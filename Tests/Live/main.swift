import Foundation
setvbuf(stdout, nil, _IOLBF, 0)
import AVFoundation
var failures = 0
func check(_ c: Bool, _ m: String, line: Int = #line) { if !c { print("  FAIL (line \(line)): \(m)"); failures += 1 } else { print("  ok: \(m)") } }
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mpr-live-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }
func tone(_ n: String, _ f: Double, _ secs: Double) -> URL {
    let url = dir.appendingPathComponent(n)
    let fmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 44100, channels: 2, interleaved: true)!   // != 48k on purpose
    let file = try! AVAudioFile(forWriting: url, settings: fmt.settings, commonFormat: .pcmFormatInt16, interleaved: true)
    let c = Int(secs * 44100); let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(c))!; b.frameLength = AVAudioFrameCount(c)
    for i in 0..<c { let v = Int16(8000 * sin(2 * Double.pi * f * Double(i) / 44100)); b.int16ChannelData![0][2 * i] = v; b.int16ChannelData![0][2 * i + 1] = v }
    try! file.write(from: b); return url
}
let a = tone("a.wav", 440, 12), b = tone("b.wav", 660, 12)
let urls = ["a": a, "b": b]
// 44.1 kHz sources into a 48 kHz plan: 6 s + 6 s with a 2 s overlap = 10 s.
let R = 48000
let plan = MixPlan(outputRateHz: R, endFrame: Int64(10 * R),
    assets: [.init(id: "a", path: "a", revision: "ra", sourceRateHz: 44100), .init(id: "b", path: "b", revision: "rb", sourceRateHz: 44100)],
    entries: [.init(id: "e1", asset: "a", sourceFrames: [0, 264_600], outputFrames: [0, Int64(6 * R)], rate: [[0, 1]]),
              .init(id: "e2", asset: "b", sourceFrames: [0, 264_600], outputFrames: [Int64(4 * R), Int64(10 * R)], rate: [[0, 1]])],
    transitions: [.init(from: "e1", to: "e2", outputFrames: [Int64(4 * R), Int64(6 * R)], curve: "equalPowerV1")])
try! PlanMath.validate(plan, portable: false)

