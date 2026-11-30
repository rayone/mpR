import Foundation
setvbuf(stdout, nil, _IOLBF, 0)
// Does DJ Spark choose the right songs? Real model, real planner, a COPY of your analysed library.
//
// 1. The library (mpr.sqlite and its journal) is copied to a temp folder; your database is never opened for writing.
// 2. Every analysed recording gets a ground-truth genre written into its metadata in that copy (tech.tags["genre"]), spread
//    evenly over eight genres, and the copy is reloaded from disk. Three Pop recordings also carry "trap hi-hats" in a late
//    comment field: weak evidence that must not make them count as trap.
// 3. Each prompt goes to the on-device model. Its reply is resolved into cues, the planner builds a set, and every pick is
//    compared with the genre it was given.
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

// --- 1. copy the library ---------------------------------------------------------------------------------------------
let tmp = fm.temporaryDirectory.appendingPathComponent("mpr-djspark-\(UUID().uuidString)")
try! fm.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: tmp) }
for f in ["library.sqlite", "library.sqlite-wal", "library.sqlite-shm", "mpr.sqlite", "mpr.sqlite-wal", "mpr.sqlite-shm", "analysis.sqlite", "analysis.sqlite-wal", "analysis.sqlite-shm"] where fm.fileExists(atPath: libraryDir + "/" + f) {
    try! fm.copyItem(atPath: libraryDir + "/" + f, toPath: tmp.appendingPathComponent(f).path)
}
let store = try! Store(directory: tmp)
let analysed = ((try? store.loadAssets()) ?? []).filter { $0.hasPlanningAnalysis && $0.duration > 60 }.sorted { $0.name < $1.name }
guard analysed.count >= 80 else { print("SKIP: only \(analysed.count) analysed recordings in the library (need 80)"); exit(0) }

// --- 2. write the ground truth into the copy's metadata ---------------------------------------------------------------
let genres = ["Trance", "Techno", "House", "Ambient", "Jazz", "Trap", "Metal", "Pop"]
var label: [String: String] = [:]          // audioRevision -> genre
var decoys = Set<String>()                  // Pop recordings that only mention trap, late in their comments
var popSeen = 0
for (i, asset) in analysed.enumerated() {
    var a = asset
    let g = genres[i % genres.count]
    a.tech?.tags["genre"] = g
    if g == "Pop" {
        popSeen += 1
        if popSeen <= 3 { a.tech?.tags["comments"] = "English, 100 BPM, Pop, Dance, trap hi-hats"; decoys.insert(a.audioRevision) }
    }
    try! store.upsert(a)
    label[a.audioRevision] = g
}
let reloaded = try! store.loadAssets().filter { label[$0.audioRevision] != nil }
check(reloaded.allSatisfy { $0.tech?.tags["genre"] == label[$0.audioRevision] }, "the genre written to the database copy reads back for all \(reloaded.count) recordings")
let perGenre = Dictionary(grouping: reloaded, by: { label[$0.audioRevision]! }).mapValues { $0.reduce(0.0) { $0 + $1.duration } / 60 }
print("library copy: \(reloaded.count) recordings; minutes of audio per genre: " + genres.map { "\($0) \(Int(perGenre[$0] ?? 0))" }.joined(separator: ", "))

let fams = Variants.families(reloaded.map { ($0.id, $0.current?.fingerprint) }, names: Dictionary(reloaded.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a }))
var tracks: [PlanningTrack] = []
for a in reloaded {
    let d = store.analysisDetail(revision: a.audioRevision).flatMap { try? JSONDecoder().decode(AnalysisDetail.self, from: $0) }
    if let t = TrackBuilder.build(asset: a, detail: d, overrides: TrackBuilder.overrides(from: (try? store.overrides(for: a.id)) ?? [], revision: a.audioRevision), family: fams[a.id]) { tracks.append(t) }
}
let trackLabel = Dictionary(uniqueKeysWithValues: tracks.map { ($0.revision, label[$0.revision] ?? "?") })

