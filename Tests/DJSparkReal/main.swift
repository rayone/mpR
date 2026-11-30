import Foundation
setvbuf(stdout, nil, _IOLBF, 0)
// What DJ Spark does with the real library, which has no genre tags. The library is copied to a temp folder and never
// written; no ground-truth genre is invented. The model reads each prompt, the planner picks from measured mood only,
// and every step is printed so a person can see why the picks are what they are.
// Skips when there is no analysed library or no built runtime/model. MPR_LIBRARY_DIR overrides the library folder.
var failures = 0
func check(_ c: Bool, _ m: String, line: Int = #line) { if !c { print("  FAIL (line \(line)): \(m)"); failures += 1 } else { print("  ok: \(m)") } }
let fm = FileManager.default
let repoRoot = ProcessInfo.processInfo.environment["MPR_ROOT"] ?? fm.currentDirectoryPath
if ProcessInfo.processInfo.environment["MPR_RUNTIME"] == nil { setenv("MPR_RUNTIME", repoRoot + "/worker/runtime", 1) }
guard let runtime = BundledRuntime.root,
      fm.fileExists(atPath: runtime.appendingPathComponent("models/interpreter-spark-1.7b/model.safetensors").path) else {
    print("SKIP: the bundled runtime or the interpreter model is not built (run worker/setup.sh)"); exit(0)
}
let libraryDir = ProcessInfo.processInfo.environment["MPR_LIBRARY_DIR"] ?? NSHomeDirectory() + "/Library/Application Support/mpR"
guard fm.fileExists(atPath: libraryDir + "/library.sqlite") || fm.fileExists(atPath: libraryDir + "/mpr.sqlite") else { print("SKIP: no library at \(libraryDir)"); exit(0) }

// --- copy the library, read only --------------------------------------------------------------------------------------
let tmp = fm.temporaryDirectory.appendingPathComponent("mpr-djspark-real-\(UUID().uuidString)")
try! fm.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: tmp) }
for f in ["library.sqlite", "library.sqlite-wal", "library.sqlite-shm", "mpr.sqlite", "mpr.sqlite-wal", "mpr.sqlite-shm", "analysis.sqlite", "analysis.sqlite-wal", "analysis.sqlite-shm"] where fm.fileExists(atPath: libraryDir + "/" + f) {
    try! fm.copyItem(atPath: libraryDir + "/" + f, toPath: tmp.appendingPathComponent(f).path)
}
let store = try! Store(directory: tmp)
let analysed = ((try? store.loadAssets()) ?? []).filter { $0.hasPlanningAnalysis && $0.duration > 60 }.sorted { $0.name < $1.name }
guard analysed.count >= 80 else { print("SKIP: only \(analysed.count) analysed recordings in the library (need 80)"); exit(0) }

let fams = Variants.families(analysed.map { ($0.id, $0.current?.fingerprint) }, names: Dictionary(analysed.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a }))
var raw: [PlanningTrack] = []
for a in analysed {
    let d = store.analysisDetail(revision: a.audioRevision).flatMap { try? JSONDecoder().decode(AnalysisDetail.self, from: $0) }
    if let t = TrackBuilder.build(asset: a, detail: d, overrides: TrackBuilder.overrides(from: (try? store.overrides(for: a.id)) ?? [], revision: a.audioRevision), family: fams[a.id]) { raw.append(t) }
}
// The same transform Planner.plan applies before it scores a track.
var tracks = VibeCalibration.apply(EnergyCalibration.apply(Variants.shareGenreEvidence(raw)))   // the same transform Planner.plan applies
var byRevision = Dictionary(uniqueKeysWithValues: tracks.map { ($0.revision, $0) })
let soundWorker = SoundWorker(cacheDir: tmp.appendingPathComponent("numba-cache"))
defer { soundWorker.terminate() }
let soundVectors = store.embeddedRevisions(model: SoundEmbedding.currentModel, preprocessing: SoundEmbedding.currentPreprocessing)
let soundOn = SoundWorker.packAvailable && analysed.allSatisfy { soundVectors.contains($0.audioRevision) }
print(soundOn ? "sound vectors: present for every analysed recording, so each plan below is built with sound similarity (MPR_SOUND=0 turns it off)"
              : "sound vectors: not present for every recording (run Tests/SoundEmbed and set MPR_LIBRARY_DIR to its scratch library), so plans use mood scores only")
