import Foundation
import AVFoundation
import Synchronization

/// One decoded piece of a deck (2^18 frames, about 5.5 s at 48 kHz). Immutable once built.
final class DeckChunk {
    let left: [Float]
    let right: [Float]                // empty for a mono source: the left channel serves both ears
    var count: Int { left.count }
    var isMono: Bool { right.isEmpty }
    init(left: [Float], right: [Float]) { self.left = left; self.right = right }
}

/// Decoded audio of one plan entry, held in fixed-size chunks so only a window around the playhead stays in
/// memory and rendering never touches a file. A chunk that is not resident reads as silence.
/// Not thread-safe: `MixRenderer` serialises every call under its lock.
final class DeckBuffer {
    static let shift = 18
    static let chunkFrames = 1 << shift
    static let mask = chunkFrames - 1

    let startFrame: Int64            // absolute source frame of index 0
    let frameCount: Int
    private var chunks: [DeckChunk?]

    init(startFrame: Int64, frameCount: Int) {
        self.startFrame = startFrame
        self.frameCount = max(0, frameCount)
        chunks = Array(repeating: nil, count: (self.frameCount + Self.chunkFrames - 1) >> Self.shift)
    }

    var chunkCount: Int { chunks.count }
    func has(_ k: Int) -> Bool { chunks[k] != nil }
    /// Chunks currently held in memory.
    var residentCount: Int { chunks.reduce(0) { $0 + ($1 == nil ? 0 : 1) } }
    /// Frames that chunk `k` should hold (the last one is shorter).
    func length(ofChunk k: Int) -> Int { min(Self.chunkFrames, frameCount - (k << Self.shift)) }
    func install(_ k: Int, _ chunk: DeckChunk) { chunks[k] = chunk }

    /// Drops every chunk outside `keep` and returns them, so the caller frees them after releasing the lock.
    func evict(keeping keep: ClosedRange<Int>) -> [DeckChunk] {
        var out: [DeckChunk] = []
        for k in chunks.indices where !keep.contains(k) { if let c = chunks[k] { out.append(c); chunks[k] = nil } }
        return out
    }

    /// Linear interpolation at an absolute fractional source position; silence outside or in a missing chunk.
    @inline(__always) func sample(at pos: Double) -> (Float, Float) {
        let p = pos - Double(startFrame)
        guard p >= 0 else { return (0, 0) }
        let i = Int(p)
        guard i < frameCount else { return (0, 0) }
        let k = i >> Self.shift, o = i & Self.mask
        guard let c = chunks[k], o < c.count else { return (0, 0) }
        let l0 = c.left[o], r0 = c.isMono ? l0 : c.right[o]
        var l1 = l0, r1 = r0
        if o + 1 < c.count { l1 = c.left[o + 1]; r1 = c.isMono ? l1 : c.right[o + 1] }
        else if k + 1 < chunks.count, let n = chunks[k + 1], n.count > 0 { l1 = n.left[0]; r1 = n.isMono ? l1 : n.right[0] }
        let f = Float(p - Double(i))
        return (l0 + (l1 - l0) * f, r0 + (r1 - r0) * f)
    }
}

/// Deterministic two-deck renderer driven by a MixPlan. `render` is pure memory work and
/// allocation-free once entries are prepared, so the live source node can call it from the
/// audio thread. Block size is fixed in ABSOLUTE output frames, so a seek into any frame
/// reproduces the same samples as playing straight through.
final class MixRenderer: @unchecked Sendable {
    static let block = 64
    /// Frames either side of an entry's source range that are decoded as well, so interpolation never reads past a deck.
    private static let margin: Int64 = 8
    /// Slack, in source frames, around the span an entry is expected to read, for rate-envelope rounding.
    private static let windowPad: Int64 = 4096

    /// Everything the renderer keeps per plan entry. Fields are guarded by `lock`, except the decoder
    /// (`reader`), which only the thread holding `decodeLock` touches.
    private final class Slot {
        let decodeLock = NSLock()
        var reader: AVAudioFile?
        var deck: DeckBuffer?
        var pos: Double?              // source position of the next block's first frame
        var eq = DeckEQ()
    }