// --- 3. the prompts ----------------------------------------------------------------------------------------------------
struct Case {
    var prompt: String
    var parts: [Set<String>]            // the genres each part of the set should play, in order
    var ordered = true                  // parts must play in this order (false: one mixed stretch, only the union matters)
    var excluded: Set<String> = []      // genres that must not be played
    var note = ""
}
let cases: [Case] = [
    Case(prompt: "30 minutes of trance", parts: [["Trance"]]),
    Case(prompt: "30 minutes of dark techno", parts: [["Techno"]]),
    Case(prompt: "30 minutes of ambient", parts: [["Ambient"]]),
    Case(prompt: "30 minutes of heavy metal", parts: [["Metal"]]),
    Case(prompt: "30 minutes of trap", parts: [["Trap"]], note: "three Pop recordings mention trap hi-hats; they must not be played"),
    Case(prompt: "30 minutes of house then jazz", parts: [["House"], ["Jazz"]]),
    Case(prompt: "30 minutes of house into jazz, ending with ambient", parts: [["House"], ["Jazz"], ["Ambient"]]),
    Case(prompt: "30 minutes of dream trap trance", parts: [["Trap", "Trance"]], ordered: false, note: "the interpreter returns this as one phrase"),
    Case(prompt: "30 minutes of trance and techno", parts: [["Trance", "Techno"]], ordered: false),
    Case(prompt: "30 minutes of uplifting trance, no pop", parts: [["Trance"]], excluded: ["Pop"]),
    Case(prompt: "30 minutes of reggae", parts: [], note: "no recording is tagged reggae: the set must say so, not pretend"),
]

let tz = TimeZone(identifier: "Australia/Perth")!
var cal = Calendar(identifier: .gregorian); cal.timeZone = tz
let now = cal.date(from: DateComponents(year: 2026, month: 11, day: 15, hour: 23, minute: 40))!
let worker = InterpreterWorker()
defer { worker.terminate() }
func bar(_ s: String) { print("\n" + String(repeating: "=", count: 100) + "\n" + s + "\n" + String(repeating: "=", count: 100)) }
var verdicts: [(String, Bool, String)] = []

