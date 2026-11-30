import Foundation
setvbuf(stdout, nil, _IOLBF, 0)
var failures = 0
func check(_ ok: Bool, _ message: String, line: Int = #line) {
    if ok { print("  ok: \(message)") } else { print("  FAIL (line \(line)): \(message)"); failures += 1 }
}

/// End to end through the real analysis plugin: index recordings from disk, have `mpr-analysis` measure them over the
/// plugin protocol, publish the result into both databases, and check that what the planner reads came out right.
///
/// Needs an installed `mpr-analysis` plugin (Settings ▸ Components builds it). It skips otherwise, and also skips when it
/// finds no audio to analyse. `MPR_E2E_AUDIO_DIR` points it at a folder; `MPR_PLUGIN_ROOT` overrides the plugin folder.
let fm = FileManager.default
let repoRoot = ProcessInfo.processInfo.environment["MPR_ROOT"] ?? fm.currentDirectoryPath
let pluginsRoot = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MPR_PLUGIN_ROOT"]
                      ?? NSHomeDirectory() + "/Library/Application Support/mpR/plugins", isDirectory: true)
let audioRoot = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MPR_E2E_AUDIO_DIR"]
                    ?? NSHomeDirectory() + "/Music", isDirectory: true)

/// Up to `limit` readable audio files anywhere under `folder`, in a stable order so a failure reproduces.
func audioFiles(under folder: URL, limit: Int) -> [URL] {
    let extensions: Set<String> = ["mp3", "wav", "flac", "m4a", "aif", "aiff"]
    guard let walk = fm.enumerator(at: folder, includingPropertiesForKeys: nil) else { return [] }
    var found: [URL] = []
    for case let url as URL in walk where extensions.contains(url.pathExtension.lowercased()) {
        found.append(url)
        if found.count >= limit * 4 { break }
    }
    return found.sorted { $0.path < $1.path }.prefix(limit).map { $0 }
}

@MainActor func run() async {
    let files = audioFiles(under: audioRoot, limit: 3)
    guard !files.isEmpty else { print("SKIP: no audio under \(audioRoot.path)"); exit(0) }
    let defaults = UserDefaults(suiteName: "mpr-e2e-\(UUID().uuidString)")!
    let host = PluginHost(root: pluginsRoot, bundleRoot: fm.temporaryDirectory, uv: nil, defaults: defaults)
    host.refresh()
    guard host.installed["analyzer"] != nil else {
        print("SKIP: the analyzeR plugin is not installed at \(pluginsRoot.path)")
        exit(0)
    }
    host.setEnabled("analyzer", true)
    defer { host.stopAll() }

    let tmp = fm.temporaryDirectory.appendingPathComponent("mpr-e2e-\(UUID().uuidString)")
    try! fm.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmp) }
    let store = try! Store(directory: tmp)

    var tracks: [(path: String, rev: String)] = []
    for url in files {
        guard let asset = try? Indexer.probe(url) else { continue }
        try! store.upsert(asset)
        tracks.append((url.path, asset.audioRevision))
    }
    guard !tracks.isEmpty else { print("SKIP: none of the files could be indexed"); exit(0) }
    print("  analysing \(tracks.count) recording(s) through the plugin")

    let dclap = NSHomeDirectory() + "/Library/Application Support/mpR/models/dclap"
    host.setBatch("analyzer", active: true)
    let reply: [String: Any]
    do {
        reply = try await host.run("analyzer", "analyse.batch",
                                   params: ["tracks": tracks.map { ["audio_path": $0.path, "audio_rev": $0.rev] },
                                            "dclap_dir": dclap, "write_tags": false])
    } catch {
        check(false, "the plugin answered: \(error.localizedDescription)")
        print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(1)
    }
    host.setBatch("analyzer", active: false)

    let batch = try! AnalysisDecode.batch(reply)
    check(batch.failures.isEmpty, "every file was measured (failures: \(batch.failures.map(\.rev)))")
    check(batch.tracks.count == tracks.count, "one result per file")

    // Publish in one chunk, the way the host does for ten files at a time.
    let byRevision = Dictionary(uniqueKeysWithValues: (try! store.loadAssets()).map { ($0.audioRevision, $0.id) })
    let published = batch.tracks.map { (revision: $0.audioRev, published: try! AnalysisDecode.publish($0)) }
    try! store.publishChunk(published.map { (id: byRevision[$0.revision]!, revision: $0.revision, published: $0.published) })

    let assets = try! store.loadAssets()
    check(assets.count == tracks.count && assets.allSatisfy { $0.hasPlanningAnalysis }, "every recording is planning-ready at version 4")

    var first: Asset?
    for track in batch.tracks {
        let measures = published.first { $0.revision == track.audioRev }!.published.measures
        check(measures.bpm != nil, "\(track.audioRev.prefix(8)): tempo measured: \(measures.bpm ?? -1)")
        check(measures.lufs != nil && measures.truePeakDb != nil, "\(track.audioRev.prefix(8)): loudness and true peak measured")
        check(!(measures.vibe ?? [:]).isEmpty,
              "\(track.audioRev.prefix(8)): the planner's mood weights are filled: \((measures.vibe ?? [:]).keys.sorted())")
        check(!store.tags(revision: track.audioRev).isEmpty, "\(track.audioRev.prefix(8)): asset_tag rows written")
        let detail = store.analysisDetail(revision: track.audioRev).flatMap { try? JSONDecoder().decode(AnalysisDetail.self, from: $0) }
        check((detail?.series.energy.count ?? 0) > 1, "\(track.audioRev.prefix(8)): the per-second energy series survived the trip")
        check((detail?.beatFrames.count ?? 0) > 4, "\(track.audioRev.prefix(8)): beat positions are on the grid")
        if first == nil { first = assets.first { $0.audioRevision == track.audioRev } }
    }
    check(store.facetCounts(facet: "style").isEmpty || store.facetCounts(facet: "style").allSatisfy { $0.count >= 1 },
          "facet counts are queryable: \(store.facetCounts(facet: "style").prefix(3))")

    // What the planner reads: a track with its series, cues and vocals, built from the stores alone.
    if let asset = first {
        let detail = store.analysisDetail(revision: asset.audioRevision).flatMap { try? JSONDecoder().decode(AnalysisDetail.self, from: $0) }
        if let planning = TrackBuilder.build(asset: asset, detail: detail, family: nil) {
            check((planning.measures.bpm ?? 0) > 0 && planning.energySeries.count > 1,
                  "the planner track has a tempo and an energy series")
            check(!planning.vibe.isEmpty, "the planner track carries mood weights")
            check(!planning.beatFrames.isEmpty, "the planner track carries its beat grid")
        } else {
            check(false, "the planner builds a track from the published analysis")
        }
    }

    print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
    exit(failures == 0 ? 0 : 1)
}
Task { @MainActor in await run() }
RunLoop.main.run()
