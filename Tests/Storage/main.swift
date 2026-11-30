import Foundation
var failures = 0
func check(_ c: Bool, _ m: String, line: Int = #line) { if !c { print("  FAIL (line \(line)): \(m)"); failures += 1 } else { print("  ok: \(m)") } }

let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mpr-store-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }

// Legacy JSON index (pre-SQLite) with one library.
let a1 = Asset(audioRevision: "rev1", name: "one", duration: 10, sampleRate: 48000, channels: 2,
               locations: [Location(path: "/x/one.mp3", bookmark: Data([1, 2]), size: 100, modified: Date(timeIntervalSinceReferenceDate: 5))])
let a2 = Asset(audioRevision: "rev2", name: "two", duration: 20, sampleRate: 44100, channels: 1,
               locations: [Location(path: "/x/two.wav", size: 200, modified: .distantPast, available: false)])
try! JSONEncoder().encode([a1, a2]).write(to: dir.appendingPathComponent("library.json"))
let lib = Library(name: "Old", sources: [.init(path: "/x", isFolder: true, bookmark: nil)], assetIDs: [a1.id, a2.id])
try! JSONEncoder().encode([lib]).write(to: dir.appendingPathComponent("libraries.json"))

var store: Store? = try! Store(directory: dir)
var assets = try! store!.loadAssets().sorted { $0.name < $1.name }
check(assets.count == 2 && assets[0].id == a1.id, "legacy assets imported with identity")
check(assets[0].locations.first?.bookmark == Data([1, 2]) && assets[1].locations.first?.available == false, "locations, bookmark and availability preserved")
var libs = try! store!.loadLibraries()
check(libs.count == 1 && libs[0].assetIDs == [a1.id, a2.id] && libs[0].sources.count == 1, "library, sources and membership imported")
check(FileManager.default.fileExists(atPath: dir.appendingPathComponent("library.json").path), "legacy JSON kept as a backup")

// Reopen: migration does not run twice, data persists.
store = nil
store = try! Store(directory: dir)
check(try! store!.loadAssets().count == 2, "reopen keeps data (migration is idempotent)")

// Atomic publish.
var m = Measures(); m.bpm = 120; m.revision = "rev1"
try! store!.publishAnalysis(assetID: a1.id, revision: "rev1", config: "v1", version: 1, measures: m, detail: Data("detail".utf8))
assets = try! store!.loadAssets()
check(assets.first { $0.id == a1.id }?.measures?.bpm == 120, "measures published")
check(store!.analysisDetail(revision: "rev1") == Data("detail".utf8), "detail row published with it")
// Stale revision: asset changed during analysis -> nothing is written, old revision survives.
var threw = false
do { try store!.publishAnalysis(assetID: a1.id, revision: "OLD", config: "v1", version: 1, measures: m, detail: Data("zzz".utf8)) } catch { threw = true }
check(threw, "publish against a stale revision fails")
check(store!.analysisDetail(revision: "OLD") == nil, "failed publish leaves no orphan detail (rolled back)")
check(try! store!.loadAssets().first { $0.id == a1.id }?.measures?.bpm == 120, "previous usable revision untouched")

