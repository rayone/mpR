import Foundation
import AVFoundation
import Synchronization

/// Lock-free single-producer/single-consumer stereo ring. The render thread writes ahead of the
/// hardware; the audio callback only copies. Indices count frames and never wrap (Int).
final class StereoRing: @unchecked Sendable {
    let capacity: Int
    private let l: UnsafeMutablePointer<Float>, r: UnsafeMutablePointer<Float>
    let writeIndex = Atomic<Int>(0), readIndex = Atomic<Int>(0)
    init(capacity: Int) {
        self.capacity = capacity
        l = .allocate(capacity: capacity); r = .allocate(capacity: capacity)
        l.initialize(repeating: 0, count: capacity); r.initialize(repeating: 0, count: capacity)
    }
    deinit { l.deallocate(); r.deallocate() }
    var available: Int { writeIndex.load(ordering: .acquiring) - readIndex.load(ordering: .acquiring) }
    var space: Int { capacity - available }
    /// Producer only. Copies in at most two contiguous runs.
    func write(_ sl: UnsafePointer<Float>, _ sr: UnsafePointer<Float>, count: Int) {
        var w = writeIndex.load(ordering: .relaxed)
        var done = 0
        while done < count {
            let off = w % capacity, n = min(count - done, capacity - off)
            (l + off).update(from: sl + done, count: n); (r + off).update(from: sr + done, count: n)
            w += n; done += n
        }
        writeIndex.store(w, ordering: .releasing)
    }
    /// Consumer only. Returns frames copied; the caller zero-fills the rest (an underrun).
    func read(_ dl: UnsafeMutablePointer<Float>, _ dr: UnsafeMutablePointer<Float>, count: Int) -> Int {
        let rd = readIndex.load(ordering: .relaxed)
        let total = max(0, min(count, writeIndex.load(ordering: .acquiring) - rd))
        var done = 0
        while done < total {
            let off = (rd + done) % capacity, n = min(total - done, capacity - off)
            (dl + done).update(from: l + off, count: n); (dr + done).update(from: r + off, count: n)
            done += n
        }
        readIndex.store(rd + total, ordering: .releasing)
        return total
    }
    /// Only while the consumer is provably not inside `read` (see `PlayerAtomics.busy`).
    func reset() { readIndex.store(0, ordering: .releasing); writeIndex.store(0, ordering: .releasing) }
}

/// Cross-thread flags. Atomic is noncopyable, so the audio callback captures this class instead.
final class PlayerAtomics: @unchecked Sendable {
    let gate = Atomic<Bool>(false)        // true = the callback may read the ring
    let busy = Atomic<Bool>(false)        // true while the callback may touch the ring; `reposition` waits on it
    let playing = Atomic<Bool>(false)     // transport state, readable from any thread
    let playhead = Atomic<Int>(0)         // audible plan frame, updated atomically to avoid torn base+consumed reads
    let underruns = Atomic<Int>(0)
    let stopFlag = Atomic<Bool>(false)
    let ended = Atomic<Bool>(false)       // renderer has produced the whole plan; empty reads are expected
}

/// Plays a MixPlan live: renderer thread -> ring -> AVAudioSourceNode -> tapMixer -> main mixer.
/// The network/visual tap sits on tapMixer, so it carries the processed programme before the
/// local mute. A seek restores both decks via the renderer.
///
/// Threading: `start`, `seek` and `resume` decode only the first few seconds (`startupSeconds`) before they return. That
/// decode is not the cost: on a 4 minute WAV and AAC it is a few ms, and a seek takes 1 to 18 ms. The one slow step is
/// the device start inside `AVAudioEngine.start()`. It took about 310 ms the first time in a session and 5 to 8 ms in
/// later processes, so it depends on CoreAudio's state, not on the process being new (M5 Max, two runs each; the M3
/// figure is pending). `warmUp()` moves that cost off the main thread at launch; with it the first start measured 8 ms.
/// The rest of a track decodes on `prefetchQueue`. Everything the render thread and the audio callback share lives in
/// `PlayerAtomics`, the ring, or the renderer's own lock; the remaining stored properties belong to the thread that
/// drives the transport.
final class MixPlayer: @unchecked Sendable {
    /// Audio decoded ahead of the playhead, and the part a blocking start or seek must have before it returns.
    private static let lookAheadSeconds = 30.0, startupSeconds = 4.0, keepBehindSeconds = 10.0
    private static let chunk = 2048

