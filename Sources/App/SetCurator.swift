import Foundation

/// Stage-level track curation through the active `dj.curate` plugin (`planR` / DJ Spark).
///
/// The curator ranks and filters ambiguous recordings using calibrated energy, BPM, Camelot key,
/// vocal tags, and cleaned generator style comments while leaving exact set timing, harmonic
/// ordering, and bar-aligned handoffs to `Planner` and `Transitions`.
enum SetCurator {
    struct Outcome: Sendable {
        typealias StringSet = Set<String>
        var byPhase: [Int: [String]] = [:]
        var rejectedByPhase: [Int: StringSet] = [:]
        var globalRejected: StringSet = []
        var note: String?
    }

    nonisolated static func cacheKey(requestText: String, spec: SetSpec, queuedIDs: [UUID]) -> String {
        let trimmed = requestText.trimmingCharacters(in: .whitespacesAndNewlines)
        let partDesc = spec.parts.map { "\($0.styles.joined(separator: ","))|\($0.moods.joined(separator: ","))|\(Int(($0.energy * 100).rounded()))" }.joined(separator: ";")
        let qDesc = queuedIDs.map(\.uuidString).joined(separator: ",")
        let mDesc = spec.metricFilters.map(\.id).joined(separator: ",")
        return "\(trimmed)|\(partDesc)|\(spec.avoid.joined(separator: ","))|\(spec.vocal.rawValue)|\(mDesc)|\(qDesc)"
    }

    @MainActor
    static func curate(
        tracks: [PlanningTrack],
        brief: SessionBrief,
        requestText: String,
        assetsByRev: [String: Asset],
        host: PluginHost,
        now: Date = Date()
    ) async -> Outcome {
        let trimmed = requestText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return Outcome() }
        let phases = brief.phases ?? []
        guard phases.contains(where: { !$0.genres.isEmpty || !$0.vibe.isEmpty }) else { return Outcome() }
        guard let curPluginID = await ensureCuratePluginID(host: host) else { return Outcome() }

        let calibrated = SoundCalibration.apply(VibeCalibration.apply(EnergyCalibration.apply(Variants.shareGenreEvidence(tracks))))
        let basePlanner = Planner()
        let eligibleIdx = calibrated.indices.filter { basePlanner.eligible(calibrated[$0], brief) }
        guard !eligibleIdx.isEmpty else { return Outcome() }

        let totalSecs = max(60, ClockPolicy.resolve(brief.ending, now: now).seconds)
        let stages = brief.stages.isEmpty ? TargetCurve.defaultStages(total: totalSecs) : brief.stages
        let curve = TargetCurve(stages: stages, totalSeconds: totalSecs)
        let queuedSet = Set(brief.queued ?? [])
        let needsOwnBatch = !host.batches.contains(curPluginID)
        if needsOwnBatch { host.setBatch(curPluginID, active: true) }
        defer { if needsOwnBatch { host.setBatch(curPluginID, active: false) } }

