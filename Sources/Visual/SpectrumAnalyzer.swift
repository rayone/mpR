import Foundation
import Accelerate
import simd

/// Log-frequency spectrum and stereo scope of the processed programme (after effects, before local mute).
/// The audio-side tap only copies samples into preallocated rings under a try-lock and returns.
/// All FFT and metric math runs in `snapshot()`, called from the display link, so a slow display drops frames, never audio.
final class SpectrumAnalyzer: @unchecked Sendable {
    static let bins = 128
    static let scopeCount = 1024
    private static let scopeRingSize = 2048
    static let fftSize = 4096
    static let lowHz: Float = 30, highHz: Float = 16000
    static let floorDb: Float = -90, ceilDb: Float = 0        // one fixed dB scale for both themes; 0 dBFS is the top
    /// Band edges in Hz, log-spaced from `lowHz` to `highHz`. They do not depend on the sample rate, so they are built once.
    private static let edges: [Float] = (0...bins).map { lowHz * pow(highHz / lowHz, Float($0) / Float(bins)) }

    private let n = SpectrumAnalyzer.fftSize
    private var ring: [Float]
    private var ringL: [Float]
    private var ringR: [Float]
    private var write = 0
    private var scopeWrite = 0
    private var rate = 48000.0
    private let lock = NSLock()
    private let fft: vDSP.FFT<DSPSplitComplex>
    private let window: [Float]
    private var re: [Float], im: [Float], mags: [Float], x: [Float]
    private(set) var peakHold = [Float](repeating: 0, count: SpectrumAnalyzer.bins)
    private(set) var scopePairs = [SIMD2<Float>](repeating: .zero, count: SpectrumAnalyzer.scopeCount)
    private(set) var bassPulse: Float = 0
    private(set) var energy: Float = 0
    private(set) var centroid: Float = 0.5
    private(set) var stereoWidth: Float = 0
    private var prevBass: Float = 0
    private var scopeGain: Float = 1.0
    private var smoothed = [Float](repeating: 0, count: SpectrumAnalyzer.bins)
    private var out = [Float](repeating: 0, count: SpectrumAnalyzer.bins)

    var audioMetrics: SIMD4<Float> { SIMD4(bassPulse, energy, centroid, stereoWidth) }