for (n, c) in cases.enumerated() {
    bar("PROMPT \(n + 1): \"\(c.prompt)\"" + (c.note.isEmpty ? "" : "   [\(c.note)]"))
    print("expected: " + (c.parts.isEmpty ? "a set that reports no recording matches" : c.parts.map { $0.sorted().joined(separator: " + ") }.joined(separator: "  ->  ") + (c.excluded.isEmpty ? "" : "   never: \(c.excluded.sorted().joined(separator: ", "))")))
    let before = failures
    let extraction: InterpreterWorker.Extraction, trace: InterpreterWorker.Trace
    do { (extraction, trace) = try worker.extractTraced(c.prompt) } catch { check(false, "the model answered: \(error.localizedDescription)"); verdicts.append((c.prompt, false, "no answer")); continue }
    print("model reply: " + trace.reply)
    let resolved = SetSpec.resolve(extraction, text: c.prompt, now: now, timeZone: tz)
    for (i, p) in resolved.spec.parts.enumerated() { print("cue \(i + 1): styles \(p.styles) moods \(p.moods) shape \(p.shape?.rawValue ?? "-")") }
    for note in resolved.notes { print("note: \(note)") }
    let seconds = (resolved.spec.lengthMinutes ?? 30) * 60
    let result = Planner().plan(tracks: tracks, brief: resolved.spec.brief(lengthSeconds: seconds, ending: resolved.ending, endingPhrase: resolved.endingPhrase), now: now)

    var picks: [(String, String, String)] = []     // (genre, name, revision)
    var timing: [String: (start: Double, length: Double)] = [:]
    if let p = result.plan {
        for e in p.entries {
            guard let a = p.assets.first(where: { $0.id == e.asset }), let t = tracks.first(where: { $0.revision == a.revision }) else { continue }
            picks.append((trackLabel[t.revision] ?? "?", t.name, t.revision))
            let rate = Double(p.outputRateHz)
            timing[t.revision] = (Double(e.outputFrames[0]) / rate, Double(e.outputFrames[1] - e.outputFrames[0]) / rate)
        }
    }
    print("picks (\(picks.count), \(Int(result.diagnostics.achievedSeconds)) s of \(Int(seconds)) s), in play order:")
    for (i, p) in picks.enumerated() {
        let t = tracks.first { $0.revision == p.2 }
        let at = timing[p.2]
        print(String(format: "  %2d. %@:%02d  %3.0f s  %-7@ %@%@", i + 1, String(Int((at?.start ?? 0) / 60)), Int((at?.start ?? 0).truncatingRemainder(dividingBy: 60)), at?.length ?? 0, p.0 as NSString, t?.path ?? p.1, decoys.contains(p.2) ? "   <- decoy" : ""))
    }
    for note in result.diagnostics.notes where note.hasPrefix("Part") || note.contains("asks for a style") { print("planner note: \(note)") }

    print("checks:")
    let union = c.parts.reduce(into: Set<String>()) { $0.formUnion($1) }
    if c.parts.isEmpty {
        check(result.plan != nil, "a set is still built (the library cannot be invented)")
        check(result.diagnostics.notes.contains { $0.contains("none tagged") }, "the planner says no recording is tagged for it")
    } else {
        let said = Set(Genre.expand(extraction.stages.flatMap { $0.styles }).styles.map { $0.lowercased() })
        check(Set(union.map { $0.lowercased() }).isSubset(of: said), "the model named every genre asked for: wanted \(union.sorted()), model said \(said.sorted())")
        check(abs(seconds - (resolved.spec.lengthMinutes ?? 0) * 60) < 1 && resolved.spec.lengthMinutes == 30, "the length is 30 minutes (\(resolved.spec.lengthMinutes.map { "\(Int($0))" } ?? "none"))")
        check(!picks.isEmpty && abs(result.diagnostics.achievedSeconds - seconds) <= 0.12 * seconds, "the set fills the length within 12% (\(Int(result.diagnostics.achievedSeconds)) s of \(Int(seconds)) s)")
        let wrong = picks.filter { !union.contains($0.0) }
        check(wrong.isEmpty, "every pick is one of \(union.sorted().joined(separator: "/")): \(picks.count - wrong.count) of \(picks.count) right" + (wrong.isEmpty ? "" : ", wrong: " + wrong.map { "\($0.0) \($0.1)" }.joined(separator: ", ")))
        check(union.isSubset(of: Set(picks.map { $0.0 })), "every requested genre is played: " + union.sorted().map { g in "\(g) \(picks.filter { $0.0 == g }.count)" }.joined(separator: ", "))
        check(picks.allSatisfy { !c.excluded.contains($0.0) }, "none of the excluded genres is played" + (c.excluded.isEmpty ? " (none excluded)" : ": \(c.excluded.sorted())"))
        check(picks.allSatisfy { !decoys.contains($0.2) } || c.prompt != "30 minutes of trap", "no decoy (a Pop song that only mentions trap) is played")
        if c.ordered && c.parts.count > 1 {
            let order = picks.compactMap { p in c.parts.firstIndex { $0.contains(p.0) } }
            check(zip(order, order.dropFirst()).allSatisfy { $0 <= $1 }, "the parts play in the requested order: \(order.map { c.parts[$0].sorted().joined(separator: "/") }.reduce(into: [String]()) { if $0.last != $1 { $0.append($1) } }.joined(separator: " -> "))")
        }
    }
    verdicts.append((c.prompt, failures == before, picks.isEmpty ? "no picks" : Dictionary(grouping: picks, by: { $0.0 }).mapValues(\.count).sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")))
}

bar("SUMMARY")
for (prompt, ok, picked) in verdicts { print(String(format: "%@  %-58@ %@", ok ? "PASS" : "FAIL", "\"\(prompt)\"" as NSString, picked)) }
print(failures == 0 ? "\nALL PASS" : "\n\(failures) check(s) FAILED"); exit(failures == 0 ? 0 : 1)
