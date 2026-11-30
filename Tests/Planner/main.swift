import Foundation
var failures = 0
func check(_ c: Bool, _ m: String, line: Int = #line) { if !c { print("  FAIL (line \(line)): \(m)"); failures += 1 } else { print("  ok: \(m)") } }

let SR = 48000
func track(_ n: Int, secs: Double, energy: Double, bpm: Double? = 124, vocal: Double? = 0, family: String? = nil, key: String? = "8A") -> PlanningTrack {
    var t = PlanningTrack(id: UUID(), revision: "rev\(n)", name: "t\(n)", path: "/m/t\(n).mp3", sampleRate: SR, frames: Int64(secs * Double(SR)))
    t.energySeries = Array(repeating: energy, count: Int(secs)); t.energyHop = 1
    if let b = bpm { t.measures.bpm = b; t.measures.bpmConfident = true; t.measures.beatStability = 0.97; t.measures.meter = 4
        let beat = 60 / b; t.beatFrames = stride(from: 0.0, to: secs, by: beat).map { Int64($0 * Double(SR)) }
        t.downbeatFrames = stride(from: 0.0, to: secs, by: beat * 4).map { Int64($0 * Double(SR)) } }
    if let v = vocal { t.vocalSeries = Array(repeating: v, count: Int(secs)) }
    t.measures.camelot = key; t.keyConfirmed = key != nil; t.familyID = family
    t.measures.endingKind = EndingKind.resolved.rawValue
    return t
}
// A library of 40 tracks across the energy range, ~3-4 min each.
var lib: [PlanningTrack] = (0..<40).map { track($0, secs: 180 + Double($0 % 5) * 20, energy: 0.1 + 0.8 * Double($0 % 10) / 9) }

let tz = TimeZone(identifier: "Australia/Perth")!
var cal = Calendar(identifier: .gregorian); cal.timeZone = tz
let now = cal.date(from: DateComponents(year: 2026, month: 11, day: 15, hour: 23, minute: 40))!
func valleyBrief(minutes: Double, exact: Bool = false) -> SessionBrief {
    let T = minutes * 60
    let st = [Stage(startSeconds: 0, endSeconds: T * 0.18, energyStart: 0.8, energyEnd: 0.8, shape: .hold, vibe: [:]),
              Stage(startSeconds: T * 0.18, endSeconds: T * 0.40, energyStart: 0.8, energyEnd: 0.35, shape: .linear, vibe: [:]),
              Stage(startSeconds: T * 0.40, endSeconds: T * 0.56, energyStart: 0.35, energyEnd: 0.35, shape: .hold, vibe: [:]),
              Stage(startSeconds: T * 0.56, endSeconds: T, energyStart: 0.35, energyEnd: 0.85, shape: .rise, vibe: [:])]
    var b = SessionBrief(originalText: "valley", ending: .duration(seconds: T), stages: st)
    b.exactStop = exact
    return b
}
let planner = Planner()

// 1. 45-minute valley, natural finish.
let t0 = Date()
let r = planner.plan(tracks: lib, brief: valleyBrief(minutes: 45), now: now)
let ms = Date().timeIntervalSince(t0) * 1000
print("  planning latency: \(Int(ms)) ms for 45 min over \(lib.count) tracks")
check(r.plan != nil, "plan produced: \(r.diagnostics.infeasible ?? "ok")")
if let p = r.plan {
    check(abs(r.diagnostics.achievedSeconds - 2700) <= 15, "natural finish within +/-15 s (got \(Int(r.diagnostics.achievedSeconds)) s)")
    check((try? PlanMath.validate(p, portable: false)) != nil, "plan validates")
    check(p.entries.count >= 10, "uses many tracks (\(p.entries.count))")
    let ids = p.entries.map(\.asset); check(Set(ids).count == ids.count, "no asset repeats when repeats are off")
    // Energy follows the valley: opening and closing excerpts higher than the middle.
    func entryEnergy(_ e: MixPlan.Entry) -> Double {
        let a = p.assets.first { $0.id == e.asset }!; let t = lib.first { $0.revision == a.revision }!
        return t.energySeries.reduce(0, +) / Double(t.energySeries.count)
    }
    let n = p.entries.count
    let open = p.entries.prefix(2).map(entryEnergy).reduce(0, +) / 2
    let mid = p.entries[(n / 2 - 1)...(n / 2)].map(entryEnergy).reduce(0, +) / 2
    let close = p.entries.suffix(2).map(entryEnergy).reduce(0, +) / 2
    check(open > mid && close > mid, String(format: "valley shape: open %.2f, middle %.2f, close %.2f", open, mid, close))
    check(r.diagnostics.meanEnergyError < 0.2, String(format: "mean energy error %.3f < 0.2", r.diagnostics.meanEnergyError))
    // Arithmetic from the plan itself: sum of entry lengths minus overlaps equals endFrame.
    let sum = p.entries.reduce(Int64(0)) { $0 + ($1.outputFrames[1] - $1.outputFrames[0]) }
    let ov = p.transitions.reduce(Int64(0)) { $0 + ($1.outputFrames[1] - $1.outputFrames[0]) }
    check(sum - ov == p.endFrame, "audible frames = sum(entries) - sum(overlaps) = endFrame (\(p.endFrame))")
    // Deterministic replay of the plan JSON.
    let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
    let again = planner.plan(tracks: lib, brief: valleyBrief(minutes: 45), now: now)
    check((try? enc.encode(p)) == (try? enc.encode(again.plan!)), "same inputs give an identical plan")
    // Baselines on the same library.
    let g = Baselines.greedy(tracks: lib, brief: valleyBrief(minutes: 45), now: now)
    let s = Baselines.greedy(tracks: lib, brief: valleyBrief(minutes: 45), now: now, shuffleSeed: 7)
    print(String(format: "  energy error: planner %.3f, greedy %.3f, shuffle %.3f", r.diagnostics.meanEnergyError, g.diagnostics.meanEnergyError, s.diagnostics.meanEnergyError))
    check(r.diagnostics.meanEnergyError <= g.diagnostics.meanEnergyError + 0.02, "planner is no worse than greedy on arc fidelity")
    check(r.diagnostics.meanEnergyError < s.diagnostics.meanEnergyError, "planner beats shuffle on arc fidelity")
}

// 2. Exact stop: the plan ends on the requested output frame; whole-songs conflict is reported.
let rx = planner.plan(tracks: lib, brief: valleyBrief(minutes: 12, exact: true), now: now)
check(rx.plan?.endFrame == Int64(12 * 60 * SR), "exact stop ends at exactly \(12 * 60 * SR) frames (got \(rx.plan?.endFrame ?? -1))")
var ws = valleyBrief(minutes: 12, exact: true); ws.wholeSongsOnly = true
let rw = planner.plan(tracks: lib, brief: ws, now: now)
check(rw.diagnostics.unmet.contains { $0.contains("Whole songs") }, "whole-songs vs exact-stop conflict is surfaced, never silent")

// 3. Infeasible: 26 minutes of eligible audio for a long request.
let small = Array(lib.prefix(8))
let tooLong = planner.plan(tracks: Array(small.prefix(2)), brief: valleyBrief(minutes: 45), now: now)
check(tooLong.diagnostics.infeasible?.contains("minutes of eligible audio") == true, "short library: \(tooLong.diagnostics.infeasible ?? "nil")")
check(tooLong.diagnostics.alternatives.contains { $0.contains("repeats") }, "offers enabling repeats")
check(tooLong.plan != nil && tooLong.diagnostics.achievedSeconds > 0 && tooLong.diagnostics.achievedSeconds < 2700, "exhausted library still returns the best achievable plan (\(Int(tooLong.diagnostics.achievedSeconds)) s) with the explanation attached")
// Regression: five 100 s tracks, 600 s requested, repeats off: every path dead-ends at 500 s. Must not be "no valid sequence".
let five = (0..<5).map { track(100 + $0, secs: 100, energy: 0.5) }
let dead = planner.plan(tracks: five, brief: SessionBrief(originalText: "x", ending: .duration(seconds: 600), stages: []), now: now)
check(dead.plan != nil && dead.diagnostics.achievedSeconds > 400 && dead.diagnostics.infeasible != nil, "dead-end beam returns the longest path (\(Int(dead.diagnostics.achievedSeconds)) s of 600) and says why")
var rep = valleyBrief(minutes: 20); rep.allowRepeats = true
let withRepeats = planner.plan(tracks: Array(lib.prefix(3)), brief: rep, now: now)
let missed = abs(withRepeats.diagnostics.achievedSeconds - 1200) > 15
check(withRepeats.plan != nil && withRepeats.diagnostics.achievedSeconds > 1100, "repeats allowed fills a short library (\(Int(withRepeats.diagnostics.achievedSeconds)) s)")
check(!missed || withRepeats.diagnostics.unmet.contains { $0.contains("Planned") }, "a miss beyond the tolerance is reported, never claimed as a fit")

// 4. Expired deadline starts nothing.
var past = valleyBrief(minutes: 5); past.ending = .deadline(instant: now.addingTimeInterval(-10), timeZoneID: tz.identifier)
check(planner.plan(tracks: lib, brief: past, now: now).plan == nil, "expired deadline plans no track")

// 5. Instrumental only: unknown vocal status excluded; known instrumental accepted.
var unknown = lib; for i in unknown.indices { unknown[i].vocalSeries = [] }
var io = valleyBrief(minutes: 10); io.vocal = .instrumentalOnly
let ioUnknown = planner.plan(tracks: unknown, brief: io, now: now)
check(ioUnknown.plan == nil && ioUnknown.diagnostics.infeasible?.contains("unknown vocal") == true || ioUnknown.diagnostics.infeasible?.contains("vocal") == true, "instrumental only excludes unknown vocal status")
var mixed = lib; for i in 0..<20 { mixed[i].vocalSeries = Array(repeating: 0.9, count: mixed[i].vocalSeries.count) }
let ioMixed = planner.plan(tracks: mixed, brief: io, now: now)
if let p = ioMixed.plan {
    let vocalRevs = Set(mixed.filter { ($0.vocalSeries.max() ?? 0) > 0.5 }.map(\.revision))
    check(!p.assets.contains { vocalRevs.contains($0.revision) }, "instrumental only never schedules a vocal track")
} else { check(false, "instrumental plan should exist: \(ioMixed.diagnostics.infeasible ?? "")") }

// 6. Variant cooldown: siblings are not placed back to back when alternatives exist.
var fam = lib; for i in 0..<fam.count { fam[i].familyID = "f\(i / 2)" }   // pairs of siblings
if let p = planner.plan(tracks: fam, brief: valleyBrief(minutes: 30), now: now).plan {
    let famOf: [String: String] = Dictionary(uniqueKeysWithValues: fam.map { ($0.revision, $0.familyID!) })
    var adjacent = 0
    for i in 1..<p.entries.count {
        let a = p.assets.first { $0.id == p.entries[i - 1].asset }!, b = p.assets.first { $0.id == p.entries[i].asset }!
        if famOf[a.revision] == famOf[b.revision] { adjacent += 1 }
    }
    check(adjacent == 0, "no back-to-back variant siblings (\(adjacent))")
}

// 7. Banned tracks never play; missing analysis is tolerated.
var banned = lib; banned[5].banned = true
check(!(planner.plan(tracks: banned, brief: valleyBrief(minutes: 20), now: now).plan?.assets.contains { $0.revision == banned[5].revision } ?? false), "banned track excluded")
var bare = lib.map { t -> PlanningTrack in var c = t; c.measures = Measures(); c.keyConfirmed = false; c.beatFrames = []; c.downbeatFrames = []; c.vocalSeries = []; return c }
let rb = planner.plan(tracks: bare, brief: valleyBrief(minutes: 20), now: now)
check(rb.plan != nil, "plans with no grids, keys or vocal data (only duration and energy)")
if let p = rb.plan { check(!p.transitions.contains { $0.technique == "phraseBlend" || $0.technique == "bassExchange" }, "no beatmatch without a reliable grid") }
var noEnergy = lib.map { t -> PlanningTrack in var c = t; c.energySeries = []; return c }
check(planner.plan(tracks: noEnergy, brief: valleyBrief(minutes: 20), now: now).plan != nil, "plans with every energy series missing")
noEnergy = []

// 8. Transition selection.
let a = track(1, secs: 200, energy: 0.5), bT = track(2, secs: 200, energy: 0.5, key: "8B")
let tc = Transitions.choose(out: a, outEnd: a.frames, inc: bT, inStart: 0, outroSeconds: 40, introSeconds: 40, style: .subtle, vocalOverlapEstimate: 0.05)
check(tc.technique == "phraseBlend" && tc.overlapSeconds > 0, "stable grids and compatible key give a phrase blend (\(tc.technique), \(String(format: "%.1f", tc.overlapSeconds)) s)")
var uncertainKey = bT; uncertainKey.keyConfirmed = false; uncertainKey.measures.camelot = "2A"
var absentKey = uncertainKey; absentKey.measures.camelot = nil
let uncertainChoice = Transitions.choose(out: a, outEnd: a.frames, inc: uncertainKey, inStart: 0, outroSeconds: 40, introSeconds: 40, style: .subtle, vocalOverlapEstimate: 0.05)
let absentChoice = Transitions.choose(out: a, outEnd: a.frames, inc: absentKey, inStart: 0, outroSeconds: 40, introSeconds: 40, style: .subtle, vocalOverlapEstimate: 0.05)
check(uncertainChoice.technique == absentChoice.technique && uncertainChoice.risk == absentChoice.risk,
      "an uncertain key is treated like an unknown key")
var shaky = bT; shaky.measures.beatStability = 0.5
check(Transitions.choose(out: a, outEnd: a.frames, inc: shaky, inStart: 0, outroSeconds: 40, introSeconds: 40, style: .subtle, vocalOverlapEstimate: 0.05).technique != "phraseBlend", "low-confidence grid cannot authorise a beatmatch")
var abrupt = a; abrupt.measures.endingKind = EndingKind.abrupt.rawValue
check(Transitions.choose(out: abrupt, outEnd: a.frames, inc: bT, inStart: 0, outroSeconds: 40, introSeconds: 40, style: .subtle, vocalOverlapEstimate: 0.05).technique == "cleanHandoff", "abrupt ending gets a clean handoff, not an outro blend")
check(Transitions.choose(out: a, outEnd: a.frames, inc: bT, inStart: 0, outroSeconds: 40, introSeconds: 40, style: .wholeSongs, vocalOverlapEstimate: 0.05).technique == "cleanHandoff", "whole-songs style protects source content")
let club = Transitions.choose(out: a, outEnd: a.frames, inc: bT, inStart: 0, outroSeconds: 60, introSeconds: 60, style: .club, vocalOverlapEstimate: 0.05)
check(club.overlapSeconds >= tc.overlapSeconds, "club style overlaps at least as long as subtle")
check(Transitions.camelotDistance("8A", "9A") == 1 && Transitions.camelotDistance("8A", "8B") == 1 && Transitions.camelotDistance("1A", "12A") == 1, "camelot distance wraps")

// 9. Genre evidence and ordered phases: a named genre wins, a mention in passing does not, a thin pool is filled.
func tagged(_ n: Int, comments: String, genre: String? = nil) -> PlanningTrack {
    var t = track(n, secs: 200, energy: 0.5)
    var tags = ["comments": comments]; if let g = genre { tags["genre"] = g }
    (t.genreStrong, t.genreWeak) = Genre.evidence(tags: tags)
    return t
}
let trapTrack = { (n: Int) in tagged(n, comments: "English, 140 BPM, Dark Trap, trap hi-hats, 808 sub-bass") }
let popTrack = { (n: Int) in tagged(n, comments: "English, 90 BPM, Electropop, Dark Pop with Trap influences, trap hi-hats, distorted 808") }
check(Genre.containsWord("dark trap", "trap") && !Genre.containsWord("something popular", "pop"), "genre words match whole words only")
check(Genre.score(popTrack(1), ["trap"]) < Genre.matchThreshold, "'with Trap influences' and 'trap hi-hats' do not make a pop song a trap song")
check(Genre.score(trapTrack(1), ["trap"]) >= Genre.matchThreshold, "a lead descriptor naming trap matches")
check(Genre.score(tagged(1, comments: "", genre: "Trap"), ["trap"]) >= Genre.matchThreshold, "a genre tag matches")
func trapPhase(_ minutes: Double) -> [Phase] { [Phase(startSeconds: 0, endSeconds: minutes * 60, genres: ["trap"], vibe: [:])] }
var trapBrief = valleyBrief(minutes: 20); trapBrief.phases = trapPhase(20)
let genreMix = (0..<8).map { trapTrack($0) } + (8..<16).map { popTrack($0) }
let gr = planner.plan(tracks: genreMix, brief: trapBrief, now: now)
let used = Set(gr.plan?.assets.map(\.revision) ?? [])
check(gr.plan != nil && !used.isEmpty && used.allSatisfy { r in genreMix.first { $0.revision == r }.map { Genre.score($0, ["trap"]) >= Genre.matchThreshold } ?? false },
      "a 20 minute trap part uses only trap tracks when eight of them fill it (\(used.count) used)")
var thin = trapBrief; thin.ending = .duration(seconds: 40 * 60); thin.phases = trapPhase(40)
let tr2 = planner.plan(tracks: genreMix, brief: thin, now: now)
check(tr2.plan != nil && tr2.diagnostics.notes.contains { $0.hasPrefix("Part 1") }, "a thin tagged pool is filled from the rest and the part is explained")
let none = planner.plan(tracks: (0..<12).map { popTrack($0) }, brief: trapBrief, now: now)
check(none.plan != nil && none.diagnostics.notes.contains { $0.contains("none tagged") }, "no tagged match still yields a plan, and says it ranked by measured mood")

// 10. Queue first: tracks the listener queued are kept when they fit, the rest of the length is filled from the library,
//     and queued tracks that do not fit the length are left out.
func lengthOf(_ p: MixPlan?) -> Double { Double(p?.endFrame ?? 0) / Double(p?.outputRateHz ?? 48000) }
let queued = (0..<4).map { track(100 + $0, secs: 200, energy: 0.3 + 0.15 * Double($0)) }
let libraryTracks = (0..<30).map { track(200 + $0, secs: 200, energy: 0.1 + 0.8 * Double($0 % 10) / 9) }
func revs(_ p: MixPlan?) -> Set<String> { Set(p?.assets.map(\.revision) ?? []) }
var qb = valleyBrief(minutes: 20); qb.queued = queued.map(\.id)
let fits = planner.plan(tracks: queued + libraryTracks, brief: qb, now: now)
check(fits.plan != nil && revs(fits.plan).isSuperset(of: Set(queued.map(\.revision))), "a 20 minute set uses all four queued tracks and fills the rest from the library (\(revs(fits.plan).count) tracks)")
check(revs(fits.plan).count > queued.count, "library tracks are added when the queue is shorter than the length")
// Short requests must land near the length, not run a whole song over it (a 7 minute request used to give 9.5).
for minutes in [7.0, 12.0, 17.0] {
    var sb = valleyBrief(minutes: minutes); sb.queued = queued.map(\.id)
    let sp = planner.plan(tracks: queued + libraryTracks, brief: sb, now: now)
    let target = minutes * 60, got = lengthOf(sp.plan)
    check(sp.plan != nil && abs(got - target) <= max(40, 0.12 * target), String(format: "a %.0f minute set with a queue is %.0f s, within 12%% of %.0f s", minutes, got, target))
}
// The queue preference is what keeps queued tracks: same tracks, same brief, queued ids set or not.
let offBeat = (0..<4).map { track(300 + $0, secs: 200, energy: 0.04) }          // far from the valley curve, so energy alone rejects them
let withQueue = { () -> SessionBrief in var b = valleyBrief(minutes: 20); b.queued = offBeat.map(\.id); return b }()
let kept = planner.plan(tracks: offBeat + libraryTracks, brief: withQueue, now: now)
let ignored = planner.plan(tracks: offBeat + libraryTracks, brief: valleyBrief(minutes: 20), now: now)
check(revs(kept.plan).isSuperset(of: Set(offBeat.map(\.revision))), "queued tracks that fit the arc badly are still used when they are queued")
check(revs(ignored.plan).isDisjoint(with: Set(offBeat.map(\.revision))), "the same tracks are not used when nothing is queued (the preference is what keeps them)")
// A queue alone, with no library to add from: 13 minutes from four 200 s songs uses all four.
var onlyQueue = valleyBrief(minutes: 13); onlyQueue.queued = queued.map(\.id)
let qOnly = planner.plan(tracks: queued, brief: onlyQueue, now: now)
check(qOnly.plan != nil && revs(qOnly.plan) == Set(queued.map(\.revision)), "a queue alone can make the set (\(revs(qOnly.plan).count) of 4 used)")
// A part with no style and no mood fits every track equally, so it adds no cost to any of them.
check(Genre.fit(track(1, secs: 100, energy: 0.5), genres: [], vibe: [:]) == 1, "a part with no style or mood scores every track 1")
check(Genre.phaseNotes(tracks: [track(1, secs: 100, energy: 0.5)], ok: [0], phases: [Phase(startSeconds: 0, endSeconds: 600, genres: [], vibe: [:])], fits: [0: [1]]).first?.contains("only the energy target applies") == true, "such a part is described as energy-only")

// 11. Phases: trap, then trance, then ambient, in that order, on a library with known moods.
func moody(_ n: Int, _ v: [String: Double]) -> PlanningTrack {
    var t = track(n, secs: 200, energy: 0.5)
    t.vibe = v.mapValues { min($0 + Double(n % 7) * 0.01, 1) }
    return t
}
let trapV: [String: Double] = ["dark": 0.9, "aggressive": 0.8, "driving": 0.6, "tense": 0.5, "uplifting": 0.1, "calm": 0.1, "ambient": 0.1, "energetic": 0.5]
let tranceV: [String: Double] = ["uplifting": 0.9, "driving": 0.8, "energetic": 0.8, "bright": 0.5, "dark": 0.1, "calm": 0.1, "ambient": 0.1]
let ambientV: [String: Double] = ["ambient": 0.9, "calm": 0.9, "dreamy": 0.8, "dark": 0.2, "uplifting": 0.1, "driving": 0.1, "energetic": 0.1]
let moods = (0..<8).map { moody(300 + $0, trapV) } + (0..<8).map { moody(400 + $0, tranceV) } + (0..<8).map { moody(500 + $0, ambientV) }
func group(_ revision: String) -> Int { revision.hasPrefix("rev3") ? 0 : revision.hasPrefix("rev4") ? 1 : 2 }
var phased = SessionBrief(originalText: "phased", ending: .duration(seconds: 1800), stages: [])
phased.phases = [Phase(startSeconds: 0, endSeconds: 540, genres: ["trap"], vibe: [:]),
                 Phase(startSeconds: 540, endSeconds: 1260, genres: ["trance"], vibe: [:]),
                 Phase(startSeconds: 1260, endSeconds: 1800, genres: ["ambient"], vibe: [:])]
let pr = planner.plan(tracks: moods, brief: phased, now: now)
let order = pr.plan.map { p in p.entries.compactMap { e in p.assets.first { $0.id == e.asset }.map { group($0.revision) } } } ?? []
check(order.first == 0 && order.last == 2 && zip(order, order.dropFirst()).allSatisfy { $0 <= $1 }, "tracks follow the order trap, trance, ambient: \(order)")
check(Set(order) == [0, 1, 2], "every named style is played")

// 12. Joins: clashing keys or tempos are not laid over each other; a dying tail may be.
var ja = track(601, secs: 200, energy: 0.5, bpm: 124, key: "8A"), jb = track(602, secs: 200, energy: 0.5, bpm: 124, key: "8A")
let same = Transitions.choose(out: ja, outEnd: ja.frames, inc: jb, inStart: 0, outroSeconds: 40, introSeconds: 40, style: .subtle, vocalOverlapEstimate: 0.5)
check(same.overlapSeconds >= 2, "compatible neighbours may overlap (\(same.technique), \(same.overlapSeconds) s)")
jb.measures.camelot = "3B"; jb.measures.bpm = 150
let clash = Transitions.choose(out: ja, outEnd: ja.frames, inc: jb, inStart: 0, outroSeconds: 40, introSeconds: 40, style: .subtle, vocalOverlapEstimate: 0.5)
check(clash.overlapSeconds == 0 && clash.technique == "cleanHandoff", "clashing key and tempo get a clean handoff, no overlap (\(clash.technique), \(clash.overlapSeconds) s)")
ja.measures.endingKind = EndingKind.fade.rawValue
let dying = Transitions.choose(out: ja, outEnd: ja.frames, inc: jb, inStart: 0, outroSeconds: 40, introSeconds: 40, style: .subtle, vocalOverlapEstimate: 0.5)
check(dying.technique == "segue" && dying.overlapSeconds >= 8, "a fading tail is overlapped even across a clash (\(dying.overlapSeconds) s)")

// 13. Whole songs: with songs long enough, the plan prefers few long pieces over many scraps.
let longs = (0..<30).map { track(700 + $0, secs: 240, energy: 0.1 + 0.8 * Double($0 % 10) / 9) }
let lp = planner.plan(tracks: longs, brief: valleyBrief(minutes: 45), now: now)
let pieceMean = lp.plan.map { p in p.entries.map { Double($0.sourceFrames[1] - $0.sourceFrames[0]) / Double(SR) }.reduce(0, +) / Double(p.entries.count) } ?? 0
check(pieceMean >= 150, String(format: "a 45 minute set from 240 s songs averages %.0f s per piece, not scraps", pieceMean))

// 14. Ruled-out genres: a recording whose genre text names one is never played; one without genre text cannot be judged.
var exBrief = valleyBrief(minutes: 20); exBrief.excludedGenres = ["rap"]
let rapper = tagged(800, comments: "English, 90 BPM, Hip Hop, Rap, boom bap drums")
let clean = (0..<8).map { tagged(810 + $0, comments: "English, 120 BPM, Electronic, House, warm pads") }
let exr = planner.plan(tracks: [rapper] + clean, brief: exBrief, now: now)
check(exr.plan != nil && !(exr.plan?.assets.contains { $0.revision == rapper.revision } ?? true), "a recording tagged rap is never planned when rap is ruled out")
check(exr.diagnostics.notes.contains { $0.contains("Avoiding") }, "the plan says what it removed and what it could not check")
var qex = valleyBrief(minutes: 20); qex.excludedGenres = ["rap"]; qex.queued = [rapper.id]
let qexr = planner.plan(tracks: [rapper] + clean, brief: qex, now: now)
check(qexr.plan?.assets.contains { $0.revision == rapper.revision } == true, "a track the listener queued is not removed by Avoid")
// 15. A spec built from parts: the set starts louder than it ends.
var pathSpec = SetSpec(); pathSpec.parts = [.init(energy: 0.7), .init(energy: 0.3), .init(energy: 0.12)]; pathSpec.lengthMinutes = 30
let pathBrief = pathSpec.brief(lengthSeconds: 1800)
let pathLib = (0..<20).map { n -> PlanningTrack in
    var t = track(900 + n, secs: 200, energy: 0.1 + 0.85 * Double(n) / 19)
    t.vibe = ["energetic": Double(n) / 19, "calm": 1 - Double(n) / 19, "ambient": 1 - Double(n) / 19]
    return t
}
let pathPlan = planner.plan(tracks: pathLib, brief: pathBrief, now: now)
func energyOf(_ rev: String) -> Double { pathLib.first { $0.revision == rev }.map { $0.energySeries.first ?? 0 } ?? 0 }
let pathEnergies = pathPlan.plan.map { p in p.entries.compactMap { e in p.assets.first { $0.id == e.asset }.map { energyOf($0.revision) } } } ?? []
check(pathEnergies.count >= 4 && (pathEnergies.prefix(2).reduce(0, +) / 2) > (pathEnergies.suffix(2).reduce(0, +) / 2) + 0.2,
      "the set starts energetic and ends quiet: \(pathEnergies.map { String(format: "%.2f", $0) })")

// 16. Energy profile (the timeline): per-second, on the library's calibrated scale, overlaps averaged, rate respected.
do {
    let R = 48000
    func entry(_ id: String, _ asset: String, src: [Int64], out: [Int64], rate: Double = 1) -> MixPlan.Entry {
        .init(id: id, asset: asset, sourceFrames: src, outputFrames: out, rate: [[0, rate]])
    }
    let pl = MixPlan(outputRateHz: R, endFrame: Int64(14 * R),
        assets: [.init(id: "a", path: "a", revision: "ra", sourceRateHz: R), .init(id: "b", path: "b", revision: "rb", sourceRateHz: 24000)],
        entries: [entry("e1", "a", src: [0, Int64(8 * R)], out: [0, Int64(8 * R)]),
                  entry("e2", "b", src: [0, 12 * 24000], out: [Int64(6 * R), Int64(14 * R)], rate: 1.5)],
        transitions: [])
    // a: 0.2 for 4 s then 0.8; b: rises 0.1 per second from 0. Bounds 0...1 leave values as they are.
    let sa = EnergyProfile.Series(hop: 1, values: [0.2, 0.2, 0.2, 0.2, 0.8, 0.8, 0.8, 0.8])
    let sb = EnergyProfile.Series(hop: 1, values: (0..<12).map { Double($0) / 10 })
    let prof = EnergyProfile.compute(plan: pl, series: ["ra": sa, "rb": sb], bounds: (0, 1))
    check(prof.count == 14, "one value per second of the plan (\(prof.count))")
    check(abs(prof[0] - 0.2) < 1e-9 && abs(prof[5] - 0.8) < 1e-9, "a lone entry reads its own series at the position it has reached")
    check(abs(prof[6] - (0.8 + 0.0) / 2) < 0.06, String(format: "where two entries overlap the values are averaged (%.2f)", prof[6]))
    // Two plans identical except for the entry's rate. At second 10 only e2 is playing, 4.5 s into it: rate 1 reads b's
    // series at 4.5 s (0.4), rate 2 at 9 s (0.9). A profile that ignored `rate` would give 0.4 for both.
    func rated(_ r: Double) -> Double {
        let p = MixPlan(outputRateHz: R, endFrame: Int64(14 * R), assets: pl.assets,
                        entries: [entry("e1", "a", src: [0, Int64(8 * R)], out: [0, Int64(8 * R)]), entry("e2", "b", src: [0, 12 * 24000], out: [Int64(6 * R), Int64(14 * R)], rate: r)], transitions: [])
        return EnergyProfile.compute(plan: p, series: ["ra": sa, "rb": sb], bounds: (0, 1))[10]
    }
    check(abs(rated(1) - 0.4) < 0.01 && abs(rated(2) - 0.9) < 0.01, String(format: "the rate moves through the series: second 10 reads %.2f at rate 1 and %.2f at rate 2", rated(1), rated(2)))
    let scaled = EnergyProfile.compute(plan: pl, series: ["ra": sa], bounds: (0.2, 0.8))
    check(abs(scaled[0] - 0) < 1e-9 && abs(scaled[5] - 1) < 1e-9, "bounds rescale energy to 0...1 exactly like the planner's calibration")
    check(scaled[10] == 0, "a second with no analysed entry reads 0, not a guess")
    let cols = EnergyProfile.columns([0, 0, 1, 1], count: 2)
    check(cols == [0, 1] && EnergyProfile.columns([], count: 4).isEmpty && EnergyProfile.columns([0.5, 0.5], count: 5).count == 5, "columns reduce the profile for drawing, and never invent data")
    let sm = EnergyProfile.smoothed((0..<40).map { $0 < 20 ? 0.0 : 1.0 })
    check(sm.count == 40 && sm[0] == 0 && sm[39] == 1 && sm[19] > 0 && sm[19] < 0.5 && sm[20] > 0.5 && sm[20] < 1 && EnergyProfile.smoothed([0.2, 0.9]) == [0.2, 0.9],
          "smoothed softens a step over about 15 s, keeps the ends and the length, and leaves a short series alone")
    let b = EnergyCalibration.bounds(series: [Array(repeating: 0.5, count: 30), (0..<30).map { Double($0) / 30 }])
    check(b.lo < b.hi, "bounds from raw series are a real range")
}

// 17. A free-text style with no profile next to a known one must not dilute it.
do {
    var dark = track(1, secs: 100, energy: 0.5); dark.vibe = ["dark": 0.9, "aggressive": 0.8, "driving": 0.6, "tense": 0.5]
    let alone = Genre.fit(dark, genres: ["trap"], vibe: [:])
    let withUnknown = Genre.fit(dark, genres: ["trap", "nonsense"], vibe: [:])
    check(alone > 0.5 && abs(alone - withUnknown) < 1e-9, String(format: "styles [trap, nonsense] fit a dark track like [trap] (%.3f vs %.3f)", alone, withUnknown))
    check(Genre.fit(dark, genres: ["nonsense"], vibe: [:]) == 0, "a style nothing knows and no recording carries fits nothing")
}

// 18. A request in the listener's own words must pick that kind of music, not whatever fits the energy curve.
// The library has no genre tags, so every decision rests on the measured mood descriptors (a heuristic, not a genre model).
do {
    func make(_ n: Int, _ kind: String, _ v: [String: Double]) -> PlanningTrack {
        var t = track(n, secs: 200, energy: 0.3 + 0.6 * Double(n % 7) / 6)     // energy is spread evenly, so it cannot decide
        t.name = "\(kind)-\(n)"
        t.vibe = v.mapValues { min($0 + Double(n % 7) * 0.01, 1) }
        return t
    }
    let base: [String: Double] = ["dark": 0.1, "bright": 0.1, "warm": 0.1, "driving": 0.1, "uplifting": 0.1, "calm": 0.1,
                                  "energetic": 0.1, "ambient": 0.1, "tense": 0.1, "dreamy": 0.1, "aggressive": 0.1]
    func v(_ over: [String: Double]) -> [String: Double] { base.merging(over) { _, new in new } }
    let kinds: [(String, [String: Double])] = [
        ("trap", v(["dark": 0.9, "aggressive": 0.7, "driving": 0.7, "tense": 0.5, "energetic": 0.4])),
        ("trance", v(["uplifting": 0.9, "driving": 0.8, "energetic": 0.8, "bright": 0.6, "dreamy": 0.4])),
        ("ambient", v(["ambient": 0.9, "calm": 0.9, "dreamy": 0.8, "warm": 0.4])),
        ("pop", v(["bright": 0.8, "warm": 0.7, "uplifting": 0.6, "energetic": 0.5, "driving": 0.3])),
        ("metal", v(["aggressive": 0.9, "energetic": 0.9, "tense": 0.7, "dark": 0.5, "driving": 0.4])),
    ]
    let library = kinds.enumerated().flatMap { ki, k in (0..<20).map { make(1000 + ki * 100 + $0, k.0, k.1) } }   // 4000 s of each kind: one kind can fill the 1800 s phase twice over
    /// Plans a 30 minute set and returns the kind of each picked recording and the achieved length in seconds.
    func picked(_ brief: SessionBrief) -> (kinds: [String], seconds: Double) {
        let r = planner.plan(tracks: library, brief: brief, now: now)
        let kinds = r.plan.map { p in p.entries.compactMap { e in p.assets.first { $0.id == e.asset }.flatMap { a in library.first { $0.revision == a.revision }?.name.split(separator: "-").first.map(String.init) } } } ?? []
        return (kinds, r.diagnostics.achievedSeconds)
    }
    func phaseBrief(_ styles: [String]) -> SessionBrief {
        var b = SessionBrief(originalText: styles.joined(separator: " "), ending: .duration(seconds: 1800), stages: [])
        b.phases = [Phase(startSeconds: 0, endSeconds: 1800, genres: styles, vibe: [:])]
        return b
    }
    /// The brief the app builds from what the interpreter returned, through the real `SetSpec.resolve` path.
    func resolvedBrief(_ styles: [String]) -> SessionBrief {
        var x = InterpreterWorker.Extraction()
        var stage = InterpreterWorker.Extraction.Stage(); stage.styles = styles
        x.stages = [stage]; x.durationPhrase = "30 minutes"
        let r = SetSpec.resolve(x, now: now, timeZone: tz)
        return r.spec.brief(lengthSeconds: 1800, ending: r.ending, endingPhrase: nil)
    }
    // (what the listener typed, the kinds that are right, the kinds that must not appear, the kinds that must each be played)
    let requests: [([String], Set<String>, Set<String>, Set<String>)] = [
        (["dream trap trance"], ["trap", "trance", "ambient"], ["pop", "metal"], ["trap", "trance"]),   // the interpreter returns this as ONE style
        (["trap", "trance"], ["trap", "trance"], ["pop", "metal", "ambient"], ["trap", "trance"]),
        (["dark trap"], ["trap"], ["pop", "ambient", "trance"], ["trap"]),
        (["uplifting trance"], ["trance"], ["metal", "ambient", "trap"], ["trance"]),
        (["heavy metal"], ["metal"], ["pop", "ambient", "trance"], ["metal"]),
        (["ambient pads"], ["ambient"], ["pop", "metal", "trap"], ["ambient"]),
    ]
    for (styles, right, wrong, each) in requests {
        // Both routes: the phase built by hand, and the one the app builds from the interpreter's extraction.
        for (route, brief) in [("phase", phaseBrief(styles)), ("resolved", resolvedBrief(styles))] {
            let (kindsPicked, seconds) = picked(brief)
            let good = kindsPicked.filter { right.contains($0) }.count
            let bad = kindsPicked.filter { wrong.contains($0) }.count
            let summary = Dictionary(grouping: kindsPicked, by: { $0 }).mapValues(\.count).sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
            // Length: the same 12% the queue-seeded tests allow for a natural finish (the last song is not cut to the second).
            check(!kindsPicked.isEmpty && bad == 0 && Double(good) / Double(max(kindsPicked.count, 1)) >= 0.8 && each.isSubset(of: Set(kindsPicked)) && abs(seconds - 1800) <= 0.12 * 1800,
                  "[\(route)] \"\(styles.joined(separator: ", "))\" plays each of \(each.sorted().joined(separator: "/")), none of \(wrong.sorted().joined(separator: "/")), for \(Int(seconds)) s: \(summary)")
        }
    }
    // A request for "electronic" must not count a trance or synthwave recording as the wrong genre: both are electronic.
    var tranceTagged = make(5001, "trance", kinds[1].1); (tranceTagged.genreStrong, tranceTagged.genreWeak) = Genre.evidence(tags: ["comments": "English, trance / vocal trance, tenor male vocal"])
    var plainTrance = tranceTagged; plainTrance.genreStrong = ""
    check(Genre.fit(tranceTagged, genres: ["electronic"], vibe: [:]) == Genre.fit(plainTrance, genres: ["electronic"], vibe: [:]), "a request for electronic does not cap a recording tagged trance")

    // Queued tracks that suit no part of the request are kept but play after it, with an advisory, and do not bend the set.
    func kindOf(_ p: MixPlan, _ e: MixPlan.Entry) -> String { p.assets.first { $0.id == e.asset }.flatMap { a in library.first { $0.revision == a.revision }?.name.split(separator: "-").first.map(String.init) } ?? "?" }
    // The three pop recordings that fit trance worst: outside its pool, so off-request when queued.
    let calLib = VibeCalibration.apply(EnergyCalibration.apply(Variants.shareGenreEvidence(library)))
    let popsByFit = calLib.filter { $0.name.hasPrefix("pop-") }.sorted { Genre.fit($0, genres: ["trance"], vibe: [:]) < Genre.fit($1, genres: ["trance"], vibe: [:]) }
    let wrongQueued = popsByFit.prefix(3).map(\.id)
    var qb = phaseBrief(["trance"]); qb.queued = Array(wrongQueued)
    let qr = planner.plan(tracks: library, brief: qb, now: now)
    if let qp = qr.plan {
        let order = qp.entries.map { kindOf(qp, $0) }
        let firstPop = order.firstIndex(of: "pop") ?? order.count
        check(order.prefix(firstPop).allSatisfy { $0 == "trance" } && order.suffix(from: firstPop).allSatisfy { $0 == "pop" } && order.filter { $0 == "pop" }.count == 3,
              "three queued pop tracks play after a trance set, in a block at the end: \(order.joined(separator: " "))")
        check(abs(qr.diagnostics.achievedSeconds - 1800) <= 0.12 * 1800, "the requested set keeps its length without the queued tracks: \(Int(qr.diagnostics.achievedSeconds)) s")
        check(qr.diagnostics.unmet.contains { $0.contains("3 of your queued tracks do not suit") && $0.contains("play after the set") }, "the plan says which queued tracks were moved to the end")
    } else { check(false, "a plan was made with off-request queued tracks (\(qr.diagnostics.infeasible ?? "?"))") }
    var eb = qb; eb.exactStop = true
    let er = planner.plan(tracks: library, brief: eb, now: now)
    check(er.plan.map { p in p.entries.allSatisfy { kindOf(p, $0) == "trance" } } == true && er.diagnostics.unmet.contains { $0.contains("left out") }, "an exact-stop set leaves the off-request queued tracks out and says so")
    // A clock deadline cannot be overrun by a tail: off-request queued tracks are left out and the plan still ends by the deadline.
    var db = SessionBrief(originalText: "trance until the deadline", ending: .deadline(instant: now.addingTimeInterval(1800), timeZoneID: "UTC"), stages: [])
    db.phases = [Phase(startSeconds: 0, endSeconds: 1800, genres: ["trance"], vibe: [:])]; db.queued = Array(wrongQueued)
    let dr = planner.plan(tracks: library, brief: db, now: now)
    let queuedNames = Set(popsByFit.prefix(3).map(\.revision))
    let deadlineHasTail = dr.plan.map { p in p.assets.contains { queuedNames.contains($0.revision) } } ?? true
    check(dr.plan != nil && !deadlineHasTail && abs(dr.diagnostics.achievedSeconds - 1800) <= 0.12 * 1800,
          "a deadline set adds no off-request queued tracks after its end: set \(Int(dr.diagnostics.achievedSeconds)) s, plan \(Int(dr.plan.map { Double($0.endFrame) / Double($0.outputRateHz) } ?? 0)) s")
    check(dr.diagnostics.unmet.contains { $0.contains("clock time") && $0.contains("left out") }, "a deadline set says the off-request queued tracks were left out")
    // Queued tracks that suit the request stay inside the set, not at the end.
    let rightQueued = library.filter { $0.name.hasPrefix("trance-") }.prefix(3).map(\.id)
    var gb = phaseBrief(["trance"]); gb.queued = Array(rightQueued)
    let gr = planner.plan(tracks: library, brief: gb, now: now)
    check(gr.plan != nil && !gr.diagnostics.unmet.contains { $0.contains("do not suit") }, "queued tracks that suit the request are not moved: \(gr.diagnostics.unmet.filter { $0.contains("queued") })")
    // A library of only pop, all queued, still builds a set for a trance request (the pool still ranks them, none is dropped for being queued).
    let popOnly = Array(library.filter { $0.name.hasPrefix("pop-") }.prefix(15))      // 3000 s: less than a trance part needs, so no pool forms and the fallback is what runs
    var ob = phaseBrief(["trance"]); ob.queued = popOnly.map(\.id)
    let orr = planner.plan(tracks: popOnly, brief: ob, now: now)
    check(orr.plan != nil && !orr.diagnostics.unmet.contains { $0.contains("do not suit") } && orr.plan.map { $0.entries.count } ?? 0 >= 10, "a library whose every track is queued builds a set and moves nothing to a tail: \(orr.plan?.entries.count ?? 0) tracks, \(Int(orr.diagnostics.achievedSeconds)) s")
}

// 18b. Sound similarity (DCLAP trial): the words a part is scored by, the rank calibration, and how a sound score changes a fit.
do {
    check(Genre.soundQueries(genres: ["techno"], vibe: ["dark": 1]) == ["dark techno"], "moods go in front of the style: \(Genre.soundQueries(genres: ["techno"], vibe: ["dark": 1]))")
    check(Genre.soundQueries(genres: ["trap", "trance"], vibe: [:]) == ["trance", "trap"] || Set(Genre.soundQueries(genres: ["trap", "trance"], vibe: [:])) == ["trap", "trance"],
          "a request for several styles is scored one style at a time (any of these)")
    let twice = Genre.soundQueries(genres: ["uplifting trance"], vibe: ["uplifting": 1])
    check(twice == ["uplifting trance"], "a mood word already in the style is not said twice: \(twice)")
    let split = Genre.soundQueries(genres: ["dark", "techno"], vibe: ["dark": 1])
    check(split.allSatisfy { !$0.contains("dark dark") }, "styles [dark, techno] plus the mood dark do not become dark dark techno: \(split)")
    check(Genre.soundQueries(genres: [], vibe: [:]).isEmpty, "a part naming nothing has no sound query")
    let phases = [Phase(startSeconds: 0, endSeconds: 600, genres: ["trap", "trance"], vibe: ["dark": 1])]
    check(Set(Genre.allSoundQueries(phases: phases)).isSuperset(of: ["dark trap", "dark trance"]), "every per-style query a phase can ask for is listed up front")

    func withSound(_ n: Int, _ score: Double?) -> PlanningTrack {
        var t = track(n, secs: 100, energy: 0.5)
        if let score { t.soundScores = ["techno": score] }
        return t
    }
    // Twelve recordings with raw cosines 0.10 ... 0.45: the rank, not the cosine, is what the planner may use.
    let raw = (0..<12).map { withSound($0, 0.10 + 0.05 * Double($0)) }
    let ranked = SoundCalibration.apply(raw)
    check(ranked[0].soundScores["techno"]! < ranked[11].soundScores["techno"]! && ranked[11].soundScores["techno"]! > 0.9 && ranked[0].soundScores["techno"]! < 0.1,
          "calibration turns raw cosines into ranks: lowest near 0, highest near 1")
    check(SoundCalibration.apply(Array(raw.prefix(4))).allSatisfy { $0.soundScores.isEmpty },
          "a query fewer than \(SoundCalibration.minimumTracks) recordings were scored for is dropped, not ranked among a handful")
    check(SoundCalibration.apply([withSound(1, nil)])[0].soundScores.isEmpty, "a recording with no vectors stays unscored, which is not the same as scored low")

    // Same mood profile, different sound score: the one that sounds like the words must fit better.
    var quiet = withSound(100, 0.05), loud = withSound(101, 0.95)
    quiet.vibe = Genre.profiles["techno"] ?? [:]; loud.vibe = Genre.profiles["techno"] ?? [:]
    let fitQuiet = Genre.fit(quiet, genres: ["techno"], vibe: [:]), fitLoud = Genre.fit(loud, genres: ["techno"], vibe: [:])
    check(fitLoud > fitQuiet + 0.2, "a recording whose best window sounds like techno fits better than one that does not: \(fitLoud) vs \(fitQuiet)")
    var unheard = quiet; unheard.soundScores = [:]
    check(Genre.fit(unheard, genres: ["techno"], vibe: [:]) == Genre.fit(unheard, genres: ["techno"], vibe: [:], soundWeight: 0),
          "a recording with no sound scores is judged by mood alone, whatever the weight")
    var soundOnly = loud; soundOnly.vibe = [:]
    check(abs(Genre.fit(soundOnly, genres: ["techno"], vibe: [:]) - 0.9 * 0.95) < 1e-9, "with no mood scores the sound rank decides, capped at 0.9 like every measured fit")
    var tagged = quiet; (tagged.genreStrong, tagged.genreWeak) = Genre.evidence(tags: ["genre": "Techno"])
    check(Genre.fit(tagged, genres: ["techno"], vibe: [:]) == 1, "a genre named in the tags still beats any sound score")
    var otherGenre = loud; (otherGenre.genreStrong, otherGenre.genreWeak) = Genre.evidence(tags: ["genre": "Trance"])
    check(Genre.fit(otherGenre, genres: ["techno"], vibe: [:]) < Genre.matchThreshold, "a recording tagged as another genre is capped below a match even when it sounds like the words")
}

// 18c. The Result card must describe how a part was really ranked, and say when the picks are no closer to the words than the library.
do {
    func scored(_ n: Int, _ cosine: Double?) -> PlanningTrack {
        var t = track(n, secs: 200, energy: 0.5)
        if let cosine { t.soundScores = ["techno": cosine] }
        return t
    }
    let phase = Phase(startSeconds: 0, endSeconds: 1800, genres: ["techno"], vibe: [:])
    let withSound = (0..<12).map { scored($0, 0.10 + 0.02 * Double($0)) }, without = (0..<12).map { scored($0, nil) }
    let okIndices = Array(0..<12)
    let soundWarning = Genre.coverageWarnings(tracks: withSound, ok: okIndices, phases: [phase]).first ?? ""
    let moodWarning = Genre.coverageWarnings(tracks: without, ok: okIndices, phases: [phase]).first ?? ""
    check(soundWarning.contains("how the audio sounds") && !soundWarning.contains("ranked by measured mood,"), "with sound scores the warning says the audio was used: \(soundWarning.prefix(120))")
    check(moodWarning.contains("ranked by measured mood") && !moodWarning.contains("how the audio sounds"), "without them it says mood only")

    // A one-track plan whose pick has a high or a low raw cosine, against a library whose cosines run 0.10 ... 0.32.
    func plan(picking revision: String) -> MixPlan {
        MixPlan(outputRateHz: 48000, endFrame: 48000 * 200, assets: [.init(id: "a1", path: "/x", revision: revision, sourceRateHz: 48000)],
                entries: [.init(id: "e1", asset: "a1", sourceFrames: [0, 48000 * 200], outputFrames: [0, 48000 * 200], rate: [[0, 1]])], transitions: [])
    }
    let good = Genre.soundSummary(raw: withSound, plan: plan(picking: withSound[11].revision), phases: [phase])
    check(good.warnings.isEmpty && good.notes.first?.contains("0.32") == true, "a pick in the library's top quarter is reported with its raw score, not warned about: \(good.notes)")
    let weak = Genre.soundSummary(raw: withSound, plan: plan(picking: withSound[2].revision), phases: [phase])
    check(weak.warnings.first?.contains("weak") == true && weak.warnings.first?.contains("median is") == true, "a pick at the library's typical score is warned about, beside the library median: \(weak.warnings)")
    check(Genre.soundSummary(raw: Array(withSound.prefix(4)), plan: plan(picking: withSound[0].revision), phases: [phase]).warnings.isEmpty,
          "too few scored recordings to say what typical is: no verdict is claimed")
}

// 19. Genre and the standard ID3 fields shown in the queue and the DJ Spark set list.
do {
    // The tag shapes a real library holds: AudioFile's friendly keys beside the raw ID3 frames, genre text only in the comment.
    let generated: [String: String] = ["title": "Snowbear 4.1", "TIT2": "Snowbear 4.1", "artist": "YuE2-3B (BF16 MLX) · Seed 463457377",
                                       "TPE1": "YuE2-3B (BF16 MLX) · Seed 463457377", "TPE2": "YuE2-3B (BF16 MLX)", "album": "Snowbear 4.1",
                                       "TALB": "Snowbear 4.1", "TRCK": "4", "track number": "4", "TCOM": "yue2:YuE2-3B-bf16",
                                       "comments": "English, 92 BPM, Electropop, Dark Pop with Trap influences, trap hi-hats"]
    let g = TrackMeta.read(generated)
    check(g.title == "Snowbear 4.1" && g.artist.hasPrefix("YuE2-3B") && g.album == "Snowbear 4.1" && g.track == "4" && g.composer == "yue2:YuE2-3B-bf16",
          "title, artist, album, track and composer read from the friendly keys")
    check(g.genres == ["Electropop"], "genre comes from the style words of the comment, not the language, the tempo or an influences note: \(g.genres)")
    check(g.byline == "YuE2-3B (BF16 MLX) · Seed 463457377 · Snowbear 4.1", "the byline is artist and album: \(g.byline)")
    // Only raw frames, as an MP3 read without AudioFile's friendly names.
    let raw = TrackMeta.read(["TIT2": "Song", "TPE1": "Band", "TALB": "Record", "TDRC": "2026-11-05", "TRCK": "3/12", "TCON": "Techno; Trance"])
    check(raw.title == "Song" && raw.artist == "Band" && raw.album == "Record" && raw.year == "2026" && raw.track == "3", "raw ID3 frames read: \(raw)")
    check(raw.genres == ["Techno", "Trance"] && raw.genreLabel == "Techno · Trance", "an explicit genre tag wins and splits on ; and ,: \(raw.genres)")
    // ID3v1 numeric genres: "(18)" and "18" are Techno. Without decoding, the file would show "(18)" and never match "techno".
    check(Genre.decodeID3Genre("(18)") == "Techno" && Genre.decodeID3Genre("18") == "Techno" && Genre.decodeID3Genre("(18)Techno") == "Techno" && Genre.decodeID3Genre("(RX)") == "" && Genre.decodeID3Genre("Dark Techno") == "Dark Techno", "numeric ID3 genre codes decode to names")
    var numeric = track(2, secs: 100, energy: 0.5); (numeric.genreStrong, numeric.genreWeak) = Genre.evidence(tags: ["TCON": "(18)"])
    check(Genre.score(numeric, ["techno"]) == 1 && TrackMeta.read(["TCON": "(18)"]).genreTag == "Techno", "a track tagged (18) matches techno and shows Techno")
    check(TrackMeta.read(["comments": "English, 92 BPM, Electropop, Dark Pop"]).genreTag.isEmpty, "a comment-only style is not shown as the ID3 genre tag")
    // The same genre under two keys (AudioFile's name and the ID3 frame), or listed twice in one value, shows once.
    check(TrackMeta.read(["genre": "Pop", "TCON": "Pop"]).genreTag == "Pop", "a genre held under two keys is shown once")
    check(TrackMeta.read(["TCON": "Hip Hop, hip hop"]).genreTag == "Hip Hop", "a genre listed twice in one value, in another case, is shown once")
    check(TrackMeta.read(["genre": "Pop", "TCON": "Hip Hop"]).genreTag == "Pop, Hip Hop" || TrackMeta.read(["genre": "Pop", "TCON": "Hip Hop"]).genreTag == "Hip Hop, Pop",
          "two different genres are both kept")
    // Keys are read in sorted order and "TCON" sorts before "genre", so the spelling kept is the ID3 frame's.
    check(TrackMeta.read(["genre": "Hip-Hop", "TCON": "Hip Hop"]).genreTag == "Hip Hop", "spellings that differ only by hyphen or space show once, as the first spelling read")
    check(TrackMeta.read(["TCON": "Hip Hop, hip-hop, HIPHOP"]).genreTag == "Hip Hop", "three spellings in one value show once")
    // No recording tagged for the requested style: the planner must warn that the ranking is a mood guess, and stay quiet when tags exist.
    let untagged = track(3, secs: 100, energy: 0.5)
    let ph = [Phase(startSeconds: 0, endSeconds: 600, genres: ["techno"], vibe: [:])]
    check(Genre.coverageWarnings(tracks: [untagged], ok: [0], phases: ph).first?.contains("no recording names it") == true, "an untagged library gets a warning for a requested style")
    check(Genre.coverageWarnings(tracks: [numeric], ok: [0], phases: [Phase(startSeconds: 0, endSeconds: 60, genres: ["techno"], vibe: [:])]).isEmpty, "no warning when tagged recordings cover the whole part")
    check(Genre.coverageWarnings(tracks: [numeric], ok: [0], phases: ph).first?.contains("1 recording names it") == true, "a part only partly covered by tagged recordings says how much")
    // Free-text comments are not style evidence; a generator's "Language, N BPM, Style" comment is. A track named for another genre is capped.
    let junk = Genre.evidence(tags: ["comments": "Global Metadata\nBasic Attributes: bpm is 92. key is E, and scale is minor. Electropop, techno"])
    check(junk.strong.isEmpty, "a free-text comment is not strong genre evidence: \(junk.strong)")
    var pop = track(4, secs: 100, energy: 0.5); pop.vibe = Genre.profiles["techno"] ?? [:]; (pop.genreStrong, pop.genreWeak) = Genre.evidence(tags: ["comments": "English, 92 BPM, Electropop, Dark Pop with Trap influences"])
    var plain = pop; plain.genreStrong = ""
    check(Genre.fit(pop, genres: ["techno"], vibe: [:]) < Genre.matchThreshold && Genre.fit(plain, genres: ["techno"], vibe: [:]) > Genre.matchThreshold, "a recording tagged as another genre is capped below a match, an untagged one with the same mood is not")
    // One take saved twice ("_raw" and plain) is one family even when the fingerprints differ, and shares the tagged copy's genre.
    let a1 = UUID(), a2 = UUID(), a3 = UUID()
    let fam = Variants.families([(a1, nil), (a2, nil), (a3, nil)], names: [a1: "Snowbear 12.1_raw", a2: "Snowbear 12.1", a3: "Snowbear 13"])
    check(fam[a1] != nil && fam[a1] == fam[a2] && fam[a3] == nil, "a take and its _raw sibling are one family: \(fam)")
    var tk = track(5, secs: 100, energy: 0.5); tk.name = "Snowbear 12.1"; (tk.genreStrong, tk.genreWeak) = Genre.evidence(tags: ["comments": "English, 92 BPM, Techno, Industrial"])
    var sib = track(6, secs: 100, energy: 0.5); sib.name = "Snowbear 12.1_raw"
    check(Variants.shareGenreEvidence([tk, sib]).last?.genreStrong == tk.genreStrong, "an untagged sibling takes its take's genre evidence")
    // The genre the test library gets must be what the planner scores and what the screen shows, with the same text.
    var tagged = track(1, secs: 100, energy: 0.5); (tagged.genreStrong, tagged.genreWeak) = Genre.evidence(tags: ["genre": "Trance"])
    check(TrackMeta.read(["genre": "Trance"]).genres == ["Trance"] && Genre.score(tagged, ["trance"]) == 1, "the genre shown is the genre the planner matches")
    // A file whose only genre tag is the raw ID3 frame (TCON) must score exactly like one with the friendly "genre" key.
    var raw3 = track(2, secs: 100, energy: 0.5); (raw3.genreStrong, raw3.genreWeak) = Genre.evidence(tags: ["TCON": "Trance"])
    check(Genre.score(raw3, ["trance"]) == 1 && Genre.score(raw3, ["techno"]) == 0, "a TCON-only file is scored as Trance by the planner")
    check(TrackMeta.read([:]).isEmpty && TrackMeta.read(["TIT2": "  "]).isEmpty, "no tags means nothing is shown, and blank text is not a tag")
}

// Key clash weight: a far key must cost clearly more than a neighbouring key (5B to 11A is 6 steps plus a letter change, 5B to 6B is 1).
do {
    let a = track(900, secs: 100, energy: 0.5, key: "5B"), far = track(901, secs: 100, energy: 0.5, key: "11A"), near = track(902, secs: 100, energy: 0.5, key: "6B")
    let gap = Planner.compatibility(a, far) - Planner.compatibility(a, near)
    check(gap >= 0.5, String(format: "a far key costs at least 0.5 more than a neighbouring key (gap %.2f)", gap))
    var unknown = a; unknown.keyConfirmed = false
    check(Planner.compatibility(unknown, near) == Planner.keyOneSideUnknown, "one unmeasured key costs the small fixed amount")
}

// A part asking for a style no recording names must say so, not look like a match.
do {
    let pool = (0..<6).map { track(950 + $0, secs: 200, energy: 0.5) }
    let phases = [Phase(startSeconds: 0, endSeconds: 600, genres: ["trance"], vibe: [:])]
    let fits = Dictionary(uniqueKeysWithValues: pool.indices.map { i in (i, phases.map { ph in Genre.fit(pool[i], genres: ph.genres, vibe: ph.vibe) }) })
    let warn = Genre.weakFitWarnings(ok: Array(pool.indices), phases: phases, fits: fits)
    check(warn.count == 1 && warn[0].contains("nothing in the library fits trance"), "untagged, unmeasured pool warns for a trance part: \(warn)")
    var tagged = pool; (tagged[0].genreStrong, tagged[0].genreWeak) = Genre.evidence(tags: ["genre": "Trance"])
    let fits2 = Dictionary(uniqueKeysWithValues: tagged.indices.map { i in (i, phases.map { ph in Genre.fit(tagged[i], genres: ph.genres, vibe: ph.vibe) }) })
    check(Genre.weakFitWarnings(ok: Array(tagged.indices), phases: phases, fits: fits2).isEmpty, "one trance-tagged track removes the warning")
}

// A mood word the interpreter put among the styles ("dark" in "dark ambient") is a mood, not a genre. It must not match genre text
// such as "Dark trap" or "Dark synth R&B": that is how a dark ambient request was filled with hip-hop and R&B (saved set, 2026-11-24).
do {
    func tagged(_ n: Int, _ comment: String) -> PlanningTrack {
        var t = track(n, secs: 200, energy: 0.5); (t.genreStrong, t.genreWeak) = Genre.evidence(tags: ["comments": comment]); return t
    }
    let trap = tagged(970, "English, 140 BPM, Dark trap, Melodic Trap, heavy 808 sub bass")
    let rnb = tagged(971, "English, 108 BPM, Dark synth R&B, Slowcore, deep 808 sub bass")
    let ambient = tagged(972, "English, 93 BPM, Dark Ambient, Slowcore, low-frequency synth pad")
    check(Genre.score(trap, ["dark", "ambient"], expanding: true) == 0, "a dark trap track does not match the style words dark + ambient")
    check(Genre.score(rnb, ["dark", "ambient"], expanding: true) == 0, "a dark R&B track does not match the style words dark + ambient")
    check(Genre.score(ambient, ["dark", "ambient"], expanding: true) == 1, "a dark ambient track still matches")
    check(Genre.score(trap, ["dark trap"], expanding: true) == 1, "asking for dark trap still finds trap")
}

// bassExchange transition must apply low-shelf cut only via transition.toEQ (never duplicated on entry.eq).
do {
    func clubTrack(_ n: Int) -> PlanningTrack {
        var t = track(n, secs: 180, energy: 0.85, bpm: 128, vocal: 0, key: "8A")
        t.measures.endingKind = EndingKind.unknown.rawValue
        return t
    }
    var brief = SessionBrief(
        originalText: "club",
        ending: .duration(seconds: 300),
        stages: [Stage(startSeconds: 0, endSeconds: 300, energyStart: 0.85, energyEnd: 0.85, shape: .hold, vibe: [:])]
    )
    brief.transitionStyle = .club
    let res = planner.plan(tracks: [clubTrack(980), clubTrack(981), clubTrack(982)], brief: brief, now: now)
    check(res.plan != nil, "club plan built for bassExchange check")
    if let p = res.plan {
        let bass = p.transitions.filter { $0.technique == "bassExchange" }
        check(!bass.isEmpty, "club plan produced at least one bassExchange transition")
        for tr in bass {
            let toEntry = p.entries.first { $0.id == tr.to }
            check(toEntry?.eq == nil, "bassExchange incoming entry does not duplicate transition toEQ (avoids -48 dB cut)")
            check(tr.toEQ?.lowDb?.first?[1] == -24, "bassExchange transition toEQ cuts low shelf by -24 dB")
        }
    }
}

// Strict vocal policies: femaleOnly, maleOnly, vocalOnly.
do {
    func vocalTrack(_ n: Int, vocalClass: String?, vocalGender: String?, vocal: Double? = 0.8) -> PlanningTrack {
        var t = track(n, secs: 200, energy: 0.6, vocal: vocal)
        t.measures.vocalClass = vocalClass
        t.measures.vocalGender = vocalGender
        return t
    }
    let pool = [
        vocalTrack(990, vocalClass: "vocal", vocalGender: "female"),
        vocalTrack(991, vocalClass: "vocal", vocalGender: "female"),
        vocalTrack(992, vocalClass: "vocal", vocalGender: "male"),
        vocalTrack(993, vocalClass: "vocal", vocalGender: "duet"),
        vocalTrack(994, vocalClass: "instrumental", vocalGender: "female", vocal: 0),
        vocalTrack(995, vocalClass: nil, vocalGender: nil, vocal: nil),
    ]
    var fb = valleyBrief(minutes: 6); fb.vocal = .femaleOnly
    let fr = planner.plan(tracks: pool, brief: fb, now: now)
    let fRevs = Set(fr.plan?.assets.map(\.revision) ?? [])
    check(fRevs == Set(["rev990", "rev991"]), "femaleOnly selects only female vocal tracks, excluding male, duet, instrumental, and unknown (\(fRevs))")
    check(fr.diagnostics.notes.contains { $0.contains("Female vocals only: 2 of 6") }, "femaleOnly reports match count in notes")

    var mb = valleyBrief(minutes: 3); mb.vocal = .maleOnly
    let mr = planner.plan(tracks: pool, brief: mb, now: now)
    check(Set(mr.plan?.assets.map(\.revision) ?? []) == Set(["rev992"]), "maleOnly selects only male vocal tracks")

    var vb = valleyBrief(minutes: 10); vb.vocal = .vocalOnly
    let vr = planner.plan(tracks: pool, brief: vb, now: now)
    let vRevs = Set(vr.plan?.assets.map(\.revision) ?? [])
    check(!vRevs.isEmpty && vRevs.isSubset(of: Set(["rev990", "rev991", "rev992", "rev993"])),
          "vocalOnly excludes instrumental and unknown tracks (\(vRevs))")

    var noneFemale = valleyBrief(minutes: 5); noneFemale.vocal = .femaleOnly
    let emptyFemale = planner.plan(tracks: [pool[2], pool[4]], brief: noneFemale, now: now)
    check(emptyFemale.plan == nil && emptyFemale.diagnostics.infeasible?.contains("Female vocals only") == true,
          "femaleOnly reports explicit infeasibility when no female vocal tracks exist")
}

// Phase 1 regression checks: equal-weight EnergyCalibration, endpoint energy sampling,
// unknown vocal segues, key/tempo clash cleanHandoff, trailing silence, and instrumentalOnly class.
do {
    // Equal-weighted per-track EnergyCalibration: long flat track does not swamp short ramp.
    let longFlat = Array(repeating: 0.5, count: 900)
    let shortRamp = (0..<20).map { Double($0) / 19.0 }
    let bEq = EnergyCalibration.bounds(series: [longFlat, shortRamp])
    check(bEq.hi > 0.75 && bEq.lo < 0.25, "equal-weighted bounds preserve spread even beside a long flat track: \(bEq)")

    // Transitions.choose samples near outEnd / inStart rather than silent file edges (.last / .first).
    var tOut = track(1010, secs: 60, energy: 0.1, bpm: 124, vocal: 0, key: "8A")
    tOut.energySeries = Array(repeating: 0.85, count: 55) + Array(repeating: 0.0, count: 5)
    tOut.measures.trailingSilence = 4.0
    var tIn = track(1011, secs: 60, energy: 0.1, bpm: 124, vocal: 0, key: "8A")
    tIn.energySeries = Array(repeating: 0.0, count: 5) + Array(repeating: 0.85, count: 55)
    let outAudibleEnd = Int64(54 * tOut.sampleRate)
    let inAudibleStart = Int64(6 * tIn.sampleRate)
    let clubAtAudible = Transitions.choose(out: tOut, outEnd: outAudibleEnd, inc: tIn, inStart: inAudibleStart,
                                           outroSeconds: 20, introSeconds: 20, style: .club, vocalOverlapEstimate: 0.0)
    check(clubAtAudible.technique == "bassExchange", "club transition samples non-silent energy at outEnd/inStart (\(clubAtAudible.technique))")

    // Unknown vocal flag shortens club segue from 8s to 4s even if vocalOverlapEstimate is 0.25 (mixed known+unknown).
    var noGridIn = tIn; noGridIn.measures.beatStability = 0.2; noGridIn.vocalSeries = []
    noGridIn.energySeries = Array(repeating: 0.3, count: 60)
    let mixSeg = Transitions.choose(out: tOut, outEnd: outAudibleEnd, inc: noGridIn, inStart: inAudibleStart,
                                    outroSeconds: 20, introSeconds: 20, style: .club, vocalOverlapEstimate: 0.25, unknownVocal: true)
    check(mixSeg.technique == "segue" && mixSeg.overlapSeconds <= 4.0 + 1e-9,
          "mixed unknown vocal status shortens segue to 4 s (\(mixSeg.overlapSeconds))")

    // Key clash forces cleanHandoff (0 overlap) when outgoing is not a fade.
    var keyClashIn = tIn; keyClashIn.measures.camelot = "2B"; keyClashIn.measures.beatStability = 0.2
    let clashChoice = Transitions.choose(out: tOut, outEnd: outAudibleEnd, inc: keyClashIn, inStart: inAudibleStart,
                                         outroSeconds: 20, introSeconds: 20, style: .subtle, vocalOverlapEstimate: 0.0)
    check(clashChoice.technique == "cleanHandoff" && clashChoice.overlapSeconds == 0, "key clash yields zero-overlap cleanHandoff")

    // Instrumental-class tracks with minor benign spikes (< 0.55) stay eligible for .instrumentalOnly.
    var instSpike = track(1012, secs: 200, energy: 0.6, bpm: 124, vocal: 0.4)
    instSpike.measures.vocalClass = "instrumental"
    var briefInst = valleyBrief(minutes: 6); briefInst.vocal = .instrumentalOnly
    check(planner.eligible(instSpike, briefInst), "instrumental-class track below VOICE_GATE is eligible for .instrumentalOnly")

    // Multi-style phase pool ("trance and melodic trap"): when the library has plenty of Trance but zero Trap,
    // the Trap group must NOT sweep queued Hip-Hop / Eurodance / Pop-Folk (fit < 0.5) into the phase pool.
    var tranceTracks: [PlanningTrack] = []
    for i in 0..<8 {
        var t = track(1020 + i, secs: 200, energy: 0.6, bpm: 136, vocal: 0.8, key: "2B")
        (t.genreStrong, t.genreWeak) = Genre.evidence(tags: ["genre": "Trance"])
        tranceTracks.append(t)
    }
    var hipHopQueued = track(1030, secs: 200, energy: 0.6, bpm: 120, vocal: 0.8, key: "2B")
    (hipHopQueued.genreStrong, hipHopQueued.genreWeak) = Genre.evidence(tags: ["genre": "Hip-Hop"])
    var euroQueued = track(1031, secs: 200, energy: 0.6, bpm: 140, vocal: 0.8, key: "2B")
    (euroQueued.genreStrong, euroQueued.genreWeak) = Genre.evidence(tags: ["genre": "Eurodance"])
    check(Genre.fit(hipHopQueued, genres: ["trance", "melodic trap"], vibe: ["uplifting": 1]) < Genre.matchThreshold,
          "Hip-Hop track is capped below matchThreshold for trance / melodic trap")
    check(Genre.fit(euroQueued, genres: ["trance", "melodic trap"], vibe: ["uplifting": 1]) < Genre.matchThreshold,
          "Eurodance track is capped below matchThreshold for trance / melodic trap")
    var multiBrief = SessionBrief(
        originalText: "trance and melodic trap",
        ending: .duration(seconds: 600),
        stages: [Stage(startSeconds: 0, endSeconds: 600, energyStart: 0.6, energyEnd: 0.6, shape: .hold, vibe: [:])]
    )
    multiBrief.phases = [Phase(startSeconds: 0, endSeconds: 600, genres: ["trance", "melodic trap"], vibe: ["uplifting": 1])]
    multiBrief.queued = [hipHopQueued.id, euroQueued.id]
    multiBrief.exactStop = true
    let multiRes = planner.plan(tracks: [hipHopQueued, euroQueued] + tranceTracks, brief: multiBrief, now: now)
    let plannedRevs = Set(multiRes.plan?.assets.map(\.revision) ?? [])
    check(!plannedRevs.contains(hipHopQueued.revision) && !plannedRevs.contains(euroQueued.revision),
          "queued Hip-Hop and Eurodance tracks do not leak into a Trance + Melodic Trap set (\(plannedRevs))")

    // Umbrella "electronic" accepts Trance/Ambient/Synthwave but still rejects Hip-Hop/Rap and Meditative/Meditation,
    // even when Rap and Meditation are sitting in the queue on a thin pool ("45 minutes of calm pop into electronic").
    var rapQueued = track(1040, secs: 163, energy: 0.88, bpm: 143, vocal: 0.9, key: "2A")
    (rapQueued.genreStrong, rapQueued.genreWeak) = Genre.evidence(tags: ["genre": "Hip-Hop, Rap"])
    rapQueued.vibe = ["driving": 0.9, "energetic": 0.9]
    var medQueued = track(1041, secs: 139, energy: 0.08, bpm: 91, vocal: 0.0, key: "3A")
    (medQueued.genreStrong, medQueued.genreWeak) = Genre.evidence(tags: ["genre": "Meditative", "comments": "English, meditation, bowls"])
    medQueued.vibe = ["calm": 0.95, "ambient": 0.9]
    check(Genre.fit(rapQueued, genres: ["electronic"], vibe: [:]) < Genre.matchThreshold,
          "Hip-Hop · Rap is capped below matchThreshold when 'electronic' is requested")
    check(Genre.fit(medQueued, genres: ["electronic"], vibe: [:]) < Genre.matchThreshold,
          "Meditative · Meditation is capped below matchThreshold when 'electronic' is requested")
    let popPool: [PlanningTrack] = (0..<4).map { i in
        var t = track(1050 + i, secs: 210, energy: 0.28, bpm: 102, vocal: 0.6, key: "3A")
        (t.genreStrong, t.genreWeak) = Genre.evidence(tags: ["genre": "Pop"])
        t.vibe = ["calm": 0.8, "warm": 0.7]
        return t
    }
    let elecPool: [PlanningTrack] = (0..<5).map { i in
        var t = track(1060 + i, secs: 220, energy: 0.55, bpm: 126, vocal: 0.3, key: "4A")
        (t.genreStrong, t.genreWeak) = Genre.evidence(tags: ["genre": "Electronic, Synthwave"])
        t.vibe = ["driving": 0.75, "energetic": 0.6]
        return t
    }
    var calmIntoElec = SessionBrief(
        originalText: "calm pop into electronic",
        ending: .duration(seconds: 1200),
        stages: [Stage(startSeconds: 0, endSeconds: 600, energyStart: 0.30, energyEnd: 0.30, shape: .hold, vibe: [:]),
                 Stage(startSeconds: 600, endSeconds: 1200, energyStart: 0.55, energyEnd: 0.55, shape: .hold, vibe: [:])]
    )
    calmIntoElec.phases = [
        Phase(startSeconds: 0, endSeconds: 600, genres: ["pop"], vibe: ["calm": 1]),
        Phase(startSeconds: 600, endSeconds: 1200, genres: ["electronic"], vibe: [:])
    ]
    calmIntoElec.queued = [rapQueued.id, medQueued.id]
    calmIntoElec.exactStop = true
    let ceRes = planner.plan(tracks: [rapQueued, medQueued] + popPool + elecPool, brief: calmIntoElec, now: now)
    let ceRevs = Set(ceRes.plan?.assets.map(\.revision) ?? [])
    check(!ceRevs.contains(rapQueued.revision) && !ceRevs.contains(medQueued.revision),
          "queued Rap and Meditation are excluded as off-request from 'calm pop into electronic' (\(ceRevs))")

    // Smooth energy progression (anti-whiplash): given the exact 6-track mix (Trance 136 4A high, Dark Ambient 120 3A very low,
    // Rap 143 2A high, Meditation 91 3A very low, Ethereal Ambient 143 2A very low, Shoegaze Hip-Hop 83 2B med-high) on a wind-down
    // curve, the planner orders high -> medium-high -> low smoothly rather than zig-zagging high -> low -> high -> low.
    var wTrance = track(1070, secs: 200, energy: 0.88, bpm: 136, vocal: 0.2, key: "4A")
    var wDarkAmb = track(1071, secs: 200, energy: 0.08, bpm: 120, vocal: 0.0, key: "3A"); wDarkAmb.vibe = ["ambient": 0.9]
    var wRap = track(1072, secs: 200, energy: 0.86, bpm: 143, vocal: 0.8, key: "2A")
    var wMed = track(1073, secs: 200, energy: 0.07, bpm: 91, vocal: 0.0, key: "3A"); wMed.vibe = ["ambient": 0.85]
    var wEthAmb = track(1074, secs: 200, energy: 0.09, bpm: 143, vocal: 0.0, key: "2A"); wEthAmb.vibe = ["ambient": 0.92]
    var wShoegaze = track(1075, secs: 200, energy: 0.58, bpm: 83, vocal: 0.4, key: "2B")
    let sixFixture = [wTrance, wDarkAmb, wRap, wMed, wEthAmb, wShoegaze]
    let windBrief = SessionBrief(
        originalText: "wind down",
        ending: .duration(seconds: 1180),
        stages: [Stage(startSeconds: 0, endSeconds: 1180, energyStart: 0.88, energyEnd: 0.08, shape: .linear, vibe: [:])]
    )
    let windRes = planner.plan(tracks: sixFixture, brief: windBrief, now: now)
    if let wp = windRes.plan {
        let eOrder = wp.entries.compactMap { e -> Double? in
            guard let rev = wp.assets.first(where: { $0.id == e.asset })?.revision else { return nil }
            return sixFixture.first { $0.revision == rev }?.energySeries.first
        }
        // Check no upward jump > 0.25 occurs after dropping to very low energy (no high -> low -> high zig-zag).
        let maxRebound = zip(eOrder, eOrder.dropFirst()).map { $1 - $0 }.max() ?? 0
        check(eOrder.count == 6 && maxRebound <= 0.10,
              "6-track wind-down progresses smoothly without energy whiplash: \(eOrder.map { String(format: "%.2f", $0) })")
    } else { check(false, "6-track wind-down produced a plan") }
}

// 21. Metric filters: Score > 6.5 (combined SB + user avg), Danceability High, Approachability > 90%.
do {
    var pool: [PlanningTrack] = []
    for i in 0..<6 {
        var t = track(1080 + i, secs: 200, energy: 0.6, bpm: 124, vocal: 0.2, key: "8A")
        t.qualityScore = i < 3 ? 6.8 : 6.1
        t.measures.danceBand = i < 4 ? "high" : "mid"
        t.measures.approachability = i < 3 ? 0.94 : 0.72
        pool.append(t)
    }
    var unmeasured = track(1090, secs: 200, energy: 0.6, bpm: 124, vocal: 0.2, key: "8A")
    unmeasured.qualityScore = nil; unmeasured.measures.danceBand = nil; unmeasured.measures.approachability = nil
    pool.append(unmeasured)

    let filters = [
        MetricFilter(field: .score, op: .gt, value: 6.5, band: nil),
        MetricFilter(field: .danceability, op: .band, value: nil, band: "high"),
        MetricFilter(field: .approachability, op: .gt, value: 90, band: nil)
    ]
    var mb = SessionBrief(originalText: "filtered", ending: .duration(seconds: 560), stages: [])
    mb.metricFilters = filters
    let mres = planner.plan(tracks: pool, brief: mb, now: now)
    let pickedRevs = Set(mres.plan?.assets.map(\.revision) ?? [])
    check(pickedRevs == Set(["rev1080", "rev1081", "rev1082"]),
          "metricFilters selects only tracks satisfying Score > 6.5, Danceability High, Approachability > 90% (\(pickedRevs.sorted()))")
    check(mres.diagnostics.notes.contains { $0.contains("Score > 6.5") && $0.contains("3 of 7") },
          "diagnostics report exact metric filter match count (\(mres.diagnostics.notes))")

    var impossible = mb
    impossible.metricFilters = [MetricFilter(field: .score, op: .gt, value: 9.9, band: nil)]
    let impRes = planner.plan(tracks: pool, brief: impossible, now: now)
    check(impRes.plan == nil && impRes.diagnostics.infeasible?.contains("Score > 9.9") == true,
          "impossible metric filter reports explicit infeasibility naming the filter (\(impRes.diagnostics.infeasible ?? "nil"))")
}

print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
