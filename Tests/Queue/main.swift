import Foundation
import AVFoundation
setvbuf(stdout, nil, _IOLBF, 0)
var failures = 0
func check(_ c: Bool, _ m: String) { if !c { print("  FAIL: \(m)"); failures += 1 } else { print("  ok: \(m)") } }

let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mpr-queue-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
func tone(_ name: String, _ hz: Double, _ secs: Double) -> Asset {
    let url = dir.appendingPathComponent(name)
    do {   // the writer must be released (flushed) before the file is probed
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let f = try! AVAudioFile(forWriting: url, settings: fmt.settings)
        let n = Int(secs * 48000); let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n))!; b.frameLength = AVAudioFrameCount(n)
        for i in 0..<n { let v = Float(0.1 * sin(2 * Double.pi * hz * Double(i) / 48000)); b.floatChannelData![0][i] = v; b.floatChannelData![1][i] = v }
        try! f.write(from: b)
    }
    return try! Indexer.probe(url)
}
@MainActor func pump(_ s: TimeInterval) async { try? await Task.sleep(for: .seconds(s)) }

@MainActor func run() async {
    let a = tone("a.wav", 220, 20), b = tone("b.wav", 330, 20), c = tone("c.wav", 440, 20), d = tone("d.wav", 550, 20)
    let s = SessionModel()
    s.setMuted(true)
    s.enqueue(a); s.enqueue(b); s.enqueue(c)
    check(!s.hasTransport && s.canGoNext, "queue of 3, nothing playing, Next is available")
    s.revealInLibrary(a.id)
    let firstReveal = s.revealRequest
    s.revealInLibrary(a.id)
    check(firstReveal?.assetID == a.id && s.revealRequest?.assetID == a.id && s.revealRequest != firstReveal,
          "showing the same recording in the Library twice is two requests, so the Library scrolls to it again")
    check(s.setBuilderState == .idle, "DJ Spark is orange (idle) while nothing is playing")
    s.toggle(); s.setMuted(true)
    check(s.hasTransport && s.queueIndex == 0 && s.nowPlaying == "a", "Play starts the first queued track")
    check(s.setBuilderState == .playingOther, "DJ Spark is red while a hand-made queue plays: something is playing, but not its set")
    await pump(1.5)
    print("  after 1.9 s of play: position=\(s.position) isPlaying=\(s.isPlaying) underruns=\(s.underruns) err=\(s.error ?? "none")")
    check(s.position > 1.0, "the playhead advances with the audio clock (position \(String(format: "%.2f", s.position)) s)")
    check(s.deck(0)?.asset.name == "a" && s.deck(1)?.asset.name == "b", "Deck A shows the current track, Deck B the next one")
    let marksBefore = s.setTimeline?.map(\.start), totalBefore = s.playingTotal, playGen = s.playbackGeneration
    check(marksBefore?.count == 3, "the timeline holds all three queued tracks while the first plays")
    s.skip(); s.setMuted(true); await pump(0.4)
    check(s.playbackGeneration == playGen, "Next seeks in place without restarting the player or stream")
    check(s.queueIndex == 1 && s.nowPlaying == "b" && s.deck(0)?.asset.name == "b" && s.deck(1)?.asset.name == "c", "Next advances to track 2; decks follow")
    check((s.deck(0)?.elapsed ?? 99) < 1.5, "Next starts the new track from its beginning (\(String(format: "%.2f", s.deck(0)?.elapsed ?? -1)) s into it)")
    check(s.setTimeline?.map(\.start) == marksBefore && abs(s.playingTotal - totalBefore) < 0.001,
          "Next keeps the timeline: the same three track starts and the same total, not a new plan from the chosen track")
    check(abs(s.position - (marksBefore?[1] ?? -99)) < 1.5, "Next moves the playhead to track 2's mark on that timeline (position \(String(format: "%.2f", s.position)) s, mark \(String(format: "%.2f", marksBefore?[1] ?? -1)) s)")
    s.skip(); s.setMuted(true); await pump(0.4)
    check(s.queueIndex == 2 && s.nowPlaying == "c" && s.deck(1) == nil, "Next reaches the last track; Deck B is empty")
    check(!s.canGoNext, "Next is disabled on the last track")
    s.skip(); await pump(0.2)
    check(s.queueIndex == 2, "Next on the last track does nothing")
    s.previous(); s.setMuted(true); await pump(0.4)
    check(s.playbackGeneration == playGen && s.queueIndex == 1 && s.nowPlaying == "b", "Back within 3 s goes to the previous track in place")
    await pump(3.4)
    s.previous(); s.setMuted(true); await pump(0.4)
    check(s.queueIndex == 1 && (s.deck(0)?.elapsed ?? 99) < 1.5, "Back after 3 s restarts the current track")
    let generation = s.playbackGeneration, underrunsBefore = s.underruns
    s.enqueue(d); await pump(0.4)
    check(s.queue.count == 4 && s.queueIndex == 1 && s.nowPlaying == "b" && s.deck(1)?.asset.name == "c", "Adding while playing keeps the current track and position")
    check(s.playbackGeneration == generation, "Adding a track edits the running plan in place: no stop, no restart, no gap")
    let cid = s.queue[2].id
    s.removeQueued(cid); await pump(0.4)
    check(s.queue.map(\.asset.name) == ["a", "b", "d"] && s.deck(1)?.asset.name == "d", "Removing the next track makes the one after it next")
    check(s.playbackGeneration == generation, "Removing an upcoming track also edits the running plan in place")
    check(s.underruns == underrunsBefore, "no audio underruns while the queue was edited (\(s.underruns - underrunsBefore))")
    s.skip(); s.setMuted(true); await pump(0.4)
    check(s.nowPlaying == "d", "Next after a removal plays the right track (the removed one is gone)")
    // The Library colours and numbers recordings from the queue's own state.
    let m1 = s.queueMarks()
    check(m1[a.id]?.state == .played && m1[a.id]?.index == 0 && m1[d.id]?.state == .onAir && m1[d.id]?.index == 2, "queue marks: played tracks are played, the one on air is on air, with their queue positions")
    s.enqueue(a); s.enqueue(c)
    let m2 = s.queueMarks()
    check(m2[a.id]?.index == 0 && m2[c.id]?.state == .queued && m2[b.id]?.state == .played, "queue marks: a repeated recording keeps its first position; later tracks are queued")
    check(s.queueMarks()[Asset.ID()] == nil, "queue marks: a recording that is not queued has no mark")
    // Removing the On Air track stops playback and removes it from the queue.
    let beforeRemoveOnAir = s.queue.count
    s.removeOnAir(); await pump(0.2)
    check(!s.hasTransport && !s.isPlaying && s.queue.count == beforeRemoveOnAir - 1,
          "removing the On Air track stops playback and removes it from the queue")
    // Reordering upcoming tracks idle & saving/listing manual playlists via saveCurrentQueue.
    let idleOrderBefore = s.queue.map(\.asset.id)
    if s.queue.count >= 2 {
        let lastIdx = s.queue.count - 1
        s.moveQueued(from: lastIdx, to: 0)
        check(s.queue.first?.asset.id == idleOrderBefore[lastIdx], "moveQueued reorders queued tracks while idle")
    }
    let testLibDir = dir.appendingPathComponent("playlist-save-lib")
    let seedStore = try! Store(directory: testLibDir)
    for asset in [a, b, c, d] { try! seedStore.upsert(asset) }
    let testLib = LibraryStore(directory: testLibDir)
    check(!s.isCurrentQueueSaved, "unsaved manual queue reports isCurrentQueueSaved == false")
    let savedPlaylistID = s.saveCurrentQueue(library: testLib)
    check(savedPlaylistID != nil && s.isCurrentQueueSaved && s.savedSets.count == 1,
          "saveCurrentQueue persists the queue into saved playlists and flips isCurrentQueueSaved")
    let savedDuplicateID = s.saveCurrentQueue(library: testLib)
    check(savedDuplicateID == savedPlaylistID && s.savedSets.count == 1,
          "saving an identical queue again deduplicates instead of creating a duplicate playlist")
    s.enqueue(b)
    check(!s.isCurrentQueueSaved, "editing the queue marks it unsaved again")
    if let savedPlaylistID {
        check(s.loadSavedSet(savedPlaylistID, library: testLib) && s.isCurrentQueueSaved,
              "loading a saved manual playlist restores its tracks and marks it saved")
    }
    s.clearQueue()
    s.stop()
    check(!s.hasTransport && s.queueIndex == nil, "Stop clears the transport")
    check(s.setBuilderState == .idle, "DJ Spark is back to idle (orange) after Stop")
    // Trashing the On Air track while playing a queue immediately plays the next surviving track.
    s.enqueue(a); s.enqueue(b); s.enqueue(c); s.enqueue(d)
    s.toggle(); s.setMuted(true); await pump(0.4)
    s.handleDeletedAssets([a.id]); s.setMuted(true); await pump(0.4)
    check(s.hasTransport && s.isPlaying && s.queueIndex == 0 && s.nowPlaying == "b",
          "trashing On Air track while playing advances playback to the next track (now \(s.nowPlaying))")
    s.handleDeletedAssets([b.id, c.id]); s.setMuted(true); await pump(0.4)
    check(s.hasTransport && s.isPlaying && s.queueIndex == 0 && s.nowPlaying == "d",
          "trashing On Air and Next together advances playback to the surviving track (now \(s.nowPlaying))")
    s.handleDeletedAssets([d.id]); await pump(0.2)
    check(!s.hasTransport && !s.isPlaying && s.queue.isEmpty,
          "trashing the last remaining track stops playback cleanly")
    // Reported bug: a file played from the Library, tracks queued while it plays, then it ends.
    let s1 = tone("s1.wav", 300, 1.5), s2 = tone("s2.wav", 400, 1.5), s3 = tone("s3.wav", 500, 1.5), s4 = tone("s4.wav", 600, 1.5)
    let q = SessionModel(); q.localVolume = 0
    q.audition(s1)
    q.enqueue(s2); q.enqueue(s3)
    check(q.setBuilderState == .playingOther, "DJ Spark is red while a single file plays")
    check(q.deck(0)?.asset.name == "s1" && q.deck(1)?.asset.name == "s2" && q.canGoNext, "while a single file plays it is On Air, the first queued track is Next, and Next is enabled")
    await pump(2.1)
    check(q.hasTransport && q.queueIndex == 0 && q.nowPlaying == "s2", "when the single file ends, the queue starts by itself (now \(q.nowPlaying), index \(q.queueIndex.map(String.init) ?? "nil"))")
    await pump(3.0)
    check(!q.hasTransport && q.finished, "the queue plays to its end and stops")
    q.enqueue(s4)
    check(q.deck(0)?.asset.name == "s4" && q.deck(1) == nil, "a track added after the queue ran out is ready on deck A")
    q.toggle(); q.localVolume = 0; await pump(0.3)
    check(q.hasTransport && q.nowPlaying == "s4", "Play starts the newly added track, not the start of the old queue")
    q.stop()
    check(q.deck(0)?.asset.name == "s4", "Stop keeps the stopped track ready, so Play resumes there")
    // Auto DJ: one button. It needs a length, or a queue to take the length from, and it will not run over playback.
    let lib = LibraryStore(directory: dir.appendingPathComponent("lib"))
    let plan = SessionModel()
    check(!plan.canAutoDJ && plan.autoDJBlocker?.contains("length") == true, "no length and an empty queue: Auto DJ is blocked with a stated reason")
    plan.spec.lengthMinutes = 1
    check(plan.canAutoDJ && plan.lengthSeconds == 60, "a typed length makes Auto DJ possible with an empty queue")
    plan.spec.lengthMinutes = nil
    plan.enqueue(a); plan.enqueue(b)
    check(plan.canAutoDJ && abs((plan.lengthSeconds ?? 0) - max(60, a.duration + b.duration - 12)) < 1, "no length typed: the set is as long as the queue (never under 60 s)")
    plan.spec.lengthMinutes = 5
    check(plan.lengthSeconds == 300, "a typed length wins over the queue's length")
    // A track earlier in the queue whose file has gone (moved, or on a drive that is off) must not stop Next: the plan now
    // holds the whole queue, but only the tracks from the chosen one on need their files.
    let gone = tone("gone.wav", 660, 20)
    let skipper = SessionModel()
    skipper.setMuted(true)
    skipper.enqueue(gone); skipper.enqueue(a); skipper.enqueue(b)
    try? FileManager.default.removeItem(at: dir.appendingPathComponent("gone.wav"))
    check((try? skipper.queue[0].location.resolvedURL()) == nil,
          "precondition: the deleted track's file no longer resolves, so this test really exercises the missing-file path")
    skipper.playQueued(1); skipper.setMuted(true); await pump(0.5)
    check(skipper.queueIndex == 1 && skipper.nowPlaying == "a" && skipper.error == nil,
          "playing past a track whose file is gone works (error: \(skipper.error ?? "none"))")
    skipper.skip(); skipper.setMuted(true); await pump(0.5)
    check(skipper.queueIndex == 2 && skipper.nowPlaying == "b" && skipper.error == nil,
          "Next past a track whose file is gone still advances, with no error (error: \(skipper.error ?? "none"))")
    skipper.stop()
    _ = lib

    // State persistence across restarts: queue items, active track, and playback offset survive relaunch.
    let persistDir = dir.appendingPathComponent("persist")
    let persistLib = LibraryStore(directory: persistDir)
    for asset in [a, b, c] { try! persistLib.store.upsert(asset) }
    do {
        let reopenedLib = LibraryStore(directory: persistDir)
        let savedSession = SessionModel()
        savedSession.bindPersistence(directory: persistDir)
        savedSession.localVolume = 0
        savedSession.enqueue(a); savedSession.enqueue(b); savedSession.enqueue(c)
        let savedIDs = savedSession.queue.map(\.id)
        savedSession.playQueued(1, from: 3.5)
        savedSession.setMuted(true)
        await pump(0.3)
        savedSession.saveStateNow()
        let shiftDir = dir.appendingPathComponent("shift")
        SessionPersistence.save(savedSession.snapshot(), to: shiftDir)
        savedSession.bindPersistence(directory: nil)
        savedSession.stop()

        let restored = SessionModel()
        restored.bindPersistence(directory: persistDir)
        restored.restoreState(library: reopenedLib)
        check(!restored.hasTransport && !restored.isPlaying, "restored session starts paused without auto-playing audio")
        check(restored.queue.map(\.id) == savedIDs && restored.resumeIndex == 1,
              "restored queue keeps order, item IDs, and track index (\(restored.resumeIndex))")
        check(restored.deck(0)?.asset.id == b.id && restored.deck(1)?.asset.id == c.id,
              "restored decks show the exact paused track on air and next track")
        check(abs((restored.deck(0)?.elapsed ?? 0) - 3.5) < 0.8,
              "restored playback offset preserves position (\(String(format: "%.2f", restored.deck(0)?.elapsed ?? -1)) s)")
        restored.localVolume = 0
        restored.toggle(); restored.setMuted(true)
        await pump(0.25)
        check(restored.hasTransport && restored.queueIndex == 1 && (restored.deck(0)?.elapsed ?? 0) > 3.0,
              "pressing Play resumes from the saved offset instead of restarting at 0:00 (\(String(format: "%.2f", restored.deck(0)?.elapsed ?? -1)) s)")
        restored.stop()

        // Missing track resilience: if track 0 is gone before restart, resumeIndex shifts cleanly to keep track b.
        try! persistLib.store.deleteAssets([a.id])
        let trimmedLib = LibraryStore(directory: persistDir)
        let shifted = SessionModel()
        shifted.bindPersistence(directory: shiftDir)
        shifted.restoreState(library: trimmedLib)
        check(shifted.queue.map(\.asset.id) == [b.id, c.id] && shifted.resumeIndex == 0 && abs(shifted.resumeSeconds - 3.5) < 0.8,
              "missing earlier track shifts resumeIndex cleanly to keep the paused track and timestamp")

        // Single-file audition state also persists and resumes cleanly.
        let singleSaver = SessionModel()
        singleSaver.bindPersistence(directory: persistDir)
        singleSaver.audition(c, from: 4.0)
        singleSaver.setMuted(true)
        await pump(0.25)
        singleSaver.saveStateNow()
        singleSaver.bindPersistence(directory: nil)
        singleSaver.stop()

        let singleRestored = SessionModel()
        singleRestored.bindPersistence(directory: persistDir)
        singleRestored.restoreState(library: trimmedLib)
        check(!singleRestored.hasTransport && singleRestored.deck(0)?.asset.id == c.id
              && abs((singleRestored.deck(0)?.elapsed ?? 0) - 4.0) < 0.8,
              "single-file audition restores paused track and timestamp")
        singleRestored.localVolume = 0
        singleRestored.toggle(); singleRestored.setMuted(true)
        await pump(0.25)
        check(singleRestored.hasTransport && (singleRestored.deck(0)?.elapsed ?? 0) > 3.5,
              "pressing Play resumes restored single-file audition near saved offset")
        singleRestored.stop()
    }

    // Planning while playing, and Queue-after vs Replace.
    do {
        let djDir = dir.appendingPathComponent("dj-playing")
        let djLib = LibraryStore(directory: djDir)
        let pool = (0..<6).map { tone("dj\($0).wav", 220 + Double($0) * 55, 65) }
        for (idx, asset) in pool.enumerated() {
            try! djLib.store.upsert(asset)
            let secs = 65.0
            let sr = 48000
            let beat = 60.0 / 124.0
            let beats = stride(from: 0.0, to: secs, by: beat).map { Int($0 * Double(sr)) }
            let downbeats = stride(from: 0.0, to: secs, by: beat * 4).map { Int($0 * Double(sr)) }
            var m = Measures()
            m.revision = asset.audioRevision; m.version = Measures.minimumVersion
            m.bpm = 124; m.bpmConfidence = 0.95; m.beatCount = beats.count; m.beatStability = 0.96
            m.key = "A"; m.scale = "minor"; m.camelot = "8A"; m.keyConfident = true
            m.energy = 0.3 + 0.1 * Double(idx); m.endingKind = EndingKind.resolved.rawValue
            let detail = AnalysisDetail(
                beatFrames: beats, sampleRate: Double(sr), frames: Int64(secs * Double(sr)),
                series: .init(hopSeconds: 1, energy: Array(repeating: m.energy ?? 0.5, count: Int(secs)),
                              rmsDb: Array(repeating: -12, count: Int(secs)),
                              onsetRateHz: Array(repeating: 2, count: Int(secs)),
                              centroidHz: Array(repeating: 1500, count: Int(secs))),
                downbeatFrames: downbeats,
                entryCues: [CueCandidate(frame: 0, score: 1, onDownbeat: true, sectionBoundary: true)],
                exitCues: [CueCandidate(frame: Int64(50 * sr), score: 1, onDownbeat: true, sectionBoundary: true)],
                vocalSeries: Array(repeating: 0, count: Int(secs))
            )
            let data = try! JSONEncoder().encode(detail)
            try! djLib.store.publishAnalysis(assetID: asset.id, revision: asset.audioRevision,
                                             config: "test", version: Measures.minimumVersion, measures: m, detail: data)
        }
        let reloadedLib = LibraryStore(directory: djDir)
        let live = SessionModel()
        live.localVolume = 0
        live.enqueue(pool[0])
        live.playQueued(0); live.setMuted(true)
        await pump(0.3)
        let genBefore = live.playbackGeneration
        live.spec.parts = [.init(energy: 0.5)]
        live.spec.lengthMinutes = 2
        check(live.canAutoDJ, "canAutoDJ is true while playing when length is set")
        live.autoDJ(library: reloadedLib)
        let t0 = Date()
        while live.planning && Date().timeIntervalSince(t0) < 30 { await pump(0.1) }
        check(live.plan != nil && (live.plan?.entries.count ?? 0) >= 2, "autoDJ succeeds while playing")
        check(live.playbackGeneration == genBefore && live.queue.count == 1 && !live.planInQueue,
              "planning while playing does not stop playback or replace the queue")
        let plannedCount = live.plan!.entries.count
        let plannedTechs = live.plan!.transitions.map(\.technique)
        let underrunsStart = live.underruns
        check(live.queuePlanAfter(), "queuePlanAfter succeeds while playing")
        await pump(0.3)
        check(live.playbackGeneration == genBefore && live.queue.count == 1 + plannedCount && live.planInQueue,
              "queuePlanAfter appends the set in place without restarting playback")
        check(live.underruns == underrunsStart, "queuePlanAfter adds zero audio underruns")
        let appendedTechs = Array((live.playing?.transitions ?? []).suffix(plannedTechs.count).map(\.technique))
        check(appendedTechs == plannedTechs, "appended set keeps its planned transitions in the running player")
        check(live.queuePlanAfter(startingAt: 1), "queuePlanAfter(startingAt: 1) queues from track 2 onward")
        check(live.queue.count == 1 + plannedCount + (plannedCount - 1), "startingAt: 1 adds remaining tracks")
        // Reordering upcoming tracks during live playback works without restarting or dropping frames.
        let countBeforeMove = live.queue.count
        if countBeforeMove >= 3 {
            let movedID = live.queue[countBeforeMove - 1].id
            let underrunsBeforeMove = live.underruns
            live.moveQueued(from: countBeforeMove - 1, to: 1)
            await pump(0.2)
            check(live.playbackGeneration == genBefore && live.queue[1].id == movedID && live.underruns == underrunsBeforeMove,
                  "moveQueued reorders upcoming tracks in place during live playback with zero underruns")
        }
        live.play(); live.setMuted(true); await pump(0.3)
        check(live.playbackGeneration != genBefore && live.queue.count == plannedCount && live.planInQueue,
              "Replace & play now (play()) replaces the queue and starts the new set")
        live.stop()

        // Queue after while auditioning a single short file: transitions into the planned set when the file ends.
        let intro = tone("intro.wav", 260, 1.5)
        let aud = SessionModel()
        aud.localVolume = 0
        aud.audition(intro); aud.setMuted(true)
        let audGen = aud.playbackGeneration
        aud.spec.parts = [.init(energy: 0.5)]; aud.spec.lengthMinutes = 2
        aud.autoDJ(library: reloadedLib)
        let t1 = Date()
        while aud.planning && Date().timeIntervalSince(t1) < 30 { await pump(0.1) }
        check(aud.playbackGeneration == audGen && aud.auditioning?.id == intro.id,
              "planning while auditioning keeps the single file playing")
        check(aud.queuePlanAfter(), "queuePlanAfter while auditioning succeeds")
        check(aud.playbackGeneration == audGen && aud.queue.count == (aud.plan?.entries.count ?? 0),
              "audition keeps playing while the planned set is queued behind it")
        await pump(2.0)
        check(aud.hasTransport && aud.queueIndex == 0 && aud.playing?.transitions.map(\.technique) == aud.plan?.transitions.map(\.technique),
              "when the auditioned file ends, the queued set starts with its planned transitions")
        aud.stop()
    }
    try? FileManager.default.removeItem(at: dir)
    print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
}
Task { @MainActor in await run() }
RunLoop.main.run()
