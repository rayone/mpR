import Foundation
setvbuf(stdout, nil, _IOLBF, 0)
var failures = 0
func check(_ c: Bool, _ m: String) { if !c { print("  FAIL: \(m)"); failures += 1 } else { print("  ok: \(m)") } }
// Whole workflow on the user's analysed library: request -> plan -> queue -> play -> edit while playing -> navigate.
// Works on a copy of the index; audio files are only read. Skips when there is no analysed library.
// MPR_E2E_SOURCE points at a frozen copy of an index folder, so a run can be repeated on the same library. Without it the suite
// copies the live one, and what it picks (the first four long recordings, and which of them the planner keeps) follows that library.
let src = ProcessInfo.processInfo.environment["MPR_E2E_SOURCE"].map { URL(fileURLWithPath: $0) }
    ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/mpR")
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mpr-session-e2e-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
for f in ["library.sqlite", "library.sqlite-wal", "library.sqlite-shm", "mpr.sqlite", "mpr.sqlite-wal", "mpr.sqlite-shm", "analysis.sqlite", "analysis.sqlite-wal", "analysis.sqlite-shm"] where FileManager.default.fileExists(atPath: src.appendingPathComponent(f).path) {
    try! FileManager.default.copyItem(at: src.appendingPathComponent(f), to: tmp.appendingPathComponent(f))
}
@MainActor func pump(_ s: TimeInterval) async { try? await Task.sleep(for: .seconds(s)) }
@MainActor func run() async {
    defer { try? FileManager.default.removeItem(at: tmp) }
    let lib = LibraryStore(directory: tmp)
    // The copy of the user's index may already hold saved sets. Start from none, so the saved-set checks below count only this run's.
    for row in (try? lib.store.loadPlans()) ?? [] { try? lib.store.deletePlan(row.id) }
    check(((try? lib.store.loadPlans()) ?? []).isEmpty, "the test starts with no saved sets")
    let ready = lib.assets.filter { $0.isAvailable && $0.hasPlanningAnalysis }
    guard ready.count >= 8 else { print("SKIP: no library analysed at version \(Measures.minimumVersion) (\(ready.count) ready)"); exit(0) }
    check(lib.pendingAnalysis == 0, "every available recording has current analysis (\(ready.count) ready, \(lib.pendingAnalysis) pending)")
    let s = SessionModel()
    s.spec.parts = [.init(moods: ["dark"], energy: 0.30), .init(moods: ["driving"], energy: 0.70), .init(energy: 0.88)]
    s.spec.lengthMinutes = 20
    check(s.canAutoDJ && s.lengthSeconds == 1200, "Auto DJ is ready with a length of 20 minutes and an empty queue")
    s.autoDJ(library: lib)
    let t0 = Date(); while s.planning && Date().timeIntervalSince(t0) < 120 { await pump(0.2) }
    guard let plan = s.plan else { check(false, "a plan was made (\(s.error ?? "?"))"); exit(1) }
    print(String(format: "  planned %d tracks, %.0f s, %d transitions in %.1f s", plan.entries.count, s.total, plan.transitions.count, Date().timeIntervalSince(t0)))
    check(plan.entries.count >= 3, "the plan has several tracks")
    check(plan.entries.allSatisfy { s.name(for: $0, in: plan) != "?" && s.asset(for: $0, in: plan)?.hasPlanningAnalysis == true },
          "every planned row resolves to an analysed library recording (no \"?\" rows)")
    check(abs(s.total - 1200) <= 30 || s.diagnostics?.unmet.contains { $0.contains("Planned") } == true, "the set is 20 minutes, or the miss is reported")
    // Pieces are whole songs, not scraps, and the request's own length is respected.
    var pieceSum = 0.0
    for e in plan.entries { pieceSum += Double(e.sourceFrames[1] - e.sourceFrames[0]) / Double(plan.assets.first { $0.id == e.asset }?.sourceRateHz ?? 48000) }
    let pieceMean = pieceSum / Double(max(plan.entries.count, 1))
    check(pieceMean >= 100, String(format: "pieces are whole songs, not scraps (mean %.0f s over %d tracks)", pieceMean, plan.entries.count))
    // Saved sets: draft builds stay unsaved until Play set (`saveCurrentSetIfUnique`), deduplicate identical track sequences,
    // and support inline renaming persisted in SQLite.
    check(s.savedSets.isEmpty, "draft build is not auto-saved before Play set (\(s.savedSets.count) saved)")
    _ = s.saveCurrentSetIfUnique(library: lib)
    check(s.savedSets.count == 1, "Play set saves the unique set (\(s.savedSets.count) saved)")
    _ = s.saveCurrentSetIfUnique(library: lib)
    check(s.savedSets.count == 1, "re-saving the identical track sequence does not create a duplicate (\(s.savedSets.count) saved)")
    let reopened = SessionModel()
    reopened.refreshSavedSets(library: lib)
    check(reopened.savedSets.count == 1
          && reopened.savedSets[0].name.contains("\(plan.entries.count)t")
          && reopened.savedSets[0].name.count <= SessionModel.maxSavedSetNameLength,
          "a new session lists it concisely within \(SessionModel.maxSavedSetNameLength) chars: \(reopened.savedSets.first?.name ?? "none")")
    if let saved = reopened.savedSets.first {
        reopened.renameSavedSet(saved.id, to: "Late Night Trance Mix With An Extraordinarily Long Custom Title Beyond Thirty Six Characters", library: lib)
        check((reopened.savedSets.first?.name.count ?? 999) <= SessionModel.maxSavedSetNameLength,
              "inline rename clamps saved set names to \(SessionModel.maxSavedSetNameLength) chars so the red cursor stays visible")
        reopened.renameSavedSet(saved.id, to: "Late Night Trance Mix", library: lib)
        check(reopened.savedSets.first?.name == "Late Night Trance Mix", "inline rename updates the saved set name in SQLite")
        _ = s.saveCurrentSetIfUnique(library: lib)
        reopened.refreshSavedSets(library: lib)
        check(reopened.savedSets.count == 1 && reopened.savedSets.first?.name == "Late Night Trance Mix",
              "playing a renamed set preserves its custom name without duplicating")
        check(reopened.loadSavedSet(saved.id, library: lib), "the saved set opens (\(reopened.error ?? "no error"))")
        check(reopened.plan?.entries.count == plan.entries.count && reopened.plan?.assets.map(\.revision) == plan.assets.map(\.revision),
              "the opened plan has the same tracks as the one that was built")
        check(reopened.queue.map(\.asset.audioRevision) == s.queue.map(\.asset.audioRevision), "its tracks are in the queue in the built order")
        check(reopened.spec == s.spec, "the cues that produced it are back in the designer")
        check(abs(reopened.total - s.total) < 0.01, String(format: "its length is unchanged (%.0f s)", reopened.total))
        if let built = s.achievedCurve(), let restored = reopened.achievedCurve() {
            check(built.count == restored.count && zip(built, restored).allSatisfy { abs($0 - $1) < 1e-9 },
                  "the opened set's energy curve equals the built one (\(built.count) points)")
        } else { check(false, "both the built and the opened set have an energy curve") }

        // Refinement: deleting a song from the built set replaces it to keep the target length; "Build again" varies the picks.
        let refineSession = SessionModel()
        refineSession.spec = s.spec
        refineSession.autoDJ(library: lib)
        let tr0 = Date(); while refineSession.planning && Date().timeIntervalSince(tr0) < 120 { await pump(0.2) }
        if let basePlan = refineSession.plan, let firstEntry = basePlan.entries.first,
           let removedRev = basePlan.assets.first(where: { $0.id == firstEntry.asset })?.revision {
            let baseRevs = basePlan.entries.compactMap { e in basePlan.assets.first { $0.id == e.asset }?.revision }
            refineSession.removePlannedEntry(at: 0, library: lib)
            let tr1 = Date(); while refineSession.planning && Date().timeIntervalSince(tr1) < 120 { await pump(0.2) }
            let afterRemoveRevs = refineSession.plan?.entries.compactMap { e in refineSession.plan?.assets.first { $0.id == e.asset }?.revision } ?? []
            check(!afterRemoveRevs.contains(removedRev)
                  && (abs(refineSession.total - 1200) <= 60 || refineSession.diagnostics?.unmet.contains { $0.contains("Planned") } == true),
                  "deleting a song excludes it and adds a replacement to keep the target length (total \(Int(refineSession.total))s)")

            refineSession.restoreExcludedDraftTracks(library: lib)
            let tr2 = Date(); while refineSession.planning && Date().timeIntervalSince(tr2) < 120 { await pump(0.2) }
            refineSession.generateSet(library: lib, vary: true)
            let tr3 = Date(); while refineSession.planning && Date().timeIntervalSince(tr3) < 120 { await pump(0.2) }
            let variedRevs = refineSession.plan?.entries.compactMap { e in refineSession.plan?.assets.first { $0.id == e.asset }?.revision } ?? []
            check(!variedRevs.isEmpty && variedRevs != baseRevs, "Build my set again (vary: true) produces a different mix")
        }
    }
    // A request naming ordered styles, with the length typed rather than written, plans three ordered parts over the whole set.
    let ordered = SessionModel()
    ordered.spec.parts = [.init(styles: ["trap"], energy: 0.70), .init(styles: ["trance"], energy: 0.70), .init(styles: ["ambient"], energy: 0.12)]
    ordered.spec.lengthMinutes = 30
    let spans = ordered.spec.phases(totalSeconds: 1800) ?? []
    check(spans.map(\.genres) == [["trap"], ["trance"], ["ambient"]] && spans.first?.startSeconds == 0 && abs((spans.last?.endSeconds ?? 0) - 1800) < 1e-6,
          "three ordered parts tile 30 minutes (\(spans.map { Int($0.endSeconds) }))")
    ordered.autoDJ(library: lib)
    let t1 = Date(); while ordered.planning && Date().timeIntervalSince(t1) < 120 { await pump(0.2) }
    check(ordered.plan != nil && (ordered.diagnostics?.notes.filter { $0.hasPrefix("Part ") }.count ?? 0) == 3, "the plan explains each of its three parts")
    if let op = ordered.plan {
        check(op.entries.count >= 3, "the ordered plan has several tracks (\(op.entries.count))")
        // Each part gets music that suits it better than the library average does (measured on the same calibrated tracks the planner saw).
        var built: [PlanningTrack] = []
        for a in lib.assets where a.isAvailable { if let t = TrackBuilder.build(asset: a, detail: lib.detail(for: a)) { built.append(t) } }
        let cal = VibeCalibration.apply(EnergyCalibration.apply(built))
        let byRevision = Dictionary(cal.map { ($0.revision, $0) }, uniquingKeysWith: { a, _ in a })
        let R = Double(op.outputRateHz)
        for (k, ph) in spans.enumerated() {
            let mean = cal.map { Genre.fit($0, genres: ph.genres, vibe: ph.vibe) }.reduce(0, +) / Double(max(cal.count, 1))
            var chosen: [Double] = []
            for e in op.entries where Double(e.outputFrames[0]) / R + 60 < ph.endSeconds && Double(e.outputFrames[1]) / R - 60 > ph.startSeconds {
                if let a = op.assets.first(where: { $0.id == e.asset }), let t = byRevision[a.revision] { chosen.append(Genre.fit(t, genres: ph.genres, vibe: ph.vibe)) }
            }
            let got = chosen.reduce(0, +) / Double(max(chosen.count, 1))
            check(!chosen.isEmpty && got > mean, String(format: "part %d (%@): chosen tracks fit %.2f against a library mean of %.2f (%d tracks)", k + 1, ph.genres.joined(separator: "/"), got, mean, chosen.count))
        }
    }
    // The first panel's sentence, as the interpreter would extract it: three sounds, energy falls across the
    // set, electronic kept, r&b/rap excluded. describe() runs this same SetSpec.resolve path (minus the model
    // subprocess, which needs the bundled runtime); here we drive resolve directly and plan from the result.
    let path = SessionModel()
    var ex = InterpreterWorker.Extraction()
    ex.stages = [["electronic"], ["electronic"], ["ambient"]].map { var s = InterpreterWorker.Extraction.Stage(); s.styles = $0; return s }
    ex.excludedStyles = ["r&b", "rap"]; ex.durationPhrase = "30 minutes"; ex.endingChoice = "duration"
    let resolved = SetSpec.resolve(ex)
    path.spec = resolved.spec
    check(path.spec.parts.count == 3 && path.spec.parts.map(\.shape) == [.build, .hold, .ease]
          && Set(path.spec.avoid) == ["r&b", "rap"] && path.spec.lengthMinutes == 30,
          "the request resolves to three parts, avoiding r&b and rap: \(path.spec.summary)")
    // The listener then edits the energy to start high and wind down (the mockup's "Build set reads the edited
    // timeline"): a peak opening easing to ambient. Energy is re-derived from the edited shapes.
    path.spec.parts[0].shape = .peak; path.spec.parts[1].shape = .ease; path.spec.parts[2].shape = .chill
    path.spec.resolveEnergies()
    check(path.spec.parts.first!.energy > path.spec.parts.last!.energy, "after editing, energy falls from peak to chill: \(path.spec.parts.map(\.energy))")
    path.autoDJ(library: lib)
    let t2 = Date(); while path.planning && Date().timeIntervalSince(t2) < 120 { await pump(0.2) }
    if let pp = path.plan {
        var built2: [PlanningTrack] = []
        for a in lib.assets where a.isAvailable { if let t = TrackBuilder.build(asset: a, detail: lib.detail(for: a)) { built2.append(t) } }
        let cal2 = Dictionary(EnergyCalibration.apply(built2).map { ($0.revision, $0) }, uniquingKeysWith: { a, _ in a })
        func mean(_ e: MixPlan.Entry) -> Double {
            guard let a = pp.assets.first(where: { $0.id == e.asset }), let t = cal2[a.revision], !t.energySeries.isEmpty else { return 0 }
            return t.energySeries.reduce(0, +) / Double(t.energySeries.count)
        }
        let es = pp.entries.map(mean)
        let head = es.prefix(3).reduce(0, +) / Double(min(3, es.count)), tail = es.suffix(3).reduce(0, +) / Double(min(3, es.count))
        check(es.count >= 5 && head > tail + 0.1, String(format: "the set starts more energetic than it ends (first three %.2f, last three %.2f, %d tracks)", head, tail, es.count))
        check(path.diagnostics?.notes.contains { $0.contains("Avoiding") } == true, "the plan reports what avoiding r&b and rap did and could not check")
    } else { check(false, "the described set produced a plan (\(path.error ?? "?"))") }
    // The selected library bounds the plan: every planned recording belongs to it.
    if let small = lib.libraries.filter({ l in lib.assets(in: l.id).filter { $0.isAvailable && $0.hasPlanningAnalysis }.count >= 5 }).min(by: { $0.assetIDs.count < $1.assetIDs.count }),
       small.assetIDs.count < lib.assets.count {
        let scoped = SessionModel()
        scoped.selectedLibrary = small.id
        scoped.spec.parts = [.init(energy: 0.5)]; scoped.spec.lengthMinutes = 10
        scoped.autoDJ(library: lib)
        let t4 = Date(); while scoped.planning && Date().timeIntervalSince(t4) < 120 { await pump(0.2) }
        let members = Set(lib.assets(in: small.id).map(\.audioRevision))
        if let sp = scoped.plan {
            check(sp.assets.allSatisfy { members.contains($0.revision) }, "every recording in the plan belongs to the selected library \"\(small.name)\" (\(sp.assets.count) of \(members.count))")
        } else { check(false, "a plan was made inside the selected library (\(scoped.error ?? "?"))") }
    }
    // One Auto DJ with a queue: the listener's tracks come first, and library tracks fill the rest of the length.
    let seeded = SessionModel()
    // Four different songs. "Song.1" and "Song.1_raw" are one take saved twice (`Variants.takeStem`), and the planner plays a take
    // once, so queueing both copies would be queueing one song twice and "kept" would count recordings, not songs.
    var pickedStems = Set<String>()
    let pick = Array(ready.filter { $0.duration > 90 && pickedStems.insert(Variants.takeStem($0.name)).inserted }.prefix(4))
    for a in pick { seeded.enqueue(a) }
    // Queue snapshots may predate a listener correction. A new plan must use the latest key.
    for a in pick { lib.setUserKey(UserKey(tonic: "C", minor: true), for: a.id) }
    seeded.spec.parts = [.init(energy: 0.5)]
    seeded.spec.lengthMinutes = 25
    check(seeded.canAutoDJ && seeded.queue.count == pick.count, "Auto DJ is ready with \(pick.count) tracks queued")
    let specBefore = seeded.spec
    seeded.autoDJ(library: lib)
    let t3 = Date(); while seeded.planning && Date().timeIntervalSince(t3) < 120 { await pump(0.2) }
    check(seeded.spec == specBefore, "running Auto DJ leaves the parts, length and options exactly as they were")
    let seededRevs = Set(seeded.plan?.assets.map(\.revision) ?? [])
    let keptCount = pick.filter { seededRevs.contains($0.audioRevision) }.count
    check(seeded.plan != nil && keptCount >= pick.count - 1, "the queued tracks are used first (\(keptCount) of \(pick.count) kept)")
    if let queuedPlan = seeded.plan {
        let kept = queuedPlan.entries.compactMap { seeded.asset(for: $0, in: queuedPlan) }
            .filter { seededRevs.contains($0.audioRevision) && pick.map(\.id).contains($0.id) }
        check(!kept.isEmpty && kept.allSatisfy { $0.tech?.userKey?.name == "Cm" },
              "planning queued recordings uses their latest listener-confirmed keys")
    }
    check(seededRevs.count > pick.count, "library tracks are added to reach 25 minutes (\(seededRevs.count) tracks)")
    check(seeded.diagnostics?.notes.first?.hasPrefix("Your queue: kept") == true, "the plan says which queued tracks were kept, added to or left out")
    check(seeded.queue.count == seeded.plan?.entries.count, "the set replaces the queue")
    // A second press must not treat the set Auto DJ just built as the listener's own queue.
    seeded.autoDJ(library: lib)
    let t4 = Date(); while seeded.planning && Date().timeIntervalSince(t4) < 120 { await pump(0.2) }
    check(seeded.diagnostics?.notes.first?.hasPrefix("Your queue:") != true, "a second Auto DJ on its own untouched result starts from the library, not from that result")
    seeded.enqueue(pick[0])
    seeded.autoDJ(library: lib)
    let t5 = Date(); while seeded.planning && Date().timeIntervalSince(t5) < 120 { await pump(0.2) }
    check(seeded.diagnostics?.notes.first?.hasPrefix("Your queue:") == true, "once the listener edits the queue it counts as theirs again")
    // Opening Set Designer (`isDesignerOpen = true`) whenever items are already in the queue (even after an AI build or saved-set load)
    // always uses Queue > [Selected Library] as the pool without overwriting the main queue until Play set.
    let preloaded = SessionModel()
    for a in pick.prefix(3) { preloaded.enqueue(a) }
    preloaded.spec.parts = [.init(energy: 0.5)]; preloaded.spec.lengthMinutes = 12
    preloaded.autoDJ(library: lib)
    let tp0 = Date(); while preloaded.planning && Date().timeIntervalSince(tp0) < 120 { await pump(0.2) }
    let queueBeforeDesigner = preloaded.queue.map(\.id)
    preloaded.isDesignerOpen = true
    check(preloaded.usesQueuePrimaryPool && preloaded.primaryQueuePoolCount == queueBeforeDesigner.count,
          "opening Set Designer with tracks already in the queue always selects Queue > Library pool (\(preloaded.primaryQueuePoolCount) queued)")
    preloaded.spec.lengthMinutes = 25
    preloaded.autoDJ(library: lib)
    let tp1 = Date(); while preloaded.planning && Date().timeIntervalSince(tp1) < 120 { await pump(0.2) }
    check(preloaded.diagnostics?.notes.first?.hasPrefix("Your queue: kept") == true,
          "Set Designer builds with existing queue items as primary pool and library as secondary")
    check(preloaded.queue.map(\.id) == queueBeforeDesigner,
          "draft builds inside Set Designer leave the main queue untouched until Play set")
    preloaded.isDesignerOpen = false

    // Real on-device Spark (`planR` dj.interpret + dj.curate) end-to-end test on the real 186-song library:
    // verifies real listener prompts + messy queue containing Rap/Meditative/Ambient/Trance produce coherent, smooth sets.
    let realPluginsRoot = src.appendingPathComponent("plugins")
    let repoRoot = ProcessInfo.processInfo.environment["MPR_ROOT"] ?? FileManager.default.currentDirectoryPath
    let bundlePlugins = URL(fileURLWithPath: repoRoot).appendingPathComponent("Resources/plugins")
    let uvCand = [URL(fileURLWithPath: "/Applications/mpR.app/Contents/Resources/uv"),
                  URL(fileURLWithPath: repoRoot).appendingPathComponent("worker/runtime/uv")].first { FileManager.default.isExecutableFile(atPath: $0.path) }
    if FileManager.default.fileExists(atPath: realPluginsRoot.appendingPathComponent("planr/data/model/model.safetensors").path),
       let uvURL = uvCand {
        let tmpPlugins = tmp.appendingPathComponent("plugins")
        let tmpPlanR = tmpPlugins.appendingPathComponent("planr")
        try? FileManager.default.createDirectory(at: tmpPlanR, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: realPluginsRoot.appendingPathComponent("planr/1.0.1").path) {
            try? FileManager.default.copyItem(at: realPluginsRoot.appendingPathComponent("planr/1.0.1"),
                                              to: tmpPlanR.appendingPathComponent("1.0.1"))
        } else if let ver = (try? FileManager.default.contentsOfDirectory(atPath: realPluginsRoot.appendingPathComponent("planr").path))?.first(where: { $0 != "data" && !$0.hasPrefix(".") }) {
            try? FileManager.default.copyItem(at: realPluginsRoot.appendingPathComponent("planr").appendingPathComponent(ver),
                                              to: tmpPlanR.appendingPathComponent(ver))
        }
        try? FileManager.default.createSymbolicLink(at: tmpPlanR.appendingPathComponent("data"),
                                                    withDestinationURL: realPluginsRoot.appendingPathComponent("planr/data"))
        try? FileManager.default.createSymbolicLink(at: tmpPlugins.appendingPathComponent("_store"),
                                                    withDestinationURL: realPluginsRoot.appendingPathComponent("_store"))
        try? FileManager.default.createSymbolicLink(at: tmpPlugins.appendingPathComponent("_uv"),
                                                    withDestinationURL: realPluginsRoot.appendingPathComponent("_uv"))
        let ud = UserDefaults(suiteName: "mpr-real-spark-\(UUID().uuidString)")!
        ud.set(["planr"], forKey: "enabledPlugins")
        let host = PluginHost(root: tmpPlugins, bundleRoot: bundlePlugins, uv: uvURL, defaults: ud)
        let sparkLib = LibraryStore(directory: tmp, plugins: host)

        // Real Prompt 1: messy queue matching the user's screenshot (Trance + Dark Ambient + Rap + Meditative + Hip-Hop + Pop)
        let messySession = SessionModel()
        let qPreds: [(Asset) -> Bool] = [
            { ($0.tech?.tags["genre"] ?? "").localizedCaseInsensitiveContains("Trance") },
            { ($0.tech?.tags["genre"] ?? "").localizedCaseInsensitiveContains("Ambient") },
            { ($0.tech?.tags["genre"] ?? "") == "Rap" || ($0.tech?.tags["comments"] ?? "").localizedCaseInsensitiveContains("rap") },
            { ($0.tech?.tags["genre"] ?? "").localizedCaseInsensitiveContains("Meditative") },
            { ($0.tech?.tags["genre"] ?? "").localizedCaseInsensitiveContains("Hip-Hop") },
            { ($0.tech?.tags["genre"] ?? "").localizedCaseInsensitiveContains("Pop") }
        ]
        for pred in qPreds {
            if let found = ready.first(where: pred) { messySession.enqueue(found) }
        }
        messySession.isDesignerOpen = true
        messySession.describeText = "45 minutes of calm pop into electronic. No rap."
        messySession.generateSet(library: sparkLib)
        let ts0 = Date(); while (messySession.describing || messySession.planning) && Date().timeIntervalSince(ts0) < 120 { await pump(0.2) }
        check(host.installed["planr"]?.version == "1.0.4", "PluginHost auto-upgraded planR to bundled 1.0.4 (\(host.installed["planr"]?.version ?? "nil"))")
        if let mp = messySession.plan {
            let achieved = messySession.diagnostics?.achievedSeconds ?? messySession.total
            let R = Double(max(mp.outputRateHz, 1))
            let inSetEntries = mp.entries.filter { Double($0.outputFrames[0]) / R < achieved - 0.5 }
            let inSetAssets = inSetEntries.compactMap { messySession.asset(for: $0, in: mp) }
            let genresPicked = inSetAssets.map { TrackMeta.read($0.tech?.tags ?? [:]).genreLabel }
            print("  [Real Spark E2E #1] \"45 minutes of calm pop into electronic. No rap.\" -> \(inSetAssets.count) set tracks (\(Int(achieved))s):")
            for (idx, entry) in inSetEntries.enumerated() {
                if let a = messySession.asset(for: entry, in: mp) {
                    let meta = TrackMeta.read(a.tech?.tags ?? [:])
                    let tech = idx == 0 ? "start" : (mp.transitions.first { $0.to == entry.id }?.technique ?? "cleanHandoff")
                    let calE = Int(((sparkLib.calibratedEnergy(a.current?.energy) ?? 0.5) * 100).rounded())
                    print("     \(idx + 1). \(a.name) | \(meta.genreLabel) | \(Int((a.current?.bpm ?? 0).rounded())) BPM | \(a.camelot) | E=\(calE)% | \(tech)")
                }
            }
            let hasOffGenre = inSetAssets.contains { a in
                let g = (a.tech?.tags["genre"] ?? "").lowercased()
                return g == "rap" || g == "meditative" || g == "hip-hop" || g == "r&b"
            }
            check(!hasOffGenre, "Real Spark + Planner set excludes Rap, Hip-Hop, R&B, and Meditative from 'calm pop into electronic' (\(genresPicked))")
            check(messySession.diagnostics?.notes.contains { $0.contains("curated") } == true,
                  "diagnostics report DJ Spark curation (\(messySession.diagnostics?.notes.first ?? ""))")
        } else {
            check(false, "Real Spark E2E #1 produced a plan (\(messySession.interpreterError ?? messySession.error ?? "?"))")
        }
        messySession.isDesignerOpen = false

        // Real Prompt 2: exact user screenshot prompt starting from a stale 628-minute spec (must resolve to 60 min, not 628 min!)
        let screenshotSession = SessionModel()
        screenshotSession.spec.lengthMinutes = 628
        screenshotSession.isDesignerOpen = true
        screenshotSession.describeText = "1 hour of calm ambient into trance pop. Start calm and build to high energy. Female vocals only, smooth transitions. No rap."
        screenshotSession.generateSet(library: sparkLib)
        let tsShot = Date(); while (screenshotSession.describing || screenshotSession.planning) && Date().timeIntervalSince(tsShot) < 120 { await pump(0.2) }
        if let sp = screenshotSession.plan {
            let achieved = screenshotSession.diagnostics?.achievedSeconds ?? screenshotSession.total
            print("  [Real Spark E2E #1b] screenshot prompt -> length=\(Int(screenshotSession.spec.lengthMinutes ?? -1))m, parts=\(screenshotSession.spec.parts.map { "\($0.styles)(\(Int($0.energy*100))%)" }), tracks=\(sp.entries.count) (\(Int(achieved))s)")
            check(screenshotSession.spec.lengthMinutes == 60 && abs(achieved - 3600) <= 300,
                  "screenshot prompt resolves to 60 min (not stale 628 min) and plans ~60 min (\(Int(achieved))s)")
            check(screenshotSession.spec.parts.count == 2
                  && screenshotSession.spec.parts[0].styles == ["ambient"]
                  && screenshotSession.spec.parts[0].energy < screenshotSession.spec.parts[1].energy,
                  "screenshot prompt keeps Part 1 ambient rising into Part 2 trance/pop: \(screenshotSession.spec.parts.map { ($0.styles, $0.energy) })")
        } else {
            check(false, "Real Spark E2E #1b produced a plan (\(screenshotSession.interpreterError ?? screenshotSession.error ?? "?"))")
        }
        screenshotSession.isDesignerOpen = false

        // Real Prompt 3: metric-filtered prompt with typo ("Danaceability High") on the real library
        let metricSession = SessionModel()
        metricSession.isDesignerOpen = true
        metricSession.describeText = "1 hour of calm ambient into trance pop. Start calm and build to high energy. Smooth transitions. No rap. Score above 6.5. Danaceability High. Approachability above 90%."
        metricSession.generateSet(library: sparkLib)
        let tsMet = Date(); while (metricSession.describing || metricSession.planning) && Date().timeIntervalSince(tsMet) < 120 { await pump(0.2) }
        check(metricSession.spec.metricFilters.count == 3,
              "metric prompt resolved all 3 filters (\(metricSession.spec.metricFilters.map(\.label)))")
        if let mp = metricSession.plan {
            let assets = mp.entries.compactMap { metricSession.asset(for: $0, in: mp) }
            let allMatch = assets.allSatisfy { a in
                metricSession.spec.metricFilters.allSatisfy { $0.matches(measures: a.current, combinedScore: a.combinedScore) }
            }
            print("  [Real Spark E2E #1c] metric-filtered prompt -> \(assets.count) tracks (\(Int(metricSession.diagnostics?.achievedSeconds ?? metricSession.total))s):")
            for (idx, a) in assets.enumerated() {
                print(String(format: "     %d. %@ | score=%.2f | dance=%@ | approach=%.0f%%",
                             idx + 1, a.name, a.combinedScore ?? -1, a.current?.danceBand ?? "?", (a.current?.approachability ?? 0) * 100))
            }
            check(!assets.isEmpty && allMatch, "every planned track satisfies Score > 6.5, Danceability High, and Approachability > 90%")
        } else {
            check(false, "Real Spark E2E #1c produced a plan (\(metricSession.interpreterError ?? metricSession.error ?? "?"))")
        }
        metricSession.isDesignerOpen = false

        // Real Prompt 4: empty queue, 1 hour female-vocal uplifting trance with club blends
        let tranceSession = SessionModel()
        tranceSession.isDesignerOpen = true
        tranceSession.describeText = "1 hour of uplifting trance, female vocals only, club beat-matched transitions. No rap."
        tranceSession.generateSet(library: sparkLib)
        let ts1 = Date(); while (tranceSession.describing || tranceSession.planning) && Date().timeIntervalSince(ts1) < 120 { await pump(0.2) }
        if let tp = tranceSession.plan {
            let achieved = tranceSession.diagnostics?.achievedSeconds ?? tranceSession.total
            let assets = tp.entries.compactMap { tranceSession.asset(for: $0, in: tp) }
            let allFemale = assets.allSatisfy { $0.current?.vocalGender == "female" && $0.current?.vocalClass != "instrumental" }
            let blends = tp.transitions.filter { $0.technique == "phraseBlend" || $0.technique == "bassExchange" }.count
            print("  [Real Spark E2E #2] \"1 hour of uplifting trance, female vocals only, club beat-matched transitions. No rap.\" -> \(assets.count) tracks (\(Int(achieved))s, \(blends) beat-matched club blends)")
            for (idx, entry) in tp.entries.enumerated() {
                if let a = tranceSession.asset(for: entry, in: tp) {
                    let meta = TrackMeta.read(a.tech?.tags ?? [:])
                    let tech = idx == 0 ? "start" : (tp.transitions.first { $0.to == entry.id }?.technique ?? "cleanHandoff")
                    let calE = Int(((sparkLib.calibratedEnergy(a.current?.energy) ?? 0.5) * 100).rounded())
                    print("     \(idx + 1). \(a.name) | \(meta.genreLabel) | \(Int((a.current?.bpm ?? 0).rounded())) BPM | \(a.camelot) | E=\(calE)% | voc=\(a.current?.vocalGender ?? "?") | \(tech)")
                }
            }
            check(allFemale && abs(achieved - 3600) <= 300 && blends >= 1,
                  "Real Spark + Planner 1hr female uplifting trance set matches vocals, length (\(Int(achieved))s), and club blends (\(blends))")
        } else {
            check(false, "Real Spark E2E #2 produced a plan (\(tranceSession.interpreterError ?? tranceSession.error ?? "?"))")
        }
        tranceSession.isDesignerOpen = false
        host.stopAllImmediately()
    }
    var lenOnly = SessionModel()
    for a in pick { lenOnly.enqueue(a) }
    check(lenOnly.spec.lengthMinutes == nil && abs((lenOnly.lengthSeconds ?? 0) - (pick.reduce(0.0) { $0 + $1.duration } - 12 * Double(pick.count - 1))) < 1, "with no length typed, the set is as long as the queue")
    lenOnly = SessionModel()
    check(!lenOnly.canAutoDJ && lenOnly.autoDJBlocker?.contains("length") == true, "with no length and an empty queue, Auto DJ says what is missing")
    s.localVolume = 0
    s.isDesignerOpen = true
    s.commitAndPlaySet(library: lib)
    s.isDesignerOpen = false
    s.setMuted(true)
    let names = plan.entries.map { s.name(for: $0, in: plan) }
    check(s.queue.map(\.asset.name) == names, "Play set puts the planned tracks into the play queue, in order")
    check(s.hasTransport && s.queueIndex == 0 && s.deck(0)?.asset.name == names[0] && s.deck(1)?.asset.name == names[1], "On Air is track 1, Next is track 2")
    check(s.setBuilderState == .playingSet, "DJ Spark is green while its own set plays")
    check(!s.savedSets.isEmpty && !s.isDesignerOpen, "Play set saves the set and closes the window")
    check(s.playing?.transitions.map(\.technique) == plan.transitions.map(\.technique), "the planner's transitions are what plays")
    await pump(2.0)
    check(s.position > 1.2 && s.underruns == 0, String(format: "audio runs (position %.2f s, %d underruns)", s.position, s.underruns))
    let generation = s.playbackGeneration
    let extra = ready.first { a in !s.queue.contains { $0.asset.id == a.id } }!
    s.enqueue(extra); await pump(0.6)
    check(s.playbackGeneration == generation, "adding a track while the set plays does not restart playback")
    check(s.queue.last?.asset.id == extra.id && s.playing?.entries.count == plan.entries.count + 1, "the added track is scheduled after the set")
    check(Array((s.playing?.transitions ?? []).prefix(plan.transitions.count)).map(\.technique) == plan.transitions.map(\.technique)
          && s.playing?.transitions.prefix(plan.transitions.count).map(\.outputFrames) == plan.transitions.map(\.outputFrames),
          "the planned transitions are untouched by the edit")
    let removeID = s.queue[3].id
    s.removeQueued(removeID); await pump(0.6)
    check(s.playbackGeneration == generation && !s.queue.contains { $0.id == removeID }, "removing a later track does not restart playback")
    check(s.underruns == 0, "no underruns across both edits (\(s.underruns))")
    s.skip(); s.setMuted(true); await pump(0.6)
    check(s.queueIndex == 1 && s.deck(0)?.asset.name == names[1], "Next puts track 2 on air")
    s.seekInCurrent(30); await pump(0.4)
    let e = s.deck(0)?.elapsed ?? -1
    check(abs(e - 30.4) < 1.0, String(format: "scrubbing On Air seeks inside that track (%.1f s)", e))
    s.stop()
    check(!s.hasTransport, "Stop clears the transport")
    // Saved sets, last because it removes a recording from the library copy: a set whose recording is gone is refused, whole.
    if let saved = reopened.savedSets.first, let gone = s.asset(for: plan.entries[0], in: plan) {
        lib.remove([gone.id])
        check(!lib.assets.contains { $0.id == gone.id }, "a recording of the set was removed from the library")
        let refused = SessionModel()
        refused.refreshSavedSets(library: lib)
        check(!refused.loadSavedSet(saved.id, library: lib) && refused.queue.isEmpty && refused.error?.contains("not in the library") == true,
              "a set with a missing recording is refused, and the queue is left alone (\(refused.error ?? "no error"))")
        reopened.deleteSavedSet(saved.id, library: lib)
        check(!reopened.savedSets.contains { $0.id == saved.id }, "deleting the set removes it from the menu (\(reopened.savedSets.count) other sets remain)")
    } else { check(false, "the saved set and its first recording are available for the removal check") }
    print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
}
Task { @MainActor in await run() }
RunLoop.main.run()