let useSound = soundOn && ProcessInfo.processInfo.environment["MPR_SOUND"] != "0"

func bar(_ s: String) { print("\n" + String(repeating: "=", count: 100) + "\n" + s + "\n" + String(repeating: "=", count: 100)) }
func clock(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }
func topVibe(_ t: PlanningTrack, _ n: Int) -> String {
    t.vibe.sorted { $0.value > $1.value }.prefix(n).map { "\($0.key) \(String(format: "%.2f", $0.value))" }.joined(separator: ", ")
}
func oneLine(_ s: String, _ n: Int) -> String {
    let flat = s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    return flat.count <= n ? flat : String(flat.prefix(n - 1)) + "…"
}
func hasGenreTag(_ a: Asset) -> Bool { !Genre.explicitGenres(a.tech?.tags ?? [:]).isEmpty }

// --- 1. the library, once ----------------------------------------------------------------------------------------------
bar("LIBRARY")
let strong = tracks.filter { !$0.genreStrong.isEmpty }.count
let tagged = analysed.filter(hasGenreTag).count
let confident = tracks.filter(\.bpmConfident).count
print("tracks: \(tracks.count) analysed recordings longer than 60 s (of \(analysed.count) loaded)")
print("genreStrong evidence: \(strong) of \(tracks.count)")
print("genre tag (TCON or equivalent, nothing from comments): \(tagged) of \(analysed.count)")
var buckets: [Int: Int] = [:]
for t in tracks {
    guard let b = t.bpm, b > 0 else { buckets[-1, default: 0] += 1; continue }
    buckets[Int(b) / 10 * 10, default: 0] += 1
}
let hist = buckets.keys.sorted().map { k -> String in
    k < 0 ? "none \(buckets[k]!)" : "\(k)-\(k + 9) \(buckets[k]!)"
}.joined(separator: ", ")
print("BPM histogram (buckets of 10): \(hist)")
print("bpmConfident: \(confident) of \(tracks.count)")
print("No file has a TCON genre tag, so nothing in a genre tag says what is techno. Generator comments name styles for some files; those comments are the only genre evidence, and this suite does not assert that a pick is techno.")

// --- the prompts -------------------------------------------------------------------------------------------------------
let prompts = [
    "30 minutes of dark techno",
    "30 minutes of trance",
    "30 minutes of ambient",
    "45 minutes of dark driving techno into uplifting trance",
]
let dancePrompts: Set<String> = ["30 minutes of dark techno", "30 minutes of trance", "45 minutes of dark driving techno into uplifting trance"]

let tz = TimeZone(identifier: "Australia/Perth")!
var cal = Calendar(identifier: .gregorian); cal.timeZone = tz
let now = cal.date(from: DateComponents(year: 2026, month: 11, day: 15, hour: 23, minute: 40))!
let worker = InterpreterWorker()
defer { worker.terminate() }
var firstSystem: String?

struct Pick { var start: Double; var length: Double; var name: String; var bpm: Double?; var fit: Double; var vibe: String; var inTop15: Bool; var revision: String }

