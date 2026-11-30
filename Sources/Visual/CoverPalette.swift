import CoreGraphics
import Foundation

/// Extracts a harmonious 8-stop spectrum ramp from embedded cover artwork so the
/// waterfall / spectrum visualizer never clashes with the track's cover art.
enum CoverPalette {
    private static let sampleSide = 32
    private static let bucketCount = 24
    private static let darkBrightness: [Double] = [0.18, 0.30, 0.46, 0.60, 0.74, 0.85, 0.93, 0.98]
    private static let darkSaturation: [Double] = [0.45, 0.58, 0.70, 0.76, 0.74, 0.68, 0.58, 0.35]
    private static let lightBrightness: [Double] = [0.84, 0.74, 0.64, 0.56, 0.49, 0.43, 0.38, 0.32]
    private static let lightSaturation: [Double] = [0.22, 0.42, 0.62, 0.72, 0.76, 0.80, 0.82, 0.76]

    private struct Bucket {
        var weight: Double = 0
        var cosHue: Double = 0
        var sinHue: Double = 0
        var satSum: Double = 0
        var briSum: Double = 0
    }

    private struct HuePeak {
        let hue: Double
        let sat: Double
        let bri: Double
        let weight: Double
    }

    /// Builds an 8-stop `0xRRGGBB` ramp from `image` tuned for dark or light mode.
    static func ramp(from image: CGImage, isDark: Bool) -> [UInt32] {
        guard let rgba = sampleRGBA(image) else { return neutralRamp(hue: 0.61, tint: 0.08, isDark: isDark) }
        let analysis = analyzeBuckets(rgba)
        let total = analysis.totalWeight
        guard total > 0, analysis.chromaticWeight / total >= 0.05 else {
            return neutralRamp(hue: analysis.meanHue, tint: min(0.14, max(0.05, analysis.meanSat)), isDark: isDark)
        }
        let peaks = dominantPeaks(from: analysis.buckets)
        guard !peaks.isEmpty else {
            return neutralRamp(hue: analysis.meanHue, tint: 0.08, isDark: isDark)
        }
        return synthesizeRamp(peaks: peaks, isDark: isDark)
    }

    private static func sampleRGBA(_ image: CGImage) -> [UInt8]? {
        let side = sampleSide
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: &bytes, width: side, height: side, bitsPerComponent: 8,
                                  bytesPerRow: side * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        return bytes
    }

    private static func analyzeBuckets(_ rgba: [UInt8]) -> (buckets: [Bucket], chromaticWeight: Double, totalWeight: Double, meanHue: Double, meanSat: Double) {
        var buckets = [Bucket](repeating: Bucket(), count: bucketCount)
        var chromaticWeight = 0.0, totalWeight = 0.0
        var allCos = 0.0, allSin = 0.0, allSat = 0.0
        for idx in stride(from: 0, to: rgba.count, by: 4) {
            let a = Double(rgba[idx + 3]) / 255.0
            guard a > 0.25 else { continue }
            let r = min(1.0, Double(rgba[idx]) / 255.0 / a)
            let g = min(1.0, Double(rgba[idx + 1]) / 255.0 / a)
            let b = min(1.0, Double(rgba[idx + 2]) / 255.0 / a)
            let (h, s, v) = rgbToHSB(r, g, b)
            let angle = h * 2.0 * .pi
            totalWeight += 1.0
            allCos += cos(angle) * (s + 0.05)
            allSin += sin(angle) * (s + 0.05)
            allSat += s
            guard s >= 0.16, v >= 0.14, v <= 0.96 else { continue }
            let w = (0.35 + s) * (0.35 + v * (1.0 - 0.35 * abs(v - 0.6)))
            let bi = min(bucketCount - 1, max(0, Int(h * Double(bucketCount))))
            buckets[bi].weight += w
            buckets[bi].cosHue += cos(angle) * w
            buckets[bi].sinHue += sin(angle) * w
            buckets[bi].satSum += s * w
            buckets[bi].briSum += v * w
            chromaticWeight += 1.0
        }
        var meanHue = atan2(allSin, allCos) / (2.0 * .pi)
        if meanHue < 0 { meanHue += 1.0 }
        let meanSat = totalWeight > 0 ? allSat / totalWeight : 0.08
        return (buckets, chromaticWeight, totalWeight, meanHue, meanSat)
    }

