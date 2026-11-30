import Foundation
import AVFoundation
setvbuf(stdout, nil, _IOLBF, 0)

func require(_ condition: Bool, _ message: String) {
    if !condition { print("FAIL: \(message)"); exit(1) }
    print("PASS: \(message)")
}
func fixture(_ url: URL, frequency: Double) throws {
    let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    let file = try AVAudioFile(forWriting: url, settings: fmt.settings)
    let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 48000)!
    buffer.frameLength = 48000
    for second in 0..<16 {
        for i in 0..<48000 {
            let t = Double(second * 48000 + i) / 48000
            let value = Float(0.08 * sin(2 * .pi * frequency * t) * (0.4 + 0.6 * exp(-8 * t.truncatingRemainder(dividingBy: 0.5))))
            buffer.floatChannelData![0][i] = value
            buffer.floatChannelData![1][i] = value
        }
        try file.write(from: buffer)
    }
}

@MainActor func settle(_ library: LibraryStore) async throws {
    let deadline = Date().addingTimeInterval(100)
    while library.isIndexing || library.isAnalysing {
        if Date() > deadline { library.cancelAnalysis(); throw CocoaError(.userCancelled) }
        try await Task.sleep(for: .milliseconds(30))
    }
}

@MainActor func run() async throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("mpr-access-\(UUID().uuidString)")
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let runtime = ProcessInfo.processInfo.environment["MPR_RUNTIME"] ?? fm.currentDirectoryPath + "/worker/runtime"
    setenv("MPR_RUNTIME", runtime, 1)
    let storeDir = dir.appendingPathComponent("index")
    let store = try Store(directory: storeDir)
    let stalePath = dir.appendingPathComponent("previous.wav")
    let newPath = dir.appendingPathComponent("new.wav")
    try fixture(stalePath, frequency: 220)
    try fixture(newPath, frequency: 440)
    let previous = try Indexer.probe(stalePath)
    try store.upsert(previous)
    let lib = Library(name: "Existing", assetIDs: [previous.id])
    try store.upsert(lib)
    let library = LibraryStore(directory: storeDir)
    require(!library.isIndexing && !library.isAnalysing, "opening the index does not scan or start analysis")
    let taggedPath = dir.appendingPathComponent("tagged.mp3")
    let generator = Process()
    generator.executableURL = URL(fileURLWithPath: runtime + "/python/bin/python3")
    generator.environment = ProcessInfo.processInfo.environment.merging(["PYTHONPATH": runtime + "/site-packages"]) { _, new in new }
    generator.arguments = ["-c", """
import numpy as np, soundfile as sf, sys
from mutagen.id3 import ID3, TIT2, TPE1, TKEY, TXXX
p = sys.argv[1]
t = np.arange(48000 * 2, dtype=np.float32) / 48000
sf.write(p, (0.05 * (np.sin(2 * np.pi * 440 * t) + np.sin(2 * np.pi * 554.365 * t) + np.sin(2 * np.pi * 659.255 * t))), 48000, format="MP3", subtype="MPEG_LAYER_III")
tags = ID3()
tags.add(TIT2(encoding=3, text=["Fixture title"]))
tags.add(TPE1(encoding=3, text=["Fixture artist"]))
tags.add(TKEY(encoding=3, text=["Dm"]))
tags.add(TXXX(encoding=3, desc="SB_SCORE_OVERALL", text=["6.322"]))
tags.add(TXXX(encoding=3, desc="SB_MELODY", text=["6.42"]))
tags.add(TXXX(encoding=3, desc="GEN_STYLE", text=["bright synths"]))
tags.save(p)
""", taggedPath.path]
    try generator.run()
    generator.waitUntilExit()
    require(generator.terminationStatus == 0, "disposable MP3 fixture is generated")
    let tagged = try Indexer.probe(taggedPath)
    let tags = try await Indexer.embeddedID3Tags(taggedPath)
    require(tags["TXXX:SB_SCORE_OVERALL"] == "6.322" && tags["TXXX:GEN_STYLE"] == "bright synths" && tags["TKEY"] == "Dm",
            "native reader recovers the key, SongBench and generator frames")
    let migrationDir = dir.appendingPathComponent("tag-migration")
    let migrationStore = try Store(directory: migrationDir)
    try migrationStore.upsert(tagged)
    let migrationLibrary = Library(name: "Before tag upgrade", assetIDs: [tagged.id])
    try migrationStore.upsert(migrationLibrary)
    let migration = LibraryStore(directory: migrationDir)
    require(migration.assets.first?.tech?.tagReaderVersion == nil && migration.assets.first?.songBenchScore == nil,
            "opening an older index does not read source files")
    migration.readEmbeddedTags(ids: [tagged.id])
    let tagDeadline = Date().addingTimeInterval(30)
    while migration.assets.first?.tech?.tagReaderVersion != 2 && Date() < tagDeadline {
        try await Task.sleep(for: .milliseconds(30))
    }
    require(migration.assets.first?.songBenchScore == 6.322, "existing indexed MP3 gains its embedded SongBench score")
    require(migration.assets.first?.keyCell == "Unknown", "a file's key tag is not mistaken for audio analysis")
    let taggedTrack = TrackBuilder.build(asset: migration.assets.first!, detail: nil)
    require(taggedTrack?.measures.camelot == nil && taggedTrack?.keyConfirmed == false,
            "the planner does not use an embedded key tag")
    require(migration.assets.first?.audioRevision == tagged.audioRevision, "tag migration preserves audio identity")
    let migratedAgain = LibraryStore(directory: migrationDir)
    require(migratedAgain.assets(in: migrationLibrary.id).first?.songBenchScore == 6.322
            && migratedAgain.assets(in: migrationLibrary.id).first?.keyCell == "Unknown",
            "the SongBench score survives reopening without reusing the key tag")
    migration.analyzeRequested(ids: [tagged.id])
    try await settle(migration)
    if migration.analysisPluginInstalled {
        require(migration.assets.first?.current?.keyName == "A",
                "audio analysis estimates the key of the A-major chord independently of the conflicting Dm tag")
    } else {
        require(migration.componentPrompt?.components.contains(.analysisPlugin) == true,
                "without the analysis plugin, Analyse offers to install it")
        print("PASS: analysis plugin is not installed here, so the chord was not analysed")
    }
    require(library.analysisStatus(for: previous) == "Not analysed", "missing measurements have an explicit status")

    let importedLib = library.createLibrary(name: "Selected files")
    library.add([newPath], to: importedLib)
    try await settle(library)
    let fresh = library.assets.first { $0.locations.contains { $0.path == newPath.path } }!
    if library.analysisPluginInstalled {
        require(fresh.hasPlanningAnalysis, "adding a file completes analysis through the plugin")
        require(library.analysisStatus(for: fresh) == "Ready", "successful analysis updates row status")
    } else {
        require(!fresh.hasPlanningAnalysis, "adding a file does not analyse it when the plugin is absent")
    }
    require(library.assets.first { $0.id == previous.id }?.current == nil, "adding a file leaves unrelated unanalysed libraries untouched")
    let retryDir = dir.appendingPathComponent("missing-key-index")
    let retryStore = try Store(directory: retryDir)
    var missingKey = fresh
    if fresh.hasPlanningAnalysis { missingKey.measures?.key = nil }
    try retryStore.upsert(missingKey)
    let retryLibrary = LibraryStore(directory: retryDir)
    retryLibrary.analyzeRequested(ids: [missingKey.id])
    if retryLibrary.analysisPluginInstalled && fresh.hasPlanningAnalysis {
        require(retryLibrary.isAnalysing, "explicit analysis retries a ready recording with no key")
    }
    require(retryLibrary.requestedSongBenchNeedsModule, "missing SongBench shows an install action when the module is absent")
    try await settle(retryLibrary)
    if retryLibrary.analysisPluginInstalled && fresh.hasPlanningAnalysis {
        require(retryLibrary.assets.first?.current?.keyName != nil, "retry publishes a key estimate for the analysed fixture")
        retryLibrary.analyzeRequested(ids: [missingKey.id])
        require(!retryLibrary.isAnalysing && retryLibrary.analysisNotice != nil, "an existing key estimate is not repeatedly reanalysed")
    }
    retryLibrary.setUserKey(UserKey(tonic: "D", minor: true), for: missingKey.id)
    let corrected = LibraryStore(directory: retryDir).assets.first!
    require(corrected.keyCell == "Dm · 7A", "listener-confirmed key survives reopening")
    let planned = TrackBuilder.build(asset: corrected, detail: nil)
    require(planned?.measures.camelot == "7A" && planned?.keyConfirmed == true,
            "planner uses the listener-confirmed key")
    require(retryLibrary.setUserRating(7, assetID: missingKey.id, revision: missingKey.audioRevision),
            "listener can rate the current recording with a whole number from 0 to 10")
    require(LibraryStore(directory: retryDir).assets.first?.tech?.userRating == 7
            && LibraryStore(directory: retryDir).assets.first?.tech?.userRatingScale == Tech.ratingScale,
            "personal rating survives reopening")
    let reimport = retryLibrary.createLibrary(name: "Reimport")
    retryLibrary.add([newPath], to: reimport)
    try await settle(retryLibrary)
    require(retryLibrary.assets.first?.tech?.userRating == 7 && retryLibrary.assets.first?.tech?.userKey?.name == "Dm",
            "personal rating and confirmed key survive reimport of the same audio")
    require(!retryLibrary.setUserRating(8, assetID: missingKey.id, revision: "different audio") &&
            !retryLibrary.setUserRating(-0.1, assetID: missingKey.id, revision: missingKey.audioRevision) &&
            !retryLibrary.setUserRating(10.1, assetID: missingKey.id, revision: missingKey.audioRevision) &&
            !retryLibrary.setUserRating(5.55, assetID: missingKey.id, revision: missingKey.audioRevision) &&
            !retryLibrary.setUserRating(.nan, assetID: missingKey.id, revision: missingKey.audioRevision),
            "rating rejects a stale audio revision, scores outside 0–10, anything finer than 0.1 and NaN")
    require(retryLibrary.setUserRating(5.4, assetID: missingKey.id, revision: missingKey.audioRevision)
            && LibraryStore(directory: retryDir).assets.first?.tech?.userRating == 5.4,
            "5.4 is accepted and survives reopening exactly")
    require(retryLibrary.setUserRating(0, assetID: missingKey.id, revision: missingKey.audioRevision)
            && LibraryStore(directory: retryDir).assets.first?.tech?.ratingScore == 0
            && LibraryStore(directory: retryDir).assets.first?.combinedScore != nil,
            "a rating of 0 is a real score: it survives reopening and is not treated as unrated")
    var legacy = missingKey
    legacy.tech?.userRating = 4
    legacy.tech?.userRatingScale = nil
    let legacyBlob = try JSONEncoder().encode(legacy.tech!)
    let legacyJSON = try JSONSerialization.jsonObject(with: legacyBlob) as! [String: Any]
    var stripped = legacyJSON
    stripped.removeValue(forKey: "userRatingScale")
    stripped["userRating"] = 4
    let starBlob = try JSONSerialization.data(withJSONObject: stripped)
    try retryLibrary.store.db.run("UPDATE asset SET tech=? WHERE id=?",
                                   [.blob(starBlob), .text(missingKey.id.uuidString)])
    require(LibraryStore(directory: retryDir).assets.first?.tech?.userRating == 8
            && LibraryStore(directory: retryDir).assets.first?.tech?.userRatingScale == Tech.ratingScale,
            "a saved 1–5 star rating opens as twice that score on the SongBench scale")
    // Ratings saved before the 0.1 scale may carry more digits (6.47) or be whole; they must still open, keep the rest of the
    // recording's tech, and show the nearest 0.1. The live library holds 6.5, 7.5, 7 and 5.4.
    for (stored, shown) in [(6.5, 6.5), (7.5, 7.5), (5.4, 5.4), (6.47, 6.5), (0.04, 0.0), (7.0, 7.0)] as [(Double, Double)] {
        var decimal = legacyJSON
        decimal["userRating"] = stored
        decimal["userRatingScale"] = Tech.ratingScale
        try retryLibrary.store.db.run("UPDATE asset SET tech=? WHERE id=?",
                                       [.blob(try JSONSerialization.data(withJSONObject: decimal)), .text(missingKey.id.uuidString)])
        let opened = LibraryStore(directory: retryDir).assets.first
        require(opened?.tech != nil && opened?.tech?.tags.isEmpty == false && opened?.tech?.ratingScore == shown,
                "a stored rating of \(stored) opens with its tags intact and shows \(shown)/10")
    }
    require(retryLibrary.setUserRating(nil, assetID: missingKey.id, revision: missingKey.audioRevision) &&
            LibraryStore(directory: retryDir).assets.first?.tech?.userRating == nil,
            "personal rating can be cleared")
    retryLibrary.setUserKey(nil, for: missingKey.id)
    require(LibraryStore(directory: retryDir).assets.first?.tech?.userKey == nil,
            "automatic key can be restored")
    let reopened = LibraryStore(directory: storeDir)
    if library.analysisPluginInstalled {
        require(reopened.assets.first { $0.id == fresh.id }?.hasPlanningAnalysis == true, "analysis is saved before restart")
    }
    // Opening an index must not delete explicitly selected Music library locations.
    let protectedStoreDir = dir.appendingPathComponent("protected-index")
    let protectedStore = try Store(directory: protectedStoreDir)
    var protectedAsset = fresh
    protectedAsset.id = UUID()
    protectedAsset.locations[0].path = Indexer.excludedRoot + "/fixture.mp3"
    try protectedStore.upsert(protectedAsset)
    let protectedLibrary = Library(name: "Explicit selection", assetIDs: [protectedAsset.id])
    try protectedStore.upsert(protectedLibrary)
    let protectedReopen = LibraryStore(directory: protectedStoreDir)
    require(protectedReopen.assets(in: protectedLibrary.id).contains { $0.id == protectedAsset.id },
            "reopening preserves explicitly selected Music library recordings")

    if library.analysisPluginInstalled {
        library.analyzePending(ids: [previous.id])
        library.cancelAnalysis()
        try await settle(library)
        require(library.assets.first { $0.id == previous.id }?.current == nil, "Stop cancels queued analysis without publishing a partial result")
        library.analyzePending(ids: [previous.id])
        try await settle(library)
        require(library.assets.first { $0.id == previous.id }?.hasPlanningAnalysis == true, "explicit selection can be analysed after Stop")
        var invalid = previous
        invalid.id = UUID(); invalid.audioRevision = "changed-payload"; invalid.name = "Stale recording"; invalid.measures = nil
        try store.upsert(invalid)
        let retry = LibraryStore(directory: storeDir)
        retry.analyzePending(ids: [invalid.id])
        try await settle(retry)
        require(retry.analysisStatus(for: invalid) == "Failed — retry", "analysis failures are visible per recording")
    } else {
        print("PASS: plugin analysis checks skipped (plugin not installed)")
    }

    // A bookmark follows a move, without first touching the old Downloads-like path.
    let moved = dir.appendingPathComponent("moved.wav")
    try fm.moveItem(at: newPath, to: moved)
    let resolved = try fresh.locations[0].resolvedURL()
    require(resolved.standardizedFileURL == moved.standardizedFileURL, "bookmark resolves a moved file instead of the stale stored path")
    // Export reads the file where it is now, not at its stale stored path.
    let exportPlan = MixPlan(outputRateHz: 48000, endFrame: 48000,
                             assets: [.init(id: "a1", path: fresh.locations[0].path, revision: fresh.audioRevision, sourceRateHz: Int(fresh.sampleRate))],
                             entries: [.init(id: "e1", asset: "a1", sourceFrames: [0, Int64(fresh.sampleRate)], outputFrames: [0, 48000], rate: [[0, 1]])],
                             transitions: [])
    let exportItems = Exporter.items(for: exportPlan, assets: [fresh])
    require(exportItems?.first?.source?.standardizedFileURL == moved.standardizedFileURL, "export resolves the moved file through its bookmark")
    let exportDest = dir.appendingPathComponent("export-out")
    try fm.createDirectory(at: exportDest, withIntermediateDirectories: true)
    let exported = try Exporter.export(items: exportItems ?? [], plan: nil, mode: .musicOnly, name: "moved", destination: exportDest)
    require(exported.copied == 1 && fm.fileExists(atPath: exportDest.appendingPathComponent("moved/Music/" + Exporter.fileName(for: exportItems![0])).path),
            "a moved recording is copied into the export")
    require(Exporter.items(for: exportPlan, assets: []) == nil, "an entry whose recording is not in the library is reported, not skipped")
    let session = SessionModel()
    session.audition(fresh)
    session.setMuted(true)
    print("  playback path=\(session.playingPath ?? "nil"), expected=\(moved.path), error=\(session.error ?? "none")")
    require(session.hasTransport && session.playingPath.map { URL(fileURLWithPath: $0).standardizedFileURL } == moved.standardizedFileURL, "single-file playback opens the resolved location")
    require(session.playing?.assets.count == 1 && session.playing?.assets.first.map { URL(fileURLWithPath: $0.path).standardizedFileURL } == moved.standardizedFileURL, "single-file playback cannot prefetch another recording")
    session.stop()

    // Invalid bookmarks do not fall back to a different copy or to the old protected path.
    var corrupt = fresh
    corrupt.locations[0].bookmark = Data([0, 1, 2])
    session.audition(corrupt)
    require(!session.hasTransport && session.error?.contains("Locate file") == true, "unresolvable bookmark reports the path and asks for explicit relinking")
    try await library.relink(assetID: fresh.id, path: newPath.path, to: moved)
    let relinked = library.assets.first { $0.id == fresh.id }!
    require(relinked.locations[0].path == moved.path, "Locate file updates only the selected recording")
    do {
        try await library.relink(assetID: fresh.id, path: moved.path, to: stalePath)
        require(false, "different audio must not relink")
    } catch { require(true, "relinking rejects a different audio payload") }
    require(try Data(contentsOf: moved) == Data(contentsOf: resolved), "playback and analysis left the source readable")

    // Cull to the Trash: siblings that are indexed on their own go too, and a restored file returns on rescan.
    let cull = dir.appendingPathComponent("cull"), bin = dir.appendingPathComponent("bin")
    try fm.createDirectory(at: cull, withIntermediateDirectories: true)
    try fm.createDirectory(at: bin, withIntermediateDirectories: true)
    let takeA = cull.appendingPathComponent("Song 4.1.6.wav"), takeB = cull.appendingPathComponent("Song 4.1.6_raw.wav")
    let other = cull.appendingPathComponent("Other.wav")
    try fixture(takeA, frequency: 330); try fixture(takeB, frequency: 331); try fixture(other, frequency: 550)
    let cullLib = library.createLibrary(name: "Cull")
    library.add([cull], to: cullLib)
    try await settle(library)
    func asset(_ u: URL) -> Asset? { library.assets.first { $0.locations.contains { $0.path.hasSuffix("/cull/" + u.lastPathComponent) } } }
    let selected = Set([asset(takeA)!.id])
    require(asset(takeB) != nil && asset(takeB)!.id != asset(takeA)!.id, "the _raw sibling is indexed as its own recording")
    let matchingFolder = cull.appendingPathComponent("Song 4.1.6", isDirectory: true)
    let matchingText = cull.appendingPathComponent("Song 4.1.6.abc")
    try fm.createDirectory(at: matchingFolder, withIntermediateDirectories: true)
    try Data("fixture".utf8).write(to: matchingText)
    let candidates = library.trashPlan(selected, siblings: true)
    require(!candidates.contains { $0.standardizedFileURL.path == matchingFolder.standardizedFileURL.path } &&
            candidates.contains { $0.standardizedFileURL.path == matchingText.standardizedFileURL.path },
            "same-name Trash includes matching files but never folders")
    try fm.removeItem(at: matchingText)
    let preview = library.trashPlan(selected, siblings: true)
    let laterFile = cull.appendingPathComponent("Song 4.1.6.txt")
    try Data("created after confirmation".utf8).write(to: laterFile)
    var moves: [(URL, URL)] = []
    func mover(_ u: URL) throws {
        let to = bin.appendingPathComponent(u.lastPathComponent)
        try fm.moveItem(at: u, to: to); moves.append((to, u))
    }
    let results = library.moveToTrash(selected, planned: preview, trash: mover)
    require(results.count == 2 && results.allSatisfy { $0.error == nil }, "the take and its _raw sibling are both moved, the unrelated file is not")
    require(asset(takeA) == nil && asset(takeB) == nil, "both recordings leave the library, including the unselected sibling")
    require(asset(other) != nil && library.library(cullLib)?.assetIDs.count == 1, "other recordings and the library membership stay intact")
    require(!fm.fileExists(atPath: takeA.path) && fm.fileExists(atPath: other.path), "only the planned files left the folder")
    require(fm.fileExists(atPath: laterFile.path), "a same-stem file created after preview is not moved")
    for (from, to) in moves { try fm.moveItem(at: from, to: to) }
    library.rescan(cullLib)
    try await settle(library)
    require(asset(takeA) != nil && asset(takeB) != nil, "files put back from the Trash return on rescan (no ignore-list entry)")

    library.add([takeA], to: cullLib)
    try await settle(library)
    let removedA = asset(takeA)!, removedOther = asset(other)!
    library.remove([removedA.id, removedOther.id])
    library.rescan(cullLib)
    try await settle(library)
    require(asset(takeA) == nil && asset(other) == nil, "rescan keeps removed files excluded")
    library.add([takeA], to: cullLib)
    try await settle(library)
    require(asset(takeA) != nil && asset(other) == nil, "explicitly re-adding a removed file restores only that file")
    let ignored = store.ignoredKeys()
    require(!ignored.paths.contains(removedA.locations[0].path) && !ignored.revisions.contains(removedA.audioRevision)
            && ignored.paths.contains(removedOther.locations[0].path) && ignored.revisions.contains(removedOther.audioRevision),
            "explicit re-add clears only the selected file's ignore records")
    library.rescan(cullLib)
    try await settle(library)
    require(asset(takeA) != nil && asset(other) == nil, "rescan preserves the explicitly re-added file without restoring other removals")
    let afterReadd = LibraryStore(directory: storeDir)
    require(afterReadd.assets(in: cullLib).contains { $0.locations.contains { $0.path == takeA.path } },
            "re-added file remains in its library after reopening")
    // A launch rescan of an unchanged library must never auto-queue analysis for unchanged unanalysed tracks.
    afterReadd.rescan(cullLib)
    try await settle(afterReadd)
    require(!afterReadd.isAnalysing && afterReadd.analysisTotal == 0,
            "rescan of unchanged recordings does not start or queue analysis")

    // Any rescan forcibly re-probes previously failed tracks even when file size & mtime appear unchanged.
    let targetAsset = afterReadd.assets(in: cullLib).first { $0.locations.contains { $0.path == takeA.path } }!
    let oldRev = targetAsset.audioRevision
    let cleanDate = Date(timeIntervalSinceReferenceDate: floor(Date().timeIntervalSinceReferenceDate))
    try fm.setAttributes([.modificationDate: cleanDate], ofItemAtPath: takeA.path)
    afterReadd.rescan(cullLib)
    try await settle(afterReadd)
    try fixture(takeA, frequency: 660)
    try fm.setAttributes([.modificationDate: cleanDate], ofItemAtPath: takeA.path)
    try store.recordAnalysisFailure(asset: targetAsset.id, revision: oldRev, reason: "Asset changed during analysis")
    let afterFailure = LibraryStore(directory: storeDir)
    afterFailure.rescan(cullLib)
    try await settle(afterFailure)
    let updatedRev = try Indexer.probe(takeA).audioRevision
    require(afterFailure.assets.first { $0.id == targetAsset.id }?.audioRevision == updatedRev && updatedRev != oldRev,
            "rescan forcibly re-probes failed tracks even with unchanged size and mtime")

    // Canonical missing-metric detection: unanalysed, v3, missing metric fields, or missing analysis.sqlite rows
    // are flagged, while a track with all required metrics and its analysis.sqlite record is not.
    func completeMeasures(rev: String) -> Measures {
        var m = Measures()
        m.revision = rev; m.version = Measures.minimumVersion
        m.lufs = -12; m.energy = 0.5; m.danceabilityDFA = 0.4; m.danceabilityML = 0.6
        m.approachability = 0.5; m.engagement = 0.5; m.acousticProb = 0.3; m.electronicProb = 0.7
        m.timbreBrightProb = 0.4; m.vocalPct = 0.2
        m.moodAggressive = 0.1; m.moodHappy = 0.4; m.moodParty = 0.5; m.moodRelaxed = 0.3; m.moodSad = 0.2
        return m
    }
    func record(rev: String) -> AnalysisRecord {
        AnalysisRecord(revision: rev, version: Measures.minimumVersion, effnetMean: nil, effnetWindows: nil, dclapMean: nil, dclapWindows: nil,
                       beats: nil, downbeats: nil, cuesJSON: "{}", fingerprint: nil, vocalCurve: nil, energyCurve: nil, subbassCurve: nil,
                       fullScoresJSON: "{}", detail: AnalysisDetail(beatFrames: [], sampleRate: 48000, frames: 1, series: .init(hopSeconds: 1, energy: [], rmsDb: [], onsetRateHz: [], centroidHz: [])))
    }
    let metricDir = dir.appendingPathComponent("metric-store")
    let metricStore = try Store(directory: metricDir)
    var mFull = Asset(audioRevision: "rev-full", name: "full", duration: 10, sampleRate: 48000, channels: 2, locations: [Location(path: takeA.path, size: 1, modified: cleanDate, available: true)])
    let fullMeas = completeMeasures(rev: "rev-full")
    mFull.measures = fullMeas
    var mPartial = Asset(audioRevision: "rev-partial", name: "partial", duration: 10, sampleRate: 48000, channels: 2, locations: [Location(path: takeA.path, size: 1, modified: cleanDate, available: true)])
    var partialMeas = completeMeasures(rev: "rev-partial"); partialMeas.moodSad = nil
    mPartial.measures = partialMeas
    var mOldV3 = Asset(audioRevision: "rev-v3", name: "v3", duration: 10, sampleRate: 48000, channels: 2, locations: [Location(path: takeA.path, size: 1, modified: cleanDate, available: true)])
    var v3Meas = completeMeasures(rev: "rev-v3"); v3Meas.version = 3
    mOldV3.measures = v3Meas
    var mMissingFacets = Asset(audioRevision: "rev-nofacets", name: "nofacets", duration: 10, sampleRate: 48000, channels: 2, locations: [Location(path: takeA.path, size: 1, modified: cleanDate, available: true)])
    let noFacetsMeas = completeMeasures(rev: "rev-nofacets")
    mMissingFacets.measures = noFacetsMeas
    let fullTags = [
        AssetTag(facet: "style", tag: "techno", score: 0.8, rank: 1, source: "auto"),
        AssetTag(facet: "genre", tag: "electronic", score: 0.7, rank: 1, source: "auto"),
        AssetTag(facet: "mood", tag: "dark", score: 0.6, rank: 1, source: "auto"),
        AssetTag(facet: "mtt", tag: "techno", score: 0.5, rank: 1, source: "auto"),
        AssetTag(facet: "instrument", tag: "synthesizer", score: 0.5, rank: 1, source: "auto"),
    ]
    try metricStore.upsert(mFull); try metricStore.upsert(mPartial); try metricStore.upsert(mOldV3); try metricStore.upsert(mMissingFacets)
    try metricStore.publishChunk([
        (mFull.id, mFull.audioRevision, PublishedAnalysis(measures: fullMeas, tags: fullTags, record: record(rev: "rev-full"))),
        (mPartial.id, mPartial.audioRevision, PublishedAnalysis(measures: partialMeas, tags: fullTags, record: record(rev: "rev-partial"))),
        (mOldV3.id, mOldV3.audioRevision, PublishedAnalysis(measures: v3Meas, tags: fullTags, record: record(rev: "rev-v3"))),
        (mMissingFacets.id, mMissingFacets.audioRevision, PublishedAnalysis(measures: noFacetsMeas, tags: [], record: record(rev: "rev-nofacets"))),
    ])
    let metricLib = LibraryStore(directory: metricDir)
    let needing = metricLib.idsNeedingAnalysis()
    require(!needing.contains(mFull.id) && needing.contains(mPartial.id) && needing.contains(mOldV3.id) && needing.contains(mMissingFacets.id),
            "idsNeedingAnalysis catches missing metrics, missing facets, and old versions while skipping complete recordings")
}

Task { @MainActor in
    do { try await run(); exit(0) }
    catch { print("FAIL: \(error)"); exit(1) }
}
RunLoop.main.run()