for (n, prompt) in prompts.enumerated() {
    bar("PROMPT \(n + 1): \"\(prompt)\"")
    let before = failures
    let started = Date()
    let extraction: InterpreterWorker.Extraction, trace: InterpreterWorker.Trace
    do { (extraction, trace) = try worker.extractTraced(prompt) } catch {
        check(false, "the model answered: \(error.localizedDescription)")
        continue
    }
    let elapsed = Date().timeIntervalSince(started)

    print("\n--- SENT TO THE MODEL ---")
    if let shared = firstSystem, let cut = trace.prompt.range(of: shared) {
        print("[system prompt: the same \(shared.count) characters as prompt 1]")
        print(String(trace.prompt[cut.upperBound...]))
    } else {
        print(trace.prompt)
    }
    if firstSystem == nil { firstSystem = trace.system }
    print("user text: \(trace.user)")
    print("\n--- RAW REPLY (\(String(format: "%.1f", elapsed)) s) ---")
    print(trace.reply)

    let resolved = SetSpec.resolve(extraction, text: prompt, now: now, timeZone: tz)
    print("\n--- CUES (SetSpec.resolve) ---")
    print("length: \(resolved.spec.lengthMinutes.map { "\(Int($0)) min" } ?? "none")")
    for (i, p) in resolved.spec.parts.enumerated() {
        print("part \(i + 1): styles \(p.styles), moods \(p.moods), shape \(p.shape?.rawValue ?? "-"), energy \(String(format: "%.2f", p.energy)), weight \(String(format: "%.2f", p.weight))")
    }
    for note in resolved.notes { print("note: \(note)") }

    let seconds = (resolved.spec.lengthMinutes ?? 30) * 60
    let brief = resolved.spec.brief(lengthSeconds: seconds, ending: resolved.ending, endingPhrase: resolved.endingPhrase)
    let phases = brief.phases ?? []
    // Sound scores for this request's phases, set before planning exactly as SessionModel.autoDJ does.
    var plannedRaw = raw
    if useSound, !phases.isEmpty {
        let queries = Genre.allSoundQueries(phases: phases)
        let scores = try! SoundScorer.scores(tracks: raw, queries: queries, store: store, worker: soundWorker)
        plannedRaw = raw.map { track in
            var scored = track
            scored.soundScores = Dictionary(uniqueKeysWithValues: zip(queries, scores[track.revision] ?? []).compactMap { q, v in v.map { (q, $0) } })
            return scored
        }
        print("sound queries: \(queries)")
    }
    tracks = SoundCalibration.apply(VibeCalibration.apply(EnergyCalibration.apply(Variants.shareGenreEvidence(plannedRaw))))
    byRevision = Dictionary(uniqueKeysWithValues: tracks.map { ($0.revision, $0) })

    // Fit of every track against the first cue, on the calibrated vibe the planner uses. Top 15 and the 5 lowest.
    if let first = phases.first {
        print("\n--- WHAT THE PLANNER HAS TO GO ON (first cue: styles \(first.genres), moods \(first.vibe.keys.sorted())) ---")
        let ranked = tracks.map { (fit: Genre.fit($0, genres: first.genres, vibe: first.vibe), t: $0) }.sorted { $0.fit > $1.fit }
        let lowestStart = max(ranked.count - 5, 15)
        for (i, row) in ranked.enumerated() where i < 15 || i >= lowestStart {
            print(String(format: "  %3d. fit %.3f  bpm %6@  confident %@  genreStrong %@  %@   [%@]",
                         i + 1, row.fit,
                         (row.t.bpm.map { String(format: "%.1f", $0) } ?? "-") as NSString,
                         row.t.bpmConfident ? "yes" : "no ",
                         (row.t.genreStrong.isEmpty ? "-" : oneLine(row.t.genreStrong, 42)) as NSString,
                         row.t.name as NSString,
                         topVibe(row.t, 4)))
            if i == 14 && lowestStart > 15 { print("  ... \(lowestStart - 15) tracks omitted ...") }
        }
    } else {
        print("\n--- WHAT THE PLANNER HAS TO GO ON ---")
        print("the first cue names no style or mood, so every track fits equally")
    }

    let result = Planner().plan(tracks: plannedRaw, brief: brief, now: now)
    print("\n--- THE PLAN ---")
    var picks: [Pick] = []
    if let plan = result.plan {
        for e in plan.entries {
            guard let a = plan.assets.first(where: { $0.id == e.asset }), let t = byRevision[a.revision] else { continue }
            let rate = Double(plan.outputRateHz)
            let start = Double(e.outputFrames[0]) / rate
            let length = Double(e.outputFrames[1] - e.outputFrames[0]) / rate
            let mid = start + length / 2
            let k = phases.isEmpty ? 0 : (phases.firstIndex { mid < $0.endSeconds } ?? phases.count - 1)
            let phase = phases.indices.contains(k) ? phases[k] : nil
            let fit = phase.map { Genre.fit(t, genres: $0.genres, vibe: $0.vibe) } ?? 1
            let ranked = phase.map { ph in tracks.map { Genre.fit($0, genres: ph.genres, vibe: ph.vibe) }.sorted(by: >) } ?? []
            let cutoff = ranked.indices.contains(14) ? ranked[14] : (ranked.last ?? 0)
            picks.append(Pick(start: start, length: length, name: t.name, bpm: t.bpm, fit: fit, vibe: topVibe(t, 3),
                              inTop15: !ranked.isEmpty && fit + 1e-9 >= cutoff, revision: t.revision))
        }
        for (i, p) in picks.enumerated() {
            print(String(format: "  %2d. %@  %5.0f s  bpm %6@  fit %.3f  %@  %@   [%@]",
                         i + 1, clock(p.start) as NSString, p.length,
                         (p.bpm.map { String(format: "%.1f", $0) } ?? "-") as NSString,
                         p.fit, (p.inTop15 ? "top15" : "OUT  ") as NSString, p.name as NSString, p.vibe))
        }
        print(String(format: "achieved %.0f s of %.0f s", result.diagnostics.achievedSeconds, seconds))
        print("picks inside the top 15 by fit for their part: \(picks.filter(\.inTop15).count) of \(picks.count)")
    } else {
        print("no plan: \(result.diagnostics.infeasible ?? "unknown")")
    }
    print("diagnostics.notes:")
    for note in result.diagnostics.notes { print("  \(note)") }
    print("diagnostics.unmet:")
    if result.diagnostics.unmet.isEmpty { print("  (none)") }
    for u in result.diagnostics.unmet { print("  \(u)") }

    // Verdicts describe the picks. They do not claim the picks are the named genre.
    print("\n--- VERDICT ---")
    let bpms = picks.compactMap(\.bpm)
    if dancePrompts.contains(prompt) {
        let inRange = bpms.filter { (118...150).contains($0) }.count
        let frac = bpms.isEmpty ? 0.0 : Double(inRange) / Double(bpms.count)
        print(String(format: "VERDICT bpm 118...150: %d of %d picks (%.0f%%)", inRange, bpms.count, frac * 100))
    } else {
        print("VERDICT bpm 118...150: not applied (this prompt is ambient, not techno or trance)")
    }
    if let lo = bpms.min(), let hi = bpms.max() {
        print(String(format: "VERDICT bpm range of picks: %.1f ... %.1f", lo, hi))
    } else {
        print("VERDICT bpm range of picks: none measured")
    }
    let warned = result.diagnostics.unmet.contains { $0.contains("asks for") }
    let asked = phases.flatMap(\.genres)
    let namedTracks = tracks.filter { Genre.score($0, asked, expanding: true) >= 1 }
    let taggedForRequest = namedTracks.count
    let taggedSeconds = namedTracks.reduce(0.0) { $0 + Double($1.frames) / Double(max($1.sampleRate, 1)) }
    let shortestPart = phases.map { $0.endSeconds - $0.startSeconds }.min() ?? seconds
    let asksGenre = phases.contains { !Genre.expand($0.genres).styles.isEmpty }
    let warningDue = asksGenre && taggedSeconds < shortestPart
    if asksGenre {
        print("VERDICT coverage warning: \(warned ? "present" : "absent") (\(taggedForRequest) tracks name the requested genre, \(Int(taggedSeconds)) s of audio against a \(Int(shortestPart)) s part)")
    } else {
        print("VERDICT coverage warning: not required (the resolved cues name no genre)")
    }
    print("VERDICT these picks are not asserted to be the named genre: nothing in a genre tag says what is techno, trance or ambient.")

    print("checks:")
    check(result.plan != nil && abs(result.diagnostics.achievedSeconds - seconds) <= 0.12 * seconds,
          "the set fills the length within 12% (\(Int(result.diagnostics.achievedSeconds)) s of \(Int(seconds)) s)")
    if asksGenre {
        check(warned == warningDue, warningDue ? "the coverage warning is present: tagged recordings cannot fill a part" : "no coverage warning: tagged recordings fill every part")
    }
    if !picks.isEmpty && !phases.isEmpty {
        var bad: [String] = []
        for p in picks {
            let mid = p.start + p.length / 2
            let k = phases.firstIndex { mid < $0.endSeconds } ?? phases.count - 1
            let ph = phases[k]
            let all = tracks.map { Genre.fit($0, genres: ph.genres, vibe: ph.vibe) }.sorted(by: >)
            let cutIndex = max(Int((Double(all.count) * 0.40).rounded(.down)) - 1, 0)
            let cut = all[min(cutIndex, all.count - 1)]
            if p.fit + 1e-9 < cut { bad.append("\(p.name) fit \(String(format: "%.3f", p.fit)) < \(String(format: "%.3f", cut))") }
        }
        check(bad.isEmpty, "every pick is inside the top 40% by fit for its part" + (bad.isEmpty ? "" : ": outside " + bad.joined(separator: "; ")))
    }
    if failures != before { print("  this prompt failed a check") }
}

