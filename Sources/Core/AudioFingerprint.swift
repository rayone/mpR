import Foundation

/// Canonical take-stem normalization and chroma fingerprint similarity shared by Library cleanup
/// and `planR` variant grouping without cross-layer dependencies.
enum AudioFingerprint {
    static func bits(_ hex: String) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(hex.count / 2)
        var it = hex.makeIterator()
        while let a = it.next(), let b = it.next(), let v = UInt8(String([a, b]), radix: 16) {
            out.append(v)
        }
        return out
    }

    /// 1 - normalised Hamming distance over the best alignment within +/- `maxShift` frames
    /// (12 bits per 0.5 s frame = 1.5 bytes; frames are re-extracted from the bit stream).
    static func similarity(_ a: String, _ b: String, maxShift: Int = 8) -> Double {
        let x = unpack(bits(a)), y = unpack(bits(b))
        guard x.count >= 12 * 20, y.count >= 12 * 20 else { return 0 }
        var best = 0.0
        for shift in -maxShift...maxShift {
            let ox = shift > 0 ? shift * 12 : 0
            let oy = shift < 0 ? -shift * 12 : 0
            let n = min(x.count - ox, y.count - oy)
            guard n >= 12 * 20 else { continue }
            var same = 0
            for i in 0..<n where x[ox + i] == y[oy + i] { same += 1 }
            best = max(best, Double(same) / Double(n))
        }
        // Chance agreement is 0.5; rescale so 0 = unrelated and 1 = identical.
        return max(0, (best - 0.5) * 2)
    }

    private static func unpack(_ b: [UInt8]) -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(b.count * 8)
        for byte in b {
            for k in (0..<8).reversed() { out.append((byte >> UInt8(k)) & 1) }
        }
        return out
    }

    /// "Snowbear 3.0.1_raw" and "Snowbear 3.0.1" are the same take.
    static func takeStem(_ name: String) -> String {
        var s = name.lowercased()
        for suffix in ["_raw", "_mastered", " (copy)", "_copy"] where s.hasSuffix(suffix) {
            s.removeLast(suffix.count)
        }
        return s.trimmingCharacters(in: .whitespaces)
    }
}
