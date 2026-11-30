import Foundation

/// How energetic each second of a plan will sound, on the planner's own calibrated 0...1 scale, so the timeline's
/// colours mean the same thing as the energy levels in the Auto DJ sheet. It reads the per-second energy series of
/// every recording the plan uses, at the source position each entry reaches at that second (rate included), and
/// averages the entries that overlap. Pure: no library or player access.
enum EnergyProfile {
    struct Series: Sendable {
        let hop: Double
        let values: [Double]
        init(hop: Double, values: [Double]) { self.hop = max(hop, 1e-6); self.values = values }
    }

    /// One value per second of the plan. A second with no analysed entry reads 0.
    static func compute(plan: MixPlan, series: [String: Series], bounds: (lo: Double, hi: Double)) -> [Double] {
        let R = Double(plan.outputRateHz)
        guard R > 0, plan.endFrame > 0 else { return [] }
        let seconds = Int((Double(plan.endFrame) / R).rounded(.up))
        var sum = [Double](repeating: 0, count: seconds), count = [Double](repeating: 0, count: seconds)
        let span = max(bounds.hi - bounds.lo, 1e-9)
        let revisionOf = Dictionary(plan.assets.map { ($0.id, ($0.revision, Double($0.sourceRateHz))) }, uniquingKeysWith: { a, _ in a })
        for e in plan.entries {
            guard let (revision, sourceRate) = revisionOf[e.asset], let s = series[revision], !s.values.isEmpty, sourceRate > 0 else { continue }
            let first = max(0, Int(Double(e.outputFrames[0]) / R)), last = min(seconds - 1, Int(Double(e.outputFrames[1] - 1) / R))
            guard first <= last else { continue }
            let rate = e.rate.first?[1] ?? 1
            for sec in first...last {
                let mid = Int64((Double(sec) + 0.5) * R)
                guard mid >= e.outputFrames[0], mid < e.outputFrames[1] else { continue }
                let src = Double(e.sourceFrames[0]) / sourceRate + Double(mid - e.outputFrames[0]) / R * rate
                let raw = s.values[min(max(Int(src / s.hop), 0), s.values.count - 1)]
                sum[sec] += min(max((raw - bounds.lo) / span, 0), 1); count[sec] += 1
            }
        }
        return (0..<seconds).map { count[$0] > 0 ? sum[$0] / count[$0] : 0 }
    }

    /// The profile reduced to `columns` values (mean of each slice), for drawing.
    static func columns(_ profile: [Double], count columns: Int) -> [Double] {
        guard columns > 0, !profile.isEmpty else { return [] }
        return (0..<columns).map { c in
            let a = c * profile.count / columns, b = max(a + 1, (c + 1) * profile.count / columns)
            let slice = profile[min(a, profile.count - 1)..<min(b, profile.count)]
            return slice.reduce(0, +) / Double(max(slice.count, 1))
        }
    }

    /// A 15 s centred moving average (7 s each side). The Auto DJ curve and the timeline under the queue both draw this,
    /// so one set reads the same in both. The planner scores the unsmoothed series.
    static func smoothed(_ v: [Double]) -> [Double] {
        let w = 7
        guard v.count > 2 * w else { return v }
        var out = [Double](repeating: 0, count: v.count), sum = 0.0
        var prefix = [0.0]; prefix.reserveCapacity(v.count + 1)
        for x in v { sum += x; prefix.append(sum) }
        for i in v.indices {
            let lo = max(0, i - w), hi = min(v.count, i + w + 1)
            out[i] = (prefix[hi] - prefix[lo]) / Double(hi - lo)
        }
        return out
    }
}