// --- queue path: six tracks that fit the first cue worst, then the same brief with and without them queued ----------
bar("QUEUE PATH: \"30 minutes of dark techno\" with 6 non-techno tracks queued")
do {
    let prompt = "30 minutes of dark techno"
    let extraction = try worker.extractTraced(prompt).0
    let resolved = SetSpec.resolve(extraction, text: prompt, now: now, timeZone: tz)
    let seconds = (resolved.spec.lengthMinutes ?? 30) * 60
    var open = resolved.spec.brief(lengthSeconds: seconds, ending: resolved.ending, endingPhrase: resolved.endingPhrase)
    let cue = (open.phases ?? []).first
    let ranked = tracks.map { t -> (fit: Double, t: PlanningTrack) in
        (cue.map { Genre.fit(t, genres: $0.genres, vibe: $0.vibe) } ?? 1, t)
    }.sorted { $0.fit < $1.fit }
    let queued = Array(ranked.prefix(6))
    let queuedIDs = Set(queued.map { $0.t.id })
    print("queued (lowest fit for the first cue, styles \(cue?.genres ?? []), moods \(cue?.vibe.keys.sorted() ?? [])):")
    for (i, row) in queued.enumerated() {
        print(String(format: "  %d. fit %.3f  bpm %6@  %@", i + 1, row.fit,
                     (row.t.bpm.map { String(format: "%.1f", $0) } ?? "-") as NSString, row.t.name as NSString))
    }
    func runQueue(_ label: String, _ brief: SessionBrief) {
        print("\n--- \(label) ---")
        let result = Planner().plan(tracks: raw, brief: brief, now: now)
        var kept = 0, added = 0
        if let plan = result.plan {
            for (i, e) in plan.entries.enumerated() {
                guard let a = plan.assets.first(where: { $0.id == e.asset }), let t = byRevision[a.revision] else { continue }
                let rate = Double(plan.outputRateHz)
                let start = Double(e.outputFrames[0]) / rate
                let length = Double(e.outputFrames[1] - e.outputFrames[0]) / rate
                let mid = start + length / 2
                let phases = brief.phases ?? []
                let k = phases.isEmpty ? 0 : (phases.firstIndex { mid < $0.endSeconds } ?? phases.count - 1)
                let fit = phases.indices.contains(k) ? Genre.fit(t, genres: phases[k].genres, vibe: phases[k].vibe) : 1
                let isQueued = queuedIDs.contains(t.id)
                if brief.queued != nil { if isQueued { kept += 1 } else { added += 1 } }
                print(String(format: "  %2d. %@  %5.0f s  bpm %6@  fit %.3f  %@  %@   [%@]",
                             i + 1, clock(start) as NSString, length,
                             (t.bpm.map { String(format: "%.1f", $0) } ?? "-") as NSString,
                             fit, (isQueued ? "QUEUED" : "library") as NSString, t.name as NSString, topVibe(t, 3)))
            }
            print(String(format: "achieved %.0f s of %.0f s", result.diagnostics.achievedSeconds, seconds))
        } else {
            print("no plan: \(result.diagnostics.infeasible ?? "unknown")")
        }
        if brief.queued == nil {
            print("queued tracks kept: n/a (queue empty); library tracks: \(result.plan?.entries.count ?? 0)")
        } else {
            print("queued tracks kept: \(kept) of \(queued.count); library tracks added: \(added)")
            print("VERDICT queued non-techno tracks kept: \(kept) of \(queued.count)")
        }
        for note in result.diagnostics.notes { print("  note: \(note)") }
        for u in result.diagnostics.unmet { print("  unmet: \(u)") }
    }
    runQueue("NO QUEUE (brief.queued = nil)", open)
    open.queued = queued.map(\.t.id)
    runQueue("QUEUE OF 6 LOWEST-FIT TRACKS (brief.queued set, libraryCost 3.0 on the rest)", open)
} catch {
    check(false, "queue path: the model answered: \(error.localizedDescription)")
}