let player = MixPlayer(plan: plan, resolve: { urls[$0.id] })
let tapBytes = NSLock(); var tapped = 0
var finished = false
player.onFinished = { finished = true }
player.setLocalMuted(true)                       // silent test; the tap must still get full-level audio
player.startNetworkTap { d in tapBytes.lock(); tapped += d.count; tapBytes.unlock() }
let t0 = Date()
try! player.start()
Thread.sleep(forTimeInterval: 1.5)
let f1 = player.currentFrame
check(player.isPlaying && f1 > Int64(0.8 * Double(R)) && f1 < Int64(2.2 * Double(R)), "playhead advances with the device clock (frame \(f1) after ~1.5 s)")
tapBytes.lock(); let t1 = tapped; tapBytes.unlock()
check(t1 > 100_000, "network tap receives processed PCM while local output is muted (\(t1) bytes)")
// Seek into the overlap while playing: both decks live.
try! player.seek(to: Int64(5 * R))
Thread.sleep(forTimeInterval: 0.6)
let f2 = player.currentFrame
check(f2 >= Int64(5 * R) && f2 < Int64(6.2 * Double(R)), "seek into the overlap lands at \(String(format: "%.2f", Double(f2) / Double(R))) s")
// Pause holds the position; resume continues.
player.pause(); let fp = player.currentFrame; Thread.sleep(forTimeInterval: 0.4)
check(player.currentFrame == fp, "pause holds the playhead")
player.resume()
let deadline = Date().addingTimeInterval(8)
while !finished && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
check(finished, "onFinished fires after the last frame is delivered")
check(player.currentFrame >= Int64(9.9 * Double(R)), "playhead reaches the end (\(player.currentFrame) of \(plan.endFrame))")
print("  underruns during test: \(player.underrunCount), wall \(String(format: "%.1f", Date().timeIntervalSince(t0))) s")
check(player.underrunCount <= 1, "no underruns beyond the initial start")
// Unplayable source surfaces before audio and is reported.
var lost = false
let p2 = MixPlayer(plan: plan, resolve: { $0.id == "a" ? nil : urls[$0.id] }); p2.onSourceLost = { _, _ in lost = true }
p2.setLocalMuted(true)
var threw = false; do { try p2.start() } catch { threw = true }
check(threw && lost, "missing source fails start and is reported")
// Live effect slot: an Audio Unit goes in and out of a playing mix without a restart; the tap still gets audio.
func spin(_ s: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(s)) }
var limiter: AVAudioUnit?
var gotUnit = false
AVAudioUnit.instantiate(with: AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: 0x6c6d7472 /* lmtr */, componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0), options: []) { u, _ in limiter = u; gotUnit = true }
let waitUnit = Date().addingTimeInterval(5); while !gotUnit && Date() < waitUnit { spin(0.05) }
check(limiter != nil, "an Apple effect Audio Unit can be instantiated for the test")
if let limiter {
    let p3 = MixPlayer(plan: plan, resolve: { urls[$0.id] })
    let b3 = NSLock(); var tapped3 = 0
    p3.setLocalMuted(true)
    p3.startNetworkTap { d in b3.lock(); tapped3 += d.count; b3.unlock() }
    try! p3.start()
    spin(0.6)
    let before = p3.currentFrame
    b3.lock(); let tapBefore = tapped3; b3.unlock()
    p3.setEffect(limiter)
    spin(0.8)
    let during = p3.currentFrame
    b3.lock(); let tapDuring = tapped3; b3.unlock()
    check(p3.effect === limiter, "the effect is in the graph")
    check(p3.isPlaying && during > before + Int64(0.4 * Double(R)), "inserting an effect does not stop or restart playback (frame \(before) -> \(during))")
    check(tapDuring > tapBefore + 50_000, "the tap keeps receiving audio through the effect (\(tapBefore) -> \(tapDuring) bytes)")
    limiter.auAudioUnit.shouldBypassEffect = true
    spin(0.4)
    check(p3.currentFrame > during, "bypassing keeps the audio flowing and the playhead moving")
    let afterBypass = p3.currentFrame
    p3.setEffect(nil)
    spin(0.6)
    check(p3.effect == nil && p3.currentFrame > afterBypass + Int64(0.3 * Double(R)), "removing the effect does not stop playback either")
    b3.lock(); let tapEnd = tapped3; b3.unlock()
    check(tapEnd > tapDuring, "and the tap keeps flowing after the effect is gone")
    // The same unit can go into the next player once the first has let go of it.
    p3.setEffect(limiter); p3.setEffect(nil); p3.stop()
    let p4 = MixPlayer(plan: plan, resolve: { urls[$0.id] })
    p4.setEffect(limiter)
    check(p4.effect === limiter, "a unit released by one player can be given to the next")
    p4.setEffect(nil); p4.stop()
    // Stopping a player that still holds the unit (a failed start, a re-seek, a dropped player) must let go of it.
    let p5 = MixPlayer(plan: plan, resolve: { urls[$0.id] })
    p5.setEffect(limiter)
    p5.setLocalMuted(true)
    try! p5.start(); spin(0.3)
    p5.stop()
    check(p5.effect == nil, "stop() detaches the effect from the engine")
    let p6 = MixPlayer(plan: plan, resolve: { urls[$0.id] })
    p6.setEffect(limiter)
    check(p6.effect === limiter, "the same unit goes into a new player after a stop that did not remove it first")
    var p7: MixPlayer? = MixPlayer(plan: plan, resolve: { urls[$0.id] })
    p6.setEffect(nil)
    p7?.setEffect(limiter)
    p7 = nil                                           // dropped without stop()
    let p8 = MixPlayer(plan: plan, resolve: { urls[$0.id] })
    p8.setEffect(limiter)
    check(p8.effect === limiter, "a player dropped without stop() also lets go of its unit")
    p8.setEffect(nil); p6.stop(); p8.stop()
}
// Is the effect actually in the signal path? A one-band EQ with -24 dB of gain cuts the tap's level to about 6%, so the
// peak of the tap's int16 samples tells wet from dry (a limiter on this quiet tone would not). The tap is read in windows
// that start after the graph change has settled, and the playhead and underruns are checked across each change.
do {
    let eq = AVAudioUnitEQ(numberOfBands: 1)
    eq.globalGain = -24
    let pl = MixPlayer(plan: plan, resolve: { urls[$0.id] })
    let lock = NSLock(); var chunks: [Data] = []
    pl.setLocalMuted(true)
    pl.startNetworkTap { d in lock.lock(); chunks.append(d); lock.unlock() }
    try! pl.start(); spin(0.5)
    var aligned = true
    func window(_ s: TimeInterval) -> Int {
        lock.lock(); chunks.removeAll(); lock.unlock()
        spin(s)
        lock.lock(); defer { lock.unlock() }
        var peak = 0
        for d in chunks {
            if d.count % 6 != 0 { aligned = false }
            d.withUnsafeBytes { raw in
                var i = 0
                while i + 2 < raw.count {
                    let b0 = Int32(raw[i]), b1 = Int32(raw[i + 1]), b2 = Int32(Int8(bitPattern: raw[i + 2]))
                    let sample = (b2 << 16) | (b1 << 8) | b0
                    peak = max(peak, Int(abs(sample)))
                    i += 3
                }
            }
        }
        return peak
    }
    let dry = window(0.5)
    let u0 = pl.underrunCount, f0 = pl.currentFrame
    pl.setEffect(eq); spin(0.4)
    let wet = window(0.5)
    let f1 = pl.currentFrame
    pl.setEffect(nil); spin(0.4)
    let back = window(0.5)
    check(aligned, "every 24-bit stereo tap chunk is 6-byte frame aligned")
    check(dry > 250_000, "the tap carries a real 24-bit signal to compare (dry peak \(dry))")
    check(wet < Int(0.3 * Double(dry)), "with the EQ at -24 dB the tap's peak falls well below dry (\(wet) against \(dry))")
    check(abs(back - dry) < max(dry / 10, 1), "after removing it the peak is back to dry (\(back) against \(dry))")
    check(f1 > f0 + Int64(0.8 * Double(R)) && pl.currentFrame > f1, "the playhead moves forward through insert and remove (\(f0) -> \(f1) -> \(pl.currentFrame))")
    check(pl.underrunCount == u0, "no underruns across insert and remove (\(u0) -> \(pl.underrunCount))")
    pl.stop()
    let pl2 = MixPlayer(plan: plan, resolve: { urls[$0.id] })
    pl2.setEffect(eq)
    check(pl2.effect === eq, "the same EQ unit goes into a second player after the first stopped")
    pl2.stop()
}
// NetworkLookahead: holds local playhead during pre-roll while streaming upcoming audio ahead, then tracks ahead and stops instantly on pause.
do {
    let lp = MixPlayer(plan: plan, resolve: { urls[$0.id] })
    lp.setLocalMuted(true)
    let netLock = NSLock(); var netBytes = 0
    lp.startNetworkTap(bits: 24, leadSeconds: 0.40) { d in netLock.lock(); netBytes += d.count; netLock.unlock() }
    try! lp.start()
    spin(0.18)
    netLock.lock(); let preRollFrames = Int64(netBytes / 6); netLock.unlock()
    check(lp.isPlaying && lp.currentFrame == 0 && preRollFrames > 4000,
          "during pre-roll local playhead holds at 0 while upcoming network audio streams ahead (netFrames=\(preRollFrames))")
    spin(0.60)
    netLock.lock(); let runningNetFrames = Int64(netBytes / 6); netLock.unlock()
    let localFrame = lp.currentFrame
    check(localFrame > Int64(0.20 * Double(R)) && runningNetFrames >= localFrame + Int64(0.30 * Double(R)),
          "after pre-roll local playhead advances and network audio stays ~0.4 s ahead (local=\(localFrame), net=\(runningNetFrames))")
    lp.updateNetworkLead(seconds: 0.60)
    spin(0.35)
    netLock.lock(); let shiftedNetFrames = Int64(netBytes / 6); netLock.unlock()
    let shiftedLocal = lp.currentFrame
    check(shiftedNetFrames >= shiftedLocal + Int64(0.50 * Double(R)),
          "updateNetworkLead shifts lookahead cleanly in place (local=\(shiftedLocal), net=\(shiftedNetFrames))")
    check(lp.underrunCount == 0, "lookahead pre-roll and handoff add zero audio underruns (\(lp.underrunCount))")
    lp.pause()
    spin(0.05)
    let pausedLocal = lp.currentFrame
    netLock.lock(); let pausedNet = netBytes; netLock.unlock()
    spin(0.20)
    netLock.lock(); let afterPauseNet = netBytes; netLock.unlock()
    check(!lp.isPlaying && lp.currentFrame == pausedLocal && afterPauseNet == pausedNet,
          "pause stops both local playhead and network lookahead immediately")
    lp.stop()
}
// VST3 to Audio Unit twin matching is by name, ignoring spaces and the vendor prefix Audio Units add.
check(AudioUnitHost.twin(ofVST3: "ValhallaSupermassive", among: ["Wider", "Valhalla Supermassive"]) == 1, "a VST3 finds its Audio Unit twin despite spacing")
check(AudioUnitHost.twin(ofVST3: "Wider", among: ["Valhalla DSP, LLC: ValhallaSupermassive", "Wider"]) == 1, "an exact name wins")
check(AudioUnitHost.twin(ofVST3: "Nothing Here", among: ["Wider"]) == nil && AudioUnitHost.twin(ofVST3: "", among: ["Wider"]) == nil, "a VST3 with no twin is reported as not hostable")
player.stop(); p2.stop()
print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
