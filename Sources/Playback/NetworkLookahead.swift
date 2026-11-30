import Foundation
import AVFoundation
import Synchronization

/// Streams upcoming mix audio `leadSeconds` ahead of `MixPlayer`'s local playhead so a buffered
/// network receiver plays sample `t` at the same moment local UI and spectrogram show `t`.
/// `leadSeconds` is measured dynamically per receiver by `streamR` (plus optional ms DSP trim),
/// never hardcoded to a single device.
final class NetworkLookahead: @unchecked Sendable {
    private static let chunk = 2048

    private(set) var leadSeconds: Double
    private let renderer: MixRenderer
    private let resolve: @Sendable (MixPlan.Asset) -> URL?
    private let rate: Double
    private var leadFrames: Int64
    private var driftOffsetFrames: Int64 = 0
    private let atomics: PlayerAtomics
    private let forwarder: TapForwarder
    private let pcmBuffer: AVAudioPCMBuffer
    private let lock = NSLock()
    private let wake = DispatchSemaphore(value: 0)
    private let done = DispatchSemaphore(value: 0)
    private let stopped = Atomic<Bool>(false)
    private let active = Atomic<Bool>(false)
    private var preRolling = false
    private var postSeekFlushDelay = false
    private var preRollOrigin: Int64 = 0
    private var preRollTarget: Int64 = 0
    private var preRollStart: TimeInterval = 0
    private var thread: Thread?

