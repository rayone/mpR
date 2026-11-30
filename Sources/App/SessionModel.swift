import Foundation
import Observation
import AVFoundation

/// Where a track is in the session. Views map each case to one palette colour (ColorScales.swift).
enum TrackState { case onAir, mixingIn, next, queued, played, ready }

/// One DJ session: set spec -> brief -> plan -> live playback, steering, save and export.
/// Planning runs off the main actor; the player owns its own render thread.
@MainActor @Observable
final class SessionModel {
    /// The set being designed (parts, length, transitions, genres to avoid). Auto DJ plans from this.
    var spec = SetSpec() { didSet { scheduleSave() } }
    /// What the listener typed. `describe()` sends it to the offline interpreter, which turns it into
    /// editable cues. The text itself is kept verbatim as the request's original wording.
    var describeText = "" { didSet { scheduleSave() } }
    /// Tracks whether the Set Designer sheet is currently presented, so plugin setup sheets open inside it instead of behind it,
    /// and snapshots whatever tracks are in the queue when opened so Queue > [Selected Library] stays stable across draft edits.
    var isDesignerOpen = false {
        didSet {
            guard isDesignerOpen != oldValue else { return }
            if isDesignerOpen {
                designerQueueSnapshot = queue
                ignoreDesignerQueue = false
            } else {
                designerQueueSnapshot = nil
                ignoreDesignerQueue = false
            }
        }
    }
    /// Snapshot of queued items captured when the Set Designer opened (`[]` when opened with an empty queue, `nil` when closed).
    private(set) var designerQueueSnapshot: [QueuedRecording]?
    /// Lets the listener toggle off the Queue primary pool for the current Set Designer draft without clearing their main queue.
    var ignoreDesignerQueue = false
    /// Revisions explicitly removed (`×`) from the current draft set; replanning excludes them and picks replacements to fill the time.
    private(set) var excludedDraftRevisions: Set<String> = []
    /// Incremented when the listener clicks "Build again" to generate a fresh variation.
    private(set) var variationSeed: UInt64 = 0
    private var previousDraftRevisions: Set<String> = []
    /// Short status note shown when refining a built set (e.g. after removing a song to replace it).
    private(set) var refinementNote: String?

    /// True when tracks were present in the queue when Set Designer opened (or currently in the queue when closed).
    var hasDesignerQueueItems: Bool { !(designerQueueSnapshot ?? queue).isEmpty }

    /// True when the Set Designer will use the listener's queued tracks as the primary pool and the selected library as secondary.
    var usesQueuePrimaryPool: Bool {
        if let snap = designerQueueSnapshot {
            return !ignoreDesignerQueue && !snap.isEmpty
        }
        if hasTransport { return false }
        return !queue.isEmpty && autoBuiltIDs != queue.map(\.id)
    }

    /// Number of queued tracks available for the primary pool.
    var primaryQueuePoolCount: Int { (designerQueueSnapshot ?? queue).count }
    /// The trimmed description most recently applied to `spec` via `describe()` or a loaded saved set.
    private(set) var lastDescribedText = ""
    var hasUnappliedDescription: Bool {
        let trimmed = describeText.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed != lastDescribedText
    }
    /// Notes from resolving the request: clock warnings, an ambiguous ending, a mood that is not measured.
    private(set) var draftNotes: [String] = []
    /// True while the interpreter is reading a description. The Describe control shows progress and blocks re-entry.
    private(set) var describing = false
    /// Set when the interpreter could not read the request. There is no rules-based fallback, so the UI shows this
    /// and leaves the cues unchanged rather than invent a set.
    private(set) var interpreterError: String?
    /// The model that produced the last cues, for the status line (e.g. "Spark-X2.6-1.7B").
    private(set) var interpreterModel = ""
    /// Last LLM prompt & raw reply returned by `dj.interpret` (`trace: true`), for in-app inspection.
    private(set) var lastTrace: InterpreterWorker.Trace?
    /// The verbatim words the set must end on, if the listener named any. Carried into the brief as a protected phrase.
    private(set) var endingPhrase: String?
    /// The ending the interpreter resolved: a duration, a local-clock deadline, or the earlier of both. nil means
    /// "as long as the queue / the stated length". `autoDJ` plans against this, so a deadline set is not silently
    /// turned into a fixed-length set and pause handling against the wall clock stays correct.
    private(set) var ending: EndingRule?
    private var describeTask: Task<Void, Never>?
    private weak var boundPlugins: PluginHost?
    private(set) var plan: MixPlan?
    private(set) var diagnostics: PlanDiagnostics?
    private(set) var planning = false
    private(set) var error: String?
    private(set) var position = 0.0
    private(set) var isPlaying = false
    private(set) var finished = false
    private(set) var underruns = 0
    private(set) var nowPlaying = ""
    let analyzer = SpectrumAnalyzer()
    let output = OutputController()
    private(set) var queue: [QueuedRecording] = []
    private(set) var queueIndex: Int?
    private var queueEntryIDs: [String: UUID] = [:]
    private var waitingForReceiver = false
    var localVolume: Float = 1 { didSet { player?.setVolume(localVolume); scheduleSave() } }

    /// The live effect. Its changes are routed to the running player.
    let plugins = EffectHost()

    init() {
        plugins.route = { [weak self] unit in self?.player?.setEffect(unit) }
        // The receiver accepting the stream mutes this Mac; an error or end gives the speakers back (see `OutputController.apply`).
        output.onMute = { [weak self] muted in self?.player?.setLocalMuted(muted) }
        output.onStreamReady = { [weak self] in self?.handleStreamReady() }
        output.onLeadChanged = { [weak self] lead in self?.player?.updateNetworkLead(seconds: lead) }
        output.onClockFeedback = { [weak self] buf, sr in self?.player?.applyClockFeedback(bufferFrames: buf, sampleRate: sr) }
        output.onRouteEnded = { [weak self] in
            guard let self else { return }
            let wasWaiting = self.waitingForReceiver
            self.waitingForReceiver = false
            self.player?.stopNetworkTap()
            self.player?.setLocalMuted(false)
            if wasWaiting, self.isPlaying { self.player?.resume() }
        }
    }

    /// Connects `OutputController` to `streamR` via `PluginHost` (lazy: no process starts until Cast is opened).
    func bindPlugins(_ host: PluginHost) {
        boundPlugins = host
        output.cacheURL = host.dataFolder(LibraryStore.streamPluginID).appendingPathComponent("netaudio-receivers.json")
        output.openTransport = { [weak host] onNotification, onExit in
            guard let host, let manifest = host.plugin(providing: "stream.control") else { return nil }
            guard let session = await host.persistentSession(for: manifest.id, onNotification: onNotification) else { return nil }
            let previousExit = session.onExit
            session.onExit = { status in
                previousExit?(status)
                onExit()
            }
            return { [weak session] method, params in
                session?.call(method, params: params) { _ in }
            }
        }
        output.closeTransport = { [weak host] in
            guard let host, let manifest = host.plugin(providing: "stream.control") else { return }
            host.setBatch(manifest.id, active: false)
            host.stop(manifest.id)
        }
    }

    struct QueuedRecording: Identifiable {
        var id = UUID()
        let asset: Asset
        let location: Location
    }

    func enqueue(_ asset: Asset, location: Location? = nil) {
        guard let location = location ?? asset.locations.first(where: \.available) else { return }
        let item = QueuedRecording(asset: asset, location: location)
        queue.append(item)
        if let set = setPlan {   // a planned set keeps its transitions; the new track follows its end
            var layout = QueueLayout(keeping: set.entries, of: set)
            if (try? layout.append([item][...])) != nil, let extended = layout.plan { setPlan = extended } else { setPlan = nil }
        }
        rebuildQueuePlan()
        scheduleSave()
    }

    /// Appends a batch of recordings in one queue update and returns their queued item IDs so Undo can remove exactly what was added.
    @discardableResult
    func enqueueBatch(_ assets: [Asset]) -> [UUID] {
        var added: [QueuedRecording] = []
        added.reserveCapacity(assets.count)
        for asset in assets {
            guard let location = asset.locations.first(where: \.available) else { continue }
            added.append(QueuedRecording(asset: asset, location: location))
        }
        guard !added.isEmpty else { return [] }
        queue.append(contentsOf: added)
        if let set = setPlan {
            var layout = QueueLayout(keeping: set.entries, of: set)
            if (try? layout.append(added[...])) != nil, let extended = layout.plan { setPlan = extended } else { setPlan = nil }
        }
        rebuildQueuePlan()
        scheduleSave()
        return added.map(\.id)
    }

    /// Removes a previously queued batch (for Undo). Any item currently on air is left untouched.
    func removeQueuedBatch(_ ids: [UUID]) {
        let targets = Set(ids)
        guard !targets.isEmpty else { return }
        var removedAny = false
        for index in queue.indices.reversed() {
            guard targets.contains(queue[index].id), index != queueIndex else { continue }
            queue.remove(at: index)
            removedAny = true
            if let current = queueIndex, index < current { queueIndex = current - 1 }
            if index < resumeIndex { resumeIndex -= 1 }
            else if index == resumeIndex, queueIndex == nil { resumeSeconds = 0 }
        }
        guard removedAny else { return }
        setPlan = nil
        rebuildQueuePlan()
        scheduleSave()
    }