        var outcome = Outcome()
        var allSelected = Set<String>()
        var allRejected = Set<String>()
        for (k, ph) in phases.enumerated() where !(ph.genres.isEmpty && ph.vibe.isEmpty) {
            let midEnergyPct = Int((curve.energy(at: (ph.startSeconds + ph.endSeconds) * 0.5) * 100).rounded())
            let step = await curateStage(index: k, total: phases.count, phase: ph, targetEnergyPct: midEnergyPct,
                                         request: trimmed, excluded: brief.excludedGenres ?? [], calibrated: calibrated,
                                         eligibleIdx: eligibleIdx, queuedSet: queuedSet,
                                         assetsByRev: assetsByRev, pluginID: curPluginID, host: host)
            if !step.selected.isEmpty { outcome.byPhase[k] = step.selected; allSelected.formUnion(step.selected) }
            if !step.rejected.isEmpty { outcome.rejectedByPhase[k] = step.rejected; allRejected.formUnion(step.rejected) }
        }
        outcome.globalRejected = allRejected.subtracting(allSelected)
        if !allSelected.isEmpty {
            let parts = outcome.byPhase.count
            let rejCount = outcome.globalRejected.count
            outcome.note = "\(host.activeSetBuilderName) curated \(allSelected.count) matching recordings across \(parts) part\(parts == 1 ? "" : "s")"
                + (rejCount == 0 ? "." : " and filtered out \(rejCount) clashing candidate\(rejCount == 1 ? "" : "s").")
        }
        return outcome
    }

    @MainActor
    private static func ensureCuratePluginID(host: PluginHost) async -> String? {
        if let existing = host.plugin(providing: "dj.curate") { return existing.id }
        if let dj = host.plugin(providing: "dj.interpret"),
           host.hasUpdate(dj.id),
           let latest = host.bundled.first(where: { $0.id == dj.id && $0.capabilities.contains("dj.curate") }) {
            await host.install(latest).value
        }
        return host.plugin(providing: "dj.curate")?.id
    }

    @MainActor
    private static func curateStage(
        index: Int,
        total: Int,
        phase: Phase,
        targetEnergyPct: Int,
        request: String,
        excluded: [String],
        calibrated: [PlanningTrack],
        eligibleIdx: [Int],
        queuedSet: Set<UUID>,
        assetsByRev: [String: Asset],
        pluginID: String,
        host: PluginHost
    ) async -> (selected: [String], rejected: Set<String>) {
        let built = buildStageCandidates(phase: phase, calibrated: calibrated, eligibleIdx: eligibleIdx,
                                         queuedSet: queuedSet, assetsByRev: assetsByRev)
        guard !built.revisions.isEmpty else { return ([], []) }
        let stageObj: [String: Any] = [
            "index": index + 1, "total": total,
            "styles": phase.genres, "moods": Array(phase.vibe.keys.sorted()),
            "target_energy_pct": min(max(targetEnergyPct, 0), 100),
            "avoid": excluded
        ]
        guard let raw = try? await host.run(pluginID, "dj.curate", params: [
            "request": request, "stage": stageObj, "candidates": built.dicts
        ]) else { return ([], []) }
        let selIDs = (raw["selected_ids"] as? [Int]) ?? []
        let rejIDs = (raw["rejected_ids"] as? [Int]) ?? []
        let picked = selIDs.compactMap { i in (1...built.revisions.count).contains(i) ? built.revisions[i - 1] : nil }
        let rejected = Set(rejIDs.compactMap { i in (1...built.revisions.count).contains(i) ? built.revisions[i - 1] : nil })
        return (picked, rejected)
    }

    nonisolated static func buildStageCandidates(
        phase: Phase,
        calibrated: [PlanningTrack],
        eligibleIdx: [Int],
        queuedSet: Set<UUID>,
        assetsByRev: [String: Asset]
    ) -> (revisions: [String], dicts: [[String: Any]]) {
        var chosen: [Int] = []
        var seen = Set<String>()
        for ti in eligibleIdx where queuedSet.contains(calibrated[ti].id) && seen.insert(calibrated[ti].revision).inserted {
            chosen.append(ti)
        }
        let ranked = eligibleIdx
            .filter { !seen.contains(calibrated[$0].revision) }
            .map { (ti: $0, fit: Genre.fit(calibrated[$0], genres: phase.genres, vibe: phase.vibe)) }
            .sorted { $0.fit > $1.fit }
        let matching = ranked.filter { $0.fit >= Genre.matchThreshold || calibrated[$0.ti].genreStrong.isEmpty }
        let source = matching.count >= 10 ? matching : ranked
        for item in source.prefix(max(0, 28 - chosen.count)) {
            seen.insert(calibrated[item.ti].revision)
            chosen.append(item.ti)
        }
        var revisions: [String] = []
        var dicts: [[String: Any]] = []
        for ti in chosen {
            let t = calibrated[ti]
            let meanE = t.energySeries.isEmpty ? 50 : Int(((t.energySeries.reduce(0, +) / Double(t.energySeries.count)) * 100).rounded())
            let vocal = (t.measures.vocalClass == "vocal" || t.measures.vocalClass == "sparse")
                ? (t.measures.vocalGender ?? "vocal")
                : (t.measures.vocalClass ?? "unknown")
            var entry: [String: Any] = [
                "desc": candidateDescription(track: t, asset: assetsByRev[t.revision]),
                "key": t.measures.camelot ?? "?",
                "energy_pct": min(max(meanE, 0), 100),
                "vocal": vocal,
                "seconds": Int((Double(t.frames) / Double(max(t.sampleRate, 1))).rounded()),
                "queued": queuedSet.contains(t.id)
            ]
            if let bpm = t.measures.bpm, bpm > 0 { entry["bpm"] = Int(bpm.rounded()) }
            revisions.append(t.revision)
            dicts.append(entry)
        }
        return (revisions, dicts)
    }

    nonisolated static func candidateDescription(track: PlanningTrack, asset: Asset?) -> String {
        let tags = asset?.tech?.tags ?? [:]
        let explicit = Genre.explicitGenres(tags).joined(separator: ", ")
        let rawComment = (tags["comments"] ?? tags["COMM:"] ?? "").split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        var fields = rawComment.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if let first = fields.first?.lowercased(), Genre.languages.contains(first) || first == "instrumental" { fields.removeFirst() }
        if let first = fields.first?.lowercased(), first.contains("bpm") { fields.removeFirst() }
        let styleText = fields.prefix(3).joined(separator: ", ")
        let joined = [explicit, styleText].filter { !$0.isEmpty }.joined(separator: " / ")
        return joined.isEmpty ? track.name : String(joined.prefix(72))
    }
}