    private var _plan: MixPlan
    /// The plan being rendered. It can be replaced while playing (see `replace`), so reads take the lock.
    var plan: MixPlan { lock.lock(); defer { lock.unlock() }; return _plan }
    private var auto: Automation
    private var assetByID: [String: MixPlan.Asset]
    private var slots: [String: Slot] = [:]
    private var limiter: Limiter
    private(set) var peak: Float = 0
    private let lock = NSLock()                       // guards plan, slots and render state (never held while decoding)
    private let frameA = Atomic<Int>(0)               // render head, published for lock-free readers
    private let endA: Atomic<Int>

    /// Absolute output frame of the next sample to render.
    var frame: Int64 { Int64(frameA.load(ordering: .acquiring)) }
    /// End of the plan in output frames. Lock-free, so the UI clock never waits on the render thread.
    var endFrame: Int64 { Int64(endA.load(ordering: .acquiring)) }
    var isFinished: Bool { frame >= endFrame }

    init(plan: MixPlan) {
        _plan = plan
        auto = Automation(plan: plan)
        assetByID = Dictionary(uniqueKeysWithValues: plan.assets.map { ($0.id, $0) })
        limiter = Limiter(rate: Double(plan.outputRateHz))
        endA = Atomic<Int>(Int(plan.endFrame))
    }

    /// Slot for `id`, created on first use. Caller holds `lock`.
    private func ensureSlot(_ id: String) -> Slot {
        if let s = slots[id] { return s }
        let s = Slot(); slots[id] = s
        return s
    }

