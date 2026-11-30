import Foundation
import AVFoundation
var failures = 0
func check(_ c: Bool, _ m: String, line: Int = #line) { if !c { print("  FAIL (line \(line)): \(m)"); failures += 1 } else { print("  ok: \(m)") } }

let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mpr-play-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }

func writeTone(_ name: String, freq: Double, secs: Double, rate: Double = 48000, amp: Float = 0.5) -> URL {
    let url = dir.appendingPathComponent(name)
    let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: false)!
    let f = try! AVAudioFile(forWriting: url, settings: fmt.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    let n = Int(secs * rate); var done = 0
    let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 8192)!
    while done < n {
        let c = min(8192, n - done); buf.frameLength = AVAudioFrameCount(c)
        for i in 0..<c { let v = amp * Float(sin(2 * Double.pi * freq * Double(done + i) / rate)); buf.floatChannelData![0][i] = v; buf.floatChannelData![1][i] = v }
        try! f.write(from: buf); done += c
    }
    return url
}
let a = writeTone("a.wav", freq: 440, secs: 60), b = writeTone("b.wav", freq: 880, secs: 60)
let urls = ["a": a, "b": b]
let resolve: (MixPlan.Asset) -> URL? = { urls[$0.id] }

let json = """
{"version":1,"outputRateHz":48000,"endFrame":5520000,
"assets":[{"id":"a","path":"Music/a.wav","revision":"fixture-a","sourceRateHz":48000},{"id":"b","path":"Music/b.wav","revision":"fixture-b","sourceRateHz":48000}],
"entries":[{"id":"e1","asset":"a","sourceFrames":[0,2880000],"outputFrames":[0,2880000],"rate":[[0,1.0]]},
{"id":"e2","asset":"b","sourceFrames":[0,2880000],"outputFrames":[2640000,5520000],"rate":[[0,1.0]]}],
"transitions":[{"from":"e1","to":"e2","outputFrames":[2640000,2880000],"curve":"equalPowerV1"}],"masterEffects":[]}
"""
let plan = try! JSONDecoder().decode(MixPlan.self, from: Data(json.utf8))

// Capture the whole render in memory (11 MB of float per channel).
var L = [Float](), R = [Float](); L.reserveCapacity(5_520_000); R.reserveCapacity(5_520_000)
let t0 = Date()
let rep = try! MixRenderer.renderOffline(plan: plan, resolve: resolve) { l, r, n in
    L.append(contentsOf: UnsafeBufferPointer(start: l, count: n)); R.append(contentsOf: UnsafeBufferPointer(start: r, count: n))
}
let wall = Date().timeIntervalSince(t0)
print(String(format: "  rendered 115 s of audio in %.2f s (%.0fx realtime)", wall, 115 / wall))
check(rep.frames == 5_520_000 && L.count == 5_520_000, "offline render is exactly 5,520,000 frames (115 s at 48 kHz)")
check(rep.peak <= 0.98 + 1e-6, String(format: "peak %.3f within the limiter ceiling", rep.peak))

func rms(_ x: [Float], _ s: Int, _ n: Int) -> Double { sqrt(x[s..<(s + n)].reduce(0.0) { $0 + Double($1 * $1) } / Double(n)) }
let solo = 0.5 / 2.0.squareRoot()
check(abs(rms(L, 1_000_000, 4800) - solo) < 0.01, "solo section carries unity gain (rms \(String(format: "%.3f", rms(L, 1_000_000, 4800))))")
// Overlap start: outgoing at full, incoming silent.  Overlap midpoint: each at cos/sin(pi/4) = 0.707.
let startOv = 2_640_000
check(abs(Double(L[startOv])) <= 0.51 && amp(L, at: startOv, n: 240, freq: 880) < 0.05, "overlap begins cleanly from outgoing deck")
// Measure each tone's amplitude in the middle of the overlap by projecting onto its frequency.
func amp(_ x: [Float], at s: Int, n: Int, freq: Double) -> Double {
    var c = 0.0, sn = 0.0
    for i in 0..<n { let ph = 2 * Double.pi * freq * Double(s + i) / 48000; c += Double(x[s + i]) * cos(ph); sn += Double(x[s + i]) * sin(ph) }
    return 2 * sqrt(c * c + sn * sn) / Double(n)
}
let mid = startOv + 120_000 - 2400
let ampA = amp(L, at: mid, n: 4800, freq: 440), ampB = amp(L, at: mid, n: 4800, freq: 880)
check(abs(ampA - 0.5 * 0.7071) < 0.02 && abs(ampB - 0.5 * 0.7071) < 0.02, String(format: "equal-power midpoint: A %.3f, B %.3f (expect 0.354)", ampA, ampB))
check(abs(ampA * ampA + ampB * ampB - 0.25) < 0.01, "power sums to unity across the overlap")
check(amp(L, at: 1_000_000, n: 4800, freq: 880) < 0.01 && amp(L, at: 4_000_000, n: 4800, freq: 440) < 0.01, "no bleed outside the overlap")
check(abs(Double(L[5_519_990])) < 0.51 && L.count == 5_520_000, "ends at plan end")

