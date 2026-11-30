import Foundation

/// Comparison baselines (spec section 4/6): greedy nearest-energy whole tracks with a fixed
/// crossfade, and shuffle plus crossfade. They share the plan format so they render identically.
enum Baselines {
    static func greedy(tracks raw: [PlanningTrack], brief: SessionBrief, now: Date, config: PlannerConfig = PlannerConfig(), shuffleSeed: UInt64? = nil) -> PlanResult {
        let total = ClockPolicy.resolve(brief.ending, now: now).seconds
        let tracks = EnergyCalibration.apply(raw)
        let stages = brief.stages.isEmpty ? TargetCurve.defaultStages(total: total) : brief.stages
        let curve = TargetCurve(stages: stages, totalSeconds: total)
        let planner = Planner(config: config)
        var pool = tracks.indices.filter { planner.eligible(tracks[$0], brief) }
        var rng = shuffleSeed.map { SeededRNG(seed: $0) }
        var st = Planner.State()
        let cross = 6.0
        while st.cursor < total - config.naturalToleranceSeconds, !pool.isEmpty {
            let t0 = st.placed.isEmpty ? 0 : st.cursor - cross
            let pick: Int
            if rng != nil { pick = Int(rng!.next() % UInt64(pool.count)) }
            else {
                pick = pool.indices.min { a, b in
                    let ta = tracks[pool[a]], tb = tracks[pool[b]]
                    return abs((planner.meanEnergy(ta, 0, ta.frames) ?? 0.5) - curve.energy(at: t0)) < abs((planner.meanEnergy(tb, 0, tb.frames) ?? 0.5) - curve.energy(at: t0))
                }!
            }
            let ti = pool.remove(at: pick)
            let t = tracks[ti]
            let o = Planner.Option(track: ti, startFrame: 0, endFrame: t.frames, energyMean: nil)
            let len = t.durationSeconds
            let ch = Transitions.Choice(technique: "segue", overlapSeconds: st.placed.isEmpty ? 0 : cross, incomingRate: 1, risk: 0, reason: "baseline crossfade")
            st.placed.append(.init(option: o, rate: 1, startSeconds: t0, lengthSeconds: len, transition: st.placed.isEmpty ? nil : ch))
            st.cursor = t0 + len
        }
        guard !st.placed.isEmpty else {
            return PlanResult(plan: nil, diagnostics: PlanDiagnostics(achievedSeconds: 0, requestedSeconds: total, meanEnergyError: 0, unmet: [], infeasible: "No eligible tracks", alternatives: []))
        }
        var b = brief; b.exactStop = false
        return planner.assemble(st, tracks: tracks, brief: b, total: total, curve: curve,
                                diag: PlanDiagnostics(achievedSeconds: 0, requestedSeconds: total, meanEnergyError: 0, unmet: [], infeasible: nil, alternatives: []))
    }
}

struct SeededRNG {
    var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E3779B97F4A7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}
