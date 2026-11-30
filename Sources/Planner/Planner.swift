import Foundation

struct PlannerConfig: Sendable {
    var outputRate = 48_000
    var beamWidth = 8
    var shortlist = 14
    var naturalToleranceSeconds = 15.0
    var minExcerptSeconds = 30.0
    var minAudibleSeconds = 60.0           // anything shorter is not worth a handoff
    var fadeOutSeconds = 3.0               // exact-stop ending
    var vocalThreshold = 0.55              // aligned with analyzer VOICE_GATE so sparse non-vocal beds are not falsely rejected
    var joinCost = 0.15                    // every join risks a bad handoff, so fewer and longer pieces win ties
    var trimCost = 0.5                     // scaled by the fraction of the song that is cut away
    var cutCost = 0.3                      // scaled by how far an entry or exit is from a natural one
    var libraryCost = 3.0                  // with queued tracks, a library recording costs this much more than a queued one: the queue is used unless the length forces a cut
    var avoidedForVariation: Set<String> = []
    var variationSeed: UInt64 = 0
    /// Ordered track revisions curated by the local LLM (`dj.curate`) for each phase index.
    var curatedByPhase: [Int: [String]] = [:]
    /// Revisions explicitly rejected for a specific phase by the local LLM (`dj.curate`).
    var curatedRejectedByPhase: [Int: Set<String>] = [:]
    /// Revisions rejected across all phases by the local LLM (`dj.curate`) and selected in none.
    var curatedGlobalRejected: Set<String> = []
    var version = "planner-1"
}

struct PlanResult: Sendable {
    var plan: MixPlan?
    var diagnostics: PlanDiagnostics
}

/// Standardized alias for planR's deterministic set-building engine.
typealias PlanR = Planner

/// Bounded-beam search over (asset, entry, exit, transition) options (spec section 4).
struct Planner: Sendable {
    var config = PlannerConfig()
    /// A styled phase draws on the best-fitting recordings holding at least this many times its length, so the search keeps
    /// some choice (energy, keys, tempo) without being handed the whole library.
    static let phasePoolMargin = 2.0

    /// One placed excerpt before frame arithmetic.
    struct Option: Hashable, Sendable {
        var track: Int
        var startFrame: Int64
        var endFrame: Int64
        var energyMean: Double?
        var inScore = 1.0              // how good a place to enter (1 = the song's own start)
        var outScore = 1.0             // how good a place to leave (1 = the song's own end)
    }
    struct Placed: Sendable {
        var option: Option
        var rate: Double
        var startSeconds: Double       // session time, rendered
        var lengthSeconds: Double
        var transition: Transitions.Choice?   // from the previous placement
    }
    struct State: Sendable {
        var placed: [Placed] = []
        var cost = 0.0
        var cursor = 0.0               // session time at which the last placement ends
        var used: Set<Int> = []
    }

    // MARK: Eligibility and options

    func eligible(_ t: PlanningTrack, _ b: SessionBrief) -> Bool {
        if t.banned || t.frames <= 0 || t.sampleRate <= 0 { return false }
        // A genre the listener ruled out never overrides a recording they queued themselves.
        if let ex = b.excludedGenres, !ex.isEmpty, Genre.score(t, ex) >= Genre.matchThreshold, !(b.queued?.contains(t.id) ?? false) { return false }
        if let filters = b.metricFilters, !filters.isEmpty, !(b.queued?.contains(t.id) ?? false) {
            if !filters.allSatisfy({ $0.matches(t) }) { return false }
        }
        switch b.vocal {
        case .instrumentalOnly:
            if t.measures.vocalClass == "instrumental" && (!b.wholeSongsOnly || !t.vocalSeries.isEmpty) { return true }
            // Uncertain vocal status excludes the whole track in whole-song mode.
            if b.wholeSongsOnly { return !t.vocalSeries.isEmpty && (t.vocalSeries.max() ?? 1) < config.vocalThreshold }
            return !t.vocalSeries.isEmpty
        case .vocalOnly:
            if t.measures.vocalClass == "vocal" || t.measures.vocalClass == "sparse" { return true }
            return t.measures.vocalClass == nil && !t.vocalSeries.isEmpty && (t.vocalSeries.max() ?? 0) >= config.vocalThreshold
        case .femaleOnly:
            return t.measures.vocalGender == "female" && t.measures.vocalClass != "instrumental"
        case .maleOnly:
            return t.measures.vocalGender == "male" && t.measures.vocalClass != "instrumental"
        case .none, .preferInstrumental, .preferVocal:
            return true
        }
    }

    func options(_ t: PlanningTrack, index: Int, brief b: SessionBrief) -> [Option] {
        let sr = Double(t.sampleRate)
        let firstAudible = t.firstAudibleFrame
        let lastAudible = t.lastAudibleFrame
        var starts: [Int64] = [firstAudible], ends: [Int64] = [lastAudible]
        var inScore: [Int64: Double] = [firstAudible: 1], outScore: [Int64: Double] = [lastAudible: 1]
        if t.userCues.locked {
            if let s = t.userCues.introStart { starts = [s]; inScore = [s: 1] }
            if let e = t.userCues.outroEnd ?? t.userCues.outroStart { ends = [e]; outScore = [e: 1] }
        } else if !b.wholeSongsOnly {
            for c in t.entryCues.sorted(by: { $0.score > $1.score }).prefix(3) { starts.append(c.frame); inScore[c.frame] = max(inScore[c.frame] ?? 0, c.score) }
            for c in t.exitCues.sorted(by: { $0.score > $1.score }).prefix(3) { ends.append(c.frame); outScore[c.frame] = max(outScore[c.frame] ?? 0, c.score) }
        }
        var out: [Option] = []
        for s in Set(starts).sorted() {
            for e in Set(ends).sorted() where Double(e - s) / sr >= config.minExcerptSeconds || (e == lastAudible && s == firstAudible && Double(e - s) / sr >= 10) {
                if b.vocal == .instrumentalOnly, !b.wholeSongsOnly {
                    let a = Int(Double(s) / sr), z = max(Int(Double(e) / sr), a + 1)
                    let seg = t.vocalSeries.isEmpty ? [1.0] : Array(t.vocalSeries[min(a, t.vocalSeries.count - 1)..<min(z, t.vocalSeries.count)])
                    if seg.isEmpty || (seg.max() ?? 1) >= config.vocalThreshold { continue }
                }
                out.append(Option(track: index, startFrame: s, endFrame: e, energyMean: meanEnergy(t, s, e), inScore: inScore[s] ?? 1, outScore: outScore[e] ?? 1))
            }
        }
        return out
    }

