import Foundation

/// Shared equal-weighted 5th–95th percentile energy calibration so the library UI, deck timelines,
/// and `planR` use the same 0...1 scale across a library without overwriting raw measurements.
enum EnergyScale {
    static let version = "pct-v2"

    /// Equal-weighted bounds across per-track energy series: each non-empty track contributes up to
    /// 16 evenly spaced samples so long tracks do not dominate short ones.
    static func bounds(series: [[Double]]) -> (lo: Double, hi: Double) {
        var samples: [Double] = []
        samples.reserveCapacity(series.count * 16)
        for s in series where !s.isEmpty {
            let k = min(16, s.count)
            if k == 1 {
                samples.append(s[0])
            } else {
                for j in 0..<k {
                    samples.append(s[j * (s.count - 1) / (k - 1)])
                }
            }
        }
        return percentileBounds(samples)
    }

    /// 5th–95th percentile bounds over scalar per-track energy means.
    static func bounds(values: [Double]) -> (lo: Double, hi: Double) {
        percentileBounds(values)
    }

    static func calibrate(_ raw: Double, bounds: (lo: Double, hi: Double)) -> Double {
        let span = bounds.hi - bounds.lo
        guard span > 1e-6 else { return min(max(raw, 0), 1) }
        return min(max((raw - bounds.lo) / span, 0), 1)
    }

    private static func percentileBounds(_ raw: [Double]) -> (lo: Double, hi: Double) {
        guard raw.count >= 5 else { return (0, 1) }
        let sorted = raw.sorted()
        let lo = sorted[Int(Double(sorted.count - 1) * 0.05)]
        let hi = sorted[Int(Double(sorted.count - 1) * 0.95)]
        return hi - lo > 1e-6 ? (lo, hi) : (0, 1)
    }
}