// --- one library only: the smallest with at least 5 members -----------------------------------------------------------
bar("LIBRARY SCOPE: smallest library with at least 5 members")
do {
    let libs = (try store.loadLibraries()).sorted { $0.assetIDs.count < $1.assetIDs.count }
    print("libraries:")
    for l in libs { print("  \(l.name): \(l.assetIDs.count) members") }
    guard let small = libs.first(where: { $0.assetIDs.count >= 5 }) else {
        print("SKIP library scope: no library has 5 members")
        throw NSError(domain: "djspark", code: 1)
    }
    let members = Set(small.assetIDs)
    let scopedRaw = raw.filter { members.contains($0.id) }
    let scoped = tracks.filter { members.contains($0.id) }
    let minutes = scopedRaw.reduce(0.0) { $0 + $1.durationSeconds } / 60
    print("planning from \"\(small.name)\" only: \(scopedRaw.count) analysed recordings, \(String(format: "%.0f", minutes)) minutes of audio")
    let prompt = "30 minutes of dark techno"
    let extraction = try worker.extractTraced(prompt).0
    let resolved = SetSpec.resolve(extraction, text: prompt, now: now, timeZone: tz)
    let seconds = (resolved.spec.lengthMinutes ?? 30) * 60
    let brief = resolved.spec.brief(lengthSeconds: seconds, ending: resolved.ending, endingPhrase: resolved.endingPhrase)
    let scopedByRev = Dictionary(uniqueKeysWithValues: scoped.map { ($0.revision, $0) })
    let result = Planner().plan(tracks: scopedRaw, brief: brief, now: now)
    print("\n--- THE PLAN (library \"\(small.name)\" only) ---")
    var outside: [String] = []
    if let plan = result.plan {
        let phases = brief.phases ?? []
        for (i, e) in plan.entries.enumerated() {
            guard let a = plan.assets.first(where: { $0.id == e.asset }), let t = scopedByRev[a.revision] else { outside.append(e.asset); continue }
            let rate = Double(plan.outputRateHz)
            let start = Double(e.outputFrames[0]) / rate
            let length = Double(e.outputFrames[1] - e.outputFrames[0]) / rate
            let mid = start + length / 2
            let k = phases.isEmpty ? 0 : (phases.firstIndex { mid < $0.endSeconds } ?? phases.count - 1)
            let fit = phases.indices.contains(k) ? Genre.fit(t, genres: phases[k].genres, vibe: phases[k].vibe) : 1
            if !members.contains(t.id) { outside.append(t.name) }
            print(String(format: "  %2d. %@  %5.0f s  bpm %6@  fit %.3f  %@   [%@]",
                         i + 1, clock(start) as NSString, length,
                         (t.bpm.map { String(format: "%.1f", $0) } ?? "-") as NSString,
                         fit, t.name as NSString, topVibe(t, 3)))
        }
        print(String(format: "achieved %.0f s of %.0f s", result.diagnostics.achievedSeconds, seconds))
    } else {
        print("no plan")
    }
    print("diagnostics.infeasible: \(result.diagnostics.infeasible ?? "(none)")")
    print("diagnostics.notes:")
    for note in result.diagnostics.notes { print("  \(note)") }
    let short = result.diagnostics.infeasible?.contains("minutes of eligible audio") == true
        || abs(result.diagnostics.achievedSeconds - seconds) > 0.12 * seconds
    if minutes * 60 < seconds - 15 {
        print("VERDICT short library: \(short ? "the planner says the library cannot fill the request" : "MISSING the short-set message") (\(String(format: "%.0f", minutes)) min for \(Int(seconds / 60)) min)")
        check(short, "a library shorter than the request is reported infeasible or comes up short")
    } else {
        print("VERDICT short library: not expected (\(String(format: "%.0f", minutes)) min of audio for \(Int(seconds / 60)) min)")
    }
    print("VERDICT every pick is a member of \"\(small.name)\": \(outside.isEmpty ? "yes" : "NO \(outside.joined(separator: ", "))")")
    check(outside.isEmpty && result.plan != nil, "every pick belongs to \"\(small.name)\"")
} catch {
    check(false, "library scope failed: \(error.localizedDescription)")
}


bar("SUMMARY")
print(failures == 0 ? "ALL PASS" : "\(failures) check(s) FAILED")
exit(failures == 0 ? 0 : 1)