    func meanEnergy(_ t: PlanningTrack, _ s: Int64, _ e: Int64) -> Double? {
        guard !t.energySeries.isEmpty else { return nil }
        let sr = Double(t.sampleRate)
        let a = max(0, Int(Double(s) / sr / t.energyHop)), z = min(t.energySeries.count, max(a + 1, Int(Double(e) / sr / t.energyHop)))
        guard a < z else { return nil }
        return t.energySeries[a..<z].reduce(0, +) / Double(z - a)
    }

    /// Extra cost of putting `b` after `a`: two keys or two tempos at once is what makes a join sound wrong, and the
    /// transition code will not overlap them, so the planner prefers neighbours that agree. Unmeasured counts as fine,
    /// except that a confident key beside an unmeasured one costs a little: the mismatch cannot be ruled out.
    /// The key constants are not tuned against listening; they only make a far clash cost more than a typical fit gap.
    static let keyClashBase = 0.25, keyClashTwoStep = 0.14, keyClashPerStep = 0.1, keyOneSideUnknown = 0.05

    static func compatibility(_ a: PlanningTrack, _ b: PlanningTrack) -> Double {
        var c = 0.0
        if a.hasTrustedKey, b.hasTrustedKey {
            if let d = Transitions.camelotDistance(a.measures.camelot, b.measures.camelot), d > 1 {
                c += d == 2 ? keyClashTwoStep : (keyClashBase + keyClashPerStep * Double(min(d, 5)))
            }
        } else if a.hasTrustedKey != b.hasTrustedKey {
            c += keyOneSideUnknown
        }
        let beatless = (a.vibe["ambient"] ?? 0) >= 0.78 || (b.vibe["ambient"] ?? 0) >= 0.78
        if !beatless, a.hasTrustedGrid, b.hasTrustedGrid, let p = a.measures.bpm, let q = b.measures.bpm, p > 0, q > 0 {
            var x = p / q; if x > 1.8 { x /= 2 } else if x < 0.55 { x *= 2 }
            let diff = abs(x - 1)
            if diff <= 0.06 {
                c += diff * 0.8
            } else {
                c += 0.12 + min(0.55, (diff - 0.06) * 2.2)
            }
        }
        return c
    }

    /// Penalises abrupt track-to-track energy whiplash (e.g. peak -> ambient -> rap -> meditation) when the target curve did not ask for it.
    func energyStepCost(from prev: Placed, to cur: Option, start: Double, len: Double, total: Double, curve: TargetCurve) -> Double {
        guard let prevMean = prev.option.energyMean, let curMean = cur.energyMean else { return 0 }
        let prevMid = min(total, max(0, prev.startSeconds + prev.lengthSeconds * 0.5))
        let curMid = min(total, max(0, start + len * 0.5))
        let expectedDelta = curve.energy(at: curMid) - curve.energy(at: prevMid)
        let actualDelta = curMean - prevMean
        let excess = abs(actualDelta - expectedDelta)
        guard excess > 0.22 else { return 0 }
        return (excess - 0.22) * 1.8
    }

    // MARK: Cost terms

    func energyCost(_ t: PlanningTrack, _ o: Option, rate: Double, at t0: Double, curve: TargetCurve) -> Double {
        let sr = Double(t.sampleRate)
        let len = Double(o.endFrame - o.startFrame) / sr / rate
        guard !t.energySeries.isEmpty else { return 0.35 }      // unknown energy is a flat penalty, never a guess
        var sum = 0.0, sq = 0.0, n = 0.0, k = 0.0
        while k < len {
            let src = Double(o.startFrame) / sr + k * rate
            let i = min(Int(src / t.energyHop), t.energySeries.count - 1)
            let d = abs(t.energySeries[max(i, 0)] - curve.energy(at: t0 + k))
            sum += d; sq += d * d; n += 1; k += 4
        }
        guard n > 0 else { return 0 }
        return sum / n + 0.5 * sq / n                           // a sustained miss costs more than a blip
    }

    func vibeCost(_ t: PlanningTrack, _ b: SessionBrief, stage: Stage?) -> Double {
        var w = b.vibe
        if let s = stage { for (k, v) in s.vibe { w[k] = max(w[k] ?? 0, v) } }
        let total = w.values.reduce(0, +)
        guard total > 0 else { return 0 }
        guard !t.vibe.isEmpty else { return 0.25 * 0.5 }
        var score = 0.0
        for (k, v) in w { score += v * (t.vibe[k] ?? 0) }
        return 0.25 * (1 - min(score / total, 1))
    }

    func vocalCost(_ t: PlanningTrack, _ b: SessionBrief) -> Double {
        guard b.vocal == .preferInstrumental || b.vocal == .preferVocal else { return 0 }
        let mean: Double? = !t.vocalSeries.isEmpty
            ? t.vocalSeries.reduce(0, +) / Double(t.vocalSeries.count)
            : t.measures.vocalPct
        guard let v = mean else { return 0.15 }
        let clamped = min(max(v, 0), 1)
        return b.vocal == .preferInstrumental ? 0.35 * clamped : 0.35 * (1 - clamped)
    }