// Seek into the overlap reproduces straight-through audio (both decks, rates and automation restored).
for target in [2_700_000, 2_640_000 + 1, 2_879_999, 3_000_001] {
    var sl = [Float](), sr = [Float]()
    _ = try! MixRenderer.renderOffline(plan: plan, resolve: resolve, from: Int64(target), frames: 2000) { l, r, n in
        sl.append(contentsOf: UnsafeBufferPointer(start: l, count: n)); sr.append(contentsOf: UnsafeBufferPointer(start: r, count: n))
    }
    var maxDiff: Float = 0
    for i in 0..<2000 { maxDiff = max(maxDiff, abs(sl[i] - L[target + i]), abs(sr[i] - R[target + i])) }
    check(maxDiff < 1e-5, "seek to frame \(target): max difference vs straight-through \(maxDiff)")
}

// Rate envelope: playing at 1.1x consumes 10% more source and shortens the render.
var fast = plan
fast.entries[0].rate = [[0, 1.1]]; fast.entries[0].sourceFrames = [0, 2_880_000]
fast.entries[0].outputFrames = [0, Int64(2_880_000 / 1.1)]
fast.entries[1].outputFrames = [fast.entries[0].outputFrames[1] - 240_000, fast.entries[0].outputFrames[1] - 240_000 + 2_880_000]
fast.transitions[0].outputFrames = [fast.entries[1].outputFrames[0], fast.entries[0].outputFrames[1]]
fast.endFrame = fast.entries[1].outputFrames[1]
check((try? PlanMath.validate(fast, portable: false)) != nil, "rate-changed plan validates")
var FL = [Float]()
_ = try! MixRenderer.renderOffline(plan: fast, resolve: resolve) { l, _, n in FL.append(contentsOf: UnsafeBufferPointer(start: l, count: n)) }
let ampFast = amp(FL, at: 100_000, n: 4800, freq: 440 * 1.1)
check(ampFast > 0.45, String(format: "1.1x playback raises pitch to 484 Hz (amp %.3f)", ampFast))

// EQ: a -24 dB low shelf on the incoming deck removes 100 Hz but leaves 4 kHz.
let low = writeTone("low.wav", freq: 100, secs: 5), high = writeTone("high.wav", freq: 4000, secs: 5)
func eqPlan(_ asset: String) -> MixPlan {
    MixPlan(outputRateHz: 48000, endFrame: 240_000, assets: [.init(id: asset, path: asset, revision: "r", sourceRateHz: 48000)],
            entries: [.init(id: "e", asset: asset, sourceFrames: [0, 240_000], outputFrames: [0, 240_000], rate: [[0, 1]],
                            eq: .init(bypass: false, lowDb: [[0, -24]]))], transitions: [])
}
let eqURLs = ["low": low, "high": high]
func renderEQ(_ id: String) -> [Float] {
    var o = [Float]()
    _ = try! MixRenderer.renderOffline(plan: eqPlan(id), resolve: { eqURLs[$0.id] }) { l, _, n in o.append(contentsOf: UnsafeBufferPointer(start: l, count: n)) }
    return o
}
let lowOut = renderEQ("low"), highOut = renderEQ("high")
check(amp(lowOut, at: 100_000, n: 4800, freq: 100) < 0.15, String(format: "low shelf cuts 100 Hz (amp %.3f of 0.5)", amp(lowOut, at: 100_000, n: 4800, freq: 100)))
check(amp(highOut, at: 100_000, n: 4800, freq: 4000) > 0.45, "low shelf leaves 4 kHz alone")

// Limiter: two loud decks summed never exceed the ceiling.
let loud = writeTone("loud.wav", freq: 300, secs: 3, amp: 0.95)
var lp = MixPlan(outputRateHz: 48000, endFrame: 144_000, assets: [.init(id: "l", path: "l", revision: "r", sourceRateHz: 48000)],
                 entries: [.init(id: "x", asset: "l", sourceFrames: [0, 144_000], outputFrames: [0, 144_000], rate: [[0, 1]]),
                           .init(id: "y", asset: "l", sourceFrames: [0, 144_000], outputFrames: [0, 144_000], rate: [[0, 1]])], transitions: [])