// A stale save() snapshot taken BEFORE an analysis result must not erase it after the result is published.
let stale = try! store!.loadAssets().first { $0.id == a1.id }!          // snapshot with measures
var snapshot = stale; snapshot.measures = nil                            // what an old in-memory copy looks like
var m2 = Measures(); m2.bpm = 99; m2.revision = "rev1"; m2.version = 2
try! store!.publishAnalysis(assetID: a1.id, revision: "rev1", config: "v2", version: 2, measures: m2, detail: Data("d2".utf8))
try! store!.upsert(snapshot)                                             // late save() from a detached task
store = nil; store = try! Store(directory: dir)                          // relaunch
check(try! store!.loadAssets().first { $0.id == a1.id }?.measures?.bpm == 99, "late save() cannot overwrite published measures (survives relaunch)")
var old1 = Asset(audioRevision: "rv", name: "o", duration: 1, sampleRate: 1, channels: 1, locations: []); var mv1 = Measures(); mv1.revision = "rv"; mv1.version = 1; old1.measures = mv1
check(old1.isAnalysed && !old1.hasPlanningAnalysis && old1.needsReanalysis, "version 1 measures still display, but are not planning-ready and are queued for re-analysis")
// Ignore list: removed items are remembered by path and revision across a relaunch.
try! store!.ignore(paths: ["/x/junk.mp3"], revisions: ["junkrev"], name: "junk")
store = nil; store = try! Store(directory: dir)
let ig = store!.ignoredKeys()
check(ig.paths.contains("/x/junk.mp3") && ig.revisions.contains("junkrev") && store!.ignoredCount() == 1, "ignore list persists by path and by revision")
try! store!.clearIgnored(); check(store!.ignoredKeys().paths.isEmpty, "restore forgets the ignore list")
// Cascade: deleting a library keeps assets; deleting assets removes membership.
try! store!.deleteLibrary(lib.id)
check(try! store!.loadAssets().count == 2 && (try! store!.loadLibraries()).isEmpty, "library delete keeps recordings")
try! store!.upsert(lib)
try! store!.deleteAssets([a2.id])
check(try! store!.loadLibraries()[0].assetIDs == [a1.id], "asset delete removes membership")

// Sound vectors (schema v4). A version-3 database, which has no sound_embedding table, upgrades without losing anything.
let v3dir = FileManager.default.temporaryDirectory.appendingPathComponent("mpr-store-v3-\(UUID().uuidString)")
defer { try? FileManager.default.removeItem(at: v3dir) }
do {
    var old: Store? = try! Store(directory: v3dir)
    try! old!.upsert(a1)
    try! old!.db.exec("DROP TABLE sound_embedding")
    try! old!.db.setUserVersion(3)                                       // exactly what an app from before the DCLAP trial left behind
    old = nil
    let upgraded = try! Store(directory: v3dir)
    check(try! upgraded.db.userVersion == Store.schemaVersion && Store.schemaVersion == 7, "a version 3 database upgrades to version 7")
    check(try! upgraded.loadAssets().map(\.id) == [a1.id], "the upgrade keeps the existing recordings")
    check(FileManager.default.fileExists(atPath: v3dir.appendingPathComponent("library-before-v7.sqlite").path), "the upgrade first saves a copy of the old database")

    func embedding(model: String, vectors: [[Float]], starts: [Double]) -> SoundEmbedding {
        let halves = vectors.flatMap { $0.map { Float16($0) } }
        let bytes = halves.withUnsafeBufferPointer { Data(buffer: $0) }
        return SoundEmbedding(model: model, preprocessing: "pre-1", dimensions: 3, starts: starts, ends: starts.map { $0 + 10 }, packed: bytes)
    }
    let first = embedding(model: "m1", vectors: [[1, 0, 0], [0, 1, 0]], starts: [0, 5])
    try! upgraded.publishEmbedding(first, revision: "rev1")
    let read = upgraded.embedding(revision: "rev1", model: "m1", preprocessing: "pre-1")
    check(read == first && read?.windowCount == 2 && read?.starts == [0, 5] && read?.ends == [10, 15], "vectors and window times round-trip")
    check(read?.vectors == [[1, 0, 0], [0, 1, 0]], "half-precision unit vectors decode to the values written")
    check(read?.best(for: [0, 1, 0]).map { $0.startSeconds == 5 && $0.score == 1 } == true, "the best window is the one that matches, with its start time")
    check(read?.similarities(to: [1, 0]).isEmpty == true, "a query with the wrong number of dimensions scores nothing")
    check(upgraded.embedding(revision: "rev1", model: "m2", preprocessing: "pre-1") == nil, "another model has no vectors until it embeds the file")
    try! upgraded.publishEmbedding(embedding(model: "m2", vectors: [[0, 0, 1]], starts: [0]), revision: "rev1")
    check(upgraded.embedding(revision: "rev1", model: "m1", preprocessing: "pre-1") == first, "a second model's row leaves the first one in place")
    check(upgraded.embeddedRevisions(model: "m1", preprocessing: "pre-1") == ["rev1"] && upgraded.embeddedRevisions(model: "m3", preprocessing: "pre-1").isEmpty,
          "a backfill sees which revisions the current model has already done")
    // The vectors belong to the audio, not the file: a tag-only rewrite of the asset must not lose them.
    var retagged = a1; retagged.name = "renamed"
    try! upgraded.upsert(retagged)
    check(upgraded.embedding(revision: "rev1", model: "m1", preprocessing: "pre-1") == first, "editing the recording's record keeps its sound vectors")
    let several = read?.bestMatches(for: [[1, 0, 0], [0, 1, 0], [0, 0, 1], [1, 0]])
    check(several?.count == 4 && several?[0]?.startSeconds == 0 && several?[1]?.startSeconds == 5 && several?[3] == nil,
          "several queries are answered from one decode, and a query of the wrong size gets nil")
    // A worker reply with the wrong number of bytes is refused, not stored as garbage.
    let bad: [String: Any] = ["model": "m1", "preprocessing": "pre-1", "dimensions": 3, "starts": [0.0, 5.0], "ends": [10.0, 15.0],
                              "vectors": Data(count: 6).base64EncodedString()]
    check(SoundEmbedding(workerReply: bad) == nil, "a worker reply whose byte count does not match windows x dimensions is rejected")
}