    func vocalOverlap(_ a: PlanningTrack, _ aEnd: Int64, _ b: PlanningTrack, _ bStart: Int64, seconds: Double) -> Double {
        vocalOverlapStatus(a, aEnd, b, bStart, seconds: seconds).risk
    }

    func vocalOverlapStatus(_ a: PlanningTrack, _ aEnd: Int64, _ b: PlanningTrack, _ bStart: Int64, seconds: Double) -> (risk: Double, unknown: Bool) {
        let win = max(seconds, 1.0)
        func windowRisk(_ t: PlanningTrack, from: Double, to: Double, isIncoming: Bool) -> (value: Double, known: Bool) {
            if !t.vocalSeries.isEmpty {
                let i = max(0, Int(from)), j = min(t.vocalSeries.count, max(i + 1, Int(to)))
                if i < j {
                    return (t.vocalSeries[i..<j].reduce(0, +) / Double(j - i), true)
                }
            }
            if isIncoming, let first = t.measures.firstVocalSec {
                return (first < to ? 0.8 : 0.0, true)
            }
            if !isIncoming, let last = t.measures.lastVocalSec {
                return (last > from ? 0.8 : 0.0, true)
            }
            return (0.5, false)
        }
        let ea = Double(aEnd) / Double(max(a.sampleRate, 1)), sb = Double(bStart) / Double(max(b.sampleRate, 1))
        let outSide = windowRisk(a, from: ea - win, to: ea, isIncoming: false)
        let inSide = windowRisk(b, from: sb, to: sb + win, isIncoming: true)
        return (max(outSide.value, 0) * 0.5 + max(inSide.value, 0) * 0.5, !(outSide.known && inSide.known))
    }

    // MARK: Search

