import Foundation

/// Pure evaluation of a plan's gain, rate and EQ automation at an output frame. No audio
/// objects, so the same code drives live playback, offline render and tests.
struct Automation: Sendable {
    let plan: MixPlan
    private let entryByID: [String: MixPlan.Entry]
    private let incoming: [String: MixPlan.Transition]   // keyed by `to`
    private let outgoing: [String: MixPlan.Transition]   // keyed by `from`

    init(plan: MixPlan) {
        self.plan = plan
        entryByID = Dictionary(uniqueKeysWithValues: plan.entries.map { ($0.id, $0) })
        incoming = Dictionary(plan.transitions.map { ($0.to, $0) }, uniquingKeysWith: { a, _ in a })
        outgoing = Dictionary(plan.transitions.map { ($0.from, $0) }, uniquingKeysWith: { a, _ in a })
    }

    /// Linear gain of an entry at an absolute output frame (entry gain curve x transition curve).
    func gain(entry e: MixPlan.Entry, at frame: Int64) -> Double {
        let off = Double(frame - e.outputFrames[0])
        var g = PlanMath.interpolate(e.gain ?? [], at: off, default: 1)
        if let t = incoming[e.id], frame >= t.outputFrames[0] {
            g *= factor(t, frame: frame, incoming: true)
        }
        if let t = outgoing[e.id], frame >= t.outputFrames[0] {
            g *= factor(t, frame: frame, incoming: false)
        }
        return g
    }

    private func factor(_ t: MixPlan.Transition, frame: Int64, incoming: Bool) -> Double {
        let start = t.outputFrames[0], end = t.outputFrames[1]
        if frame >= end { return incoming ? 1 : 0 }
        let off = Double(frame - start)
        if t.curve == "explicit" {
            return PlanMath.interpolate((incoming ? t.toGain : t.fromGain) ?? [], at: off, default: incoming ? 1 : 0)
        }
        let u = off / Double(end - start)
        let ep = PlanMath.equalPower(u)
        return incoming ? ep.inc : ep.out
    }

    /// Source seconds consumed per output second at an output frame.
    func rate(entry e: MixPlan.Entry, at frame: Int64) -> Double {
        PlanMath.interpolate(e.rate, at: Double(frame - e.outputFrames[0]), default: 1)
    }

    /// Low/mid/high EQ in dB at a frame: the entry's own EQ plus any transition EQ.
    func eq(entry e: MixPlan.Entry, at frame: Int64) -> (low: Double, mid: Double, high: Double) {
        func band(_ eq: MixPlan.EQ?, _ pick: (MixPlan.EQ) -> [[Double]]?, origin: Int64) -> Double {
            guard let eq, !eq.bypass, let pts = pick(eq) else { return 0 }
            return PlanMath.interpolate(pts, at: Double(frame - origin), default: 0)
        }
        var low = band(e.eq, { $0.lowDb }, origin: e.outputFrames[0])
        var mid = band(e.eq, { $0.midDb }, origin: e.outputFrames[0])
        var high = band(e.eq, { $0.highDb }, origin: e.outputFrames[0])
        func accumulate(_ t: MixPlan.Transition?, incoming: Bool) {
            guard let t, frame >= t.outputFrames[0], let q = incoming ? t.toEQ : t.fromEQ, !q.bypass else { return }
            let o = t.outputFrames[0]
            let at = min(Double(frame - o), Double(t.outputFrames[1] - o))
            low += q.lowDb.map { PlanMath.interpolate($0, at: at, default: 0) } ?? 0
            mid += q.midDb.map { PlanMath.interpolate($0, at: at, default: 0) } ?? 0
            high += q.highDb.map { PlanMath.interpolate($0, at: at, default: 0) } ?? 0
        }
        accumulate(incoming[e.id], incoming: true)
        accumulate(outgoing[e.id], incoming: false)
        return (low, mid, high)
    }

    func entries(activeAt frame: Int64) -> [MixPlan.Entry] {
        plan.entries.filter { frame >= $0.outputFrames[0] && frame < $0.outputFrames[1] }
    }

    /// Next frame after `frame` at which an entry starts or ends, or the plan end.
    func nextBoundary(after frame: Int64) -> Int64 {
        var b = plan.endFrame
        for e in plan.entries {
            for f in e.outputFrames where f > frame && f < b { b = f }
        }
        return b
    }
}
