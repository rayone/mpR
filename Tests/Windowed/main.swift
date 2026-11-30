import Foundation
setvbuf(stdout, nil, _IOLBF, 0)
import AVFoundation
// Long and compressed sources through the windowed decks: seeks must reproduce straight-through audio,
// and the decoded chunks held in memory must follow the playhead window, not the track length.
var failures = 0
func check(_ c: Bool, _ m: String, line: Int = #line) { if !c { print("  FAIL (line \(line)): \(m)"); failures += 1 } else { print("  ok: \(m)") } }
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mpr-windowed-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }

// A 4 minute stereo sweep-ish signal: two sines whose frequencies drift, so every second differs.
let secs = 240, sr = 44100.0
let wav = dir.appendingPathComponent("long.wav")
do {
    let fmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sr, channels: 2, interleaved: true)!
    let f = try! AVAudioFile(forWriting: wav, settings: fmt.settings, commonFormat: .pcmFormatInt16, interleaved: true)
    let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 44100)!; b.frameLength = 44100
    for s in 0..<secs {
        for i in 0..<44100 {
            let t = Double(s * 44100 + i) / sr
            b.int16ChannelData![0][2 * i] = Int16(6000 * sin(2 * Double.pi * (200 + 2 * t) * t / 8))
            b.int16ChannelData![0][2 * i + 1] = Int16(6000 * sin(2 * Double.pi * (300 + 3 * t) * t / 8))
        }
        try! f.write(from: b)
    }
}
let aac = dir.appendingPathComponent("long.m4a")
let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
p.arguments = ["-f", "m4af", "-d", "aac", "-b", "128000", wav.path, aac.path]
try! p.run(); p.waitUntilExit()
guard p.terminationStatus == 0 else { print("SKIP: afconvert unavailable"); exit(0) }

let R = 48000
func plan(_ url: URL) -> MixPlan {
    let frames = Int64(secs) * 44100, out = Int64(secs * R)
    return MixPlan(outputRateHz: R, endFrame: out,
        assets: [.init(id: "a", path: "a", revision: "r", sourceRateHz: 44100)],
        entries: [.init(id: "e1", asset: "a", sourceFrames: [0, frames], outputFrames: [0, out], rate: [[0, 1]])], transitions: [])
}

for (label, url) in [("WAV", wav), ("AAC", aac)] {
    let pl = plan(url)
    let resolve: (MixPlan.Asset) -> URL? = { _ in url }
    // Reference: whole entry decoded, rendered at a few absolute frames.
    let ref = MixRenderer(plan: pl); try! ref.prepareAll(resolve: resolve)
    func render(_ r: MixRenderer, at frame: Int64, count: Int) -> ([Float], [Float]) {
        r.seek(to: frame)
        var l = [Float](repeating: 0, count: count), rr = l
        l.withUnsafeMutableBufferPointer { lp in rr.withUnsafeMutableBufferPointer { rp in r.render(count: count, left: lp.baseAddress!, right: rp.baseAddress!) } }
        return (l, rr)
    }
    // Windowed: prepare only a window around the target, as MixPlayer's prefetch does.
    let win = MixRenderer(plan: pl)
    var worst: Float = 0
    for target in [0, 20 * R, 120 * R + 17, 60 * R, 235 * R, 3 * R + 5].map(Int64.init) {
        try! win.prepare(entryID: "e1", resolve: resolve, window: max(0, target - Int64(2 * R))...(target + Int64(10 * R)))
        let a = render(win, at: target, count: 4096), b = render(ref, at: target, count: 4096)
        for i in 0..<4096 { worst = max(worst, abs(a.0[i] - b.0[i]), abs(a.1[i] - b.1[i])) }
    }
    check(worst < 1e-6, "\(label): windowed audio equals the fully decoded render at six positions, forward and back (max diff \(worst))")
    let chunks = ref.residentChunks, held = win.residentChunks
    print("  \(label): full decode holds \(chunks) chunks, windowed holds \(held)")
    check(held > 0 && held <= 4 && held < chunks / 4, "\(label): windowed memory is a few chunks, not the track (\(held) of \(chunks))")
}

// MixPlayer end to end on the AAC: start, seek around, memory stays bounded while playing.
let aacPlan = plan(aac)
let player = MixPlayer(plan: aacPlan, resolve: { _ in aac })
player.setLocalMuted(true)
let t0 = Date(); try! player.start(at: 0)
print(String(format: "  AAC start blocked %.0f ms (M5 Max; the M3 figure is pending)", Date().timeIntervalSince(t0) * 1000))
for target in [150, 10, 200, 90] {
    let t = Date(); try! player.seek(to: Int64(target * R))
    print(String(format: "  AAC seek to %d s blocked %.0f ms", target, Date().timeIntervalSince(t) * 1000))
    Thread.sleep(forTimeInterval: 0.6)
    check(player.currentFrame >= Int64(target * R), "playhead continues from \(target) s after the seek (frame \(player.currentFrame))")
}
Thread.sleep(forTimeInterval: 6)
check(player.residentChunks <= 12, "memory stays bounded while playing: \(player.residentChunks) chunks resident (\(player.residentChunks * 2 * 4 * (1 << 18) / 1_000_000) MB at most)")
check(player.underrunCount <= 2, "few underruns across the seeks (\(player.underrunCount))")
player.stop()
print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