    func plan(tracks rawTracks: [PlanningTrack], brief: SessionBrief, now: Date) -> PlanResult {
        let res = ClockPolicy.resolve(brief.ending, now: now)
        let total = res.seconds
        var diag = PlanDiagnostics(achievedSeconds: 0, requestedSeconds: total, meanEnergyError: 0, unmet: [], infeasible: nil, alternatives: [])
        guard total > 0 else {
            if case .duration = brief.ending { diag.infeasible = "No length was given. Enter a length in minutes, or queue some tracks so the set can be as long as the queue." }
            else { diag.infeasible = "The ending is already in the past; no track was started." }
            return PlanResult(plan: nil, diagnostics: diag)
        }
        let tracks = SoundCalibration.apply(VibeCalibration.apply(EnergyCalibration.apply(Variants.shareGenreEvidence(rawTracks))))
        let stages = brief.stages.isEmpty ? TargetCurve.defaultStages(total: total) : brief.stages
        let curve = TargetCurve(stages: stages, totalSeconds: total)

        // Parts that name a style or mood are planned in order: each track is scored against the part it sits in.
        let phases = brief.phases ?? []
        let queuedSet = Set(brief.queued ?? [])
        let eligibleIdx = tracks.indices.filter { eligible(tracks[$0], brief) }
        if let ex = brief.excludedGenres, !ex.isEmpty {
            let removed = tracks.indices.filter { Genre.score(tracks[$0], ex) >= Genre.matchThreshold && !queuedSet.contains(tracks[$0].id) }.count
            let blind = eligibleIdx.filter { tracks[$0].genreStrong.isEmpty }.count
            diag.notes.append("Avoiding \(ex.joined(separator: ", ")): \(removed) recording\(removed == 1 ? "" : "s") removed by their genre text. \(blind) of the \(eligibleIdx.count) remaining carry no genre text, so this could not be checked on them.")
            let queuedConflicts = eligibleIdx.filter { queuedSet.contains(tracks[$0].id) && Genre.score(tracks[$0], ex) >= Genre.matchThreshold }
            if !queuedConflicts.isEmpty {
                let conflictNames = queuedConflicts.prefix(4).map { tracks[$0].name }.joined(separator: ", ")
                diag.unmet.append("\(queuedConflicts.count) queued track\(queuedConflicts.count == 1 ? "" : "s") matched avoided genre (\(ex.joined(separator: ", "))) but \(queuedConflicts.count == 1 ? "was" : "were") kept because you queued \(queuedConflicts.count == 1 ? "it" : "them"): \(conflictNames).")
            }
        }
        if [.vocalOnly, .femaleOnly, .maleOnly].contains(brief.vocal) {
            diag.notes.append("\(brief.vocal.label): \(eligibleIdx.count) of \(tracks.count) recordings matched.")
        }
        if let filters = brief.metricFilters, !filters.isEmpty {
            let matched = tracks.indices.filter { ti in filters.allSatisfy { $0.matches(tracks[ti]) } }.count
            let summary = filters.map(\.label).joined(separator: ", ")
            diag.notes.append("Filters (\(summary)): \(matched) of \(tracks.count) recordings matched.")
        }
        // Exclude non-queued candidates that the LLM curator explicitly rejected across all stages (unless everything was rejected).
        let afterCuratorReject = eligibleIdx.filter { ti in
            queuedSet.contains(tracks[ti].id) || !config.curatedGlobalRejected.contains(tracks[ti].revision)
        }
        let all = afterCuratorReject.isEmpty ? eligibleIdx : afterCuratorReject
        if all.isEmpty {
            if let filters = brief.metricFilters, !filters.isEmpty {
                let summary = filters.map(\.label).joined(separator: ", ")
                diag.infeasible = "No recordings matched \(summary). Relax a metric filter, add a folder, or run analysis."
            } else {
                switch brief.vocal {
                case .instrumentalOnly:
                    diag.infeasible = "No eligible instrumental audio. Tracks with unknown vocal status are excluded by \"instrumental only\". Relax to \"prefer instrumental\", add a folder, or run vocal analysis."
                case .femaleOnly, .maleOnly, .vocalOnly:
                    diag.infeasible = "No recordings matched \"\(brief.vocal.label)\". Relax the vocal filter in Mix settings, add a folder, or run vocal analysis."
                default:
                    diag.infeasible = "The selected libraries contain no playable, unbanned audio."
                }
            }
            diag.alternatives = ["Add a folder", "Relax the exclusion"]
            return PlanResult(plan: nil, diagnostics: diag)
        }
        var optsAll: [Int: [Option]] = [:]
        var maxLenAll: [Int: Double] = [:]
        for ti in all {
            let os = options(tracks[ti], index: ti, brief: brief)
            optsAll[ti] = os
            let rate = Double(tracks[ti].sampleRate)
            maxLenAll[ti] = os.map { Double($0.endFrame - $0.startFrame) / rate }.max() ?? 0
        }

        // A phase that asks for a style or mood is played from the recordings that fit it best, when those hold enough audio
        // to fill it with some choice left. Ranked by fit, not cut at a fixed score: the descriptors are ranks within this
        // library, so "best fitting" is the only statement that means the same thing in every library. The pool is sized
        // from the longest usable excerpt of each track (`maxLenAll`), because that is what the search can actually place.
        // A request naming several styles ("trap, trance") fills an equal share from each, so the style that scores lower
        // is still played. A phase with no pool accepts any recording.
        var allowed: [Int: Set<Int>] = [:]
        var curatedRanks: [Int: [Int: Int]] = [:]
        for (k, ph) in phases.enumerated() where !(ph.genres.isEmpty && ph.vibe.isEmpty) {
            let need = (ph.endSeconds - ph.startSeconds) * Self.phasePoolMargin
            let groups = Genre.styleGroups(ph.genres)
            let phaseRejected = config.curatedRejectedByPhase[k] ?? []
            var pool = Set<Int>(), totalHave = 0.0
            var countedFamilies = Set<String>()       // a family plays once, so its copies add no audio beyond the first
            for group in groups {
                let share = need / Double(groups.count)
                var fits: [Int: Double] = [:]
                for ti in all where !phaseRejected.contains(tracks[ti].revision) {
                    fits[ti] = Genre.fit(tracks[ti], genres: group, vibe: ph.vibe)
                }
                var have = 0.0
                for ti in fits.keys.sorted(by: { (fits[$0] ?? 0) > (fits[$1] ?? 0) }) where !pool.contains(ti) {
                    if totalHave >= need || have >= share || (fits[ti] ?? 0) < Genre.matchThreshold { break }
                    pool.insert(ti)
                    if let f = tracks[ti].familyID, !countedFamilies.insert(f).inserted { continue }
                    let len = maxLenAll[ti] ?? 0
                    have += len
                    totalHave += len
                }
            }
            if let curatedRevs = config.curatedByPhase[k], !curatedRevs.isEmpty {
                let byRev = Dictionary(all.map { (tracks[$0].revision, $0) }, uniquingKeysWith: { a, _ in a })
                var rankMap: [Int: Int] = [:]
                for (rank, rev) in curatedRevs.enumerated() {
                    guard let ti = byRev[rev], !phaseRejected.contains(rev) else { continue }
                    let fit = Genre.fit(tracks[ti], genres: ph.genres, vibe: ph.vibe)
                    guard fit >= Genre.matchThreshold || tracks[ti].genreStrong.isEmpty else { continue }
                    rankMap[ti] = rank
                    if pool.insert(ti).inserted {
                        if let f = tracks[ti].familyID, !countedFamilies.insert(f).inserted { continue }
                        totalHave += maxLenAll[ti] ?? 0
                    }
                }
                curatedRanks[k] = rankMap
            }
            // If one requested style in a multi-style phase ("trance and melodic trap") had fewer matching tracks than its equal
            // share, top up the pool from the other matching style(s) of the phase before declaring a shortfall, rather than
            // pulling in non-matching (fit < 0.5) tracks.
            if totalHave < need, groups.count > 1 {
                var overallFits: [Int: Double] = [:]
                for ti in all where !pool.contains(ti) && !phaseRejected.contains(tracks[ti].revision) {
                    overallFits[ti] = Genre.fit(tracks[ti], genres: ph.genres, vibe: ph.vibe)
                }
                for ti in overallFits.keys.sorted(by: { (overallFits[$0] ?? 0) > (overallFits[$1] ?? 0) }) {
                    if totalHave >= need || (overallFits[ti] ?? 0) < Genre.matchThreshold { break }
                    pool.insert(ti)
                    if let f = tracks[ti].familyID, !countedFamilies.insert(f).inserted { continue }
                    totalHave += maxLenAll[ti] ?? 0
                }
            }
            let phaseTarget = ph.endSeconds - ph.startSeconds
            let short = totalHave < phaseTarget
            if short {
                let minutes = Int(pool.reduce(0.0) { $0 + (maxLenAll[$1] ?? 0) } / 60)
                diag.notes.append("Part \(k + 1) asks for a style or mood, but the library holds only \(minutes) minutes of audio to draw from, so other recordings may fill it.")
            } else if !pool.isEmpty && pool.count < all.count {
                allowed[k] = pool
            }
        }

        // A queued track that sits outside every part's pool (or below matchThreshold when a part is short) would bend the set
        // away from the request. It is kept, but played after the set (see below), not inside it.
        let offRequest = offRequestQueued(tracks: tracks, all: all, allowed: allowed, phases: phases, brief: brief)
        let ok = all.filter { !offRequest.contains($0) }
        let opts: [[Option]] = ok.map { optsAll[$0] ?? [] }
        let maxLen = maxLenAll.filter { !offRequest.contains($0.key) }
        var phaseFit: [Int: [Double]] = [:]
        for ti in ok { phaseFit[ti] = phases.map { Genre.fit(tracks[ti], genres: $0.genres, vibe: $0.vibe) } }
        diag.notes += Genre.phaseNotes(tracks: tracks, ok: ok, phases: phases, fits: phaseFit)
        diag.unmet += Genre.coverageWarnings(tracks: tracks, ok: ok, phases: phases)
        diag.unmet += Genre.weakFitWarnings(ok: ok, phases: phases, fits: phaseFit)
        let audible = zip(ok, opts).reduce(0.0) { acc, p in
            acc + (p.1.map { Double($0.endFrame - $0.startFrame) / Double(tracks[p.0].sampleRate) }.max() ?? 0)
        }
        if audible < total - config.naturalToleranceSeconds && !brief.allowRepeats {
            diag.infeasible = String(format: "These libraries contain only %.0f minutes of eligible audio for a %.0f minute request. Play a shorter set, add a folder, or enable repeats.", audible / 60, total / 60)
            diag.alternatives = ["Play a shorter set (\(Int(audible / 60)) min)", "Add a folder", "Enable repeats"]
        }
        var beam = [State()]
        var finished: [State] = []
        var deadEnds: [State] = []          // states with no unused option left: kept so an exhausted library still yields a plan
        var steps = 0
        while !beam.isEmpty, steps < 400 {
            steps += 1
            var next: [State] = []
            for st in beam {
                let remaining = total - st.cursor
                if remaining <= 0.5 { finished.append(st); continue }
                let prev = st.placed.last
                var cands: [(State, Double)] = []
                for (ti, tOpts) in zip(ok, opts) {
                    if !brief.allowRepeats && st.used.contains(ti) { continue }
                    // With repeats off, a variant family (same take re-encoded, or a near-identical sibling) plays once per set.
                    if !brief.allowRepeats, let f = tracks[ti].familyID, st.placed.contains(where: { tracks[$0.option.track].familyID == f }) { continue }
                    let t = tracks[ti]
                    let compat = prev.map { Self.compatibility(tracks[$0.option.track], t) } ?? 0
                    for o in tOpts {
                        var tr: Transitions.Choice?
                        var rate = 1.0
                        var overlap = 0.0
                        if let p = prev {
                            let pt = tracks[p.option.track]
                            if pt.id == t.id { continue }
                            let choice = join(from: p, pt, to: t, option: o, brief: brief)
                            tr = choice; rate = choice.incomingRate; overlap = choice.overlapSeconds
                        }
                        let len = Double(o.endFrame - o.startFrame) / Double(t.sampleRate) / rate
                        if len <= overlap + 1 { continue }
                        let start = prev.map { $0.startSeconds + $0.lengthSeconds - overlap } ?? 0
                        let stage = stages.first { start >= $0.startSeconds && start < $0.endSeconds }
                        var c = energyCost(t, o, rate: rate, at: start, curve: curve) * 2.0 * (len / 240).clamped(0.25, 1.5)
                        c += vibeCost(t, brief, stage: stage)
                        c += vocalCost(t, brief)
                        if !phases.isEmpty {
                            let mid = start + len / 2
                            let k = phases.firstIndex { mid < $0.endSeconds } ?? phases.count - 1
                            if let pool = allowed[k], !pool.contains(ti) { continue }
                            if config.curatedRejectedByPhase[k]?.contains(t.revision) == true, allowed[k] != nil { continue }
                            c += Genre.penalty * (1 - (phaseFit[ti]?[k] ?? 0))
                            if let rank = curatedRanks[k]?[ti] {
                                c -= max(0.10, 0.26 - Double(rank) * 0.02)
                            }
                        }
                        c += (tr?.risk ?? 0) * 0.4
                        if brief.transitionStyle == .club, let tech = tr?.technique {
                            if tech == "bassExchange" || tech == "phraseBlend" { c -= 0.55 }
                            else if tech == "segue" { c -= 0.15 }
                            else if tech == "cleanHandoff" { c += 0.25 }
                        }
                        if let p = prev {
                            c += energyStepCost(from: p, to: o, start: start, len: len, total: total, curve: curve)
                        }
                        // Fewer, longer pieces: a join costs, a trimmed song costs, and a cut where the music does not
                        // naturally enter or leave costs. In `.club` mode, BPM/Camelot compatibility is weighted higher
                        // and cue-point trims are discounted so the search chains beat-matched blends on clean cues.
                        let compatWeight = brief.transitionStyle == .club ? 1.8 : 1.0
                        c += config.joinCost + compat * compatWeight
                        let isQueued = queuedSet.contains(t.id)
                        let trimScale = brief.wholeSongsOnly ? 2.0 : (brief.transitionStyle == .club ? 0.5 : 1.0)
                        c += config.trimCost * (1 - Double(o.endFrame - o.startFrame) / Double(max(t.frames, 1))) * trimScale * (isQueued ? 2 : 1)
                        if !queuedSet.isEmpty, !isQueued { c += config.libraryCost }
                        c += config.cutCost * ((1 - o.inScore) + (1 - o.outScore))
                        if let p = prev, let f = t.familyID, f == tracks[p.option.track].familyID { c += 0.8 }   // variant cooldown
                        if let q = t.qualityScore { c -= 0.05 * q }                                              // optional evidence only
                        if config.variationSeed > 0 {
                            if config.avoidedForVariation.contains(t.revision) { c += 0.55 }
                            c += Self.variationJitter(revision: t.revision, seed: config.variationSeed)
                        }
                        if o.startFrame != t.firstAudibleFrame || o.endFrame != t.lastAudibleFrame { c += brief.wholeSongsOnly ? 1 : 0.05 }  // edits to originals
                        // Exceeding the remaining time is allowed only for the final excerpt, and costs its overshoot.
                        let end = start + len
                        if end > total + config.naturalToleranceSeconds && !brief.exactStop { c += (end - total - config.naturalToleranceSeconds) / total }
                        var ns = st
                        ns.placed.append(Placed(option: o, rate: rate, startSeconds: start, lengthSeconds: len, transition: tr))
                        ns.cursor = end
                        ns.used.insert(ti)
                        if !brief.allowRepeats {
                            let left = maxLen.reduce(0.0) { ns.used.contains($1.key) ? $0 : $0 + $1.value }
                            let shortfall = total - config.naturalToleranceSeconds - (end + left)
                            if shortfall > 0 { c += shortfall / total * 3 }
                        }
                        ns.cost += c
                        cands.append((ns, c))
                    }
                }
                if cands.isEmpty { deadEnds.append(st) }
                cands.sort { $0.1 < $1.1 }
                next += cands.prefix(config.shortlist).map(\.0)
            }
            // Retain alternatives with different elapsed times and last tracks, not just the cheapest.
            next.sort { $0.cost / max($0.cursor, 1) < $1.cost / max($1.cursor, 1) }
            var seen = Set<String>(), kept: [State] = []
            for s in next {
                let key = "\(s.placed.last?.option.track ?? -1)-\(Int(s.cursor / 15))"
                if seen.insert(key).inserted { kept.append(s) }
                if kept.count >= config.beamWidth { break }
            }
            var live: [State] = []
            for s in kept {
                if s.cursor >= total - config.naturalToleranceSeconds { finished.append(s); continue }
                live.append(s)
                // A state that stops a little short may also end the set. Without this, whole songs that cannot land
                // inside the tolerance force one more song, and a 7 minute request ran to 9.5 minutes. The final ranking
                // compares the miss on both sides, so the closer one wins.
                if s.cursor >= total * 0.85, !brief.exactStop { finished.append(s) }
            }
            beam = live
        }
        if finished.isEmpty, let best = (beam + deadEnds).max(by: { $0.cursor < $1.cursor }) { finished = [best] }   // library exhausted: report what is achievable
        guard !finished.isEmpty else {
            diag.infeasible = diag.infeasible ?? "No valid sequence could be built."
            return PlanResult(plan: nil, diagnostics: diag)
        }
        // Final ranking: add duration error.
        func finalCost(_ s: State) -> Double {
            let err = abs(s.cursor - total) / total
            let tol = brief.exactStop ? 0 : config.naturalToleranceSeconds
            // Per 3 minutes of set, not per track: dividing by the track count made many short pieces look cheap.
            return s.cost / max(s.cursor / 180, 1) + (abs(s.cursor - total) <= tol ? 0 : err * 3)
        }
        var best = finished.min { finalCost($0) < finalCost($1) }!
        var tail = 0
        if !offRequest.isEmpty {
            var asked: [String] = []
            for ph in phases { for w in ph.genres + ph.vibe.keys.sorted() where !asked.contains(w) { asked.append(w) } }
            let label = asked.joined(separator: ", ")
            let clockEnding: Bool = { if case .duration = brief.ending { return false }; return true }()
            if brief.exactStop || clockEnding {
                let why = brief.exactStop ? "this set must stop at an exact time" : "this set must end at a clock time"
                diag.unmet.append("\(offRequest.count) of your queued tracks do not suit \"\(label)\" and were left out, because \(why).")
            } else {
                let before = best.placed.count, startCursor = best.cursor
                let placedTail: State
                (placedTail, _) = appendOffRequest(best, order: offRequest, tracks: tracks, brief: brief)
                best = placedTail
                tail = best.placed.count - before
                let names = best.placed.suffix(tail).map { tracks[$0.option.track].name }
                let left = offRequest.count - tail
                var line = "\(offRequest.count) of your queued tracks do not suit \"\(label)\": " + names.prefix(4).joined(separator: ", ") + (names.count > 4 ? ", …" : "")
                line += tail > 0 ? ". They play after the set, adding \(Int((best.cursor - startCursor) / 60)) min." : "."
                if left > 0 { line += " \(left) could not be placed and were left out." }
                diag.unmet.append(line)
            }
        }
        return assemble(best, tracks: tracks, brief: brief, total: total, curve: curve, diag: diag, tail: tail)
    }

