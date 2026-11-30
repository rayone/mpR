import Foundation

/// Chooses a handoff technique and its overlap from the two passages (spec section 5).
enum Transitions {
    struct Choice: Equatable {
        var technique: String            // cleanHandoff | segue | phraseBlend | bassExchange | cut
        var overlapSeconds: Double
        var incomingRate: Double         // source seconds per output second for the incoming entry
        var risk: Double                 // 0...1, feeds the planner cost
        var reason: String
    }

    static func camelotDistance(_ a: String?, _ b: String?) -> Int? {
        CamelotKey.distance(a, b)
    }

    /// `outroSeconds`/`introSeconds` are the rendered spans available for overlap (cue windows).
    static func choose(out: PlanningTrack, outEnd: Int64, inc: PlanningTrack, inStart: Int64,
                       outroSeconds: Double, introSeconds: Double, style: SessionBrief.TransitionStyle,
                       vocalOverlapEstimate: Double, unknownVocal: Bool = false) -> Choice {
        let o = out.measures, i = inc.measures
        let outAbrupt = o.ending == .abrupt || o.ending == .truncated
        let gridOK = out.hasTrustedGrid && inc.hasTrustedGrid && (o.beatStability ?? 0) >= 0.74 && (i.beatStability ?? 0) >= 0.74
            && (o.meter ?? 4) == (i.meter ?? 4)
        let ratio = gridOK ? o.bpm.flatMap { p in i.bpm.map { q in p / q } } : nil
        // Half/double tempo equivalence.
        var r = ratio
        if let x = r { if x > 1.8 { r = x / 2 } else if x < 0.55 { r = x * 2 } }
        let tempoOK = r.map { abs($0 - 1) <= 0.06 } ?? false
        let keyDist = out.hasTrustedKey && inc.hasTrustedKey ? camelotDistance(o.camelot, i.camelot) : nil
        let keyOK = keyDist.map { $0 <= 1 } ?? true

        if style == .wholeSongs || outAbrupt || (o.ending == .resolved && outroSeconds < 3) {
            return Choice(technique: "cleanHandoff", overlapSeconds: 0, incomingRate: 1, risk: 0.05,
                          reason: outAbrupt ? "abrupt ending supports a cut, not an outro blend" : "resolved ending preserved")
        }
        let maxBlendVocal = style == .club ? 0.42 : 0.35
        if tempoOK, keyOK, let r, vocalOverlapEstimate < maxBlendVocal, let bpm = o.bpm, bpm > 0 {
            let bar = barLength(out: out, bpm: bpm, meter: o.meter ?? 4)
            if bar.isFinite, bar > 0.25 {
                let want = (style == .club ? 64.0 : 32.0) * 60.0 / bpm   // 16-bar club blend or 8-bar subtle blend
                let cap = min(outroSeconds, introSeconds)
                var len = want
                while len > cap && len > 2 * bar { len /= 2 }           // multiple-phrase fallbacks
                len = (len / bar).rounded(.down) * bar
                if len >= 2 * bar {
                    len = phaseSnappedOverlap(target: len, bar: bar, out: out, outEnd: outEnd, inc: inc, inStart: inStart, cap: cap)
                    let strong = style == .club && energyAt(out, frame: outEnd, trailing: true) > 0.5
                    return Choice(technique: strong ? "bassExchange" : "phraseBlend", overlapSeconds: len,
                                  incomingRate: min(max(r, 0.94), 1.06), risk: 0.1 + (keyDist.map { Double($0) * 0.05 } ?? 0.1),
                                  reason: "stable grids, \(Int((len / bar).rounded())) bars")
                }
            }
        }
        if style == .club && !tempoOK && vocalOverlapEstimate < 0.5 && energyAt(inc, frame: inStart, trailing: false) > 0.6 {
            return Choice(technique: "cut", overlapSeconds: 0, incomingRate: 1, risk: 0.3, reason: "tempo mismatch, strong incoming accent")
        }
        // Unknown or partially unknown vocal status shortens overlaps cleanly rather than forbidding them;
        // only a measured vocal conflict (> 0.5) forces a clean handoff.
        let isUnknownVocal = unknownVocal || abs(vocalOverlapEstimate - 0.5) <= 1e-9
        var tempoClash = false
        if out.hasTrustedGrid, inc.hasTrustedGrid, let p = o.bpm, let q = i.bpm, p > 0, q > 0 {
            var x = p / q; if x > 1.8 { x /= 2 } else if x < 0.55 { x *= 2 }
            tempoClash = abs(x - 1) > 0.08
        }
        let keyClash = out.hasTrustedKey && inc.hasTrustedKey && (keyDist ?? 0) > 1
        let fading = o.ending == .fade
        let room = min(max(outroSeconds, 0), max(introSeconds, 0))
        var seg = min(isUnknownVocal ? 4.0 : (style == .club ? 8.0 : 6.0), room)
        if fading {
            seg = min(max(seg, 8), room)
        } else if tempoClash || keyClash {
            // Clashing non-fading endings never overlap.
            seg = 0
        }
        if seg >= 2, vocalOverlapEstimate <= 0.5 + 1e-9 {
            return Choice(technique: "segue", overlapSeconds: seg, incomingRate: 1, risk: 0.2 + vocalOverlapEstimate * 0.3,
                          reason: fading ? "dying tail: the next track comes in under it" : isUnknownVocal ? "short segue, vocals unknown" : "short radio segue")
        }
        return Choice(technique: "cleanHandoff", overlapSeconds: 0, incomingRate: 1, risk: 0.15 + vocalOverlapEstimate * 0.2,
                      reason: tempoClash || keyClash ? "key or tempo clash: no overlap" : gridOK ? "vocal conflict" : "grid not reliable enough for a blend")
    }

