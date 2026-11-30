import Accelerate
@preconcurrency import AVFoundation
import Foundation
import Synchronization

/// Measures true end-to-end network receiver latency (HTTP buffer + decode + AVR DSP + room)
/// using a brief logarithmic sine sweep played through the active stream and captured via the Mac's mic.
/// Works identically across HEOS, DLNA, Google Cast, and AirPlay with zero per-model assumptions.
enum AcousticCalibrator {
    struct Match: Sendable {
        let lagSeconds: Double
        let snr: Double
    }

    enum CalibrationError: LocalizedError {
        case micPermissionDenied
        case micUnavailable
        case signalNotDetected(snr: Double)

        var errorDescription: String? {
            switch self {
            case .micPermissionDenied:
                return "Microphone access is required to calibrate sync. Allow mpR in System Settings → Privacy & Security → Microphone."
            case .micUnavailable:
                return "Could not open the Mac microphone for sync calibration."
            case .signalNotDetected:
                return "Could not hear the calibration chirp from the receiver. Check receiver volume and try again."
            }
        }
    }

    static let sampleRate = 48_000.0
    static let chirpDuration = 0.25
    static let minConfidenceSNR = 6.5

    /// Farina exponential sine sweep (900 Hz -> 3600 Hz) with smooth 10 ms Hann fade-in/out.
    static func generateChirp(sampleRate: Double = AcousticCalibrator.sampleRate,
                              duration: Double = AcousticCalibrator.chirpDuration,
                              f0: Double = 900, f1: Double = 3600,
                              amplitude: Float = 0.28) -> [Float] {
        let count = max(1, Int((duration * sampleRate).rounded()))
        let k = log(f1 / f0) / duration
        let fade = max(1, Int((0.010 * sampleRate).rounded()))
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(i) / sampleRate
            let phase = 2.0 * Double.pi * f0 * (exp(k * t) - 1.0) / k
            var env = 1.0
            if i < fade { env = 0.5 * (1.0 - cos(Double.pi * Double(i) / Double(fade))) }
            else if i >= count - fade { env = 0.5 * (1.0 - cos(Double.pi * Double(count - 1 - i) / Double(fade))) }
            out[i] = Float(sin(phase) * env) * amplitude
        }
        return out
    }

    /// Packs mono Float32 samples into 24-bit interleaved stereo PCM matching `MixPlayer.networkTapBits`.
    static func pack24BitStereo(_ mono: [Float]) -> Data {
        var bytes = [UInt8](repeating: 0, count: mono.count * 6)
        for i in 0..<mono.count {
            let clamped = max(-1.0 as Float, min(1.0 as Float, mono[i]))
            let v = Int32((clamped * 8_388_607.0).rounded())
            let b0 = UInt8(truncatingIfNeeded: v)
            let b1 = UInt8(truncatingIfNeeded: v >> 8)
            let b2 = UInt8(truncatingIfNeeded: v >> 16)
            let off = i * 6
            bytes[off] = b0; bytes[off + 1] = b1; bytes[off + 2] = b2
            bytes[off + 3] = b0; bytes[off + 4] = b1; bytes[off + 5] = b2
        }
        return Data(bytes)
    }

    /// FFT cross-correlation (`recording * conj(template)`) with parabolic peak interpolation and SNR gating.
    static func measureLag(recording: [Float], template: [Float], sampleRate: Double,
                           minLagSeconds: Double = 0.05, maxLagSeconds: Double = 5.0) -> Match? {
        guard !template.isEmpty, recording.count > template.count else { return nil }
        let minIdx = max(0, Int((minLagSeconds * sampleRate).rounded()))
        let maxIdx = min(recording.count - template.count, Int((maxLagSeconds * sampleRate).rounded()))
        guard maxIdx > minIdx else { return nil }

        var log2n = 1
        while (1 << log2n) < (recording.count + template.count) { log2n += 1 }
        let n = 1 << log2n
        guard let setup = vDSP_create_fftsetup(vDSP_Length(log2n), FFTRadix(kFFTRadix2)) else { return nil }
        defer { vDSP_destroy_fftsetup(setup) }

        var rRe = [Float](repeating: 0, count: n), rIm = [Float](repeating: 0, count: n)
        var tRe = [Float](repeating: 0, count: n), tIm = [Float](repeating: 0, count: n)
        rRe.replaceSubrange(0..<recording.count, with: recording)
        tRe.replaceSubrange(0..<template.count, with: template)

        rRe.withUnsafeMutableBufferPointer { rr in rIm.withUnsafeMutableBufferPointer { ri in
            tRe.withUnsafeMutableBufferPointer { tr in tIm.withUnsafeMutableBufferPointer { ti in
                var rSplit = DSPSplitComplex(realp: rr.baseAddress!, imagp: ri.baseAddress!)
                var tSplit = DSPSplitComplex(realp: tr.baseAddress!, imagp: ti.baseAddress!)
                vDSP_fft_zip(setup, &rSplit, 1, vDSP_Length(log2n), FFTDirection(FFT_FORWARD))
                vDSP_fft_zip(setup, &tSplit, 1, vDSP_Length(log2n), FFTDirection(FFT_FORWARD))
                for i in 0..<n {
                    let a = rr[i], b = ri[i], c = tr[i], d = ti[i]
                    rr[i] = a * c + b * d
                    ri[i] = b * c - a * d
                }
                vDSP_fft_zip(setup, &rSplit, 1, vDSP_Length(log2n), FFTDirection(FFT_INVERSE))
            } }
        } }

        var bestIdx = minIdx
        var bestVal: Float = 0
        for k in minIdx...maxIdx {
            let v = abs(rRe[k])
            if v > bestVal { bestVal = v; bestIdx = k }
        }
        let guardBand = max(64, Int(0.02 * sampleRate))
        var sumSq: Double = 0
        var bgCount = 0
        for k in minIdx...maxIdx where abs(k - bestIdx) > guardBand {
            let v = Double(rRe[k])
            sumSq += v * v
            bgCount += 1
        }
        let rms = bgCount > 0 ? sqrt(sumSq / Double(bgCount)) : 0
        let snr = rms > 1e-9 ? Double(bestVal) / rms : 0
        guard snr >= minConfidenceSNR else { return nil }

        var refined = Double(bestIdx)
        if bestIdx > minIdx && bestIdx < maxIdx {
            let y0 = Double(abs(rRe[bestIdx - 1])), y1 = Double(abs(rRe[bestIdx])), y2 = Double(abs(rRe[bestIdx + 1]))
            let denom = y0 - 2 * y1 + y2
            if abs(denom) > 1e-9 { refined += max(-0.5, min(0.5, 0.5 * (y0 - y2) / denom)) }
        }
        return Match(lagSeconds: refined / sampleRate, snr: snr)
    }

    /// Captures mic audio while sending a chirp through `sendChirp`, returning the measured room-to-DAC latency.
    static func calibrate(sampleRate: Double = AcousticCalibrator.sampleRate,
                          listenSeconds: Double = 4.2,
                          sendChirp: @escaping @Sendable (Data) -> Void) async throws -> Match {
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        guard granted else { throw CalibrationError.micPermissionDenied }

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let hwFormat = input.inputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0,
              let targetFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: hwFormat, to: targetFmt) else {
            throw CalibrationError.micUnavailable
        }

        let chirp = generateChirp(sampleRate: sampleRate)
        let pcm = pack24BitStereo(chirp)
        let capacity = Int((listenSeconds + 0.8) * sampleRate)
        let ringBuf = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        ringBuf.initialize(repeating: 0, count: capacity)
        defer { ringBuf.deallocate() }
        let writeCount = AtomicIntBox()
        let outFramesMax = AVAudioFrameCount(ceil(Double(4096) * sampleRate / hwFormat.sampleRate)) + 64
        guard let scratchOut = AVAudioPCMBuffer(pcmFormat: targetFmt, frameCapacity: outFramesMax) else {
            throw CalibrationError.micUnavailable
        }

        input.installTap(onBus: 0, bufferSize: 2048, format: hwFormat) { buf, _ in
            guard buf.frameLength > 0, buf.frameLength <= 4096 else { return }
            scratchOut.frameLength = 0
            var err: NSError?
            nonisolated(unsafe) var fed = false
            nonisolated(unsafe) let srcBuf = buf
            converter.convert(to: scratchOut, error: &err) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true; status.pointee = .haveData; return srcBuf
            }
            guard let ch = scratchOut.floatChannelData, scratchOut.frameLength > 0 else { return }
            let n = Int(scratchOut.frameLength)
            let start = writeCount.reserve(count: n, limit: capacity)
            if start < capacity {
                let copyCount = min(n, capacity - start)
                (ringBuf + start).update(from: ch[0], count: copyCount)
            }
        }
        defer {
            input.removeTap(onBus: 0)
            engine.stop()
        }

        try engine.start()
        try await Task.sleep(for: .milliseconds(160))
        let sendIndex = min(writeCount.load(), capacity)
        sendChirp(pcm)
        try await Task.sleep(for: .milliseconds(Int(listenSeconds * 1000)))

        let totalCount = min(writeCount.load(), capacity)
        let afterSend: [Float] = sendIndex < totalCount
            ? Array(UnsafeBufferPointer(start: ringBuf + sendIndex, count: totalCount - sendIndex))
            : []
        let micLatency = max(0, input.presentationLatency)
        guard let match = measureLag(recording: afterSend, template: chirp, sampleRate: sampleRate) else {
            throw CalibrationError.signalNotDetected(snr: 0)
        }
        return Match(lagSeconds: max(0.05, match.lagSeconds - micLatency), snr: match.snr)
    }
}

private final class AtomicIntBox: @unchecked Sendable {
    private let value = Atomic<Int>(0)
    func load() -> Int { value.load(ordering: .acquiring) }
    func reserve(count: Int, limit: Int) -> Int {
        while true {
            let cur = value.load(ordering: .relaxed)
            if cur >= limit { return limit }
            let next = min(cur + count, limit)
            if value.compareExchange(expected: cur, desired: next, ordering: .acquiringAndReleasing).exchanged {
                return cur
            }
        }
    }
}