    /// Queued tracks that suit no part of the request. Even when a phase has too little matching library audio to lock `allowed[k]`,
    /// a queued track whose fit is below `matchThreshold` (e.g. Rap or Meditation against "calm pop into electronic") is still treated
    /// as off-request unless every eligible track would be excluded.
    func offRequestQueued(tracks: [PlanningTrack], all: [Int], allowed: [Int: Set<Int>], phases: [Phase], brief: SessionBrief) -> [Int] {
        guard !phases.isEmpty, let queue = brief.queued, !queue.isEmpty else { return [] }
        let order = Dictionary(zip(queue, 0...), uniquingKeysWith: { a, _ in a })
        let queued = Set(queue)
        let off = all.filter { ti in
            guard queued.contains(tracks[ti].id) else { return false }
            if config.curatedGlobalRejected.contains(tracks[ti].revision) { return true }
            return phases.indices.allSatisfy { k in
                let ph = phases[k]
                if ph.genres.isEmpty && ph.vibe.isEmpty { return false }
                if config.curatedRejectedByPhase[k]?.contains(tracks[ti].revision) == true { return true }
                if let pool = allowed[k] { return !pool.contains(ti) }
                return Genre.fit(tracks[ti], genres: ph.genres, vibe: ph.vibe) < Genre.matchThreshold
            }
        }.sorted { (order[tracks[$0].id] ?? 0) < (order[tracks[$1].id] ?? 0) }
        return off.count == all.count ? [] : off
    }