    /// Starts and stops a throwaway engine so the first real `start` does not pay CoreAudio's one-time setup on the main
    /// thread. Safe to call from any thread, once, at launch.
    static func warmUp() {
        let e = AVAudioEngine()
        _ = e.mainMixerNode
        try? e.start()
        e.stop()
    }

    private let engine = AVAudioEngine()
    private let tapMixer = AVAudioMixerNode()
    private var source: AVAudioSourceNode?
    private let renderer: MixRenderer
    private let ring: StereoRing
    private let resolve: @Sendable (MixPlan.Asset) -> URL?
    private let rate: Double
    /// The live effect between the decks and the tap mixer, if any. Anything downstream (speakers, network, visualizer)
    /// hears the processed programme. Touched only from the main thread.
    private(set) var effect: AVAudioUnit?

    private let a = PlayerAtomics()
    private let wake = DispatchSemaphore(value: 0)
    /// Serialises the producer's render+write against a reposition, so the ring is never reset
    /// while the producer is mid-write. The audio callback never takes this lock.
    private let produceLock = NSLock()

    private var producer: Thread?
    private var producerDone: DispatchSemaphore?
    /// Touched only on `prefetchQueue`.
    private var prefetch: DispatchWorkItem?
    private let prefetchQueue = DispatchQueue(label: "mpr.prefetch", qos: .userInitiated)
    /// One tap on tapMixer feeds every consumer (network, visual). AVAudioEngine allows a single
    /// tap per bus. Consumers are read under a try-lock: if the lock is busy the buffer is skipped
    /// for them, never delaying audio.
    private let consumerLock = NSLock()
    private var consumers: [(id: String, run: (AVAudioPCMBuffer) -> Void)] = []
    private var tapInstalled = false
    private var tapForwarder: TapForwarder?
    private var lookahead: NetworkLookahead?
    private var networkTapConfig: (bits: Int, leadSeconds: Double, handler: (Data) -> Void)?
    private var savedVolume: Float = 1
    private(set) var localMuted = false

    /// Called off the main thread when a source cannot be opened. The session decides what to do.
    var onSourceLost: (@Sendable (String, Error) -> Void)?
    /// Called once when the plan has been fully rendered and drained.
    var onFinished: (@Sendable () -> Void)?

    var isPlaying: Bool { a.playing.load(ordering: .acquiring) }
    var plan: MixPlan { renderer.plan }
    var underrunCount: Int { a.underruns.load(ordering: .relaxed) }
    var outputRate: Int { Int(rate) }
    /// Decoded chunks held in memory across all decks. Diagnostics and tests: it should follow the playhead window.
    var residentChunks: Int { renderer.residentChunks }

    /// Audible plan frame (frames already delivered to the device). Lock-free and tear-free.
    var currentFrame: Int64 { min(Int64(a.playhead.load(ordering: .acquiring)), renderer.endFrame) }
    var currentSeconds: Double { Double(currentFrame) / rate }