    private static func dominantPeaks(from buckets: [Bucket]) -> [HuePeak] {
        let sortedIndices = buckets.indices.sorted { buckets[$0].weight > buckets[$1].weight }
        guard let topIdx = sortedIndices.first, buckets[topIdx].weight > 0 else { return [] }
        let topWeight = buckets[topIdx].weight
        var chosenIndices: [Int] = []
        var peaks: [HuePeak] = []
        for idx in sortedIndices {
            let b = buckets[idx]
            guard b.weight > 0 else { break }
            if !peaks.isEmpty && b.weight < topWeight * 0.12 { break }
            let tooClose = chosenIndices.contains { prior in
                let d = abs(prior - idx)
                return min(d, bucketCount - d) < 3
            }
            guard !tooClose else { continue }
            chosenIndices.append(idx)
            var hue = atan2(b.sinHue, b.cosHue) / (2.0 * .pi)
            if hue < 0 { hue += 1.0 }
            peaks.append(HuePeak(hue: hue, sat: b.satSum / b.weight, bri: b.briSum / b.weight, weight: b.weight))
            if peaks.count == 3 { break }
        }
        return peaks
    }

    private static func synthesizeRamp(peaks: [HuePeak], isDark: Bool) -> [UInt32] {
        let anchors: [(hue: Double, sat: Double)]
        if peaks.count == 1 {
            let p = peaks[0]
            anchors = [(wrapHue(p.hue - 0.06), p.sat), (p.hue, p.sat), (wrapHue(p.hue + 0.08), p.sat)]
        } else {
            // Order extracted hues from deeper/shadow tones to brightest/warmest peak highlight.
            let ordered = peaks.sorted { ($0.bri + ($0.sat * 0.1)) < ($1.bri + ($1.sat * 0.1)) }
            let low = ordered.first!
            let high = ordered.last!
            let mid = ordered.count == 3 ? ordered[1] : peaks[0]
            anchors = [(low.hue, low.sat), (mid.hue, mid.sat), (high.hue, high.sat)]
        }
        let maxCoverSat = min(0.95, max(0.32, (peaks.map(\.sat).max() ?? 0.65) + 0.18))
        let targetBri = isDark ? darkBrightness : lightBrightness
        let targetSat = isDark ? darkSaturation : lightSaturation
        return (0..<8).map { i in
            let t = Double(i) / 7.0
            let h = t < 0.5
                ? lerpHue(anchors[0].hue, anchors[1].hue, t * 2.0)
                : lerpHue(anchors[1].hue, anchors[2].hue, (t - 0.5) * 2.0)
            let s = min(targetSat[i], maxCoverSat)
            return hsbToHex(h: h, s: s, b: targetBri[i])
        }
    }

    private static func neutralRamp(hue: Double, tint: Double, isDark: Bool) -> [UInt32] {
        let bri = isDark ? darkBrightness : lightBrightness
        let sat = min(0.14, max(0.06, tint))
        return (0..<8).map { i in hsbToHex(h: hue, s: i == 7 ? sat * 0.6 : sat, b: bri[i]) }
    }

    private static func wrapHue(_ h: Double) -> Double {
        let r = h.truncatingRemainder(dividingBy: 1.0)
        return r < 0 ? r + 1.0 : r
    }

    private static func lerpHue(_ a: Double, _ b: Double, _ t: Double) -> Double {
        var d = b - a
        if d > 0.5 { d -= 1.0 }
        if d < -0.5 { d += 1.0 }
        return wrapHue(a + d * t)
    }

    private static func rgbToHSB(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
        let hi = max(r, max(g, b)), lo = min(r, min(g, b)), delta = hi - lo
        let s = hi > 0 ? delta / hi : 0
        guard delta > 1e-6 else { return (0, 0, hi) }
        var h: Double
        if hi == r { h = (g - b) / delta }
        else if hi == g { h = 2.0 + (b - r) / delta }
        else { h = 4.0 + (r - g) / delta }
        h /= 6.0
        if h < 0 { h += 1.0 }
        return (h, s, hi)
    }

    private static func hsbToHex(h: Double, s: Double, b: Double) -> UInt32 {
        let h6 = wrapHue(h) * 6.0
        let sector = Int(h6) % 6
        let f = h6 - floor(h6)
        let p = b * (1.0 - s), q = b * (1.0 - s * f), t = b * (1.0 - s * (1.0 - f))
        let rgb: (Double, Double, Double) = switch sector {
        case 0: (b, t, p)
        case 1: (q, b, p)
        case 2: (p, b, t)
        case 3: (p, q, b)
        case 4: (t, p, b)
        default: (b, p, q)
        }
        let ri = UInt32(min(255, max(0, Int((rgb.0 * 255.0).rounded()))))
        let gi = UInt32(min(255, max(0, Int((rgb.1 * 255.0).rounded()))))
        let bi = UInt32(min(255, max(0, Int((rgb.2 * 255.0).rounded()))))
        return (ri << 16) | (gi << 8) | bi
    }
}