    /// How `t` follows the placement `p`: the transition choice (overlap and tempo change included) the search and the tail share.
    func join(from p: Placed, _ pt: PlanningTrack, to t: PlanningTrack, option o: Option, brief: SessionBrief) -> Transitions.Choice {
        let outro = Double(p.option.endFrame - max(p.option.startFrame, pt.userCues.outroStart ?? p.option.endFrame - Int64(30 * Double(pt.sampleRate)))) / Double(pt.sampleRate) / p.rate
        let intro = Double((t.userCues.introEnd ?? (o.startFrame + Int64(30 * Double(t.sampleRate)))) - o.startFrame) / Double(t.sampleRate)
        let overlapWindow = min(12.0, max(1.0, min(outro, intro)))
        let vo = vocalOverlapStatus(pt, p.option.endFrame, t, o.startFrame, seconds: overlapWindow)
        return Transitions.choose(out: pt, outEnd: p.option.endFrame, inc: t, inStart: o.startFrame,
                                  outroSeconds: outro, introSeconds: intro, style: brief.transitionStyle,
                                  vocalOverlapEstimate: vo.risk, unknownVocal: vo.unknown)
    }

    /// Plays the off-request queued tracks one after another following the finished set, each as its longest piece. A track
    /// whose family already plays, or that cannot be joined, is returned as skipped.
    func appendOffRequest(_ st: State, order: [Int], tracks: [PlanningTrack], brief: SessionBrief) -> (State, skipped: [Int]) {
        var s = st, skipped: [Int] = []
        for ti in order {
            let t = tracks[ti]
            if !brief.allowRepeats, let f = t.familyID, s.placed.contains(where: { tracks[$0.option.track].familyID == f }) { skipped.append(ti); continue }
            guard let o = options(t, index: ti, brief: brief).max(by: { ($0.endFrame - $0.startFrame, $0.inScore + $0.outScore) < ($1.endFrame - $1.startFrame, $1.inScore + $1.outScore) }) else { skipped.append(ti); continue }
            var tr: Transitions.Choice?, rate = 1.0, overlap = 0.0
            if let p = s.placed.last {
                let pt = tracks[p.option.track]
                if pt.id == t.id { skipped.append(ti); continue }
                let choice = join(from: p, pt, to: t, option: o, brief: brief)
                tr = choice; rate = choice.incomingRate; overlap = choice.overlapSeconds
            }
            let len = Double(o.endFrame - o.startFrame) / Double(t.sampleRate) / rate
            if len <= overlap + 1 { skipped.append(ti); continue }
            let start = s.placed.last.map { $0.startSeconds + $0.lengthSeconds - overlap } ?? 0
            s.placed.append(Placed(option: o, rate: rate, startSeconds: start, lengthSeconds: len, transition: tr))
            s.cursor = start + len
            s.used.insert(ti)
        }
        return (s, skipped)
    }