    init(plan: MixPlan, resolve: @escaping @Sendable (MixPlan.Asset) -> URL?) {
        self.renderer = MixRenderer(plan: plan)
        self.resolve = resolve
        rate = Double(plan.outputRateHz)
        ring = StereoRing(capacity: Int(rate) * 2)     // 2 s of look-ahead
        let fmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        let ring = self.ring, a = self.a
        let node = AVAudioSourceNode(format: fmt) { _, _, frames, abl -> OSStatus in
            // `busy` and `gate` are a handshake with `reposition`: it closes the gate, then waits for busy to clear
            // before it resets the ring, so the ring is never reset while this callback is inside `read`.
            a.busy.store(true, ordering: .sequentiallyConsistent)
            defer { a.busy.store(false, ordering: .releasing) }
            let bufs = UnsafeMutableAudioBufferListPointer(abl)
            let n = Int(frames)
            guard bufs.count >= 2, let l = bufs[0].mData?.assumingMemoryBound(to: Float.self),
                  let r = bufs[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            var got = 0
            if a.gate.load(ordering: .sequentiallyConsistent) {
                got = ring.read(l, r, count: n)
                a.playhead.add(got, ordering: .releasing)
                if got < n, !a.ended.load(ordering: .acquiring) { a.underruns.add(1, ordering: .relaxed) }
            }
            if got < n { for i in got..<n { l[i] = 0; r[i] = 0 } }
            return noErr
        }
        source = node
        engine.attach(node); engine.attach(tapMixer)
        engine.connect(node, to: tapMixer, format: fmt)
        engine.connect(tapMixer, to: engine.mainMixerNode, format: fmt)
    }

    /// Puts `unit` (or nothing) between the source node and the tap mixer. The graph is reconnected while the engine
    /// runs; the renderer, the ring and the playhead are not involved, so playback does not restart. The unit is detached
    /// from this engine whenever it is replaced, so the same instance can be given to the next player.
    func setEffect(_ unit: AVAudioUnit?) {
        guard let source else { return }
        let fmt = source.outputFormat(forBus: 0)
        if let old = effect, old !== unit { engine.detach(old) }
        engine.disconnectNodeOutput(source)
        if let unit {
            if !engine.attachedNodes.contains(unit) { engine.attach(unit) }
            engine.connect(source, to: unit, format: fmt)
            engine.connect(unit, to: tapMixer, format: fmt)
        } else {
            engine.connect(source, to: tapMixer, format: fmt)
        }
        effect = unit
        if let cfg = networkTapConfig {
            startNetworkTap(bits: cfg.bits, leadSeconds: cfg.leadSeconds, cfg.handler)
        }
    }

    /// An effect still attached to a stopped or dropped engine would make the next `attach` of the same unit raise an
    /// Objective-C exception and kill the app, so every way out of a player lets go of it.
    private func releaseEffect() {
        guard let e = effect else { return }
        engine.disconnectNodeOutput(e)
        engine.detach(e)
        effect = nil
    }

    /// The producer thread holds no reference to the player, so dropping the last reference ends it.
    deinit {
        a.stopFlag.store(true, ordering: .releasing)
        a.gate.store(false, ordering: .releasing)
        wake.signal()
        releaseEffect()
    }

    // MARK: Transport

    /// Decodes the first `startupSeconds`, positions the renderer and starts the device. Blocks for that decode.
    func start(at frame: Int64 = 0) throws {
        a.stopFlag.store(false, ordering: .relaxed)
        let ahead = max(Self.startupSeconds, (lookahead?.leadSeconds ?? 0) + 2.0)
        try prepareWindow(around: frame, ahead: ahead, blocking: true)
        reposition(to: frame)
        if !engine.isRunning { try engine.start() }
        startProducerIfNeeded()
        a.playing.store(true, ordering: .releasing)
        if let lookahead {
            lookahead.beginPreRoll(from: frame)
        } else {
            a.gate.store(true, ordering: .releasing)
        }
        schedulePrefetch()
    }

    func pause() {
        a.gate.store(false, ordering: .releasing)
        a.playing.store(false, ordering: .releasing)
        lookahead?.pause()
    }

    func resume() {
        if !engine.isRunning { try? engine.start() }
        a.playing.store(true, ordering: .releasing)
        if let lookahead {
            try? lookahead.prepare(around: currentFrame, ahead: Self.startupSeconds)
            lookahead.beginPreRoll(from: currentFrame, afterSeek: true)
        } else {
            a.gate.store(true, ordering: .releasing)
        }
        schedulePrefetch()
    }

    func stop() {
        a.stopFlag.store(true, ordering: .releasing)
        a.gate.store(false, ordering: .releasing)
        a.playing.store(false, ordering: .releasing)
        lookahead?.stop()
        lookahead = nil
        networkTapConfig = nil
        wake.signal()
        prefetchQueue.async { [weak self] in self?.prefetch?.cancel(); self?.prefetch = nil }
        engine.stop()
        releaseEffect()
        // Wait for the previous producer thread to exit before clearing `producer` so a subsequent `start()`
        // never launches a second concurrent producer against the SPSC ring.
        if let done = producerDone { _ = done.wait(timeout: .now() + .seconds(2)) }
        producerDone = nil
        producer = nil
    }

    /// Moves the playhead to a plan frame, including into an overlap, optionally swapping in a trimmed plan.
    /// Both decks, rates and gain automation are restored by the renderer; the ring is refilled before audio resumes.
    /// Blocks only while the first `startupSeconds` at the new position decode (nothing when they are already resident).
    func seek(to frame: Int64, plan: MixPlan? = nil) throws {
        let was = isPlaying
        a.gate.store(false, ordering: .releasing)
        lookahead?.pause()
        if let plan {
            produceLock.lock()
            renderer.setPlan(plan)
            produceLock.unlock()
        }
        let ahead = max(Self.startupSeconds, (lookahead?.leadSeconds ?? 0) + 2.0)
        if let plan, let lookahead { lookahead.reposition(to: frame, plan: plan, playing: false) }
        try prepareWindow(around: frame, ahead: ahead, blocking: true)
        reposition(to: frame)
        if let lookahead {
            lookahead.reposition(to: frame, plan: nil, playing: was)
        } else if was {
            a.gate.store(true, ordering: .releasing)
        }
        schedulePrefetch()
    }

    /// Applies a queue edit to the running plan without a seek, a ring reset or a new engine, so
    /// audio never pauses. Fails (returns false) when the edit touches anything due within
    /// `guardSeconds` of the render head; the caller then re-seeks. New decks decode right away
    /// on the prefetch queue, never on the caller's thread.
    func replace(plan: MixPlan, guardSeconds: Double = 6) -> Bool {
        let guardFrames = Int64(guardSeconds * rate)
        if let lookahead, !lookahead.replace(plan: plan, guardFrames: guardFrames) {
            return false
        }
        produceLock.lock()
        let ok = renderer.replace(plan: plan, guardFrames: guardFrames)
        if ok { a.ended.store(renderer.isFinished, ordering: .releasing) }
        produceLock.unlock()
        guard ok else { return false }
        wake.signal()
        schedulePrefetch()
        return true
    }

    private func reposition(to frame: Int64) {
        produceLock.lock(); defer { produceLock.unlock() }
        // Close the gate, then wait briefly for a callback that already read it open to leave `ring.read`.
        a.gate.store(false, ordering: .sequentiallyConsistent)
        var spins = 0
        while a.busy.load(ordering: .sequentiallyConsistent), spins < 400 { usleep(100); spins += 1 }
        var stoppedEngineForReset = false
        if a.busy.load(ordering: .sequentiallyConsistent), engine.isRunning {
            engine.pause()
            stoppedEngineForReset = true
            while a.busy.load(ordering: .sequentiallyConsistent) { usleep(100) }
        }
        renderer.seek(to: frame)
        if !a.busy.load(ordering: .sequentiallyConsistent) { ring.reset() }
        a.playhead.store(Int(frame), ordering: .releasing)
        a.ended.store(renderer.isFinished, ordering: .releasing)
        // Fill a first chunk synchronously so resume is gap-free.
        var l = [Float](repeating: 0, count: Self.chunk), r = l
        var filled = 0
        while filled < 4096, ring.space >= Self.chunk, !renderer.isFinished {
            Self.renderChunk(renderer, ring, &l, &r)
            filled += Self.chunk
        }
        if stoppedEngineForReset, a.playing.load(ordering: .acquiring) { try? engine.start() }
    }

    @inline(__always)
    private static func renderChunk(_ renderer: MixRenderer, _ ring: StereoRing, _ l: inout [Float], _ r: inout [Float]) {
        l.withUnsafeMutableBufferPointer { lp in r.withUnsafeMutableBufferPointer { rp in
            renderer.render(count: chunk, left: lp.baseAddress!, right: rp.baseAddress!)
            ring.write(lp.baseAddress!, rp.baseAddress!, count: chunk) } }
    }

    private func startProducerIfNeeded() {
        guard producer == nil else { return }
        let done = DispatchSemaphore(value: 0)
        producerDone = done
        let r = renderer, rg = ring, at = a, wk = wake, lk = produceLock
        let t = Thread { [weak self] in
            defer { done.signal() }
            Self.produceLoop(r, rg, at, wk, lk) { self?.onFinished?() }
        }
        t.qualityOfService = .userInteractive; t.name = "mpr.render"
        producer = t; t.start()
    }

    /// Renders ahead of the device until stopped. A static function over the shared pieces, so the thread never
    /// keeps the player alive.
    private static func produceLoop(_ renderer: MixRenderer, _ ring: StereoRing, _ a: PlayerAtomics, _ wake: DispatchSemaphore,
                                    _ lock: NSLock, finished: () -> Void) {
        var l = [Float](repeating: 0, count: chunk), r = l
        var finishedSent = false
        while !a.stopFlag.load(ordering: .relaxed) {
            lock.lock()
            if renderer.isFinished {
                lock.unlock()                    // never hold the lock across a callback or a wait
                a.ended.store(true, ordering: .releasing)
                if ring.available == 0, !finishedSent, a.playing.load(ordering: .acquiring) { finishedSent = true; finished() }
                _ = wake.wait(timeout: .now() + .milliseconds(20)); continue
            }
            finishedSent = false
            if ring.space >= chunk {
                renderChunk(renderer, ring, &l, &r)
                lock.unlock()
            } else { lock.unlock(); _ = wake.wait(timeout: .now() + .milliseconds(10)) }
        }
    }

    // MARK: Decoding ahead of need (file access never happens on the render path)

    /// Decodes `ahead` seconds from `frame` for every entry that overlaps it, drops audio far behind the playhead and
    /// closes entries that are over. With `blocking`, a source that cannot open and is due within a second throws.
    private func prepareWindow(around frame: Int64, ahead: Double, blocking: Bool) throws {
        let horizon = frame + Int64(ahead * rate)
        let entries = renderer.plan.entries
        for e in entries where e.outputFrames[1] > frame && e.outputFrames[0] < horizon {
            guard !a.stopFlag.load(ordering: .acquiring) else { return }
            do { try renderer.prepare(entryID: e.id, resolve: resolve, window: frame...horizon) }
            catch { onSourceLost?(e.id, error); if blocking && e.outputFrames[0] <= frame + Int64(rate) { throw error } }
        }
        let behind = frame - Int64(Self.keepBehindSeconds * rate)
        for e in entries where e.outputFrames[1] <= behind { renderer.release(entryID: e.id) }
        try? lookahead?.prepare(around: frame, ahead: ahead)
    }

    /// (Re)arms the prefetch loop. All bookkeeping happens on `prefetchQueue`, so callers may be on any thread.
    private func schedulePrefetch() {
        prefetchQueue.async { [weak self] in self?.arm(after: 0.05) }
    }

    private func arm(after delay: Double) {
        guard !a.stopFlag.load(ordering: .acquiring) else { return }
        prefetch?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, !self.a.stopFlag.load(ordering: .relaxed) else { return }
            try? self.prepareWindow(around: self.currentFrame, ahead: Self.lookAheadSeconds, blocking: false)
            self.arm(after: 4)
        }
        prefetch = w
        prefetchQueue.asyncAfter(deadline: .now() + delay, execute: w)
    }

