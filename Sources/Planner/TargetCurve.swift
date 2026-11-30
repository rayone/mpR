import Foundation

/// Target energy as a function of session time, built from the brief's stages.
struct TargetCurve: Sendable {
    let stages: [Stage]
    let totalSeconds: Double

    func energy(at t: Double) -> Double {
        guard let s = stages.first(where: { t >= $0.startSeconds && t < $0.endSeconds }) ?? stages.last(where: { t >= $0.endSeconds }) ?? stages.first else { return 0.5 }
        let len = max(s.endSeconds - s.startSeconds, 1e-6)
        let u = min(max((t - s.startSeconds) / len, 0), 1)
        let a = s.energyStart, b = s.energyEnd
        switch s.shape {
        case .hold: return a
        case .rise, .fall, .linear: return a + (b - a) * u
        case .valley: return a + (b - a) * sin(Double.pi * u)          // dips to `b` mid-stage, back to `a`
        case .peak: return a + (b - a) * sin(Double.pi * u)
        case .waves: return (a + b) / 2 + (b - a) / 2 * sin(4 * Double.pi * u)
        }
    }

    /// The default arc when the request names no shape: a warm-up, a long build to a peak at about two thirds,
    /// a short plateau, then a release. A set is flat only when the request asks for it ("steady", "flat").
    static func defaultStages(total: Double) -> [Stage] {
        func st(_ a: Double, _ b: Double, _ e0: Double, _ e1: Double, _ s: Stage.Shape) -> Stage {
            Stage(startSeconds: a * total, endSeconds: b * total, energyStart: e0, energyEnd: e1, shape: s, vibe: [:])
        }
        return [st(0, 0.15, 0.35, 0.5, .rise), st(0.15, 0.65, 0.5, 0.85, .rise), st(0.65, 0.8, 0.85, 0.85, .hold), st(0.8, 1, 0.85, 0.45, .fall)]
    }
}

/// Rescales raw analysis energy to 0...1 using the library's own equal-weighted 5th-95th percentile, so
/// "energy 0.8" means "high for this library". The raw series is never overwritten.
enum EnergyCalibration {
    static let version = EnergyScale.version
    static func bounds(_ tracks: [PlanningTrack]) -> (lo: Double, hi: Double) { bounds(series: tracks.map(\.energySeries)) }
    /// The same 5th to 95th percentile bounds from raw per-second series, weighted equally per track.
    static func bounds(series: [[Double]]) -> (lo: Double, hi: Double) { EnergyScale.bounds(series: series) }
    static func apply(_ tracks: [PlanningTrack]) -> [PlanningTrack] {
        let b = bounds(tracks)
        return tracks.map { t in
            var c = t
            c.energySeries = t.energySeries.map { EnergyScale.calibrate($0, bounds: b) }
            return c
        }
    }
}