    /// Decodes the part of an entry that output frames `window` will read, and drops what lies outside it.
    /// A nil window decodes the whole entry and keeps it (offline rendering). Call from a background thread ahead of need.
    func prepare(entryID: String, resolve: (MixPlan.Asset) -> URL?, window: ClosedRange<Int64>? = nil) throws {
        lock.lock()
        guard let e = _plan.entries.first(where: { $0.id == entryID }), let a = assetByID[e.asset] else { lock.unlock(); return }
        let outRate = _plan.outputRateHz
        let slot = ensureSlot(entryID)
        lock.unlock()

        slot.decodeLock.lock(); defer { slot.decodeLock.unlock() }
        if slot.reader == nil {
            guard let url = resolve(a) else { throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: a.path]) }
            let file = try AVAudioFile(forReading: url)
            // Rate can consume slightly more than the nominal range; decode generously.
            let consumed = PlanMath.sourceFramesConsumed(e, sourceRate: a.sourceRateHz, outputRate: outRate)
            let end = e.sourceFrames[0] + max(consumed, e.sourceFrames[1] - e.sourceFrames[0]) + 64
            let start = max(0, e.sourceFrames[0] - Self.margin), stop = min(file.length, end + Self.margin)
            let deck = DeckBuffer(startFrame: start, frameCount: Int(max(0, stop - start)))
            slot.reader = file
            lock.lock(); if slots[entryID] === slot { slot.deck = deck }; lock.unlock()
        }
        guard let file = slot.reader, let deck = slot.deck, deck.chunkCount > 0 else { return }

        var first = 0, last = deck.chunkCount - 1
        if let w = window {
            let out0 = e.outputFrames[0], len = e.outputFrames[1] - out0
            guard w.upperBound > out0, w.lowerBound < e.outputFrames[1] else { return }
            func sourceFrame(atOutput f: Int64) -> Int64 {
                e.sourceFrames[0] + PlanMath.sourceFramesConsumed(e, sourceRate: a.sourceRateHz, outputRate: outRate,
                                                                  upTo: min(max(f - out0, 0), len))
            }
            first = max(0, Int((sourceFrame(atOutput: w.lowerBound) - Self.windowPad - deck.startFrame) >> Int64(DeckBuffer.shift)))
            let hi = sourceFrame(atOutput: w.upperBound) + Self.windowPad + 64 - deck.startFrame
            guard hi >= 0 else { return }
            last = min(last, Int(hi >> Int64(DeckBuffer.shift)))
            guard first <= last else { return }
        }

        var scratch: AVAudioPCMBuffer?
        for k in first...last where !deck.has(k) {
            if scratch == nil { scratch = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1 << 16) }
            guard let scratch else { throw CocoaError(.fileReadUnknown) }
            let chunk = try Self.decodeChunk(file: file, deck: deck, index: k, scratch: scratch)
            lock.lock(); if slots[entryID] === slot { deck.install(k, chunk) }; lock.unlock()
        }
        if window != nil {
            lock.lock(); let dropped = deck.evict(keeping: first...last); lock.unlock()
            _ = dropped                                // freed here, outside the lock
        }
    }

    /// Reads chunk `index` of `deck` from `file`, seeking only when the file is not already positioned there.
    private static func decodeChunk(file: AVAudioFile, deck: DeckBuffer, index k: Int, scratch: AVAudioPCMBuffer) throws -> DeckChunk {
        let begin = deck.startFrame + Int64(k << DeckBuffer.shift)
        if file.framePosition != begin { file.framePosition = begin }
        let want = deck.length(ofChunk: k)
        let mono = file.processingFormat.channelCount == 1
        var l = [Float](), r = [Float]()
        l.reserveCapacity(want); if !mono { r.reserveCapacity(want) }
        var remaining = want
        while remaining > 0 {
            try file.read(into: scratch, frameCount: AVAudioFrameCount(min(remaining, Int(scratch.frameCapacity))))
            let n = Int(scratch.frameLength); if n == 0 { break }
            guard let ch = scratch.floatChannelData else { throw CocoaError(.fileReadUnknown) }
            l.append(contentsOf: UnsafeBufferPointer(start: ch[0], count: n))
            if !mono { r.append(contentsOf: UnsafeBufferPointer(start: ch[1], count: n)) }
            remaining -= n
        }
        return DeckChunk(left: l, right: r)
    }

    func prepareAll(resolve: (MixPlan.Asset) -> URL?) throws {
        for e in plan.entries { try prepare(entryID: e.id, resolve: resolve) }
    }

    /// Decoded chunks held across every entry. For tests and diagnostics: it shows memory following the window.
    var residentChunks: Int {
        lock.lock(); defer { lock.unlock() }
        return slots.values.reduce(0) { $0 + ($1.deck?.residentCount ?? 0) }
    }

    func release(entryID: String) {
        lock.lock(); let gone = slots.removeValue(forKey: entryID); lock.unlock()
        _ = gone                                       // deck and file close here, outside the lock
    }

    /// Swaps in a plan that differs only after the render head, without touching the ring, the
    /// limiter or any deck that is playing, so a queue edit is inaudible. Everything that can
    /// affect output before `frame + guardFrames` (entries, their assets, transitions, the end)
    /// must be identical; otherwise this returns false and the caller must re-seek instead.
    /// The guard leaves time to decode a newly added deck before it is needed.
    func replace(plan new: MixPlan, guardFrames: Int64) -> Bool {
        let removed: [Slot]
        do {
            lock.lock(); defer { lock.unlock() }
            guard new.outputRateHz == _plan.outputRateHz else { return false }
            let limit = frame + guardFrames
            let newAssets = Dictionary(uniqueKeysWithValues: new.assets.map { ($0.id, $0) })
            let oldEarly = _plan.entries.filter { $0.outputFrames[0] < limit }
            guard oldEarly == new.entries.filter({ $0.outputFrames[0] < limit }),
                  oldEarly.allSatisfy({ assetByID[$0.asset] == newAssets[$0.asset] }),
                  _plan.transitions.filter({ $0.outputFrames[0] < limit }) == new.transitions.filter({ $0.outputFrames[0] < limit }),
                  new.endFrame >= limit || new.endFrame == _plan.endFrame else { return false }
            removed = commitPlan(new, assets: newAssets)
        }
        _ = removed
        return true
    }

    /// Replaces the plan when playback is paused/gated (for example cutting an outgoing overlap on skip).
    func setPlan(_ new: MixPlan) {
        let removed: [Slot]
        do {
            lock.lock(); defer { lock.unlock() }
            guard new.outputRateHz == _plan.outputRateHz else { return }
            let newAssets = Dictionary(uniqueKeysWithValues: new.assets.map { ($0.id, $0) })
            removed = commitPlan(new, assets: newAssets)
            cacheStart = -1
        }
        _ = removed
    }

    private func commitPlan(_ new: MixPlan, assets newAssets: [String: MixPlan.Asset]) -> [Slot] {
        let oldByID = Dictionary(uniqueKeysWithValues: _plan.entries.map { ($0.id, $0) })
        let newByID = Dictionary(uniqueKeysWithValues: new.entries.map { ($0.id, $0) })
        var removed: [Slot] = []
        for id in Array(slots.keys) {
            guard let n = newByID[id], let o = oldByID[id], n.sourceFrames == o.sourceFrames,
                  n.rate == o.rate, newAssets[n.asset] == assetByID[o.asset] else {
                if let old = slots.removeValue(forKey: id) { removed.append(old) }
                continue
            }
        }
        _plan = new; auto = Automation(plan: new); assetByID = newAssets
        endA.store(Int(new.endFrame), ordering: .releasing)
        return removed
    }

    /// Moves the playhead to `target`. Deck positions are rebuilt by integrating the same
    /// aligned blocks the renderer uses, so a seek into an overlap restores both decks, rates
    /// and gain automation exactly. EQ filter memory and limiter gain restart from rest
    /// (a few milliseconds of settling), which is inaudible for gain-only plans.
    func seek(to target: Int64) {
        lock.lock(); defer { lock.unlock() }
        let B = Int64(Self.block)
        let t = max(0, min(target, _plan.endFrame))
        let aligned = t - t % B
        frameA.store(Int(t), ordering: .releasing)
        cacheStart = -1
        for s in slots.values { s.pos = nil; s.eq = DeckEQ() }
        limiter = Limiter(rate: Double(_plan.outputRateHz))
        for e in _plan.entries where aligned >= e.outputFrames[0] && aligned < e.outputFrames[1] {
            guard let a = assetByID[e.asset] else { continue }
            let k = Double(a.sourceRateHz) / Double(_plan.outputRateHz)
            var p = Double(e.sourceFrames[0])
            var b = e.outputFrames[0] - e.outputFrames[0] % B
            while b < aligned {
                let lo = max(b, e.outputFrames[0]), hi = min(b + B, e.outputFrames[1])
                if hi > lo { p += auto.rate(entry: e, at: lo) * k * Double(hi - lo) }
                b += B
            }
            ensureSlot(e.id).pos = p
        }
    }

    private var cacheStart: Int64 = -1
    private let cacheL = UnsafeMutablePointer<Float>.allocate(capacity: MixRenderer.block)
    private let cacheR = UnsafeMutablePointer<Float>.allocate(capacity: MixRenderer.block)
    deinit { cacheL.deallocate(); cacheR.deallocate() }

    /// Renders `count` frames into left/right (overwritten). Past the end it writes silence.
    /// Every aligned block is mixed exactly once and served from a cache, so output does not
    /// depend on how callers split their requests.
    func render(count: Int, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>) {
        lock.lock(); defer { lock.unlock() }
        let B = Int64(Self.block)
        var f = Int64(frameA.load(ordering: .relaxed))
        let end = _plan.endFrame
        defer { frameA.store(Int(f), ordering: .releasing) }
        var done = 0
        while done < count {
            if f >= end {
                for i in done..<count { left[i] = 0; right[i] = 0 }
                return
            }
            let bs = f - f % B
            if cacheStart != bs { mixBlock(at: bs, cacheL, cacheR); cacheStart = bs }
            let off = Int(f - bs)
            let n = min(Self.block - off, count - done, Int(end - f))
            for i in 0..<n { left[done + i] = cacheL[off + i]; right[done + i] = cacheR[off + i] }
            f += Int64(n); done += n
        }
    }

    /// Mixes one aligned block of `block` frames starting at absolute output frame `at`.
    private func mixBlock(at start: Int64, _ outL: UnsafeMutablePointer<Float>, _ outR: UnsafeMutablePointer<Float>) {
        let B = Self.block
        for i in 0..<B { outL[i] = 0; outR[i] = 0 }
        let outRate = Double(_plan.outputRateHz)
        for e in _plan.entries where start < e.outputFrames[1] && start + Int64(B) > e.outputFrames[0] {
            guard let a = assetByID[e.asset], let slot = slots[e.id], let deck = slot.deck else { continue }
            let k = Double(a.sourceRateHz) / outRate
            var p = slot.pos ?? Double(e.sourceFrames[0])
            let activeStart = max(start, e.outputFrames[0])
            let activeEnd = min(start + Int64(B), e.outputFrames[1])
            let activeSpan = Float(max(1, activeEnd - activeStart))
            let rate = auto.rate(entry: e, at: activeStart) * k
            let g0 = Float(auto.gain(entry: e, at: activeStart))
            let g1 = Float(auto.gain(entry: e, at: min(start + Int64(B), e.outputFrames[1] - 1)))
            let band = auto.eq(entry: e, at: activeStart)
            var q = slot.eq
            q.update(lowDb: band.low, midDb: band.mid, highDb: band.high, rate: outRate)
            for i in 0..<B {
                let f = start + Int64(i)
                guard f >= e.outputFrames[0], f < e.outputFrames[1] else { continue }
                let (sl, sr) = deck.sample(at: p)
                let g = g0 + (g1 - g0) * Float(f - activeStart) / activeSpan
                var l = Double(sl), r = Double(sr)
                if q.active { (l, r) = q.process(l, r) }
                outL[i] += Float(l) * g; outR[i] += Float(r) * g
                p += rate
            }
            // A block that straddles the entry start only advances by the frames it played.
            slot.pos = p
            slot.eq = q
        }
        for i in 0..<B {
            limiter.process(&outL[i], &outR[i])
            peak = max(peak, abs(outL[i]), abs(outR[i]))
        }
    }

    // MARK: Offline render

    struct Report { var frames: Int64; var peak: Float; var seconds: Double }

    /// Renders the whole plan. Calls `sink(left,right,count)` per chunk; nothing is retained.
    static func renderOffline(plan: MixPlan, resolve: (MixPlan.Asset) -> URL?, from: Int64 = 0, frames: Int64? = nil,
                              sink: (UnsafePointer<Float>, UnsafePointer<Float>, Int) throws -> Void) throws -> Report {
        let r = MixRenderer(plan: plan)
        try r.prepareAll(resolve: resolve)
        if from > 0 { r.seek(to: from) }
        let total = min(frames ?? (plan.endFrame - from), plan.endFrame - from)
        let chunk = 4096
        var l = [Float](repeating: 0, count: chunk), rr = l
        var done: Int64 = 0
        while done < total {
            let n = Int(min(Int64(chunk), total - done))
            l.withUnsafeMutableBufferPointer { lp in rr.withUnsafeMutableBufferPointer { rp in
                r.render(count: n, left: lp.baseAddress!, right: rp.baseAddress!) } }
            try sink(l, rr, n)
            done += Int64(n)
        }
        return Report(frames: done, peak: r.peak, seconds: Double(done) / Double(plan.outputRateHz))
    }

    /// Writes a 32-bit float stereo WAV.
    static func renderToFile(plan: MixPlan, resolve: (MixPlan.Asset) -> URL?, output: URL) throws -> Report {
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(plan.outputRateHz), channels: 2, interleaved: false)!
        let out = try AVAudioFile(forWriting: output, settings: fmt.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4096)!
        return try renderOffline(plan: plan, resolve: resolve) { l, r, n in
            buf.frameLength = AVAudioFrameCount(n)
            buf.floatChannelData![0].update(from: l, count: n); buf.floatChannelData![1].update(from: r, count: n)
            try out.write(from: buf)
        }
    }
}