    private static func energyAt(_ track: PlanningTrack, frame: Int64, trailing: Bool, windowSeconds: Double = 8.0) -> Double {
        guard !track.energySeries.isEmpty, track.sampleRate > 0 else { return 0 }
        let sec = Double(frame) / Double(track.sampleRate)
        let from = trailing ? max(0, sec - windowSeconds) : sec
        let to = trailing ? sec : sec + windowSeconds
        let a = max(0, Int(from / track.energyHop))
        let b = min(track.energySeries.count, max(a + 1, Int(ceil(to / track.energyHop))))
        guard a < b else { return 0 }
        return track.energySeries[a..<b].reduce(0, +) / Double(b - a)
    }

    private static func barLength(out: PlanningTrack, bpm: Double, meter: Int) -> Double {
        var bar = 60.0 / bpm * Double(meter)
        if out.downbeatFrames.count >= 3, out.sampleRate > 0 {
            let d = zip(out.downbeatFrames.dropFirst(), out.downbeatFrames).map { Double($0 - $1) / Double(out.sampleRate) }.sorted()
            if d[d.count / 2] > 0.25 { bar = d[d.count / 2] }
        }
        return bar
    }

    /// Shifts a bar-aligned overlap only when reliable beat grids show a sub-beat phase offset between `outEnd` and `inStart`.
    private static func phaseSnappedOverlap(target: Double, bar: Double, out: PlanningTrack, outEnd: Int64,
                                            inc: PlanningTrack, inStart: Int64, cap: Double) -> Double {
        guard out.beatFrames.count >= 4, inc.beatFrames.count >= 4, out.sampleRate > 0, inc.sampleRate > 0 else { return target }
        let srOut = Double(out.sampleRate), srIn = Double(inc.sampleRate)
        let lastBeats = out.beatFrames.filter { $0 <= outEnd }
        guard let lastOutBeat = lastBeats.last, let firstInBeat = inc.beatFrames.first(where: { $0 >= inStart }) else { return target }
        let beatStep = bar / Double(max(out.measures.meter ?? 4, 1))
        guard beatStep > 0.1 else { return target }
        let outPhase = Double(outEnd - lastOutBeat) / srOut
        let inPhase = Double(firstInBeat - inStart) / srIn
        var delta = (outPhase - inPhase).truncatingRemainder(dividingBy: beatStep)
        if delta > beatStep * 0.5 { delta -= beatStep } else if delta < -beatStep * 0.5 { delta += beatStep }
        guard abs(delta) > 0.02 else { return target }
        let adjusted = target + delta
        return adjusted >= 2 * bar && adjusted <= cap ? adjusted : target
    }
}