    init?(plan: MixPlan, resolve: @escaping @Sendable (MixPlan.Asset) -> URL?,
          rate: Double, leadSeconds: Double, bits: Int, atomics: PlayerAtomics,
          handler: @escaping (Data) -> Void) {
        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2),
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(Self.chunk)),
              let fwd = TapForwarder(inFormat: fmt, maxFrames: AVAudioFrameCount(Self.chunk), bits: bits, handler: handler) else {
            return nil
        }
        let clamped = min(max(0, leadSeconds), 8.0)
        self.leadSeconds = clamped
        self.renderer = MixRenderer(plan: plan)
        self.resolve = resolve
        self.rate = rate
        self.leadFrames = max(0, Int64((clamped * rate).rounded()))
        self.atomics = atomics
        self.forwarder = fwd
        self.pcmBuffer = buf
        let t = Thread { [weak self] in
            defer { self?.done.signal() }
            self?.runLoop()
        }
        t.qualityOfService = .userInitiated
        t.name = "mpr.net-lookahead"
        self.thread = t
        t.start()
    }

    func prepare(around frame: Int64, ahead: Double) throws {
        lock.lock()
        let lead = leadSeconds
        lock.unlock()
        let horizon = frame + Int64((ahead + lead) * rate)
        let entries = renderer.plan.entries
        for e in entries where e.outputFrames[1] > frame && e.outputFrames[0] < horizon {
            guard !stopped.load(ordering: .acquiring) else { return }
            try renderer.prepare(entryID: e.id, resolve: resolve, window: frame...horizon)
        }
        let behind = frame - Int64(10.0 * rate)
        for e in entries where e.outputFrames[1] <= behind { renderer.release(entryID: e.id) }
    }

    /// Smoothly updates the audio lead in place without seeking or interrupting receiver playback:
    /// increasing lead holds the local gate briefly while network audio advances at 1.0x;
    /// decreasing lead lets local playhead catch up by the delta.
    func setLeadSeconds(_ seconds: Double) {
        lock.lock()
        let clamped = min(max(0, seconds), 8.0)
        let newFrames = max(0, Int64((clamped * rate).rounded()))
        let oldFrames = leadFrames
        leadSeconds = clamped
        leadFrames = newFrames
        driftOffsetFrames = 0
        if preRolling {
            preRollTarget = min(renderer.endFrame, preRollOrigin + newFrames)
        } else if active.load(ordering: .acquiring), newFrames > oldFrames {
            let playhead = Int64(atomics.playhead.load(ordering: .acquiring))
            let target = min(renderer.endFrame, playhead + newFrames)
            if renderer.frame < target {
                atomics.gate.store(false, ordering: .sequentiallyConsistent)
                preRollOrigin = renderer.frame
                preRollTarget = target
                preRollStart = ProcessInfo.processInfo.systemUptime
                postSeekFlushDelay = false
                preRolling = true
            }
        }
        lock.unlock()
        wake.signal()
    }

    /// Gentle crystal-drift lock: keeps `streamR`'s Mac-side PCM cushion near ~80 ms over multi-hour sets
    /// so receiver/Mac sample-clock ppm mismatch or track-skip flushes never starve the receiver buffer.
    func applyClockFeedback(bufferFrames: Int64, sampleRate: Double) {
        guard sampleRate > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        guard active.load(ordering: .relaxed), !preRolling else { return }
        let target = Int64(0.08 * rate)
        let deadband = Int64(0.04 * rate)
        let err = bufferFrames - target
        guard abs(err) > deadband else { return }
        let step = Int64(0.008 * rate)
        let maxCorr = Int64(0.25 * rate)
        let delta: Int64 = err > 0 ? step : -step
        driftOffsetFrames = min(max(-maxCorr, driftOffsetFrames + delta), maxCorr)
    }

    func beginPreRoll(from frame: Int64, afterSeek: Bool = false) {
        lock.lock()
        renderer.seek(to: frame)
        driftOffsetFrames = 0
        preRollOrigin = frame
        preRollTarget = min(renderer.endFrame, frame + leadFrames)
        preRollStart = ProcessInfo.processInfo.systemUptime + (afterSeek ? 0.02 : 0.0)
        postSeekFlushDelay = afterSeek
        preRolling = preRollTarget > frame
        active.store(true, ordering: .releasing)
        let openImmediately = !preRolling
        lock.unlock()
        if openImmediately, atomics.playing.load(ordering: .acquiring) {
            atomics.gate.store(true, ordering: .releasing)
        }
        wake.signal()
    }

    func reposition(to frame: Int64, plan: MixPlan?, playing: Bool) {
        lock.lock()
        if let plan { renderer.setPlan(plan) }
        renderer.seek(to: frame)
        driftOffsetFrames = 0
        if playing {
            preRollOrigin = frame
            preRollTarget = min(renderer.endFrame, frame + leadFrames)
            preRollStart = ProcessInfo.processInfo.systemUptime + 0.02
            postSeekFlushDelay = true
            preRolling = preRollTarget > frame
            active.store(true, ordering: .releasing)
        } else {
            preRolling = false
            postSeekFlushDelay = false
            active.store(false, ordering: .releasing)
        }
        let openImmediately = playing && !preRolling
        lock.unlock()
        if openImmediately, atomics.playing.load(ordering: .acquiring) {
            atomics.gate.store(true, ordering: .releasing)
        }
        wake.signal()
    }

    func replace(plan: MixPlan, guardFrames: Int64) -> Bool {
        lock.lock()
        let ok = renderer.replace(plan: plan, guardFrames: guardFrames)
        if ok, preRolling { preRollTarget = min(plan.endFrame, preRollOrigin + leadFrames) }
        lock.unlock()
        if ok { wake.signal() }
        return ok
    }

    func pause() {
        lock.lock()
        active.store(false, ordering: .releasing)
        preRolling = false
        postSeekFlushDelay = false
        lock.unlock()
        wake.signal()
    }

    func stop() {
        stopped.store(true, ordering: .releasing)
        active.store(false, ordering: .releasing)
        wake.signal()
        _ = done.wait(timeout: .now() + .seconds(2))
        thread = nil
    }

    private func runLoop() {
        while !stopped.load(ordering: .acquiring) {
            if !active.load(ordering: .acquiring) {
                _ = wake.wait(timeout: .now() + .milliseconds(25))
                continue
            }
            let waitMs = step()
            if waitMs > 0 { _ = wake.wait(timeout: .now() + .milliseconds(waitMs)) }
        }
    }

    private func step() -> Int {
        lock.lock(); defer { lock.unlock() }
        guard active.load(ordering: .relaxed), let ch = pcmBuffer.floatChannelData else { return 20 }
        let now = ProcessInfo.processInfo.systemUptime
        if postSeekFlushDelay {
            if now < preRollStart { return 8 }
            postSeekFlushDelay = false
        }
        let limit: Int64
        if preRolling {
            let elapsed = max(0, now - preRollStart)
            // Keep a ~120 ms (3-chunk) cushion ahead during pre-roll so post-seek flushes never starve the receiver's jitter buffer.
            let cushion = Int64(Self.chunk * 3)
            limit = min(preRollTarget, preRollOrigin + Int64(elapsed * rate) + cushion)
        } else {
            let playhead = Int64(atomics.playhead.load(ordering: .acquiring))
            let effectiveLead = max(0, leadFrames - driftOffsetFrames)
            limit = min(renderer.endFrame, playhead + effectiveLead)
        }
        let cur = renderer.frame
        let avail = limit - cur
        let minEmit: Int64 = (limit >= renderer.endFrame || (preRolling && limit >= preRollTarget)) ? 1 : Int64(Self.chunk / 2)
        if avail >= minEmit {
            let n = Int(min(Int64(Self.chunk), avail))
            renderer.render(count: n, left: ch[0], right: ch[1])
            pcmBuffer.frameLength = AVAudioFrameCount(n)
            forwarder.forward(pcmBuffer)
        }
        if preRolling, renderer.frame >= preRollTarget {
            let needed = Double(preRollTarget - preRollOrigin) / rate
            if now - preRollStart >= needed {
                preRolling = false
                if atomics.playing.load(ordering: .acquiring) {
                    atomics.gate.store(true, ordering: .releasing)
                }
            }
        }
        return (limit - renderer.frame) >= minEmit ? 0 : 12
    }
}