    // MARK: Output routing (processed-PCM tap)

    func setVolume(_ volume: Float) {
        savedVolume = min(max(volume, 0), 1)
        if !localMuted { engine.mainMixerNode.outputVolume = savedVolume }
    }

    var tapFormat: (sampleRate: Int, channels: Int) { (Int(rate), 2) }

    func setLocalMuted(_ muted: Bool) {
        guard muted != localMuted else { return }
        if muted { savedVolume = engine.mainMixerNode.outputVolume; engine.mainMixerNode.outputVolume = 0 }
        else { engine.mainMixerNode.outputVolume = savedVolume }
        localMuted = muted
    }

    private func setConsumer(_ id: String, _ run: ((AVAudioPCMBuffer) -> Void)?) {
        consumerLock.lock()
        consumers.removeAll { $0.id == id }
        if let run { consumers.append((id, run)) }
        let want = !consumers.isEmpty
        consumerLock.unlock()
        if want && !tapInstalled {
            let fmt = tapMixer.outputFormat(forBus: 0)
            tapMixer.installTap(onBus: 0, bufferSize: 2048, format: fmt) { [weak self] buf, _ in
                guard let self, self.consumerLock.try() else { return }
                let list = self.consumers
                self.consumerLock.unlock()
                for c in list { c.run(buf) }
            }
            tapInstalled = true
        } else if !want && tapInstalled {
            tapMixer.removeTap(onBus: 0); tapInstalled = false
        }
    }

