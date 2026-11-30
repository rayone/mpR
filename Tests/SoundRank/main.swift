import Foundation
setvbuf(stdout, nil, _IOLBF, 0)
// Does sound similarity rank recordings better than the mood scores alone? Ground truth is the genre that generator comments
// name outright ("English, industrial techno / ..."). That text is HIDDEN from every ranker below, so the check is not circular:
// each ranker sees only audio measurements, and the comments are used only to mark which recordings are right answers.
// Runs on the scratch library written by Tests/SoundEmbed (MPR_SCRATCH_LIBRARY, default /tmp/mpr-dclap-lib).
// Not part of the ordinary run: it needs the scratch library from Tests/SoundEmbed. Set MPR_SOUND_HARNESS=1 to run it.
guard ProcessInfo.processInfo.environment["MPR_SOUND_HARNESS"] == "1" else {
    print("SKIP: sound harness is off (set MPR_SOUND_HARNESS=1, after Tests/SoundEmbed has embedded the scratch library)"); exit(0)
}
var failures = 0
func check(_ ok: Bool, _ message: String, line: Int = #line) { if !ok { print("  FAIL (line \(line)): \(message)"); failures += 1 } else { print("  ok: \(message)") } }
let fm = FileManager.default
let repoRoot = ProcessInfo.processInfo.environment["MPR_ROOT"] ?? fm.currentDirectoryPath
if ProcessInfo.processInfo.environment["MPR_RUNTIME"] == nil { setenv("MPR_RUNTIME", repoRoot + "/worker/runtime", 1) }
let scratch = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MPR_SCRATCH_LIBRARY"] ?? "/tmp/mpr-dclap-lib")
guard BundledRuntime.root != nil, SoundWorker.packAvailable,
      fm.fileExists(atPath: scratch.appendingPathComponent("library.sqlite").path) || fm.fileExists(atPath: scratch.appendingPathComponent("mpr.sqlite").path) else {
    print("SKIP: needs the runtime, the DCLAP model pack and the scratch library from Tests/SoundEmbed"); exit(0)
}
let store = try! Store(directory: scratch)
let assets = ((try? store.loadAssets()) ?? []).filter { $0.hasPlanningAnalysis && $0.duration > 60 }.sorted { $0.name < $1.name }
let names = Dictionary(assets.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
let families = Variants.families(assets.map { ($0.id, $0.current?.fingerprint) }, names: names)
var built: [PlanningTrack] = []
for asset in assets {
    let detail = store.analysisDetail(revision: asset.audioRevision).flatMap { try? JSONDecoder().decode(AnalysisDetail.self, from: $0) }
    if let track = TrackBuilder.build(asset: asset, detail: detail, overrides: TrackBuilder.overrides(from: (try? store.overrides(for: asset.id)) ?? [], revision: asset.audioRevision),
                                      family: families[asset.id]) { built.append(track) }
}
// Ground truth first (an untagged sibling inherits its take's comment), then hide the comment text from the rankers.
let labelled = Variants.shareGenreEvidence(built)
func blind(_ track: PlanningTrack) -> PlanningTrack { var t = track; t.genreStrong = ""; t.genreWeak = ""; return t }
let withVectors = labelled.filter { store.embedding(revision: $0.revision, model: SoundEmbedding.currentModel, preprocessing: SoundEmbedding.currentPreprocessing) != nil }
print("library copy: \(labelled.count) analysed recordings, \(withVectors.count) with sound vectors")
check(withVectors.count == labelled.count, "every analysed recording has sound vectors (run Tests/SoundEmbed first)")

// One recording per take: "12.1" and "12.1_raw" are the same music, and counting both would double every hit.
var stems = Set<String>()
let candidates = labelled.filter { stems.insert(Variants.takeStem($0.name)).inserted }
let worker = SoundWorker(cacheDir: scratch.appendingPathComponent("numba-cache"))
defer { worker.terminate() }

struct Case { var genre: String; var query: String }
let cases = [Case(genre: "techno", query: "techno"), Case(genre: "techno", query: "dark techno"), Case(genre: "trance", query: "trance"),
             Case(genre: "trance", query: "uplifting trance"), Case(genre: "ambient", query: "ambient"), Case(genre: "ambient", query: "dark ambient pads"),
             Case(genre: "trap", query: "trap")]
/// The phase the planner would build from the words, and the sound query it derives from that phase. Scoring the derived query
/// (not the typed words) is what makes this a test of the planner's own path.
func derive(_ c: Case) -> (genres: [String], moods: [String: Double], query: String) {
    let genres = [c.query.replacingOccurrences(of: "dark ", with: "").replacingOccurrences(of: "uplifting ", with: "").replacingOccurrences(of: " pads", with: "")]
    let moods: [String: Double] = c.query.hasPrefix("dark") ? ["dark": 1] : c.query.hasPrefix("uplifting") ? ["uplifting": 1] : [:]
    return (genres, moods, Genre.soundQueries(genres: genres, vibe: moods).first ?? c.query)
}
let queries = Array(Set(cases.map { derive($0).query })).sorted()
let raw = try! SoundScorer.scores(tracks: candidates.map(blind), queries: queries, store: store, worker: worker)
func scored(_ source: [PlanningTrack]) -> [PlanningTrack] {
    SoundCalibration.apply(source.map { track in
        var t = blind(track)
        t.soundScores = Dictionary(uniqueKeysWithValues: zip(queries, raw[track.revision] ?? []).compactMap { q, v in v.map { (q, $0) } })
        return t
    })
}
let calibrated = VibeCalibration.apply(EnergyCalibration.apply(scored(candidates)))
let moodOnly = VibeCalibration.apply(EnergyCalibration.apply(candidates.map(blind)))

func precision(_ ranked: [PlanningTrack], truth: Set<String>, at k: Int) -> Double {
    Double(ranked.prefix(k).filter { truth.contains($0.revision) }.count) / Double(min(k, max(ranked.count, 1)))
}
func line(_ label: String, _ ranked: [PlanningTrack], truth: Set<String>) -> String {
    let p = [5, 10, 20].map { String(format: "%.2f", precision(ranked, truth: truth, at: $0)) }
    return "    \(label.padding(toLength: 22, withPad: " ", startingAt: 0)) P@5 \(p[0])  P@10 \(p[1])  P@20 \(p[2])"
}
/// Usual tempo ranges, used only as a second opinion that does not come from either ranker. Techno and trance sit in 120-150 BPM;
/// ambient is slower, but the analysis often reports ambient material at double tempo, so no range is claimed for it.
let tempoRange: [String: ClosedRange<Double>] = ["techno": 118...150, "trance": 125...150]
var soundWins = 0, blendWins = 0, compared = 0
for c in cases {
    let truth = Set(candidates.filter { Genre.score($0, [c.genre]) >= 1 }.map(\.revision))
    guard truth.count >= 2 else { print("\n\"\(c.query)\" (\(c.genre)): only \(truth.count) labelled recordings, skipped"); continue }
    let phase = derive(c)
    let phaseGenres = phase.genres, moods = phase.moods, query = phase.query
    let byMood = moodOnly.sorted { Genre.fit($0, genres: phaseGenres, vibe: moods) > Genre.fit($1, genres: phaseGenres, vibe: moods) }
    let bySound = scored(candidates).sorted { ($0.soundScores[query] ?? -1) > ($1.soundScores[query] ?? -1) }
    let byBlend = calibrated.sorted { Genre.fit($0, genres: phaseGenres, vibe: moods) > Genre.fit($1, genres: phaseGenres, vibe: moods) }
    print("\n\"\(c.query)\" -> sound query \"\(query)\": \(truth.count) of \(candidates.count) takes are labelled \(c.genre) (random P@10 would be \(String(format: "%.2f", Double(truth.count) / Double(candidates.count))))")
    print(line("mood scores only", byMood, truth: truth))
    print(line("sound only", bySound, truth: truth))
    print(line("blend (weight \(Genre.soundWeight))", byBlend, truth: truth))
    for weight in [0.3, 0.5, 0.9] {
        let swept = calibrated.sorted { Genre.fit($0, genres: phaseGenres, vibe: moods, soundWeight: weight) > Genre.fit($1, genres: phaseGenres, vibe: moods, soundWeight: weight) }
        print(line("blend (weight \(weight))", swept, truth: truth))
    }
    // Tempo is an input to neither ranker, so it is an independent check: is the top 10 in the usual range for the genre?
    if let range = tempoRange[c.genre] {
        func inRange(_ ranked: [PlanningTrack]) -> String {
            let top = ranked.prefix(10).compactMap(\.bpm)
            return "\(top.filter { range.contains($0) }.count) of \(top.count) at \(Int(range.lowerBound))-\(Int(range.upperBound)) BPM"
        }
        print("    tempo of the top 10:   mood only \(inRange(byMood)); sound only \(inRange(bySound)); blend \(inRange(byBlend))")
    }
    compared += 1
    if precision(bySound, truth: truth, at: 10) > precision(byMood, truth: truth, at: 10) { soundWins += 1 }
    if precision(byBlend, truth: truth, at: 10) > precision(byMood, truth: truth, at: 10) { blendWins += 1 }
}
print("\nsummary: of \(compared) comparisons, sound-only beat mood-only on P@10 in \(soundWins), the blend beat it in \(blendWins)")
print("these labels come from generator comments on \(candidates.count) takes: a small sample, so read the differences as a direction, not a measurement of accuracy")
print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