    func removeQueued(_ id: UUID) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        if index == queueIndex {
            stop()
            queue.remove(at: index)
            setPlan = nil
            resumeIndex = min(index, queue.count)
            resumeSeconds = 0
            scheduleSave()
            return
        }
        queue.remove(at: index)
        setPlan = nil
        if let current = queueIndex, index < current { queueIndex = current - 1 }
        if index < resumeIndex { resumeIndex -= 1 }
        else if index == resumeIndex, queueIndex == nil { resumeSeconds = 0 }
        rebuildQueuePlan()
        scheduleSave()
    }

    /// Stops playback (if active) and removes the track currently on the On Air deck (queued or single-file audition).
    func removeOnAir() {
        if let index = deckIndex(0) {
            removeQueued(queue[index].id)
        } else if auditioning != nil || pendingAudition != nil {
            stop()
        }
    }

    /// Updates playback and queue after assets are deleted/trashed from the library.
    /// If the currently playing On Air track is trashed while playing, advances immediately to the next surviving queued track.
    func handleDeletedAssets(_ deletedIDs: Set<Asset.ID>) {
        guard !deletedIDs.isEmpty else { return }
        let wasPlaying = isPlaying, wasQueueIndex = queueIndex
        let removedAudition = auditioning.map { deletedIDs.contains($0.id) } ?? false
        let removedPending = pendingAudition.map { deletedIDs.contains($0.asset.id) } ?? false
        let removedQueueCurrent = wasQueueIndex.map { queue.indices.contains($0) && deletedIDs.contains(queue[$0].asset.id) } ?? false
        let hasQueuedMatch = queue.contains { deletedIDs.contains($0.asset.id) }
        guard hasQueuedMatch || removedAudition || removedPending else { return }

        let beforeCurrent = wasQueueIndex.map { cur in queue[..<cur].filter { deletedIDs.contains($0.asset.id) }.count } ?? 0
        let beforeResume = queue.prefix(min(resumeIndex, queue.count)).filter { deletedIDs.contains($0.asset.id) }.count
        let oldResumeDeleted = queue.indices.contains(resumeIndex) && deletedIDs.contains(queue[resumeIndex].asset.id)
        if removedQueueCurrent || removedAudition { stop() }
        if removedPending { pendingAudition = nil }
        if hasQueuedMatch {
            queue.removeAll { deletedIDs.contains($0.asset.id) }
            setPlan = nil
        }
        finishDeletedTransition(wasPlaying: wasPlaying, wasQueueIndex: wasQueueIndex, removedQueueCurrent: removedQueueCurrent,
                                removedAudition: removedAudition, beforeCurrent: beforeCurrent, beforeResume: beforeResume,
                                oldResumeDeleted: oldResumeDeleted)
    }

    private func finishDeletedTransition(wasPlaying: Bool, wasQueueIndex: Int?, removedQueueCurrent: Bool,
                                         removedAudition: Bool, beforeCurrent: Int, beforeResume: Int, oldResumeDeleted: Bool) {
        if removedQueueCurrent, let cur = wasQueueIndex {
            let nextIdx = max(0, cur - beforeCurrent)
            resumeIndex = min(nextIdx, queue.count); resumeSeconds = 0
            if wasPlaying && queue.indices.contains(nextIdx) { playQueued(nextIdx); return }
        } else if removedAudition {
            let nextIdx = max(0, resumeIndex - beforeResume)
            resumeIndex = min(nextIdx, queue.count); resumeSeconds = 0
            if wasPlaying && queue.indices.contains(nextIdx) { playQueued(nextIdx); return }
        } else {
            if let cur = wasQueueIndex { queueIndex = max(0, cur - beforeCurrent) }
            resumeIndex = min(max(0, resumeIndex - beforeResume), queue.count)
            if wasQueueIndex == nil && (oldResumeDeleted || resumeIndex >= queue.count) { resumeSeconds = 0 }
        }
        rebuildQueuePlan()
        scheduleSave()
    }

    /// Reorders an upcoming queued track in place without interrupting active playback.
    func moveQueued(from sourceIndex: Int, to destinationIndex: Int) {
        guard queue.indices.contains(sourceIndex), queue.indices.contains(destinationIndex), sourceIndex != destinationIndex else { return }
        if let current = queueIndex, sourceIndex <= current || destinationIndex <= current { return }
        let resumedID = (queueIndex == nil && queue.indices.contains(resumeIndex)) ? queue[resumeIndex].id : nil
        let item = queue.remove(at: sourceIndex)
        queue.insert(item, at: destinationIndex)
        if let resumedID, let mapped = queue.firstIndex(where: { $0.id == resumedID }) { resumeIndex = mapped }
        setPlan = nil
        rebuildQueuePlan()
        scheduleSave()
    }

    func clearQueue() { stop(); queue.removeAll(); setPlan = nil; planInQueue = false; resumeIndex = 0; resumeSeconds = 0; scheduleSave() }

    /// What a deck shows. Slot 0 is the track on air (or ready to start), slot 1 the one after it.
    /// `elapsed` is the position inside the recording; `startsIn` is set while the track is still waiting.
    /// `heard` is output seconds since the entry started (negative while it waits), for blend progress.
    /// `index` is the queue position (nil for a single file played from the Library); views number and colour decks by it.
    struct DeckInfo { let asset: Asset; let elapsed: Double; let live: Bool; let playing: Bool; let mixing: Bool; let startsIn: Double?; let heard: Double; var index: Int? = nil }

    func deck(_ slot: Int) -> DeckInfo? {
        // A single file played (or restored paused) from the Library is on air; the queue waits behind it as Next.
        if slot == 0, queueIndex == nil {
            if let a = auditioning {
                return DeckInfo(asset: a, elapsed: min(position, a.duration), live: true, playing: isPlaying, mixing: false, startsIn: nil, heard: position)
            }
            if let pending = pendingAudition {
                return DeckInfo(asset: pending.asset, elapsed: min(pending.seconds, pending.asset.duration), live: false, playing: false, mixing: false, startsIn: nil, heard: pending.seconds)
            }
        }
        guard let i = deckIndex(slot) else { return nil }
        let item = queue[i]
        var elapsed = (slot == 0 && !hasTransport) ? min(resumeSeconds, item.asset.duration) : 0.0
        var startsIn: Double?, mixing = false
        var heard = (slot == 0 && !hasTransport) ? elapsed : 0.0
        if let plan = playing, hasTransport, let entry = plan.entries.first(where: { queueEntryIDs[$0.id] == item.id }) {
            let R = Double(plan.outputRateHz), start = Double(entry.outputFrames[0]) / R
            let sr = plan.assets.first { $0.id == entry.asset }.map { Double($0.sourceRateHz) } ?? R
            let sourceStart = Double(entry.sourceFrames[0]) / sr
            heard = position - start
            if position >= start {
                elapsed = min(sourceStart + (position - start) * (entry.rate.first?[1] ?? 1), item.asset.duration)
                mixing = slot == 1
            } else { elapsed = sourceStart; startsIn = start - position }
        }
        return DeckInfo(asset: item.asset, elapsed: elapsed, live: hasTransport && slot == 0, playing: isPlaying, mixing: mixing, startsIn: startsIn, heard: heard, index: i)
    }

    /// Where the handoff between the two decks sits inside one deck's own recording, in source seconds.
    /// `start` is where the blend begins (deck A starts leaving, deck B joins), `end` where it is complete.
    /// `otherIndex` is the queue position of the other deck, for its colour.
    struct Handoff { let start: Double; let end: Double; let otherIndex: Int }

    func handoff(forSlot slot: Int) -> Handoff? {
        guard auditioning == nil, let ia = deckIndex(0), let ib = deckIndex(1), let plan = playing ?? setPlan,
              let ea = plan.entries.first(where: { $0.id == queue[ia].id.uuidString }),
              let eb = plan.entries.first(where: { $0.id == queue[ib].id.uuidString }) else { return nil }
        let R = Double(plan.outputRateHz)
        let t = plan.transitions.first { $0.from == ea.id && $0.to == eb.id }
        let s = t?.outputFrames[0] ?? eb.outputFrames[0], e = t?.outputFrames[1] ?? eb.outputFrames[0]
        func source(_ en: MixPlan.Entry, _ f: Int64) -> Double {
            let sr = plan.assets.first { $0.id == en.asset }.map { Double($0.sourceRateHz) } ?? R
            return Double(en.sourceFrames[0]) / sr + Double(f - en.outputFrames[0]) / R * (en.rate.first?[1] ?? 1)
        }
        let en = slot == 0 ? ea : eb
        return Handoff(start: source(en, s), end: source(en, e), otherIndex: slot == 0 ? ib : ia)
    }

    /// When a set of several queued tracks is playing: each track's start in the running plan, in output
    /// seconds, with its queue position. Nil for a single file or a one-track queue, which scrub that track.
    var setTimeline: [(index: Int, start: Double)]? {
        guard queueIndex != nil, let plan = playing, plan.entries.count > 1 else { return nil }
        let R = Double(plan.outputRateHz)
        let marks = plan.entries.compactMap { e -> (index: Int, start: Double)? in
            guard let i = queue.firstIndex(where: { $0.id.uuidString == e.id }) else { return nil }
            return (i, Double(e.outputFrames[0]) / R)
        }
        return marks.count > 1 ? marks.sorted { $0.start < $1.start } : nil
    }

    /// The queue index shown on a deck: slot 0 on air (or ready), slot 1 next. With nothing playing the
    /// decks show where Play will start (`resumeIndex`); during a single-file play, Next is that track.
    private func deckIndex(_ slot: Int) -> Int? {
        let i: Int
        if let q = queueIndex { i = q + slot }
        else if auditioning != nil || pendingAudition != nil { guard slot == 1 else { return nil }; i = resumeIndex }
        else { i = resumeIndex + slot }
        return queue.indices.contains(i) ? i : nil
    }

    /// First queue index listed above the decks.
    var upcomingStart: Int { queueIndex.map { $0 + 2 } ?? ((auditioning != nil || pendingAudition != nil) ? resumeIndex + 1 : resumeIndex + 2) }

    /// Where Play starts the queue when nothing from it is playing: the track after the last one heard,
    /// or the one that was on air when Stop or quit occurred, at `resumeSeconds` within that track.
    private(set) var resumeIndex = 0
    private(set) var resumeSeconds = 0.0
    private(set) var pendingAudition: (asset: Asset, location: Location, seconds: Double)?

    /// Seconds until a queued track starts in the running plan, or nil when it is not scheduled yet.
    func startsIn(_ id: UUID) -> Double? {
        guard hasTransport, let plan = playing, let e = plan.entries.first(where: { queueEntryIDs[$0.id] == id }) else { return nil }
        let s = Double(e.outputFrames[0]) / Double(plan.outputRateHz) - position
        return s > 0 ? s : nil
    }

    /// Output seconds left in the running plan.
    var remainingSeconds: Double { max(0, playingTotal - position) }

    /// Where a recording sits in the queue, for colouring it in the Library. `index` is nil for a single file
    /// played from the Library that is not queued.
    struct QueueMark: Equatable { let index: Int?; let state: TrackState }

    /// Every queued recording's place and state (first occurrence of a repeated recording), built in one pass.
    /// It reads only the queue and where playback is in it, never the playhead, so the Library table does not
    /// reload while a track plays. A handoff in progress still reads as Next here.
    func queueMarks() -> [Asset.ID: QueueMark] {
        var marks: [Asset.ID: QueueMark] = [:]
        let cursor = queueIndex ?? resumeIndex, air = deckIndex(0), next = deckIndex(1)
        for (i, item) in queue.enumerated() where marks[item.asset.id] == nil {
            let state: TrackState = i < cursor ? .played : i == air ? (queueIndex != nil ? .onAir : .ready) : i == next ? .next : .queued
            marks[item.asset.id] = QueueMark(index: i, state: state)
        }
        if let a = auditioning { marks[a.id] = QueueMark(index: marks[a.id]?.index, state: .onAir) }
        else if let p = pendingAudition { marks[p.asset.id] = QueueMark(index: marks[p.asset.id]?.index, state: .ready) }
        return marks
    }
    /// The recording a single-file play started (not part of the queue).
    private(set) var auditioning: Asset?

    /// Plays the queue from `index`. When already playing the same queued layout, seeks in place so audio hardware and
    /// `streamR` stay running with zero squeak or reconnect gap; otherwise builds a layout from `index` and starts fresh.
    func playQueued(_ index: Int, from seconds: Double = 0, rebuild: Bool = false) {
        guard queue.indices.contains(index) else { return }
        if !rebuild, let p = player, let current = playing, queueIndex != nil,
           let entry = current.entries.first(where: { queueEntryIDs[$0.id] == queue[index].id }) {
            let R = Double(current.outputRateHz)
            let sr = current.assets.first { $0.id == entry.asset }.map { Double($0.sourceRateHz) } ?? R
            let offset = max(0, seconds - Double(entry.sourceFrames[0]) / sr) / (entry.rate.first?[1] ?? 1)
            let targetSeconds = Double(entry.outputFrames[0]) / R + offset
            let targetFrame = Int64(targetSeconds * R)
            do {
                var trimmedLayout = QueueLayout(keeping: current.entries, of: current)
                trimmedLayout.cutOverlap(into: entry.id)
                let trimmed = trimmedLayout.plan ?? current
                try p.seek(to: targetFrame, plan: trimmed)
                playing = trimmed
                if !waitingForReceiver, !p.isPlaying { p.resume(); isPlaying = true; output.transport("resume") }
                queueIndex = index; position = targetSeconds
                nowPlaying = queue[index].asset.name
                playingPath = current.assets.first { $0.id == entry.asset }?.path
                finished = false; error = nil; lastTickPosition = nil
                output.seek(targetSeconds)
                output.setTitle(queue[index].asset.name)
                scheduleSave()
                return
            } catch { /* fall back to a full rebuild below */ }
        }
        // A planned set still in its planned order plays the planner's own cues and transitions.
        // `seconds` is a position inside the recording, so it maps through the entry's source start and rate.
        if let set = setPlan, let entry = set.entries.first(where: { $0.id == queue[index].id.uuidString }) {
            do {
                var urls: [String: URL] = [:]
                for e in set.entries where urls[e.asset] == nil {
                    guard let item = queue.first(where: { $0.id.uuidString == e.id }) else { continue }
                    urls[e.asset] = try item.location.resolvedURL()
                }
                let R = Double(set.outputRateHz)
                let sr = set.assets.first { $0.id == entry.asset }.map { Double($0.sourceRateHz) } ?? R
                let offset = max(0, seconds - Double(entry.sourceFrames[0]) / sr) / (entry.rate.first?[1] ?? 1)
                let box = SourceURLs(urls)
                start(plan: set, label: queue[index].asset.name, from: Double(entry.outputFrames[0]) / R + offset, adopt: false, sources: box)
                guard player != nil else { return }
                sources = box; queueIndex = index
                queueEntryIDs = Dictionary(uniqueKeysWithValues: set.entries.compactMap { e in UUID(uuidString: e.id).map { (e.id, $0) } })
                scheduleSave()
            } catch { self.error = error.localizedDescription }
            return
        }
        do {
            // Lay out the whole queue, not only the tracks from `index`, so the timeline keeps every track where the queue puts
            // it and Next and Previous only move the playhead along it. The track before the chosen one is cut where the chosen
            // one begins, so its tail is not heard under the first seconds of the song.
            var layout = QueueLayout(rate: 48000)
            // A track before the chosen one whose file has moved or gone offline is left out of the plan, not an error: it is
            // not being played, and Next and Previous must still work past it. `append` resolves the file before it changes
            // anything, so a failed item leaves the layout as it was. From the chosen track on, a failure stops playback.
            for earlier in queue[..<index] { try? layout.append([earlier][...]) }
            try layout.append(queue[index...])
            // A zero-length recording has no entry: start at the first one from `index` that does.
            let byID = Dictionary(layout.entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            guard let first = queue[index...].compactMap({ byID[$0.id.uuidString] }).first else {
                error = "Nothing playable in the queue: the selected recordings have no audio length. Rescan the library."; return
            }
            layout.cutOverlap(into: first.id)
            guard let plan = layout.plan else { return }
            let origin = Double(first.outputFrames[0]) / Double(plan.outputRateHz)
            names = Dictionary(queue.map { ($0.asset.audioRevision, $0.asset.name) }, uniquingKeysWith: { first, _ in first })
            let box = SourceURLs(layout.urls)
            start(plan: plan, label: queue[index].asset.name, from: origin + seconds, adopt: false, sources: box)
            guard player != nil else { return }
            sources = box; queueEntryIDs = layout.ids; queueIndex = index
            scheduleSave()
        } catch { self.error = error.localizedDescription }
    }

    /// The queue changed while playing. Tracks added at the end keep the whole running plan, planner
    /// cues and transitions included. After a removal or reorder, everything committed (audible now or
    /// due within 9 s) stays exactly as it is and only the tracks after it are laid out again. Either way
    /// the plan is swapped into the running renderer, so audio never stops; only an edit to a committed
    /// track falls back to a re-seek.
    private func rebuildQueuePlan() {
        guard queueIndex != nil, hasTransport, !queueEntryIDs.isEmpty else { return }
        guard let p = player, let current = playing, let sources else { return reseekQueue() }
        let order = current.entries.sorted { $0.outputFrames[0] < $1.outputFrames[0] }
        let planned = order.compactMap { UUID(uuidString: $0.id) }
        var kept = order, tailStart: Int
        if let first = planned.first, let k = queue.firstIndex(where: { $0.id == first }),
           Array(queue[k...].prefix(planned.count).map(\.id)) == planned {
            tailStart = k + planned.count
        } else {
            let now = p.currentFrame
            kept = order.filter { $0.outputFrames[0] < now + Int64(9 * Double(current.outputRateHz)) }
            // Committed tracks still to be heard must still be consecutive queue items, in the same order.
            let live = kept.filter { $0.outputFrames[1] > now }.compactMap { UUID(uuidString: $0.id) }
            guard let first = live.first, let i0 = queue.firstIndex(where: { $0.id == first }),
                  Array(queue[i0...].prefix(live.count).map(\.id)) == live else { return reseekQueue() }
            tailStart = i0 + live.count
        }
        do {
            var layout = QueueLayout(keeping: kept, of: current)
            try layout.append(queue[tailStart...])
            guard let plan = layout.plan else { return }
            sources.add(layout.urls)
            guard p.replace(plan: plan) else { return reseekQueue() }
            playing = plan; queueEntryIDs = layout.ids
            for item in queue { names[item.asset.audioRevision] = names[item.asset.audioRevision] ?? item.asset.name }
        } catch { self.error = error.localizedDescription }
    }

    /// Rebuilds the plan at the same position (one short gap). Used only when an edit touches a committed track.
    private func reseekQueue() {
        guard let index = queueIndex else { return }
        let wasPlaying = isPlaying, elapsed = deck(0)?.elapsed ?? 0
        playQueued(index, from: elapsed, rebuild: true)
        if !wasPlaying, player != nil { player?.pause(); waitingForReceiver = false; isPlaying = false }
    }

    /// Next is available whenever the Next deck has a track, including after a single file or a drained queue.
    var canGoNext: Bool { queueIndex.map { queue.indices.contains($0 + 1) } ?? (deckIndex(1) != nil) }
    var canGoPrevious: Bool { hasTransport || resumeSeconds > 0 || (pendingAudition?.seconds ?? 0) > 0 }

    /// Back: restart the current track unless it has barely started, then go to the previous one.
    func previous() {
        guard hasTransport else {
            if pendingAudition != nil { pendingAudition?.seconds = 0; scheduleSave() }
            else if resumeSeconds > 0 { resumeSeconds = 0; scheduleSave() }
            return
        }
        if let index = queueIndex {
            if (deck(0)?.heard ?? 0) > 3 || index == 0 { playQueued(index) } else { playQueued(index - 1) }
        } else { seek(toSeconds: 0) }
    }

    /// Opening the Cast panel starts the output service and discovery; nothing is streamed until a receiver is chosen.
    func openOutputs() { output.open() }
    /// Selects a receiver and holds local playback until the receiver has woken up and entered active streaming,
    /// then feeds upcoming audio ahead of the local playhead so UI/visualizer and receiver output stay in sync.
    func cast(to receiver: NetworkReceiver) {
        player?.stopNetworkTap()
        output.select(receiver, title: nowPlaying, rate: player?.outputRate, bits: MixPlayer.networkTapBits)
        if let p = player, isPlaying {
            p.pause()
            p.setLocalMuted(true)
            waitingForReceiver = true
        }
    }
    /// Back to this Mac: the receiver is released, the tap removed and the local speakers unmuted.
    func stopCasting() {
        let wasWaiting = waitingForReceiver
        waitingForReceiver = false
        output.stopCasting()
        player?.stopNetworkTap()
        player?.setLocalMuted(false)
        output.localMuted = false
        if wasWaiting, isPlaying { player?.resume() }
    }
    func setLocalMuted(_ muted: Bool) { output.localMuted = muted; player?.setLocalMuted(muted) }

    /// Pauses music briefly while `OutputController.calibrateSync` plays a 0.25 s chirp through the active receiver
    /// and measures true room-to-DAC latency via the Mac mic, then resumes with the calibrated lead.
    func calibrateOutputSync() {
        guard output.isRouting, !output.isConnecting, !output.calibrating else { return }
        let wasPlaying = isPlaying
        if wasPlaying {
            player?.pause()
            isPlaying = false
        }
        Task { [weak self] in
            guard let self else { return }
            _ = await self.output.calibrateSync()
            if wasPlaying, self.player != nil, !self.isPlaying {
                self.player?.resume()
                self.isPlaying = true
            }
        }
    }
    private func handleStreamReady() {
        attachOutput()
        if waitingForReceiver {
            waitingForReceiver = false
            if isPlaying { player?.resume() }
        }
    }
    private func attachOutput(configure: Bool = true) {
        guard output.isRouting, !output.isConnecting, let player else { return }
        let feed = output.feed
        player.startNetworkTap(bits: MixPlayer.networkTapBits, leadSeconds: output.effectiveLeadSeconds) { feed.write($0) }
        if configure { output.configure(rate: player.outputRate, title: nowPlaying, bits: MixPlayer.networkTapBits) }
        player.setLocalMuted(output.localMuted)
    }
    var selectedLibrary: Library.ID? { didSet { scheduleSave() } }
    private var persistenceDirectory: URL?
    private let saveQueue = DispatchQueue(label: "mpr.session.save", qos: .utility)
    private var lastPeriodicSave = Date.distantPast
    private var isRestoring = false
    /// The latest "show in Library" request from the decks or the queue. The Library owns the selection and the scroll.
    private(set) var revealRequest: RevealRequest?
    func revealInLibrary(_ id: Asset.ID) { revealRequest = RevealRequest(assetID: id, serial: (revealRequest?.serial ?? 0) + 1) }
    /// Tracks whether the Library table currently has rows selected, so plain ↑/↓ knows whether to navigate Library or Queue.
    var hasLibrarySelection = false
    /// Live width (including leading inset) of the Library table's first visible column for the divider stop.
    var libraryFirstColumnWidth: Double = 240
    /// Incremented when clicking the bottom transport pane to clear any Library selection.
    private(set) var clearLibrarySelectionSerial = 0
    func clearLibrarySelection() { clearLibrarySelectionSerial += 1 }
    /// Incremented when ⌘F asks to focus the Library search field.
    private(set) var focusSearchSerial = 0
    func focusLibrarySearch() { focusSearchSerial += 1 }
    /// Incremented when ⌘O asks to reveal selected / On Air file(s) in Finder.
    private(set) var openInFinderSerial = 0
    func requestOpenInFinder() { openInFinderSerial += 1 }
    /// The recording selected in the Library, set by the Library view. The queue panel draws its cover while nothing is playing
    /// (`CoverChoice`). Only an id: the asset is looked up fresh, so a re-tagged file shows its new cover.
    var librarySelectionID: Asset.ID?
    private var player: MixPlayer?
    /// Called once for each recording that has been listened to long enough: its audio revision, when it started and how long it
    /// was heard. The app wires this to `LibraryStore.recordPlay`.
    var onPlayed: ((_ revision: String, _ started: Date, _ seconds: Double) -> Void)?
    private var playCounter = PlayCounter()
    private var lastTickPosition: Double?
    private var timer: Timer?
    /// Increments on every stop or restart of the player. A queue edit that keeps playing never changes it.
    private(set) var playbackGeneration: UInt64 = 0
    private(set) var playingPath: String?
    private var names: [String: String] = [:]          // revision -> display name
    private var tracksByRevision: [String: PlanningTrack] = [:]
    private var sources: SourceURLs?
    private var plannedAssets: [String: Asset] = [:]  // revision -> asset, for turning a plan into queue items
    /// The planned set mapped onto queue item ids. Valid while the queue holds the planned order
    /// (tracks added at the end extend it); a removal clears it.
    private var setPlan: MixPlan?
    private var cachedCuration: (key: String, outcome: SetCurator.Outcome)?

    var total: Double { Double(plan?.endFrame ?? 0) / Double(plan?.outputRateHz ?? 48000) }

    /// Reads the description with the active `dj.interpret` plugin (`planR` / configured LLM) over JSON-RPC 2.0.
    /// If no `dj.interpret` plugin is installed yet, opens the unified first-use setup sheet and retries automatically on confirm.
    func describe(library: LibraryStore, now: Date = Date(), timeZone: TimeZone = .current, onSuccess: (@MainActor () -> Void)? = nil) {
        let text = describeText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !describing else { return }
        guard let djPlugin = library.plugins.plugin(providing: "dj.interpret") else {
            library.promptPlanR { [weak self, weak library] in
                guard let self, let library else { return }
                self.describe(library: library, now: now, timeZone: timeZone, onSuccess: onSuccess)
            }
            return
        }
        describing = true; interpreterError = nil; draftNotes = []; lastTrace = nil
        let keep = spec
        let host = library.plugins
        describeTask = Task { [weak self] in
            defer { Task { @MainActor [weak self] in self?.describeTask = nil } }
            do {
                let raw = try await host.run(djPlugin.id, "dj.interpret", params: ["text": text, "trace": true])
                let data = try JSONSerialization.data(withJSONObject: raw)
                let extraction = try JSONDecoder().decode(InterpreterWorker.Extraction.self, from: data)
                struct TraceWrapper: Decodable { var trace: InterpreterWorker.Trace?; enum CodingKeys: String, CodingKey { case trace = "_trace" } }
                let trace = try? JSONDecoder().decode(TraceWrapper.self, from: data).trace
                let resolved = SetSpec.resolve(extraction, keeping: keep, text: text, now: now, timeZone: timeZone)
                guard let self, !Task.isCancelled else { return }
                self.spec = resolved.spec
                self.draftNotes = resolved.notes
                self.endingPhrase = resolved.endingPhrase
                self.ending = resolved.ending
                self.interpreterModel = resolved.model
                self.lastTrace = trace
                self.lastDescribedText = text
                self.describing = false
                self.error = nil
                onSuccess?()
            } catch {
                guard let self else { return }
                let cancelled = error is CancellationError || (error as? PluginHost.JobFailure)?.isCancelled == true
                self.describing = false
                if !cancelled {
                    self.interpreterError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
            }
        }
    }

    /// Unified 1-button action: parses the prompt with `planR` (when needed) and builds the set, or builds a fresh variation when `vary` is true.
    func generateSet(library: LibraryStore, vary: Bool = false, now: Date = Date(), timeZone: TimeZone = .current) {
        guard !describing, !planning else { return }
        if vary {
            if let currentPlan = plan {
                previousDraftRevisions.formUnion(currentPlan.assets.map(\.revision))
            }
            variationSeed += 1
            refinementNote = "Built variation #\(variationSeed + 1) from your pool."
            ensureDefaultLengthIfNeeded()
            autoDJ(library: library, now: now)
            return
        }
        excludedDraftRevisions = []
        variationSeed = 0
        previousDraftRevisions = []
        refinementNote = nil
        let text = describeText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty && text != lastDescribedText {
            if let djID = library.plugins.plugin(providing: "dj.interpret")?.id {
                library.plugins.setBatch(djID, active: true)
            }
            describe(library: library, now: now, timeZone: timeZone) { [weak self, weak library] in
                guard let self, let library else { return }
                self.ensureDefaultLengthIfNeeded()
                self.autoDJ(library: library, now: now, releaseDJBatch: true)
            }
        } else {
            ensureDefaultLengthIfNeeded()
            autoDJ(library: library, now: now)
        }
    }

    private func ensureDefaultLengthIfNeeded() {
        if lengthSeconds == nil {
            spec.lengthMinutes = 30
        }
    }

    /// Removes a track from the built draft set and immediately replans so the AI adds another matching song to make up the time.
    func removePlannedEntry(at index: Int, library: LibraryStore, now: Date = Date()) {
        guard !planning, let currentPlan = plan, currentPlan.entries.indices.contains(index) else { return }
        let entry = currentPlan.entries[index]
        guard let planAsset = currentPlan.assets.first(where: { $0.id == entry.asset }) else { return }
        let removedTitle = name(for: entry, in: currentPlan)
        excludedDraftRevisions.insert(planAsset.revision)
        refinementNote = "Removed \"\(removedTitle)\" — added a replacement to keep the target length."
        autoDJ(library: library, now: now)
    }

    /// Restores any songs removed during refinement and rebuilds the set.
    func restoreExcludedDraftTracks(library: LibraryStore, now: Date = Date()) {
        guard !excludedDraftRevisions.isEmpty else { return }
        excludedDraftRevisions = []
        refinementNote = nil
        autoDJ(library: library, now: now)
    }

    /// Stops an in-flight Describe by cancelling the JSON-RPC `dj.interpret` request.
    func cancelDescribe() { describeTask?.cancel(); describeTask = nil; describing = false }

    /// Seconds the set will run: the length set in the spec, else the active queue pool's own length less a typical handoff per join.
    var lengthSeconds: Double? {
        if let m = spec.lengthMinutes, m > 0 { return m * 60 }
        let poolQueue: [QueuedRecording] = if let snap = designerQueueSnapshot {
            ignoreDesignerQueue ? [] : snap
        } else {
            queue
        }
        guard !poolQueue.isEmpty else { return nil }
        return max(60, poolQueue.reduce(0.0) { $0 + $1.asset.duration } - 12 * Double(poolQueue.count - 1))
    }

    /// Builds the planner's input for these recordings off the main actor.
    private nonisolated static func buildPlanningTracks(assets: [Asset], store: Store) -> (tracks: [PlanningTrack], names: [String: String], byRev: [String: Asset], tracksByRev: [String: PlanningTrack]) {
        var tracks: [PlanningTrack] = []
        let fams = Variants.families(assets.map { ($0.id, $0.current?.fingerprint) }, names: Dictionary(assets.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a }))
        for a in assets {
            let ov = TrackBuilder.overrides(from: (try? store.overrides(for: a.id)) ?? [], revision: a.audioRevision)
            let assetTags = store.tags(revision: a.audioRevision)
            let detail = store.analysisDetail(revision: a.audioRevision).flatMap { try? JSONDecoder().decode(AnalysisDetail.self, from: $0) }
            if let t = TrackBuilder.build(asset: a, detail: detail, overrides: ov, family: fams[a.id], tags: assetTags) { tracks.append(t) }
        }
        return (tracks,
                Dictionary(assets.map { ($0.audioRevision, $0.name) }, uniquingKeysWith: { a, _ in a }),
                Dictionary(assets.map { ($0.audioRevision, $0) }, uniquingKeysWith: { a, _ in a }),
                Dictionary(tracks.map { ($0.revision, $0) }, uniquingKeysWith: { a, _ in a }))
    }

    private func planningTracks(for assets: [Asset], library: LibraryStore) -> [PlanningTrack] {
        let built = Self.buildPlanningTracks(assets: assets, store: library.store)
        names = built.names
        plannedAssets = built.byRev
        tracksByRevision = built.tracksByRev
        return built.tracks
    }

    /// Why Auto DJ cannot run now, or nil when it can.
    var autoDJBlocker: String? {
        if planning { return "Planning…" }
        if lengthSeconds == nil { return "Set a length, or queue some tracks so the set can be as long as the queue." }
        return nil
    }
    var canAutoDJ: Bool { autoDJBlocker == nil }

    /// One Auto DJ for both cases. When tracks are in the active queue pool, it uses those first, drops the ones that do not
    /// fit the length or the shape, and adds recordings from the selected library only for what they do not cover. When the
    /// queue pool is empty (or ignored), it chooses from the selected library.
    func autoDJ(library: LibraryStore, now: Date = Date(), releaseDJBatch: Bool = false) {
        guard canAutoDJ, let secs = lengthSeconds else {
            if releaseDJBatch, let djID = library.plugins.plugin(providing: "dj.interpret")?.id {
                library.plugins.setBatch(djID, active: false)
            }
            return
        }
        let startedWhilePlaying = hasTransport
        let whole = queue
        // While Set Designer is open, `designerQueueSnapshot` holds whatever tracks were in the queue when opened (Queue > [Selected Library]).
        let baseQueue: [QueuedRecording] = if let snap = designerQueueSnapshot {
            ignoreDesignerQueue ? [] : snap
        } else if startedWhilePlaying || autoBuiltIDs == whole.map(\.id) {
            []
        } else {
            whole
        }
        let excluded = excludedDraftRevisions
        let mine = baseQueue.filter { !excluded.contains($0.asset.audioRevision) }
        var seen = Set<String>()
        var currentByID: [Asset.ID: Asset] = [:]
        if !mine.isEmpty {
            currentByID.reserveCapacity(library.assets.count)
            for asset in library.assets { currentByID[asset.id] = asset }
        }
        var assets = mine.map { item in
            if let current = currentByID[item.asset.id], current.audioRevision == item.asset.audioRevision { return current }
            return item.asset
        }.filter { $0.isAvailable && !excluded.contains($0.audioRevision) && seen.insert($0.audioRevision).inserted }
        let queuedIDs = assets.map(\.id)
        let distinctMine = Set(mine.map(\.asset.audioRevision))
        for a in library.assets(in: selectedLibrary) where a.isAvailable && !excluded.contains(a.audioRevision) && seen.insert(a.audioRevision).inserted {
            assets.append(a)
        }
        var brief = spec.brief(lengthSeconds: secs, ending: ending, endingPhrase: endingPhrase)
        brief.queued = queuedIDs.isEmpty ? nil : queuedIDs
        planning = true; error = nil; plan = nil; planInQueue = false
        let b = brief
        let varSeed = variationSeed
        let varAvoid = previousDraftRevisions
        let soundAvailable = library.soundSearchAvailable
        let store = library.store
        let candidateAssets = assets
        Task { [weak self] in
            let built = await Task.detached(priority: .userInitiated) {
                Self.buildPlanningTracks(assets: candidateAssets, store: store)
            }.value
            guard let self else { return }
            self.names = built.names
            self.plannedAssets = built.byRev
            self.tracksByRevision = built.tracksByRev
            let tracks = built.tracks
            var planned = tracks
            var soundNote: String?
            let queries = Genre.allSoundQueries(phases: b.phases ?? [])
            if !queries.isEmpty {
                if soundAvailable {
                    do {
                        let scores = try await library.soundScoresAsync(tracks: tracks, queries: queries)
                        planned = tracks.map { track in
                            var scored = track
                            let row = scores[track.revision] ?? []
                            scored.soundScores = Dictionary(uniqueKeysWithValues: zip(queries, row).compactMap { query, value in value.map { (query, $0) } })
                            return scored
                        }
                        let heard = planned.filter { !$0.soundScores.isEmpty }.count
                        soundNote = heard == planned.count
                            ? "Sound similarity read all \(heard) recordings against \"\(queries.joined(separator: "\", \""))\"."
                            : "Sound similarity covered \(heard) of \(planned.count) recordings; the rest were ranked by measured mood only."
                    } catch {
                        soundNote = "Sound similarity was not used: \(error.localizedDescription). Parts were ranked by measured mood."
                    }
                } else {
                    soundNote = "Sound similarity was not used: analyzeR is not installed. Parts were ranked by measured mood."
                }
            }
            let scoredTracks = planned
            let curKey = SetCurator.cacheKey(requestText: self.describeText, spec: self.spec, queuedIDs: queuedIDs)
            let curator: SetCurator.Outcome
            if let hit = self.cachedCuration, hit.key == curKey {
                curator = hit.outcome
            } else {
                let fresh = await SetCurator.curate(tracks: scoredTracks, brief: b, requestText: self.describeText,
                                                    assetsByRev: built.byRev, host: library.plugins, now: now)
                if !fresh.byPhase.isEmpty || !fresh.globalRejected.isEmpty {
                    self.cachedCuration = (curKey, fresh)
                }
                curator = fresh
            }
            if releaseDJBatch, let djID = library.plugins.plugin(providing: "dj.interpret")?.id {
                library.plugins.setBatch(djID, active: false)
            }
            let r = await Task.detached(priority: .userInitiated) {
                var cfg = PlannerConfig()
                cfg.variationSeed = varSeed
                cfg.avoidedForVariation = varAvoid
                cfg.curatedByPhase = curator.byPhase
                cfg.curatedRejectedByPhase = curator.rejectedByPhase
                cfg.curatedGlobalRejected = curator.globalRejected
                return Planner(config: cfg).plan(tracks: scoredTracks, brief: b, now: now)
            }.value
            let note = soundNote
            let rawScored = scoredTracks
            var d = r.diagnostics
            if let curNote = curator.note { d.notes.insert(curNote, at: 0) }
            if let plan = r.plan, !queries.isEmpty {
                let summary = Genre.soundSummary(raw: rawScored, plan: plan, phases: b.phases ?? [])
                d.unmet += summary.warnings
                d.notes.insert(contentsOf: summary.notes, at: 0)
            }
            if let note { d.notes.insert(note, at: 0) }
            self.planning = false
            guard let p = r.plan else { self.diagnostics = d; self.error = d.infeasible ?? "No plan"; return }
            if !distinctMine.isEmpty {
                let used = Set(p.assets.map(\.revision))
                let kept = distinctMine.intersection(used).count
                let dropped = mine.filter { !used.contains($0.asset.audioRevision) }
                var droppedNames: [String] = [], droppedSeen = Set<String>()
                for item in dropped where droppedSeen.insert(item.asset.audioRevision).inserted { droppedNames.append(item.asset.name) }
                let added = used.subtracting(distinctMine).count
                var line = "Your queue: kept \(kept) of \(distinctMine.count)"
                if mine.count > distinctMine.count { line += " (\(mine.count - distinctMine.count) repeated)" }
                if added > 0 { line += ", added \(added) from the library" }
                if !droppedNames.isEmpty { line += ", left out \(droppedNames.count) (" + droppedNames.prefix(4).joined(separator: ", ") + (droppedNames.count > 4 ? ", …" : "") + ")" }
                d.notes.insert(line + ".", at: 0)
            }
            self.plan = p; self.diagnostics = d
            if !self.isDesignerOpen && !startedWhilePlaying && !self.hasTransport && self.queue.map(\.id) == whole.map(\.id) {
                _ = self.loadPlanIntoQueue()
            }
        }
    }

    /// Queue item ids Auto DJ itself produced; while the queue still matches, it is treated as empty on the next press.
    private var autoBuiltIDs: [UUID]?
    /// True once the current `plan` has been placed into the play queue (either replaced or queued after).
    private(set) var planInQueue = false

    /// Planned per-second energy of the whole set, delegating to `EnergyProfile.compute` (single source of truth).
    func achievedCurve() -> [Double]? {
        guard let plan else { return nil }
        let cal = EnergyCalibration.apply(Array(tracksByRevision.values))
        let byRev = Dictionary(cal.map { ($0.revision, EnergyProfile.Series(hop: $0.energyHop, values: $0.energySeries)) },
                               uniquingKeysWith: { a, _ in a })
        return EnergyProfile.compute(plan: plan, series: byRev, bounds: (0, 1))
    }

    /// The library recording behind a plan entry (plans store revisions, not asset ids).
    func asset(for entry: MixPlan.Entry, in plan: MixPlan) -> Asset? {
        plan.assets.first { $0.id == entry.asset }.flatMap { plannedAssets[$0.revision] }
    }

    func name(for entry: MixPlan.Entry, in plan: MixPlan) -> String {
        guard let a = plan.assets.first(where: { $0.id == entry.asset }) else { return "?" }
        return plannedAssets[a.revision]?.name ?? names[a.revision] ?? URL(fileURLWithPath: a.path).deletingPathExtension().lastPathComponent
    }

    // MARK: transport

    /// Puts the planned set into the play queue, replacing it. The planner's cues and transitions play
    /// as planned; tracks added later follow the end of the set.
    @discardableResult
    func loadPlanIntoQueue() -> Bool {
        guard let plan, let items = resolveQueueItems(for: plan) else { return false }
        var idMap: [String: String] = [:]
        for (e, item) in zip(plan.entries, items) { idMap[e.id] = item.id.uuidString }
        var mapped = plan
        mapped.entries = plan.entries.map { var e = $0; e.id = idMap[e.id] ?? e.id; return e }
        mapped.transitions = plan.transitions.map { var t = $0; t.from = idMap[t.from] ?? t.from; t.to = idMap[t.to] ?? t.to; return t }
        stop()
        autoBuiltIDs = items.map(\.id)
        queue = items; setPlan = mapped; planInQueue = true; resumeIndex = 0; resumeSeconds = 0
        saveStateNow()
        return true
    }

    /// Switches the Set Designer to Library-only mode (ignoring queued tracks for this draft without wiping the main queue until Play set).
    func rebuildFromLibraryOnly(library: LibraryStore) {
        if isDesignerOpen {
            ignoreDesignerQueue = true
        } else {
            clearQueue()
        }
        ensureDefaultLengthIfNeeded()
        autoDJ(library: library)
    }

    /// Appends the planned set (from `startIndex` onward) after the current queue, keeping playback running
    /// and preserving the planned cues and transitions.
    @discardableResult
    func queuePlanAfter(startingAt startIndex: Int = 0) -> Bool {
        guard let plan, startIndex >= 0, startIndex < plan.entries.count else { return false }
        let subPlan = slice(of: plan, startingAt: startIndex)
        guard let items = resolveQueueItems(for: subPlan) else { return false }
        do {
            if queueIndex != nil, hasTransport {
                try appendToRunningPlan(subPlan, items: items)
            } else {
                try appendToIdleOrAuditionQueue(subPlan, items: items)
            }
            for item in items { names[item.asset.audioRevision] = names[item.asset.audioRevision] ?? item.asset.name }
            autoBuiltIDs = nil; planInQueue = true; error = nil
            scheduleSave()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    private func resolveQueueItems(for plan: MixPlan) -> [QueuedRecording]? {
        var items: [QueuedRecording] = []
        for e in plan.entries {
            guard let asset = asset(for: e, in: plan), let location = asset.locations.first(where: \.available) else {
                error = "A planned recording is no longer available. Rescan the library and plan again."; return nil
            }
            items.append(QueuedRecording(asset: asset, location: location))
        }
        return items
    }

    private func slice(of plan: MixPlan, startingAt startIndex: Int) -> MixPlan {
        let sorted = plan.entries.sorted { $0.outputFrames[0] < $1.outputFrames[0] }
        let kept = Array(sorted[startIndex...])
        let keptIDs = Set(kept.map(\.id)), assetIDs = Set(kept.map(\.asset))
        var copy = plan
        copy.entries = kept
        copy.assets = plan.assets.filter { assetIDs.contains($0.id) }
        copy.transitions = plan.transitions.filter { keptIDs.contains($0.from) && keptIDs.contains($0.to) }
        copy.endFrame = kept.map { $0.outputFrames[1] }.max() ?? plan.endFrame
        return copy
    }

    private func appendToRunningPlan(_ subPlan: MixPlan, items: [QueuedRecording]) throws {
        guard let p = player, let current = playing, let sources else {
            queue.append(contentsOf: items)
            setPlan = nil
            reseekQueue()
            return
        }
        let ordered = current.entries.sorted { $0.outputFrames[0] < $1.outputFrames[0] }
        var layout = QueueLayout(keeping: ordered, of: current)
        try layout.append(plan: subPlan, items: items)
        guard let merged = layout.plan else { return }
        sources.add(layout.urls)
        queue.append(contentsOf: items)
        if let existingSet = setPlan {
            var setLayout = QueueLayout(keeping: existingSet.entries, of: existingSet)
            try? setLayout.append(plan: subPlan, items: items)
            setPlan = setLayout.plan
        }
        if p.replace(plan: merged) {
            playing = merged
            queueEntryIDs = layout.ids
        } else {
            reseekQueue()
        }
    }

    private func appendToIdleOrAuditionQueue(_ subPlan: MixPlan, items: [QueuedRecording]) throws {
        if queue.isEmpty {
            var layout = QueueLayout(rate: subPlan.outputRateHz)
            try layout.append(plan: subPlan, items: items)
            queue = items; setPlan = layout.plan; resumeIndex = 0; resumeSeconds = 0
        } else if let existingSet = setPlan {
            var layout = QueueLayout(keeping: existingSet.entries, of: existingSet)
            try layout.append(plan: subPlan, items: items)
            queue.append(contentsOf: items)
            setPlan = layout.plan
        } else {
            var layout = QueueLayout(rate: subPlan.outputRateHz)
            try layout.append(plan: subPlan, items: items)
            queue.append(contentsOf: items)
            setPlan = nil
        }
    }

    /// Plays the planned set from its first track, through the queue.
    func play() { if loadPlanIntoQueue() { playQueued(0) } }

    /// Audition one file: a one-entry plan through the same player, so there is exactly one engine and one transport.
    func audition(_ asset: Asset, from seconds: Double = 0, location: Location? = nil) {
        stop()
        guard let selected = location ?? asset.locations.first(where: \.available) else {
            error = "\(asset.name) is unavailable. Locate this file in the inspector."
            return
        }
        do {
            let url = try selected.resolvedURL()
            let sr = Int(asset.sampleRate), R = 48000
            let frames = Int64(asset.duration * Double(sr))
            let entry = MixPlan.Entry(id: "e1", asset: "a1", sourceFrames: [0, frames],
                                      outputFrames: [0, Int64(asset.duration * Double(R))], rate: [[0, 1]])
            let plan = MixPlan(outputRateHz: R, endFrame: entry.outputFrames[1],
                               assets: [.init(id: "a1", path: url.path, revision: asset.audioRevision, sourceRateHz: sr)],
                               entries: [entry], transitions: [])
            names = [asset.audioRevision: asset.name]
            start(plan: plan, label: asset.name, from: seconds, adopt: false, file: url)
            if player != nil { auditioning = asset; scheduleSave() }
        } catch {
            self.error = "Cannot open \(asset.name) at \(selected.path): \(error.localizedDescription). Use Locate file to select its current location."
        }
    }

    private func start(plan: MixPlan, label: String, from seconds: Double = 0, adopt: Bool = true, file: URL? = nil, sources box: SourceURLs? = nil) {
        stop()
        nowPlaying = label
        if adopt { self.plan = plan }
        playing = plan
        let generation = playbackGeneration
        let paths = Dictionary(uniqueKeysWithValues: plan.assets.map { ($0.id, $0.path) })
        let p = MixPlayer(plan: plan) {
            if let url = box?.url($0.id) { return url }
            if let file { return file }
            return paths[$0.id].map { URL(fileURLWithPath: $0) }
        }
        p.onFinished = { [weak self] in Task { @MainActor in
            guard let self, self.playbackGeneration == generation else { return }
            self.finishedPlayback()
        } }
        p.onSourceLost = { [weak self] id, e in Task { @MainActor in
            guard let self, self.playbackGeneration == generation else { return }
            self.error = "Source lost for \(id): \(e.localizedDescription)"
        } }
        do {
            if let u = plugins.unit { p.setEffect(u) }
            p.setVolume(localVolume)
            if output.isRouting { p.setLocalMuted(output.isConnecting ? true : output.localMuted) }
            let startFrame = Int64(seconds * Double(plan.outputRateHz))
            try p.start(at: startFrame)
            let an = analyzer; an.reset()
            p.installVisualTap { l, r, n, rate in an.feed(left: l, right: r, count: n, sampleRate: rate) }
            player = p; isPlaying = true; finished = false; error = nil; position = seconds
            if output.isRouting && output.isConnecting {
                p.pause()
                waitingForReceiver = true
                output.configure(rate: p.outputRate, title: nowPlaying, bits: MixPlayer.networkTapBits)
            } else {
                waitingForReceiver = false
                attachOutput()
            }
            playingPath = file?.path
            timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 20, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
        } catch {
            p.setEffect(nil); p.stop()
            playing = nil; playingPath = nil
            self.error = error.localizedDescription
        }
    }

    /// The plan currently loaded in the player (a set, or a one-file audition).
    private(set) var playing: MixPlan?
    var playingTotal: Double { Double(playing?.endFrame ?? 0) / Double(playing?.outputRateHz ?? 48000) }

    /// Calibrated energy per second of the plan in the player, for the timeline. Empty until computed.
    private(set) var playingEnergy: [Double] = []
    private var energyBounds: (key: Int, lo: Double, hi: Double)?

    /// Recomputes `playingEnergy` for the plan now playing. It reads the stored per-second series, so it costs a
    /// database read per recording and runs off the main actor. Energy is scaled with the library's own 5th to
    /// 95th percentile, the same scale the planner and the Auto DJ sheet use. The bounds are cached against the set of
    /// audio revisions in the library, so adding, removing or replacing a recording recomputes them and nothing else does.
    func refreshEnergy(library: LibraryStore) {
        guard let plan = playing else { playingEnergy = []; return }
        let revisions = Array(Set(plan.assets.map(\.revision)))
        // Only recordings with planning analysis have a series, so finishing analysis on an existing recording changes the key.
        let everyRevision = library.assets.filter(\.hasPlanningAnalysis).map(\.audioRevision)
        let key = Set(everyRevision).hashValue
        let cached = energyBounds.flatMap { $0.key == key ? ($0.lo, $0.hi) : nil }
        let store = library.store
        Task.detached {
            func series(_ rev: String) -> EnergyProfile.Series? {
                guard let data = store.analysisDetail(revision: rev), let d = try? JSONDecoder().decode(EnergySeriesOnly.self, from: data) else { return nil }
                return .init(hop: d.series.hopSeconds, values: d.series.energy)
            }
            var b = cached
            if b == nil {
                let b2 = EnergyCalibration.bounds(series: everyRevision.compactMap { series($0)?.values })
                b = (b2.lo, b2.hi)
            }
            let bounds = b ?? (0, 1)
            var by: [String: EnergyProfile.Series] = [:]
            for r in revisions { if let s = series(r) { by[r] = s } }
            let profile = EnergyProfile.compute(plan: plan, series: by, bounds: bounds)
            await MainActor.run {
                self.energyBounds = (key, bounds.0, bounds.1)
                if self.playing == plan { self.playingEnergy = profile }
            }
        }
    }

    var hasTransport: Bool { player != nil }
    var canTogglePlayback: Bool { hasTransport || !queue.isEmpty || plan != nil || pendingAudition != nil || deck(0) != nil }

    /// What planR's button shows: its own set is playing, something else is (a hand-made queue or a single file), or
    /// nothing is. A set stays "its own" while tracks are only added to the end; removing one hands it back to the queue.
    enum SetBuilderState: Equatable { case playingSet, playingOther, idle }
    var setBuilderState: SetBuilderState {
        guard hasTransport else { return .idle }
        return setPlan != nil && auditioning == nil ? .playingSet : .playingOther
    }

    /// Adds the output seconds since the last tick to every recording sounding now, and reports a play when one has been heard long
    /// enough (`PlayCounter`). A pause moves the output by nothing and a seek by more than a tick, so neither counts as listening.
    private func countListening(position pos: Double, frame: Int64) {
        defer { lastTickPosition = pos }
        guard let last = lastTickPosition, let plan = playing else { return }
        let step = pos - last
        for entry in plan.entries where entry.outputFrames[0] <= frame && frame < entry.outputFrames[1] {
            guard let source = plan.assets.first(where: { $0.id == entry.asset }) else { continue }
            let length = Double(entry.outputFrames[1] - entry.outputFrames[0]) / Double(plan.outputRateHz)
            if let heard = playCounter.hear(entry.id, step: step, length: length) {
                onPlayed?(source.revision, Date().addingTimeInterval(-heard), heard)
            }
        }
    }

    private func tick() {
        guard let p = player else { return }
        let frame = p.currentFrame
        let rate = Double(playing?.outputRateHz ?? p.outputRate)
        let pos = Double(frame) / rate, under = p.underrunCount
        if pos != position { position = pos }
        if under != underruns { underruns = under }
        countListening(position: pos, frame: frame)
        guard let plan = playing, !queueEntryIDs.isEmpty else { return }
        if let entry = activeEntry(in: plan, at: frame), let id = queueEntryIDs[entry.id],
           let index = queue.firstIndex(where: { $0.id == id }), index != queueIndex {
            queueIndex = index; nowPlaying = queue[index].asset.name
            playingPath = plan.assets.first { $0.id == entry.asset }?.path
        }
        if Date().timeIntervalSince(lastPeriodicSave) >= 2.0 {
            lastPeriodicSave = Date()
            scheduleSave()
        }
    }

    private func activeEntry(in plan: MixPlan, at frame: Int64) -> MixPlan.Entry? {
        let active = plan.entries.filter { $0.outputFrames[0] <= frame && frame < $0.outputFrames[1] }
            .sorted { $0.outputFrames[0] < $1.outputFrames[0] }
        guard active.count >= 2 else { return active.last }
        // During a handoff the outgoing track stays "current" until the midpoint, so Next never skips one.
        let later = active[active.count - 1], earlier = active[active.count - 2]
        return frame >= (later.outputFrames[0] + earlier.outputFrames[1]) / 2 ? later : earlier
    }

    func toggle() {
        guard let p = player else {
            if let pending = pendingAudition {
                pendingAudition = nil
                audition(pending.asset, from: pending.seconds, location: pending.location)
            } else if let i = deckIndex(0) {
                let offset = resumeSeconds; resumeSeconds = 0
                playQueued(i, from: offset)
            } else if !queue.isEmpty {
                playQueued(0)
            } else {
                play()
            }
            return
        }
        if isPlaying {
            waitingForReceiver = false
            p.pause(); isPlaying = false; output.transport("pause"); scheduleSave()
        } else if output.isRouting && output.isConnecting {
            waitingForReceiver = true; isPlaying = true; scheduleSave()
        } else {
            p.resume(); isPlaying = true; output.transport("resume"); scheduleSave()
        }
    }

    /// The player drained its plan. Tear the transport down so Play, Next and queue edits act on the
    /// queue again, then continue with the first queued track the finished plan did not include.
    private func finishedPlayback() {
        let next = queueIndex.map { $0 + 1 } ?? resumeIndex
        stop()
        resumeIndex = min(next, queue.count)
        finished = true
        scheduleSave()
        if resumeIndex < queue.count { playQueued(resumeIndex) }
    }

    func seek(toSeconds s: Double) {
        guard let p = player, let plan = playing else { return }
        let frame = Int64(s * Double(plan.outputRateHz))
        do { try p.seek(to: frame) } catch { self.error = "Cannot seek: \(error.localizedDescription)" }
        position = s
        output.seek(s)
        scheduleSave()
    }

    /// Moves the start position of a paused/restored track before pressing Play.
    func seekReady(toSeconds s: Double) {
        if let pending = pendingAudition {
            pendingAudition?.seconds = min(max(0, s), max(0, pending.asset.duration - 0.1))
            scheduleSave()
        } else if let i = deckIndex(0) {
            resumeSeconds = min(max(0, s), max(0, queue[i].asset.duration - 0.1))
            scheduleSave()
        }
    }

    /// Seeks inside the track on air. `seconds` is a position in that recording, as its deck shows it.
    func seekInCurrent(_ seconds: Double) {
        guard hasTransport else { seekReady(toSeconds: seconds); return }
        guard let plan = playing, let i = queueIndex, queue.indices.contains(i),
              let entry = plan.entries.first(where: { queueEntryIDs[$0.id] == queue[i].id }) else { return seek(toSeconds: seconds) }
        let R = Double(plan.outputRateHz)
        let sr = plan.assets.first { $0.id == entry.asset }.map { Double($0.sourceRateHz) } ?? R
        let t = Double(entry.outputFrames[0]) / R + max(0, seconds - Double(entry.sourceFrames[0]) / sr) / (entry.rate.first?[1] ?? 1)
        seek(toSeconds: min(t, Double(entry.outputFrames[1]) / R - 0.05))
    }

    /// Scans the active timeline forward or backward by `delta` seconds, matching `NowPlayingTimelineView`.
    func scanTimeline(by delta: Double) {
        if !hasTransport {
            guard let ready = deck(0) else { return }
            seekReady(toSeconds: min(max(0, ready.elapsed + delta), max(0, ready.asset.duration - 0.1)))
            return
        }
        if setTimeline != nil || deck(0)?.live != true {
            guard playingTotal > 0 else { return }
            seek(toSeconds: min(max(0, position + delta), max(0, playingTotal - 0.1)))
        } else if let onAir = deck(0) {
            seekInCurrent(min(max(0, onAir.elapsed + delta), max(0, onAir.asset.duration - 0.1)))
        }
    }

    /// How the next track comes in: the planned technique and blend length, read from the running plan.
    func handoffIntoNext() -> (technique: String, seconds: Double)? {
        guard let plan = playing, let i = queueIndex, queue.indices.contains(i + 1),
              let entry = plan.entries.first(where: { queueEntryIDs[$0.id] == queue[i + 1].id }) else { return nil }
        guard let t = plan.transitions.first(where: { $0.to == entry.id }) else { return ("cleanHandoff", 0) }
        return (t.technique ?? "segue", Double(t.outputFrames[1] - t.outputFrames[0]) / Double(plan.outputRateHz))
    }

    /// Moves queue tracks forward or backward whether transport is active or paused/idle.
    func stepQueue(forward: Bool) {
        if hasTransport {
            forward ? skip() : previous()
            return
        }
        guard !queue.isEmpty else { return }
        pendingAudition = nil
        let cur = resumeIndex < queue.count ? resumeIndex : 0
        if forward {
            if cur + 1 < queue.count { resumeIndex = cur + 1; resumeSeconds = 0; scheduleSave() }
        } else if resumeSeconds > 3 {
            resumeSeconds = 0; scheduleSave()
        } else if cur > 0 {
            resumeIndex = cur - 1; resumeSeconds = 0; scheduleSave()
        }
    }

    /// Next: the track on the Next deck, from its beginning. With nothing playing from the queue, this starts it.
    func skip() {
        let next = queueIndex.map { $0 + 1 } ?? deckIndex(1)
        if let next, queue.indices.contains(next) { playQueued(next) }
    }

    func stop() {
        playbackGeneration &+= 1
        waitingForReceiver = false
        timer?.invalidate(); timer = nil
        player?.stopNetworkTap()
        player?.removeVisualTap(); player?.setEffect(nil); player?.stop(); player = nil
        isPlaying = false; position = 0
        playing = nil; playingPath = nil; playingEnergy = []
        playCounter.reset(); lastTickPosition = nil
        if let i = queueIndex { resumeIndex = i }
        resumeSeconds = 0; pendingAudition = nil
        queueEntryIDs.removeAll(); queueIndex = nil; sources = nil; auditioning = nil
        scheduleSave()
    }

    func setMuted(_ m: Bool) { player?.setLocalMuted(m) }

    // MARK: State persistence

    func bindPersistence(directory: URL?) {
        persistenceDirectory = directory
    }

    func snapshot() -> SessionSnapshot {
        let items = queue.map {
            SessionSnapshot.Item(id: $0.id, assetID: $0.asset.id, audioRevision: $0.asset.audioRevision, locationPath: $0.location.path)
        }
        let activeIndex = min(queueIndex ?? resumeIndex, queue.count)
        let activeSeconds = queueIndex != nil ? (deck(0)?.elapsed ?? 0) : resumeSeconds
        let queueIDSet = Set(queue.map { $0.id.uuidString })
        let validPlan = setPlan.flatMap { p in p.entries.allSatisfy { queueIDSet.contains($0.id) } ? p : nil }
        let single = auditioning.map { ($0.id, $0.audioRevision, playingPath, min(position, $0.duration)) }
            ?? pendingAudition.map { ($0.asset.id, $0.asset.audioRevision, $0.location.path, $0.seconds) }
        return SessionSnapshot(
            queue: items, setPlan: validPlan, autoBuiltIDs: autoBuiltIDs,
            resumeIndex: activeIndex, resumeSeconds: max(0, activeSeconds),
            auditionAssetID: single?.0, auditionRevision: single?.1,
            auditionLocationPath: single?.2, auditionSeconds: max(0, single?.3 ?? 0),
            selectedLibrary: selectedLibrary, localVolume: localVolume,
            spec: spec, describeText: describeText
        )
    }

    func saveStateNow() {
        guard let dir = persistenceDirectory else { return }
        let snap = snapshot()
        saveQueue.sync { SessionPersistence.save(snap, to: dir) }
    }

    func scheduleSave() {
        guard !isRestoring, let dir = persistenceDirectory else { return }
        let snap = snapshot()
        saveQueue.async { SessionPersistence.save(snap, to: dir) }
    }

    func restoreState(library: LibraryStore) {
        guard let dir = persistenceDirectory, let snap = SessionPersistence.load(from: dir) else { return }
        isRestoring = true
        defer { isRestoring = false }
        localVolume = min(max(snap.localVolume, 0), 1)
        spec = snap.spec
        describeText = snap.describeText
        if let libID = snap.selectedLibrary, library.library(libID) != nil { selectedLibrary = libID }
        let byID = Dictionary(library.assets.filter(\.isAvailable).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let byRev = Dictionary(library.assets.filter(\.isAvailable).map { ($0.audioRevision, $0) }, uniquingKeysWith: { a, _ in a })
        var resolved: [QueuedRecording] = [], indexMap: [Int: Int] = [:]
        for (oldIndex, item) in snap.queue.enumerated() {
            guard let (asset, loc) = resolveAsset(id: item.assetID, revision: item.audioRevision, preferredPath: item.locationPath, byID: byID, byRev: byRev) else { continue }
            indexMap[oldIndex] = resolved.count
            resolved.append(QueuedRecording(id: item.id, asset: asset, location: loc))
        }
        queue = resolved
        setPlan = (resolved.count == snap.queue.count) ? snap.setPlan : nil
        autoBuiltIDs = (resolved.map(\.id) == snap.autoBuiltIDs) ? snap.autoBuiltIDs : nil
        applyRestoredCursor(snap, resolved: resolved, indexMap: indexMap)
        if let (asset, loc) = resolveAsset(id: snap.auditionAssetID, revision: snap.auditionRevision, preferredPath: snap.auditionLocationPath, byID: byID, byRev: byRev) {
            pendingAudition = (asset, loc, min(max(0, snap.auditionSeconds), max(0, asset.duration - 0.5)))
        }
    }

    private func applyRestoredCursor(_ snap: SessionSnapshot, resolved: [QueuedRecording], indexMap: [Int: Int]) {
        if snap.resumeIndex == snap.queue.count {
            resumeIndex = resolved.count; resumeSeconds = 0
        } else if let mapped = indexMap[snap.resumeIndex] {
            resumeIndex = mapped
            resumeSeconds = min(max(0, snap.resumeSeconds), max(0, resolved[mapped].asset.duration - 0.5))
        } else {
            resumeIndex = (snap.resumeIndex + 1..<snap.queue.count).compactMap { indexMap[$0] }.first ?? resolved.count
            resumeSeconds = 0
        }
    }

    private func resolveAsset(id: UUID?, revision: String?, preferredPath: String?,
                              byID: [UUID: Asset], byRev: [String: Asset]) -> (Asset, Location)? {
        let asset = id.flatMap { byID[$0] } ?? revision.flatMap { byRev[$0] }
        guard let asset else { return nil }
        guard let loc = preferredPath.flatMap({ p in asset.locations.first { $0.path == p && $0.available } })
                ?? asset.locations.first(where: \.available) else { return nil }
        return (asset, loc)
    }

    // MARK: Saved sets

    /// One line of the Sets menu. The line (date, tracks, length, style) is stored as the row's name, so listing the menu never
    /// decodes a plan.
    struct SavedSet: Identifiable, Equatable {
        let id: UUID
        let name: String
        let created: Date
    }

    /// What is stored for a set: the plan, and the cues and words that produced it, so opening it shows the same designer.
    private struct SavedSetFile: Codable {
        var version = 1
        var plan: MixPlan
        var spec: SetSpec
        var request: String
        var notes: PlanDiagnostics
        var isManualPlaylist: Bool? = nil
    }

    private(set) var savedSets: [SavedSet] = []
    private(set) var lastSavedQueueSignature: String?

    var currentQueueSignature: String {
        queue.map(\.asset.audioRevision).joined(separator: ",")
    }

    var isCurrentQueueSaved: Bool {
        !queue.isEmpty && lastSavedQueueSignature == currentQueueSignature
    }

    func refreshSavedSets(library: LibraryStore) {
        let rows = (try? library.store.loadPlans()) ?? []
        savedSets = rows.map { SavedSet(id: $0.id, name: $0.name, created: $0.created) }
    }

    /// Maximum character length for a saved set name so double-clicking to edit inline always keeps the red cursor visible inside the dropdown.
    static let maxSavedSetNameLength = 36

    static func clampSavedSetName(_ raw: String) -> String {
        let collapsed = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard collapsed.count > maxSavedSetNameLength else { return collapsed }
        return String(collapsed.prefix(maxSavedSetNameLength)).trimmingCharacters(in: .whitespaces)
    }

    /// Saves the current `plan` into Set History if its track sequence is unique; if an identical sequence already exists,
    /// refreshes its timestamp while preserving any custom name the listener gave it. Called when clicking Play set.
    @discardableResult
    func saveCurrentSetIfUnique(library: LibraryStore) -> UUID? {
        guard let plan else { return nil }
        let diagnostics = diagnostics ?? PlanDiagnostics(achievedSeconds: total, requestedSeconds: total, meanEnergyError: 0, unmet: [], infeasible: nil, alternatives: [])
        let file = SavedSetFile(plan: plan, spec: spec, request: describeText, notes: diagnostics)
        guard let json = try? JSONEncoder().encode(file) else { error = "Could not save this set."; return nil }
        let sig = Self.planSignature(plan)
        let existing = (try? library.store.loadPlans()) ?? []
        if let match = existing.first(where: { row in
            guard let decoded = try? JSONDecoder().decode(SavedSetFile.self, from: row.json) else { return false }
            return Self.planSignature(decoded.plan) == sig
        }) {
            let cleanExisting = Self.clampSavedSetName(match.name)
            try? library.store.savePlan(id: match.id, name: cleanExisting, json: json)
            if sig == currentQueueSignature { lastSavedQueueSignature = sig }
            refreshSavedSets(library: library)
            return match.id
        }
        let achievedSecs = diagnostics.achievedSeconds > 0 ? diagnostics.achievedSeconds : total
        let minutes = max(1, Int((achievedSecs / 60).rounded()))
        let suffix = " · \(plan.entries.count)t · \(minutes)m"
        let budget = max(10, Self.maxSavedSetNameLength - suffix.count)
        let trimmedPrompt = describeText.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseRaw = !trimmedPrompt.isEmpty ? trimmedPrompt : spec.summary
        let base = String(baseRaw.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(budget)).trimmingCharacters(in: .whitespaces)
        let name = Self.clampSavedSetName((base.isEmpty ? "Mix" : base) + suffix)
        let newID = UUID()
        do { try library.store.savePlan(id: newID, name: name, json: json) } catch { self.error = "Could not save this set: \(error.localizedDescription)"; return nil }
        if sig == currentQueueSignature { lastSavedQueueSignature = sig }
        refreshSavedSets(library: library)
        return newID
    }

    /// Saves the current play queue (manual or planned) into saved playlists.
    /// Identical track sequences refresh their timestamp while keeping any custom name.
    @discardableResult
    func saveCurrentQueue(library: LibraryStore) -> UUID? {
        guard !queue.isEmpty else { return nil }
        let sig = currentQueueSignature
        if let setPlan, plan != nil, Self.planSignature(setPlan) == sig {
            let saved = saveCurrentSetIfUnique(library: library)
            if saved != nil { lastSavedQueueSignature = sig }
            return saved
        }
        var layout = QueueLayout(rate: 48000)
        do {
            try layout.append(queue[...])
        } catch {
            self.error = "Could not save this playlist: \(error.localizedDescription)"
            return nil
        }
        guard let builtPlan = layout.plan else {
            self.error = "Could not save this playlist."
            return nil
        }
        let achievedSecs = Double(builtPlan.endFrame) / Double(max(builtPlan.outputRateHz, 1))
        let notes = PlanDiagnostics(achievedSeconds: achievedSecs, requestedSeconds: achievedSecs, meanEnergyError: 0, unmet: [], infeasible: nil, alternatives: [])
        let file = SavedSetFile(plan: builtPlan, spec: SetSpec(), request: "", notes: notes, isManualPlaylist: true)
        guard let json = try? JSONEncoder().encode(file) else {
            self.error = "Could not save this playlist."
            return nil
        }
        let existing = (try? library.store.loadPlans()) ?? []
        if let match = existing.first(where: { row in
            guard let decoded = try? JSONDecoder().decode(SavedSetFile.self, from: row.json) else { return false }
            return Self.planSignature(decoded.plan) == sig
        }) {
            let cleanExisting = Self.clampSavedSetName(match.name)
            try? library.store.savePlan(id: match.id, name: cleanExisting, json: json)
            lastSavedQueueSignature = sig
            refreshSavedSets(library: library)
            return match.id
        }
        let minutes = max(1, Int((achievedSecs / 60).rounded()))
        let suffix = " · \(queue.count)t · \(minutes)m"
        let budget = max(10, Self.maxSavedSetNameLength - suffix.count)
        let firstTitle = queue.first?.asset.name.split(whereSeparator: \.isWhitespace).joined(separator: " ") ?? "Playlist"
        let base = String(firstTitle.prefix(budget)).trimmingCharacters(in: .whitespaces)
        let name = Self.clampSavedSetName((base.isEmpty ? "Playlist" : base) + suffix)
        let newID = UUID()
        do {
            try library.store.savePlan(id: newID, name: name, json: json)
        } catch {
            self.error = "Could not save this playlist: \(error.localizedDescription)"
            return nil
        }
        lastSavedQueueSignature = sig
        refreshSavedSets(library: library)
        return newID
    }

    private static func planSignature(_ plan: MixPlan) -> String {
        let revByID = Dictionary(plan.assets.map { ($0.id, $0.revision) }, uniquingKeysWith: { a, _ in a })
        return plan.entries.map { revByID[$0.asset] ?? $0.asset }.joined(separator: ",")
    }

    /// Saves the current set to history (if unique) and starts playing it (optionally from `startingAt`).
    func commitAndPlaySet(library: LibraryStore, startingAt index: Int? = nil) {
        _ = saveCurrentSetIfUnique(library: library)
        if let index {
            if loadPlanIntoQueue() { playQueued(index) }
        } else {
            play()
        }
    }

    /// Saves the current set to history (if unique) and appends it after current playback.
    @discardableResult
    func commitQueueAfter(library: LibraryStore, startingAt index: Int = 0) -> Bool {
        _ = saveCurrentSetIfUnique(library: library)
        return queuePlanAfter(startingAt: index)
    }

    /// Renames a saved set inline (clamped to `maxSavedSetNameLength` and persisted in SQLite `mix_plan`).
    func renameSavedSet(_ id: UUID, to newName: String, library: LibraryStore) {
        let clamped = Self.clampSavedSetName(newName)
        guard !clamped.isEmpty else { return }
        do { try library.store.renamePlan(id: id, name: clamped) } catch { self.error = "Could not rename this set: \(error.localizedDescription)" }
        refreshSavedSets(library: library)
    }

    /// Puts a saved set back: its cues into the designer and, when idle or `replacePlaying` is true, its tracks into the queue.
    /// While playback is active and `replacePlaying` is false, opens the set in the designer without interrupting playback.
    @discardableResult
    func loadSavedSet(_ id: UUID, library: LibraryStore, replacePlaying: Bool = false) -> Bool {
        guard let file = decodeSavedSet(id, library: library) else { return false }
        let isManual = file.isManualPlaylist == true
        if !isManual {
            spec = file.spec; describeText = file.request
            lastDescribedText = file.request.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        plan = file.plan; diagnostics = file.notes; error = nil
        if (!hasTransport && !isDesignerOpen) || replacePlaying {
            guard loadPlanIntoQueue() else { return false }
            autoBuiltIDs = isManual ? nil : queue.map(\.id)
            lastSavedQueueSignature = currentQueueSignature
        } else {
            planInQueue = false
        }
        return true
    }

    /// Loads a saved set and queues its tracks after whatever is currently playing or queued.
    @discardableResult
    func queueSavedSetAfter(_ id: UUID, library: LibraryStore) -> Bool {
        guard let file = decodeSavedSet(id, library: library) else { return false }
        spec = file.spec; describeText = file.request
        lastDescribedText = file.request.trimmingCharacters(in: .whitespacesAndNewlines)
        plan = file.plan; diagnostics = file.notes; error = nil
        return queuePlanAfter()
    }

    private func decodeSavedSet(_ id: UUID, library: LibraryStore) -> SavedSetFile? {
        guard !planning else { error = "Wait for planning to finish before opening a set."; return nil }
        guard let row = ((try? library.store.loadPlans()) ?? []).first(where: { $0.id == id }),
              let file = try? JSONDecoder().decode(SavedSetFile.self, from: row.json) else {
            error = "That saved set could not be read."; return nil
        }
        let wanted = Set(file.plan.assets.map(\.revision))
        var found: [String: Asset] = [:]
        for asset in library.assets where asset.isAvailable && wanted.contains(asset.audioRevision) && found[asset.audioRevision] == nil {
            found[asset.audioRevision] = asset
        }
        let missing = file.plan.assets.filter { found[$0.revision] == nil }
        guard missing.isEmpty else {
            let names = missing.prefix(3).map { URL(fileURLWithPath: $0.path).deletingPathExtension().lastPathComponent }.joined(separator: ", ")
            error = "Cannot open this set: \(missing.count) recording\(missing.count == 1 ? " is" : "s are") not in the library or unavailable (\(names)\(missing.count > 3 ? ", …" : ""))."
            return nil
        }
        // The same tracks the build calibrated over (the scoped library plus this set's own), so the energy curve matches the built one.
        var seenRevisions = Set<String>(), forTracks: [Asset] = []
        for asset in library.assets(in: selectedLibrary).filter(\.isAvailable) + Array(found.values) where seenRevisions.insert(asset.audioRevision).inserted {
            forTracks.append(asset)
        }
        _ = planningTracks(for: forTracks, library: library)
        return file
    }

    func deleteSavedSet(_ id: UUID, library: LibraryStore) {
        do { try library.store.deletePlan(id) } catch { self.error = "Could not delete this set: \(error.localizedDescription)" }
        refreshSavedSets(library: library)
    }

    // MARK: export

    func export(library: LibraryStore, mode: Exporter.Mode, to dest: URL) -> String {
        guard let plan else { return "No plan" }
        guard let items = Exporter.items(for: plan, assets: library.assets) else { return "Asset missing from library" }
        do {
            let o = try Exporter.export(items: items, plan: plan, mode: mode, name: "mpR Set \(Date().formatted(date: .numeric, time: .omitted))", destination: dest)
            return "Exported \(o.copied) files to \(o.folder.path)"
        } catch { return error.localizedDescription }
    }

    func exportAsync(library: LibraryStore, mode: Exporter.Mode, to dest: URL) async -> String {
        guard let plan else { return "No plan" }
        guard let items = Exporter.items(for: plan, assets: library.assets) else { return "Asset missing from library" }
        let exportName = "mpR Set \(Date().formatted(date: .numeric, time: .omitted))"
        return await Task.detached(priority: .userInitiated) {
            do {
                let o = try Exporter.export(items: items, plan: plan, mode: mode, name: exportName, destination: dest)
                return "Exported \(o.copied) files to \(o.folder.path)"
            } catch { return error.localizedDescription }
        }.value
    }
}

/// Just the per-second energy of an analysis detail row. Decoding only this skips building the beat, cue and passage arrays.
private struct EnergySeriesOnly: Decodable {
    struct Series: Decodable { var hopSeconds: Double; var energy: [Double] }
    var series: Series
}