    static let networkTapBits = 24

    func startNetworkTap(bits: Int = MixPlayer.networkTapBits, leadSeconds: Double = 0,
                         _ handler: @escaping (Data) -> Void) {
        lookahead?.stop()
        lookahead = nil
        setConsumer("network", nil)
        tapForwarder = nil
        networkTapConfig = (bits, leadSeconds, handler)

        if leadSeconds > 0, effect == nil,
           let net = NetworkLookahead(plan: renderer.plan, resolve: resolve, rate: rate,
                                      leadSeconds: leadSeconds, bits: bits, atomics: a, handler: handler) {
            let cur = currentFrame
            try? net.prepare(around: cur, ahead: max(Self.startupSeconds, leadSeconds + 2.0))
            lookahead = net
            if a.playing.load(ordering: .acquiring) {
                a.gate.store(false, ordering: .sequentiallyConsistent)
                net.beginPreRoll(from: cur)
            } else {
                net.reposition(to: cur, plan: nil, playing: false)
            }
            schedulePrefetch()
            return
        }

        let inFormat = tapMixer.outputFormat(forBus: 0)
        guard let fwd = TapForwarder(inFormat: inFormat, maxFrames: 32768, bits: bits, handler: handler) else { return }
        tapForwarder = fwd
        setConsumer("network") { fwd.forward($0) }
        if a.playing.load(ordering: .acquiring) {
            a.gate.store(true, ordering: .releasing)
        }
    }

