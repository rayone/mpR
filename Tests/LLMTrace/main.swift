import Foundation
setvbuf(stdout, nil, _IOLBF, 0)
// End to end through the real on-device model: what is sent to it, what it replies, the cues those become, and the tracks the
// planner then picks from a library with no genre tags (only measured mood descriptors). Everything is printed so a person can
// read the whole exchange. Skips when the bundled runtime or model is not built.
var failures = 0
func check(_ c: Bool, _ m: String, line: Int = #line) { if !c { print("  FAIL (line \(line)): \(m)"); failures += 1 } else { print("  ok: \(m)") } }
let repoRoot = ProcessInfo.processInfo.environment["MPR_ROOT"] ?? FileManager.default.currentDirectoryPath
if ProcessInfo.processInfo.environment["MPR_RUNTIME"] == nil { setenv("MPR_RUNTIME", repoRoot + "/worker/runtime", 1) }
guard BundledRuntime.root != nil,
      FileManager.default.fileExists(atPath: BundledRuntime.root!.appendingPathComponent("models/interpreter-spark-1.7b/model.safetensors").path) else {
    print("SKIP: the bundled runtime or the interpreter model is not built (run worker/setup.sh)"); exit(0)
}

// A library of five kinds, 30 tracks each, no genre tags. Energy is spread evenly so only the style can separate the kinds.
let SR = 48000
func track(_ n: Int, _ kind: String, _ v: [String: Double]) -> PlanningTrack {
    var t = PlanningTrack(id: UUID(), revision: "rev\(n)", name: "\(kind)-\(n)", path: "/m/\(n).mp3", sampleRate: SR, frames: Int64(200 * SR))
    t.energySeries = Array(repeating: 0.3 + 0.6 * Double(n % 7) / 6, count: 200); t.energyHop = 1
    t.measures.bpm = 124; t.measures.bpmConfident = true; t.measures.beatStability = 0.97; t.measures.meter = 4
    t.beatFrames = stride(from: 0.0, to: 200, by: 60.0 / 124).map { Int64($0 * Double(SR)) }
    t.downbeatFrames = stride(from: 0.0, to: 200, by: 240.0 / 124).map { Int64($0 * Double(SR)) }
    t.measures.camelot = "8A"; t.keyConfirmed = true; t.measures.endingKind = EndingKind.resolved.rawValue
    t.vibe = v.mapValues { min($0 + Double(n % 7) * 0.01, 1) }
    return t
}
let base: [String: Double] = Dictionary(uniqueKeysWithValues: Genre.descriptors.map { ($0, 0.1) })
func v(_ o: [String: Double]) -> [String: Double] { base.merging(o) { _, n in n } }
let kinds: [(String, [String: Double])] = [
    ("trap", v(["dark": 0.9, "aggressive": 0.7, "driving": 0.7, "tense": 0.5, "energetic": 0.4])),
    ("trance", v(["uplifting": 0.9, "driving": 0.8, "energetic": 0.8, "bright": 0.6, "dreamy": 0.4])),
    ("ambient", v(["ambient": 0.9, "calm": 0.9, "dreamy": 0.8, "warm": 0.4])),
    ("pop", v(["bright": 0.8, "warm": 0.7, "uplifting": 0.6, "energetic": 0.5, "driving": 0.3])),
    ("metal", v(["aggressive": 0.9, "energetic": 0.9, "tense": 0.7, "dark": 0.5, "driving": 0.4])),
]
let library = kinds.enumerated().flatMap { ki, k in (0..<30).map { track(1000 + ki * 100 + $0, k.0, k.1) } }
print("library: \(library.count) recordings, \(kinds.map { "\($0.0) 30" }.joined(separator: ", ")); no genre tags, energy spread evenly")

// (what the listener types, kinds that must be played, kinds that must not appear)
let cases: [(String, Set<String>, Set<String>)] = [
    ("30 minutes of dream trap trance", ["trap", "trance"], ["pop", "metal"]),
    ("30 minutes of heavy metal", ["metal"], ["pop", "ambient", "trance"]),
    ("30 minutes of uplifting trance then ambient pads", ["trance", "ambient"], ["pop", "metal"]),
    ("30 minutes of dark trap", ["trap"], ["pop", "ambient", "trance"]),
    ("30 mins of uplift trance and melodic trap", ["trance", "trap"], ["pop", "metal"]),
]

let tz = TimeZone(identifier: "Australia/Perth")!
var cal = Calendar(identifier: .gregorian); cal.timeZone = tz
let now = cal.date(from: DateComponents(year: 2026, month: 11, day: 15, hour: 23, minute: 40))!
let worker = InterpreterWorker()
defer { worker.terminate() }
var firstSystem: String?

func bar(_ title: String) { print("\n" + String(repeating: "=", count: 100) + "\n" + title + "\n" + String(repeating: "=", count: 100)) }

for (n, (text, must, mustNot)) in cases.enumerated() {
    bar("CASE \(n + 1): \"\(text)\"")
    let started = Date()
    let extraction: InterpreterWorker.Extraction, trace: InterpreterWorker.Trace
    do { (extraction, trace) = try worker.extractTraced(text) } catch { check(false, "the model answered: \(error.localizedDescription)"); continue }
    let seconds = Date().timeIntervalSince(started)

    // The full chat-templated prompt (system prompt, the listener's words, the generation marker) is printed for the first case.
    // The system prompt is the same for every case, so later cases print only the part after it.
    print("\n--- SENT TO THE MODEL (chat-templated prompt) ---")
    if let shared = firstSystem, let cut = trace.prompt.range(of: shared) {
        print("[system prompt: the same \(shared.count) characters as case 1]")
        print(String(trace.prompt[cut.upperBound...]))
    } else {
        print(trace.prompt)
    }
    if firstSystem == nil { firstSystem = trace.system }
    print("\n--- RAW REPLY FROM THE MODEL (\(String(format: "%.1f", seconds)) s) ---")
    print(trace.reply)

    // The cues the app builds from that reply, through the real resolver.
    let resolved = SetSpec.resolve(extraction, text: text, now: now, timeZone: tz)
    print("\n--- CUES THE APP BUILDS (SetSpec.resolve) ---")
    print("length: \(resolved.spec.lengthMinutes.map { "\(Int($0)) min" } ?? "none")")
    for (i, p) in resolved.spec.parts.enumerated() {
        print("part \(i + 1): styles \(p.styles), moods \(p.moods), shape \(p.shape?.rawValue ?? "-"), energy \(p.energy), weight \(p.weight)")
    }
    for note in resolved.notes { print("note: \(note)") }

    // The plan the planner makes from them.
    let seconds30 = (resolved.spec.lengthMinutes ?? 30) * 60
    let brief = resolved.spec.brief(lengthSeconds: seconds30, ending: resolved.ending, endingPhrase: resolved.endingPhrase)
    let result = Planner().plan(tracks: library, brief: brief, now: now)
    print("\n--- WHAT THE PLANNER PICKS ---")
    var picked: [String] = []
    if let p = result.plan {
        for (i, e) in p.entries.enumerated() {
            guard let a = p.assets.first(where: { $0.id == e.asset }), let t = library.first(where: { $0.revision == a.revision }) else { continue }
            let top = t.vibe.sorted { $0.value > $1.value }.prefix(3).map { "\($0.key) \(String(format: "%.2f", $0.value))" }.joined(separator: ", ")
            let at = Double(e.outputFrames[0]) / Double(p.outputRateHz)
            print(String(format: "%2d. %5.0f s  %@   [%@]", i + 1, at, t.name, top))
            picked.append(String(t.name.split(separator: "-").first ?? ""))
        }
        print("achieved \(Int(result.diagnostics.achievedSeconds)) s of \(Int(seconds30)) s")
    } else { print("no plan: \(result.diagnostics.infeasible ?? "unknown")") }
    for note in result.diagnostics.notes { print("planner note: \(note)") }

    print("\n--- CHECKS ---")
    // Every genre the listener named must come back from the model. The planner can still land on the right tracks by
    // accident (the mood "dark" ranks trap first), so this checks the model's reading, not only the final picks.
    let said = Set(Genre.expand(extraction.stages.flatMap { $0.styles }).styles)
    let typed = Set(Genre.expand([text]).styles)
    check(!extraction.stages.isEmpty && typed.isSubset(of: said),
          "the model returned every genre named in \"\(text)\": wanted \(typed.sorted()), got \(said.sorted())")
    check(resolved.spec.lengthMinutes == 30, "the length came out as 30 minutes (\(resolved.spec.lengthMinutes.map { "\($0)" } ?? "none"))")
    let counts = Dictionary(grouping: picked, by: { $0 }).mapValues(\.count)
    let summary = counts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
    check(!picked.isEmpty && must.isSubset(of: Set(picked)), "every wanted kind is played: \(must.sorted().joined(separator: ", ")) in [\(summary)]")
    check(picked.allSatisfy { !mustNot.contains($0) }, "none of the unwanted kinds is played: \(mustNot.sorted().joined(separator: ", "))")
}

print(failures == 0 ? "\nALL PASS" : "\n\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