    init() {
        ring = [Float](repeating: 0, count: SpectrumAnalyzer.fftSize)
        ringL = [Float](repeating: 0, count: SpectrumAnalyzer.scopeRingSize)
        ringR = [Float](repeating: 0, count: SpectrumAnalyzer.scopeRingSize)
        window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: SpectrumAnalyzer.fftSize, isHalfWindow: false)
        fft = vDSP.FFT(log2n: 12, radix: .radix2, ofType: DSPSplitComplex.self)!
        re = [Float](repeating: 0, count: SpectrumAnalyzer.fftSize / 2); im = re
        mags = re; x = [Float](repeating: 0, count: SpectrumAnalyzer.fftSize)
    }

    /// Audio-thread safe: bounded copy under a try-lock, no allocation.
    func feed(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int, sampleRate: Double) {
        guard lock.try() else { return }
        rate = sampleRate
        let scopeN = Self.scopeRingSize
        for i in 0..<count {
            let l = left[i], r = right[i]
            ring[write] = 0.5 * (l + r)
            write = (write + 1) % n
            ringL[scopeWrite] = l
            ringR[scopeWrite] = r
            scopeWrite = (scopeWrite + 1) % scopeN
        }
        lock.unlock()
    }

    func reset() {
        lock.lock()
        for i in 0..<n { ring[i] = 0 }
        for i in 0..<Self.scopeRingSize { ringL[i] = 0; ringR[i] = 0 }
        write = 0; scopeWrite = 0
        lock.unlock()
        for i in smoothed.indices { smoothed[i] = 0; peakHold[i] = 0 }
        for i in scopePairs.indices { scopePairs[i] = .zero }
        bassPulse = 0; energy = 0; centroid = 0.5; stereoWidth = 0; prevBass = 0; scopeGain = 1.0
    }

    /// 128 levels in 0...1 on a fixed -90...0 dB scale, fast attack and slow decay, plus stereo/beat metrics.
    func snapshot(decay: Float = 0.80) -> [Float] {
        lock.lock()
        let p = write, sp = scopeWrite, sr = Float(rate)
        ring.withUnsafeBufferPointer { rp in
            x.withUnsafeMutableBufferPointer { xp in
                xp.baseAddress!.update(from: rp.baseAddress! + p, count: n - p)
                (xp.baseAddress! + (n - p)).update(from: rp.baseAddress!, count: p)
            }
        }
        updateScopeAndWidth(scopePos: sp)
        lock.unlock()
        computeSpectrum(sampleRate: sr, decay: decay)
        updateSpectralMetrics()
        return smoothed
    }

    private func computeSpectrum(sampleRate sr: Float, decay: Float) {
        x.withUnsafeMutableBufferPointer { xp in
            window.withUnsafeBufferPointer { wp in vDSP_vmul(xp.baseAddress!, 1, wp.baseAddress!, 1, xp.baseAddress!, 1, vDSP_Length(n)) }
        }
        re.withUnsafeMutableBufferPointer { rp in im.withUnsafeMutableBufferPointer { ip in
            var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
            x.withUnsafeBufferPointer { xp in
                xp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2)) }
            }
            fft.forward(input: split, output: &split)
            vDSP.squareMagnitudes(split, result: &mags)
        } }
        // vDSP's real FFT is scaled x2, which cancels the Hann coherent gain of 0.5: a full-scale sine reads n/2, i.e. 0 dBFS.
        let binHz = sr / Float(n), half = n / 2, norm = 1 / Float(half)
        func magnitudeAt(_ f: Float) -> Float {
            let p = f / binHz, i = Int(p), t = p - Float(i)
            let a = mags[min(max(i, 1), half - 1)], b = mags[min(max(i + 1, 1), half - 1)]
            return (a * (1 - t) + b * t).squareRoot() * norm
        }
        let B = SpectrumAnalyzer.bins, span = SpectrumAnalyzer.ceilDb - SpectrumAnalyzer.floorDb
        for b in 0..<B {
            let f0 = Self.edges[b], f1 = Self.edges[b + 1]
            var m: Float = 0
            if (f1 - f0) < binHz { m = magnitudeAt((f0 + f1) / 2) }
            else { var f = f0; while f <= f1 { m = max(m, magnitudeAt(f)); f += binHz } }
            let db = 20 * log10(max(m, 1e-9))
            out[b] = min(max((db - SpectrumAnalyzer.floorDb) / span, 0), 1)
            smoothed[b] = max(out[b], smoothed[b] * decay)
            peakHold[b] = max(smoothed[b], peakHold[b] - 0.004)
        }
    }

    private func updateScopeAndWidth(scopePos: Int) {
        let cap = Self.scopeRingSize, count = Self.scopeCount
        let start = (scopePos - count + cap) % cap
        var midSq: Float = 0, sideSq: Float = 0, energySq: Float = 0
        for i in 0..<count {
            let idx = (start + i) % cap
            let l = ringL[idx], r = ringR[idx]
            let m = 0.5 * (l + r), s = 0.5 * (l - r)
            midSq += m * m; sideSq += s * s
            energySq += 0.5 * (l * l + r * r)
        }
        let rms = sqrt(energySq / Float(count))
        let targetGain = min(max(0.78 / max(rms * 2.6, 0.06), 0.7), 6.0)
        scopeGain = scopeGain * 0.88 + targetGain * 0.12
        for i in 0..<count {
            let idx = (start + i) % cap
            let l = ringL[idx] * scopeGain, r = ringR[idx] * scopeGain
            scopePairs[i] = SIMD2(l / (1 + 0.25 * abs(l)), r / (1 + 0.25 * abs(r)))
        }
        let mRms = sqrt(midSq / Float(count)), sRms = sqrt(sideSq / Float(count))
        let targetWidth = (mRms + sRms) > 1e-4 ? min(max(sRms / (mRms + sRms) * 2.0, 0), 1) : 0
        stereoWidth = stereoWidth * 0.65 + targetWidth * 0.35
    }

    private func updateSpectralMetrics() {
        var bassSum: Float = 0, totalSum: Float = 0, weightedSum: Float = 0
        for b in 0..<Self.bins {
            let v = smoothed[b]
            if b < 24 { bassSum += v }
            totalSum += v
            weightedSum += v * Float(b) / Float(Self.bins - 1)
        }
        let bassNow = bassSum / 24
        let flux = max(bassNow - prevBass, 0) * 5.0
        prevBass = bassNow
        bassPulse = min(max(max(bassPulse * 0.84, flux + bassNow * 0.45), 0), 1)
        energy = energy * 0.80 + (totalSum / Float(Self.bins)) * 0.20
        if totalSum > 1e-3 {
            centroid = centroid * 0.82 + (weightedSum / totalSum) * 0.18
        }
    }
}