lp.endFrame = 144_000
var lpeak: Float = 0
_ = try! MixRenderer.renderOffline(plan: lp, resolve: { _ in loud }) { l, _, n in for i in 0..<n { lpeak = max(lpeak, abs(l[i])) } }
check(lpeak <= 0.981, String(format: "limiter holds two hot decks at %.3f", lpeak))

// Missing source surfaces as an error before any audio is produced.
var threw = false
do { _ = try MixRenderer.renderOffline(plan: plan, resolve: { _ in nil }) { _, _, _ in } } catch { threw = true }
check(threw, "unresolvable source fails before rendering")

// Live queue edit: swapping in a plan that only changes what comes after the render head is
// sample-identical to rendering the edited plan straight through, so the edit cannot be heard.
let headOnly = MixPlan(outputRateHz: 48000, endFrame: 480_000, assets: [.init(id: "a", path: "a", revision: "ra", sourceRateHz: 48000)],
                       entries: [.init(id: "x", asset: "a", sourceFrames: [0, 480_000], outputFrames: [0, 480_000], rate: [[0, 1]])], transitions: [])
var edited = headOnly
edited.assets.append(.init(id: "b", path: "b", revision: "rb", sourceRateHz: 48000))
edited.entries.append(.init(id: "y", asset: "b", sourceFrames: [0, 480_000], outputFrames: [384_000, 864_000], rate: [[0, 1]]))
edited.transitions = [.init(from: "x", to: "y", outputFrames: [384_000, 480_000], curve: "equalPowerV1", technique: "segue")]
edited.endFrame = 864_000
func renderAll(_ r: MixRenderer, _ n: Int) -> [Float] {
    var l = [Float](repeating: 0, count: n), rr = l
    l.withUnsafeMutableBufferPointer { lp in rr.withUnsafeMutableBufferPointer { rp in r.render(count: n, left: lp.baseAddress!, right: rp.baseAddress!) } }
    return l
}
let straight = MixRenderer(plan: edited); try! straight.prepareAll(resolve: resolve)
let reference = renderAll(straight, 864_000)
let live = MixRenderer(plan: headOnly); try! live.prepareAll(resolve: resolve)
var spliced = renderAll(live, 48_000 + 37)                     // odd split: mid-block, like a real producer chunk
check(live.replace(plan: edited, guardFrames: 144_000), "an edit 7 s ahead of the render head is accepted live")
try! live.prepareAll(resolve: resolve)                           // decodes only the new deck
spliced += renderAll(live, 864_000 - spliced.count)
check(spliced == reference, "live plan swap is sample-identical to rendering the edited plan straight through")
let late = MixRenderer(plan: headOnly); try! late.prepareAll(resolve: resolve)
_ = renderAll(late, 360_000)
check(!late.replace(plan: edited, guardFrames: 144_000), "an edit inside the guard window (handoff due in 0.5 s) is refused, so the caller re-seeks")

// Transition EQ on a mid-block entry start must apply (not be skipped when block start < entry start).
let midStart: Int64 = 1024 + 123 // mid-block offset inside block 1024..<2048
var midPlan = MixPlan(outputRateHz: 48000, endFrame: 96_000,
                      assets: [.init(id: "b", path: "b", revision: "rb", sourceRateHz: 48000)],
                      entries: [.init(id: "e1", asset: "b", sourceFrames: [0, 96_000], outputFrames: [0, 48_000], rate: [[0, 1]]),
                                .init(id: "e2", asset: "b", sourceFrames: [0, 96_000 - midStart], outputFrames: [midStart, 96_000], rate: [[0, 1]])],
                      transitions: [.init(from: "e1", to: "e2", outputFrames: [midStart, 48_000], curve: "equalPowerV1",
                                          technique: "bassExchange",
                                          fromEQ: .init(bypass: false, lowDb: [[0, 0], [Double(48_000 - midStart), -24]]),
                                          toEQ: .init(bypass: false, lowDb: [[0, -24], [Double(48_000 - midStart), 0]]))])
let midAuto = Automation(plan: midPlan)
let eqAtStart = midAuto.eq(entry: midPlan.entries[1], at: midStart)
check(abs(eqAtStart.low - (-24)) < 0.01, String(format: "bassExchange incoming EQ starts at -24 dB, not -48 dB (got %.2f)", eqAtStart.low))

print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