    // MARK: Frame arithmetic and plan assembly

    /// `tail` is how many of the last placements are queued tracks played after the requested set: they are part of the plan
    /// but not of the length and energy the request is judged on.
    func assemble(_ st: State, tracks: [PlanningTrack], brief: SessionBrief, total: Double, curve: TargetCurve, diag baseDiag: PlanDiagnostics, tail: Int = 0) -> PlanResult {
        let R = config.outputRate
        var diag = baseDiag
        var assets: [MixPlan.Asset] = [], assetID: [UUID: String] = [:]
        var entries: [MixPlan.Entry] = [], transitions: [MixPlan.Transition] = []
        var outCursor: Int64 = 0
        var prevEnd: Int64 = 0
        var errSum = 0.0, errN = 0.0
        var setCursor: Int64 = 0
        let fade = Int64(0.010 * Double(R))                        // 10 ms click suppression

        for (i, p) in st.placed.enumerated() {
            let t = tracks[p.option.track]
            if assetID[t.id] == nil {
                assetID[t.id] = "a\(assets.count + 1)"
                assets.append(.init(id: assetID[t.id]!, path: t.path, revision: t.revision, sourceRateHz: t.sampleRate))
            }
            var srcStart = p.option.startFrame, srcEnd = p.option.endFrame
            var outLen = PlanMath.outputFrames(sourceFrames: srcEnd - srcStart, sourceRate: t.sampleRate, outputRate: R, rate: p.rate)
            var overlapFrames: Int64 = 0
            if i > 0 { overlapFrames = Int64(((p.transition?.overlapSeconds ?? 0) * Double(R)).rounded()) }
            let outStart = i == 0 ? 0 : prevEnd - overlapFrames
            var gain: [[Double]]? = nil
            let isLast = i == st.placed.count - 1
            // Ending policy: exact stop truncates the final entry at the requested frame with a fade.
            let target = Int64((total * Double(R)).rounded())
            if isLast, brief.exactStop {
                outLen = max(1, target - outStart)
                srcEnd = min(srcStart + Int64(Double(outLen) / Double(R) * p.rate * Double(t.sampleRate)), t.frames)
                if srcEnd - srcStart < 1 { srcEnd = srcStart + 1 }
                let fadeLen = min(Int64(config.fadeOutSeconds * Double(R)), outLen)
                gain = [[Double(max(outLen - fadeLen, 0)), 1], [Double(outLen), 0]]
                if brief.wholeSongsOnly { diag.unmet.append("Whole songs only conflicts with an exact stop; the last track is faded at the requested time.") }
            }
            let tech = p.transition?.technique ?? "start"
            if i > 0, overlapFrames == 0 {
                let prevTrack = tracks[st.placed[i - 1].option.track]
                // A song left in the middle fades over 1.5 s; one that reached its own ending is only de-clicked.
                let leftAtEnd = st.placed[i - 1].option.endFrame >= prevTrack.frames - Int64(((prevTrack.measures.trailingSilence ?? 0) + 1.5) * Double(prevTrack.sampleRate))
                    || prevTrack.measures.ending == .abrupt
                let outFade = leftAtEnd ? fade : Int64(1.5 * Double(R))
                // Gapless handoff or cut: short ramps instead of an abrupt edge.
                gain = (gain ?? []) + [[0, 0], [Double(min(fade, outLen)), 1]]
                gain = gain!.sorted { $0[0] < $1[0] }
                var dedup: [[Double]] = []; for g in gain! where dedup.last?[0] != g[0] { dedup.append(g) }
                gain = dedup
                if var prevEntry = entries.popLast() {
                    let n = prevEntry.outputFrames[1] - prevEntry.outputFrames[0]
                    let f = min(outFade, n / 2)
                    var g = prevEntry.gain ?? [[0, 1]]
                    if let last = g.last?[0], last < Double(n - f) { g.append([Double(n - f), 1]); g.append([Double(n), 0]) }
                    prevEntry.gain = g; entries.append(prevEntry)
                }
            }
            let e = MixPlan.Entry(id: "e\(i + 1)", asset: assetID[t.id]!, sourceFrames: [srcStart, srcEnd],
                                  outputFrames: [outStart, outStart + outLen], rate: [[0, p.rate]], gain: gain,
                                  eq: nil,
                                  cues: t.userCues.locked ? t.userCues : nil)
            if i > 0, overlapFrames > 0 {
                var tr = MixPlan.Transition(from: "e\(i)", to: "e\(i + 1)", outputFrames: [outStart, outStart + overlapFrames], curve: "equalPowerV1", technique: tech)
                if tech == "bassExchange" {   // outgoing bass leaves as the incoming bass arrives, on the phrase boundary
                    tr.fromEQ = .init(bypass: false, lowDb: [[0, 0], [Double(overlapFrames), -24]])
                    tr.toEQ = .init(bypass: false, lowDb: [[0, -24], [Double(overlapFrames) / 2, -24], [Double(overlapFrames), 0]])
                }
                transitions.append(tr)
            }
            entries.append(e)
            prevEnd = outStart + outLen
            outCursor = prevEnd
            if i < st.placed.count - tail { setCursor = prevEnd }
            srcStart = p.option.startFrame
            // Achieved-energy error over this entry.
            let sr = Double(t.sampleRate)
            var k = 0.0
            while k < Double(outLen) / Double(R), !t.energySeries.isEmpty, i < st.placed.count - tail {
                let i2 = min(Int((Double(srcStart) / sr + k * p.rate) / t.energyHop), t.energySeries.count - 1)
                errSum += abs(t.energySeries[max(i2, 0)] - curve.energy(at: Double(outStart) / Double(R) + k)); errN += 1; k += 4
            }
        }
        let plan = MixPlan(outputRateHz: R, endFrame: outCursor, assets: assets, entries: entries, transitions: transitions,
                           masterEffects: [], brief: brief, plannerVersion: config.version)
        do { try PlanMath.validate(plan, portable: false) } catch {
            diag.infeasible = "Internal plan validation failed: \(error)"
            return PlanResult(plan: nil, diagnostics: diag)
        }
        diag.achievedSeconds = Double(setCursor) / Double(R)
        diag.meanEnergyError = errN > 0 ? errSum / errN : 0
        let tol = brief.exactStop ? 0.001 : config.naturalToleranceSeconds
        if abs(diag.achievedSeconds - total) > tol {
            diag.unmet.append(String(format: "Planned %.0f s against %.0f s requested.", diag.achievedSeconds, total))
        }
        if tracks.contains(where: { $0.energySeries.isEmpty }) { diag.unmet.append("Some tracks have no energy analysis; their fit is unscored.") }
        if diag.meanEnergyError > 0.25 { diag.unmet.append(String(format: "Energy follows the requested arc only loosely (mean error %.2f); the library may lack material for part of it.", diag.meanEnergyError)) }
        let blends = transitions.filter { $0.technique != "segue" }.count, segues = transitions.filter { $0.technique == "segue" }.count
        let clean = max(entries.count - 1 - transitions.count, 0)
        var srcSum = 0.0, fullSum = 0.0
        for (k, p) in st.placed.enumerated() where k < entries.count { srcSum += Double(p.option.endFrame - p.option.startFrame) / Double(tracks[p.option.track].sampleRate); fullSum += tracks[p.option.track].durationSeconds }
        diag.notes.append(String(format: "%d tracks, on average %.0f s of a %.0f s song. Joins: %d beat-matched blends, %d short overlaps, %d clean handoffs (used when key or tempo clash, or the song already ended).",
                                 entries.count, srcSum / Double(max(entries.count, 1)), fullSum / Double(max(entries.count, 1)), blends, segues, clean))
        return PlanResult(plan: plan, diagnostics: diag)
    }

    /// Deterministic small tie-breaker jitter (`0 ..< 0.22`) when the user clicks "Build again" (`variationSeed > 0`).
    private static func variationJitter(revision: String, seed: UInt64) -> Double {
        var h: UInt64 = 14_695_981_039_346_656_037 ^ (seed &* 1_099_511_628_211)
        for byte in revision.utf8 {
            h ^= UInt64(byte)
            h &*= 1_099_511_628_211
        }
        return Double(h % 2200) / 10_000.0
    }
}

extension Double {
    func clamped(_ lo: Double, _ hi: Double) -> Double { Swift.min(Swift.max(self, lo), hi) }
}