    func updateNetworkLead(seconds: Double) {
        guard let cfg = networkTapConfig else { return }
        networkTapConfig = (cfg.bits, seconds, cfg.handler)
        if let lookahead, seconds > 0, effect == nil {
            try? lookahead.prepare(around: currentFrame, ahead: max(Self.startupSeconds, seconds + 2.0))
            lookahead.setLeadSeconds(seconds)
        } else {
            startNetworkTap(bits: cfg.bits, leadSeconds: seconds, cfg.handler)
        }
    }

    func applyClockFeedback(bufferFrames: Int64, sampleRate: Double) {
        lookahead?.applyClockFeedback(bufferFrames: bufferFrames, sampleRate: sampleRate)
    }

    /// Detaches the network consumer. Un-muting this Mac is the caller's decision (`setLocalMuted`).
    func stopNetworkTap() {
        networkTapConfig = nil
        lookahead?.stop()
        lookahead = nil
        setConsumer("network", nil)
        tapForwarder = nil
        if a.playing.load(ordering: .acquiring) {
            a.gate.store(true, ordering: .releasing)
        }
    }

    /// Float tap for visual consumers, from the same processed signal (before local mute).
    func installVisualTap(_ handler: @escaping @Sendable (UnsafePointer<Float>, UnsafePointer<Float>, Int, Double) -> Void) {
        setConsumer("visual") { buf in
            guard let ch = buf.floatChannelData else { return }
            handler(ch[0], ch[buf.format.channelCount > 1 ? 1 : 0], Int(buf.frameLength), buf.format.sampleRate)
        }
    }

    func removeVisualTap() { setConsumer("visual", nil) }
}