// Split stores, user tags, a chunk that commits together or not at all, and facet counts.
do {
    let split = FileManager.default.temporaryDirectory.appendingPathComponent("mpr-split-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: split) }
    try! FileManager.default.createDirectory(at: split, withIntermediateDirectories: true)
    var seededMeasures = Measures(); seededMeasures.revision = a1.audioRevision; seededMeasures.version = 3; seededMeasures.bpm = 99
    var before: Store? = try! Store(directory: split)
    try! before!.upsert(a1)
    try! before!.publishAnalysis(assetID: a1.id, revision: a1.audioRevision, config: "v3", version: 3, measures: seededMeasures,
                                 detail: try! JSONEncoder().encode(AnalysisDetail(beatFrames: [1, 2], sampleRate: 48000, frames: 100,
                                    series: .init(hopSeconds: 1, energy: [0.4], rmsDb: [-20], onsetRateHz: [1], centroidHz: [1000]), vocalSeries: [0.1])))
    try! before!.db.setUserVersion(4)
    before = nil
    // Put the file back under the old name, which is what the migration renames.
    for suffix in ["", "-wal", "-shm"] {
        let from = split.appendingPathComponent("library.sqlite" + suffix)
        if FileManager.default.fileExists(atPath: from.path) {
            try! FileManager.default.moveItem(at: from, to: split.appendingPathComponent("mpr.sqlite" + suffix))
        }
    }
    let migrated = try! Store(directory: split)
    check(FileManager.default.fileExists(atPath: split.appendingPathComponent("library.sqlite").path), "mpr.sqlite is renamed to library.sqlite")
    check(FileManager.default.fileExists(atPath: split.appendingPathComponent("mpr-before-split.sqlite").path), "the rename keeps a backup")
    check(try! migrated.loadAssets().first?.measures?.bpm == 99, "the version 3 measures survive the split")
    let carried = migrated.analysisDetail(revision: a1.audioRevision).flatMap { try? JSONDecoder().decode(AnalysisDetail.self, from: $0) }
    check(carried?.series.energy == [0.4] && carried?.beatFrames == [1, 2], "the detail blob moves to analysis.sqlite")
    check(!(try! migrated.loadAssets()).first!.hasPlanningAnalysis, "a version 3 row is not planning-ready")

    try! migrated.addUserTag(revision: a1.audioRevision, facet: "mood", tag: "handmade")
    var fresh = Measures(); fresh.revision = a1.audioRevision; fresh.version = 4; fresh.bpm = 120
    let auto = [AssetTag(facet: "mood", tag: "dark", score: 0.9, rank: 1, source: "auto"),
                AssetTag(facet: "mood", tag: "handmade", score: 0.4, rank: 2, source: "auto"),
                AssetTag(facet: "style", tag: "techno", score: 0.8, rank: 1, source: "auto")]
    let published = PublishedAnalysis(measures: fresh, tags: auto, record: AnalysisRecord(
        revision: a1.audioRevision, version: 4, effnetMean: nil, effnetWindows: nil, dclapMean: nil, dclapWindows: nil,
        beats: nil, downbeats: nil, cuesJSON: "{}", fingerprint: Data([1, 2]), vocalCurve: nil, energyCurve: nil, subbassCurve: nil,
        fullScoresJSON: "{}", detail: AnalysisDetail(beatFrames: [], sampleRate: 48000, frames: 1, series: .init(hopSeconds: 1, energy: [0.5], rmsDb: [], onsetRateHz: [], centroidHz: []))))
    try! migrated.publishChunk([(a1.id, a1.audioRevision, published)])
    let kept = migrated.tags(revision: a1.audioRevision)
    check(kept.contains { $0.tag == "handmade" && $0.source == "user" }, "a user tag survives reanalysis")
    check(kept.contains { $0.tag == "dark" && $0.source == "auto" } && !kept.contains { $0.tag == "handmade" && $0.source == "auto" },
          "auto tags are replaced, and a user tag wins a clash")
    check(Set(migrated.facetCounts(facet: "mood").map(\.tag)) == ["dark", "handmade"],
          "facet counts list both moods: \(migrated.facetCounts(facet: "mood"))")
    check(migrated.facetCounts(facet: "style").map { "\($0.tag):\($0.count)" } == ["techno:1"], "facet counts group one style")
    check(!migrated.analysedRevisions(version: 4).contains(a1.audioRevision),
          "a revision missing genre/mtt/instrument facets is not treated as complete on launch rescan")
    var fullTags = auto + [
        AssetTag(facet: "genre", tag: "electronic", score: 0.7, rank: 1, source: "auto"),
        AssetTag(facet: "mtt", tag: "techno", score: 0.6, rank: 1, source: "auto"),
        AssetTag(facet: "instrument", tag: "synthesizer", score: 0.5, rank: 1, source: "auto"),
    ]
    let fullPublished = PublishedAnalysis(measures: fresh, tags: fullTags, record: published.record)
    try! migrated.publishChunk([(a1.id, a1.audioRevision, fullPublished)])
    check(migrated.analysedRevisions(version: 4).contains(a1.audioRevision),
          "a revision with all required facets (style, genre, mood, mtt, instrument) is complete")

    var other = Asset(audioRevision: "rev-b", name: "b", duration: 1, sampleRate: 1, channels: 1, locations: [])
    try! migrated.upsert(other)
    var gone = Measures(); gone.revision = "nope"; gone.version = 4
    var threwChunk = false
    do { try migrated.publishChunk([(a1.id, "stale", published), (other.id, other.audioRevision, PublishedAnalysis(measures: gone, tags: [], record: published.record))]) } catch { threwChunk = true }
    let untouched = (try! migrated.loadAssets()).first { $0.id == other.id }
    check(threwChunk && migrated.tags(revision: "nope").isEmpty && untouched?.measures == nil,
          "a chunk with one stale revision writes nothing")
}

// Newer schema is refused rather than downgraded.
try! store!.db.setUserVersion(99); store = nil
check((try? Store(directory: dir)) == nil, "database from a newer app is refused")

do {
    let vocal = Data([0x00, 0x3C]).base64EncodedString()
    let reply: [String: Any] = [
        "schema": "analyse.batch/1", "analysis_version": 4,
        "results": [[
            "audio_rev": "rev-x", "analysis_version": 4,
            "scalars": ["duration_seconds": 2.0, "sample_rate": 48000.0, "frames": 96000.0, "bpm": 126.0, "bpm_confidence": 0.62,
                        "key": "D", "scale": "minor", "camelot": "7A", "key_confident": true, "vocal_class": "vocal",
                        "primary_mood": "dark", "mood_sad": 0.7, "danceability_dfa": 0.4] as [String: Any],
            "tags": [["facet": "mood", "tag": "dark", "score": 0.8, "rank": 1]],
            "series": ["hop_seconds": 1.0, "energy": [0.2, 0.6], "rms_db": [-30.0, -18.0], "onset_rate_hz": [1.0, 2.0], "centroid_hz": [400.0, 800.0]],
            "blobs": ["vocal_curve_f16": vocal],
            "cues": ["sections": [Any](), "entryCues": [Any](), "exitCues": [Any]()],
            "full_scores": ["tuning_cents": -3.0], "beat_frames_source": [100, 200]
        ] as [String: Any]],
        "failures": [["audio_rev": "rev-y", "message": "could not decode"]]
    ]
    let decoded = try! AnalysisDecode.batch(reply)
    check(decoded.tracks.count == 1 && decoded.failures.first?.rev == "rev-y", "the batch splits results from failures")
    let built = try! AnalysisDecode.publish(decoded.tracks[0])
    check(built.measures.bpm == 126 && built.measures.bpmConfident == true && built.measures.keyName == "Dm" && built.measures.keyIsConfident, "scalars become measures")
    check(abs((built.measures.bpmConfidence ?? 0) - 0.62) < 1e-9, "the fractional tempo confidence survives: \(built.measures.bpmConfidence ?? -1)")
    check(built.measures.moodSad == 0.7 && built.measures.vibe?["dark"] == 0.8 && built.tags.first?.tag == "dark", "mood heads and mood tags populate Measures")
    check(built.record.detail.series.energy == [0.2, 0.6] && built.record.detail.beatFrames == [100, 200], "series and beats land in the detail")
    check(built.record.detail.vocalSeries?.count == 1, "the vocal curve decodes from float16")

    // Mood-head scores survive a Store relaunch even when asset_tag mood rows also populate `summary.vibe`.
    let moodDir = FileManager.default.temporaryDirectory.appendingPathComponent("mpr-store-mood-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: moodDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: moodDir) }
    var mStore: Store? = try! Store(directory: moodDir)
    let moodAsset = Asset(audioRevision: "rev-x", name: "x", duration: 2, sampleRate: 48000, channels: 2, locations: [])
    try! mStore!.upsert(moodAsset)
    var richPublished = built
    richPublished.measures.moodAggressive = 0.25
    richPublished.measures.moodHappy = 0.72
    richPublished.measures.moodParty = 0.64
    richPublished.measures.moodRelaxed = 0.18
    richPublished.measures.moodSad = 0.70
    try! mStore!.publishChunk([(moodAsset.id, moodAsset.audioRevision, richPublished)])
    mStore = nil
    mStore = try! Store(directory: moodDir)
    let reloaded = try! mStore!.loadAssets().first { $0.id == moodAsset.id }?.measures
    check(reloaded?.moodAggressive == 0.25 && reloaded?.moodHappy == 0.72 && reloaded?.moodParty == 0.64
          && reloaded?.moodRelaxed == 0.18 && reloaded?.moodSad == 0.70 && reloaded?.vibe?["dark"] == 0.8,
          "all 5 mood-head scores and tag vibes survive Store relaunch")

    var bad = reply; bad["schema"] = "analyse.batch/9"
    check((try? AnalysisDecode.batch(bad)) == nil, "an unknown schema is refused")

    // All 11 MoodDescriptors are populated when scalar + acoustic/timbre/rhythmic metrics exist,
    // and Store.loadAssets merges blob/summary vibes with max(...) rather than clobbering.
    var m11 = Measures()
    m11.moodAggressive = 0.20; m11.moodHappy = 0.70; m11.moodParty = 0.65; m11.moodRelaxed = 0.45; m11.moodSad = 0.30
    m11.timbreBrightProb = 0.55; m11.acousticProb = 0.40; m11.danceabilityML = 0.75; m11.onsetRateHz = 3.6; m11.energy = 0.60
    let enriched11 = MoodDescriptor.enrich(measures: m11, tags: [("mood", "dream", 0.52), ("genre", "ambient", 0.44)])
    check(Set(MoodDescriptor.all).isSubset(of: Set(enriched11.keys)) && enriched11.values.allSatisfy { $0 >= 0 && $0 <= 1 },
          "all 11 MoodDescriptors populated and clamped within 0...1 (\(enriched11.keys.sorted()))")
    check(abs((enriched11["dreamy"] ?? 0) - 0.52) < 1e-9 && abs((enriched11["bright"] ?? 0) - 0.55) < 1e-9,
          "Jamendo dream maps to dreamy and timbre_bright_prob maps to bright")

    // saveDirty and json_extract embeddedRevisions check.
    var dAsset = Asset(audioRevision: "rev-dirty", name: "dirty", duration: 10, sampleRate: 48000, channels: 2, locations: [])
    try! mStore!.saveDirty(assets: [dAsset], libraries: [])
    check((try! mStore!.loadAssets()).contains { $0.id == dAsset.id && $0.name == "dirty" }, "saveDirty persists asset updates")
    dAsset.name = "dirty-updated"
    try! mStore!.saveDirty(assets: [dAsset], libraries: [])
    check((try! mStore!.loadAssets()).first { $0.id == dAsset.id }?.name == "dirty-updated", "saveDirty updates existing asset")

    let vec512 = Data(count: 512 * 2)
    let jsonScores = #"{"dclap":{"model":"m-json","preprocessing":"pre-j","starts":[0.0],"ends":[10.0]}}"#
    let jRec = AnalysisRecord(
        revision: "rev-json-dclap", version: 4, effnetMean: nil, effnetWindows: nil, dclapMean: nil, dclapWindows: vec512,
        beats: nil, downbeats: nil, cuesJSON: "{}", fingerprint: nil, vocalCurve: nil, energyCurve: nil, subbassCurve: nil,
        fullScoresJSON: jsonScores,
        detail: AnalysisDetail(beatFrames: [], sampleRate: 48000, frames: 1, series: .init(hopSeconds: 1, energy: [], rmsDb: [], onsetRateHz: [], centroidHz: []))
    )
    let jdAsset = Asset(audioRevision: "rev-json-dclap", name: "jd", duration: 10, sampleRate: 48000, channels: 2, locations: [])
    try! mStore!.upsert(jdAsset)
    var jm = Measures(); jm.revision = "rev-json-dclap"; jm.version = 4
    try! mStore!.publishChunk([(jdAsset.id, "rev-json-dclap", PublishedAnalysis(measures: jm, tags: [], record: jRec))])
    check(mStore!.embeddedRevisions(model: "m-json", preprocessing: "pre-j").contains("rev-json-dclap"),
          "embeddedRevisions finds DCLAP embeddings via SQLite json_extract")

    // Library metadata (v7): notes, colour tag, autoRescanOnLaunch, createdAt persist across reopen,
    // and upgrading from v6 preserves existing libraries with sensible defaults.
    let v7Dir = FileManager.default.temporaryDirectory.appendingPathComponent("mpr-store-v7-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: v7Dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: v7Dir) }
    var v7Store: Store? = try! Store(directory: v7Dir)
    let createdDate = Date(timeIntervalSinceReferenceDate: 12345)
    let richLib = Library(name: "Night Sets", sources: [.init(path: "/music/night", isFolder: true, bookmark: nil)],
                          assetIDs: [], notes: "Warehouse dubs & 126 BPM cuts", colorTag: "cyan",
                          autoRescanOnLaunch: false, createdAt: createdDate)
    try! v7Store!.upsert(richLib)
    v7Store = nil
    v7Store = try! Store(directory: v7Dir)
    let loadedRich = try! v7Store!.loadLibraries().first { $0.id == richLib.id }
    check(loadedRich?.name == "Night Sets"
          && loadedRich?.notes == "Warehouse dubs & 126 BPM cuts"
          && loadedRich?.colorTag == "cyan"
          && loadedRich?.autoRescanOnLaunch == false
          && abs((loadedRich?.createdAt?.timeIntervalSinceReferenceDate ?? 0) - 12345) < 0.001,
          "Library v7 metadata round-trips across reopen")

    // Simulate a v6 database without the v7 columns and verify upgrade preserves libraries.
    try! v7Store!.db.exec("ALTER TABLE library DROP COLUMN notes; ALTER TABLE library DROP COLUMN color_tag; ALTER TABLE library DROP COLUMN auto_rescan; ALTER TABLE library DROP COLUMN created;")
    try! v7Store!.db.setUserVersion(6)
    v7Store = nil
    let migratedV7 = try! Store(directory: v7Dir)
    let migratedLib = try! migratedV7.loadLibraries().first { $0.id == richLib.id }
    check(try! migratedV7.db.userVersion == 7
          && migratedLib?.name == "Night Sets"
          && migratedLib?.notes == ""
          && migratedLib?.colorTag == nil
          && migratedLib?.autoRescanOnLaunch == true,
          "v6 database upgrades to v7 keeping existing libraries with defaults")
}

print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
