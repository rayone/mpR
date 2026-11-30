import Foundation

/// Lays queued recordings end to end with a short equal-power segue. Entry ids are the queue item
/// UUIDs, so an edited queue reproduces identical entries for every track that did not change.
struct QueueLayout {
    let rate: Int
    var assets: [MixPlan.Asset] = [], entries: [MixPlan.Entry] = [], transitions: [MixPlan.Transition] = []
    var urls: [String: URL] = [:]
    var end: Int64 = 0

    init(rate: Int) { self.rate = rate }

    /// Starts from the committed head of a running plan, kept verbatim (including planner transitions).
    init(keeping kept: [MixPlan.Entry], of plan: MixPlan) {
        rate = plan.outputRateHz
        let ids = Set(kept.map(\.id)), assetIDs = Set(kept.map(\.asset))
        entries = kept
        assets = plan.assets.filter { assetIDs.contains($0.id) }
        transitions = plan.transitions.filter { ids.contains($0.from) && ids.contains($0.to) }
        end = kept.map { $0.outputFrames[1] }.max() ?? 0
    }

    var plan: MixPlan? { entries.isEmpty ? nil : MixPlan(outputRateHz: rate, endFrame: end, assets: assets, entries: entries, transitions: transitions) }
    var ids: [String: UUID] { Dictionary(uniqueKeysWithValues: entries.compactMap { e in UUID(uuidString: e.id).map { (e.id, $0) } }) }

    mutating func append(_ items: ArraySlice<SessionModel.QueuedRecording>) throws {
        for item in items {
            let length = Int64(item.asset.duration * Double(rate))
            guard length > 0 else { continue }
            let id = item.id.uuidString, assetID = "qa-" + id
            let url = try item.location.resolvedURL()
            urls[assetID] = url
            let previous = entries.last
            let prevLength = previous.map { $0.outputFrames[1] - $0.outputFrames[0] } ?? 0
            let overlap: Int64 = previous == nil ? 0 : min(4 * Int64(rate), prevLength / 4, length / 4)
            let start = end - overlap
            assets.append(.init(id: assetID, path: url.path, revision: item.asset.audioRevision, sourceRateHz: Int(item.asset.sampleRate)))
            entries.append(.init(id: id, asset: assetID, sourceFrames: [0, Int64(item.asset.duration * item.asset.sampleRate)],
                                 outputFrames: [start, start + length], rate: [[0, 1]]))
            if let previous, overlap > 0 {
                transitions.append(.init(from: previous.id, to: id, outputFrames: [start, end], curve: "equalPowerV1", technique: "segue"))
            }
            end = start + length
        }
    }

    /// Appends a planned set (preserving all internal cues, rates, gains, EQs and transitions) after the
    /// current layout, joined with an equal-power segue when another track precedes it.
    mutating func append(plan appended: MixPlan, items: [SessionModel.QueuedRecording]) throws {
        let ordered = appended.entries.sorted { $0.outputFrames[0] < $1.outputFrames[0] }
        guard !ordered.isEmpty, ordered.count == items.count else { return }
        let ns = String(UUID().uuidString.prefix(8))
        let srcAssets = Dictionary(appended.assets.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var assetIDMap: [String: String] = [:]
        for (entry, item) in zip(ordered, items) where assetIDMap[entry.asset] == nil {
            let newAssetID = "set-\(ns)-\(entry.asset)"
            let url = try item.location.resolvedURL()
            let src = srcAssets[entry.asset]
            assetIDMap[entry.asset] = newAssetID
            urls[newAssetID] = url
            assets.append(.init(id: newAssetID, path: url.path, revision: src?.revision ?? item.asset.audioRevision,
                                sourceRateHz: src?.sourceRateHz ?? Int(item.asset.sampleRate),
                                digestAlgorithm: src?.digestAlgorithm, payloadVersion: src?.payloadVersion))
        }
        let targetRate = rate
        let srcRate = appended.outputRateHz
        func scale(_ f: Int64) -> Int64 {
            srcRate == targetRate ? f : Int64((Double(f) * Double(targetRate) / Double(srcRate)).rounded())
        }
        let baseStart = scale(ordered[0].outputFrames[0])
        let firstLen = max(0, scale(ordered[0].outputFrames[1]) - baseStart)
        let shift = joinOverlap(firstID: items[0].id.uuidString, firstLength: firstLen, baseStart: baseStart)
        var entryIDMap: [String: String] = [:]
        for (entry, item) in zip(ordered, items) {
            let newID = item.id.uuidString
            entryIDMap[entry.id] = newID
            var remapped = entry
            remapped.id = newID
            remapped.asset = assetIDMap[entry.asset] ?? entry.asset
            remapped.outputFrames = [scale(entry.outputFrames[0]) + shift, scale(entry.outputFrames[1]) + shift]
            if appended.outputRateHz != rate {
                let ratio = Double(rate) / Double(appended.outputRateHz)
                remapped.rate = entry.rate.map { $0.count >= 2 ? [$0[0] * ratio, $0[1]] : $0 }
            }
            entries.append(remapped)
            end = max(end, remapped.outputFrames[1])
        }
        for t in appended.transitions {
            guard let fromID = entryIDMap[t.from], let toID = entryIDMap[t.to] else { continue }
            var remapped = t
            remapped.from = fromID
            remapped.to = toID
            remapped.outputFrames = [scale(t.outputFrames[0]) + shift, scale(t.outputFrames[1]) + shift]
            transitions.append(remapped)
        }
    }

    private mutating func joinOverlap(firstID: String, firstLength: Int64, baseStart: Int64) -> Int64 {
        guard let previous = entries.last else { return -baseStart }
        let prevLen = previous.outputFrames[1] - previous.outputFrames[0]
        let overlap = min(4 * Int64(rate), prevLen / 4, firstLength / 4)
        let joinStart = end - overlap
        if overlap > 0 {
            transitions.append(.init(from: previous.id, to: firstID, outputFrames: [joinStart, end],
                                     curve: "equalPowerV1", technique: "segue"))
        }
        return joinStart - baseStart
    }

    /// Starts playback at `id` without the end of the track before it: that track is cut where this one begins and the segue
    /// between them is dropped. Every start position, and so the whole timeline, stays exactly where the full queue puts it.
    mutating func cutOverlap(into id: String) {
        guard let index = entries.firstIndex(where: { $0.id == id }), index > 0 else { return }
        let start = entries[index].outputFrames[0]
        var previous = entries[index - 1]
        guard previous.outputFrames[1] > start, let asset = assets.first(where: { $0.id == previous.asset }) else { return }
        previous.sourceFrames[1] = previous.sourceFrames[0] + Int64(Double(start - previous.outputFrames[0]) * Double(asset.sourceRateHz) / Double(rate))
        previous.outputFrames[1] = start
        entries[index - 1] = previous
        transitions.removeAll { $0.from == previous.id && $0.to == id }
    }
}

/// Where each asset of the running plan lives on disk. The render and prefetch threads resolve through it; a queue edit
/// adds entries for new tracks while the plan plays.
final class SourceURLs: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [String: URL]
    init(_ urls: [String: URL]) { self.urls = urls }
    func add(_ more: [String: URL]) { lock.lock(); urls.merge(more) { _, new in new }; lock.unlock() }
    func url(_ id: String) -> URL? { lock.lock(); defer { lock.unlock() }; return urls[id] }
}
