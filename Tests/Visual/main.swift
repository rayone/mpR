import Foundation
import Metal
import AppKit
setvbuf(stdout, nil, _IOLBF, 0)
var failures = 0
func check(_ c: Bool, _ m: String) { if !c { print("  FAIL: \(m)"); failures += 1 } else { print("  ok: \(m)") } }

// 1. Analyzer calibration: sines at known levels must read monotonically with headroom, and 0 dBFS must not clip below it.
func read(level db: Double, hz: Double = 1000) -> Float {
    let a = SpectrumAnalyzer(); let amp = Float(pow(10, db / 20)); var buf = [Float](repeating: 0, count: 2048)
    for c in 0..<4 { for i in 0..<2048 { buf[i] = amp * Float(sin(2 * Double.pi * hz * Double(c * 2048 + i) / 48000)) }
        buf.withUnsafeBufferPointer { a.feed(left: $0.baseAddress!, right: $0.baseAddress!, count: 2048, sampleRate: 48000) } }
    return a.snapshot(decay: 0).max()!
}
let levels = [-60.0, -40.0, -20.0, -6.0, 0.0].map { read(level: $0) }
print("  sine readings at -60,-40,-20,-6,0 dBFS:", levels.map { String(format: "%.2f", $0) })
check(zip(levels, levels.dropFirst()).allSatisfy { $0 < $1 }, "readings rise strictly with level (no saturation below 0 dBFS)")
check(levels[2] < 0.9 && levels[3] > 0.9 && levels[4] > 0.97, "-20 dBFS has headroom (below 0.9), -6 dBFS is near the top, 0 dBFS reaches it")
check(abs(Double(levels[4] - levels[3]) * 90 - 6) < 1.5, "6 dB step reads about 6 dB on the 90 dB scale")
let an = SpectrumAnalyzer()
func band(_ hz: Float) -> Int { Int(log(hz / SpectrumAnalyzer.lowHz) / log(SpectrumAnalyzer.highHz / SpectrumAnalyzer.lowHz) * Float(SpectrumAnalyzer.bins)) }
var l = [Float](repeating: 0, count: 2048)
for chunk in 0..<4 { for i in 0..<2048 { l[i] = Float(sin(2 * Double.pi * 1000 * Double(chunk * 2048 + i) / 48000)) }
    l.withUnsafeBufferPointer { an.feed(left: $0.baseAddress!, right: $0.baseAddress!, count: 2048, sampleRate: 48000) } }
let s = an.snapshot()
check(s.firstIndex(of: s.max()!)! >= band(1000) - 1 && s.firstIndex(of: s.max()!)! <= band(1000) + 1, "the peak sits at the 1 kHz band")
check(s[band(10000)] < 0.5 && s[band(100)] < 0.5, "away from 1 kHz the spectrum stays low")

// Stereo scope (1024 samples + AGC) + width + bass pulse check.
do {
    let stereo = SpectrumAnalyzer()
    var lBuf = [Float](repeating: 0, count: 2048), rBuf = [Float](repeating: 0, count: 2048)
    for i in 0..<2048 {
        let wave = 0.08 * Float(sin(2 * Double.pi * 60 * Double(i) / 48000))
        lBuf[i] = wave; rBuf[i] = -0.3 * wave
    }
    for _ in 0..<6 {
        lBuf.withUnsafeBufferPointer { lp in rBuf.withUnsafeBufferPointer { rp in
            stereo.feed(left: lp.baseAddress!, right: rp.baseAddress!, count: 2048, sampleRate: 48000)
        } }
        _ = stereo.snapshot()
    }
    let scopePeak = stereo.scopePairs.map { max(abs($0.x), abs($0.y)) }.max() ?? 0
    check(stereo.scopePairs.count == SpectrumAnalyzer.scopeCount && SpectrumAnalyzer.scopeCount == 1024
          && stereo.stereoWidth > 0.5 && stereo.bassPulse > 0.05 && scopePeak > 0.25 && scopePeak <= 1.2,
          String(format: "stereo metrics report width %.2f, bassPulse %.2f, AGC peak %.2f across %d scope samples", stereo.stereoWidth, stereo.bassPulse, scopePeak, stereo.scopePairs.count))
}

// 2. Renderer: shaders compile, frames are not blank, waterfall shows the spectrum shape, flat view too.
guard let dev = MTLCreateSystemDefaultDevice(), let r = WaterfallRenderer(device: dev) else { print("  FAIL: renderer init", "\(String(describing: WaterfallRenderer(device: MTLCreateSystemDefaultDevice()!)?.lastError))"); exit(1) }
check(true, "Metal library compiled and pipelines created on \(dev.name)")
/// Repeatable noise in 0...1, so the frames this suite renders (and the pixel counts it asserts on) are the same every run.
func noise(_ t: Double, _ b: Int) -> Float {
    var h = UInt32(truncatingIfNeeded: Int(t * 1000) &* 2654435761 &+ b &* 40503)
    h ^= h >> 15; h = h &* 2246822519; h ^= h >> 13
    return Float(h % 1000) / 1000
}
func spectrum(_ t: Double) -> [Float] {   // moving ridge plus a bass body
    (0..<128).map { b in
        let x = Float(b) / 127
        let ridge = exp(-pow((x - Float(0.45 + 0.2 * sin(t * 0.6))) / 0.06, 2))
        let bass = 0.75 * exp(-pow(x / 0.12, 2))
        return min(1, 0.12 + bass + 0.6 * ridge + 0.04 * noise(t, b))
    }
}
let syntheticScope: [SIMD2<Float>] = (0..<SpectrumAnalyzer.scopeCount).map { i in
    let th = Float(i) / Float(SpectrumAnalyzer.scopeCount) * 6.28318 * 2
    return SIMD2(0.55 * sin(th), 0.55 * cos(th * 1.5))
}
for i in 0..<160 { let sp = spectrum(Double(i) / 6); r.push(sp, peaks: sp.map { min($0 + 0.08, 1) }, scope: syntheticScope, audio: SIMD4(0.65, 0.55, 0.45, 0.7)) }
let outDir = ProcessInfo.processInfo.environment["MPR_VISUAL_OUT"] ?? NSTemporaryDirectory() + "mpr-visual"; try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
func png(_ px: [UInt8], _ w: Int, _ h: Int, _ name: String) {
    var rgba = px; for i in stride(from: 0, to: rgba.count, by: 4) { rgba.swapAt(i, i + 2) }
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: w * 4, bitsPerPixel: 32)!
    rgba.withUnsafeBufferPointer { memcpy(rep.bitmapData!, $0.baseAddress!, rgba.count) }
    try? rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(outDir)/\(name).png"))
}
func stats(_ px: [UInt8], canvas: (UInt8, UInt8, UInt8)) -> (nonCanvas: Double, maxLum: Int, distinct: Int) {
    var non = 0; var mx = 0; var set = Set<UInt32>()
    for i in stride(from: 0, to: px.count, by: 4) {
        let b = px[i], g = px[i + 1], rr = px[i + 2]
        if abs(Int(b) - Int(canvas.2)) > 6 || abs(Int(g) - Int(canvas.1)) > 6 || abs(Int(rr) - Int(canvas.0)) > 6 { non += 1 }
        mx = max(mx, Int(rr) + Int(g) + Int(b)); set.insert(UInt32(b) | UInt32(g) << 8 | UInt32(rr) << 16)
    }
    return (Double(non) / Double(px.count / 4), mx / 3, set.count)
}
let W = 1400, H = 760
var results: [(String, (nonCanvas: Double, maxLum: Int, distinct: Int))] = []
for (mode, cam, name) in [(WaterfallRenderer.Mode.waterfall, WaterfallRenderer.Camera.low, "night_waterfall_low"), (.waterfall, .overhead, "night_waterfall_overhead"),
                          (.waterfall, .front, "night_waterfall_front"), (.flat, .low, "night_flat")] {
    r.mode = mode; r.camera = cam
    guard let px = r.renderOffscreen(width: W, height: H) else { check(false, "\(name) rendered (\(r.lastError ?? "?"))"); continue }
    png(px, W, H, name); let st = stats(px, canvas: (0x1a, 0x1b, 0x26)); results.append((name, st))
    let floor = name.contains("front") ? 0.05 : 0.08   // edge-on rows overlap, so fewer pixels differ from the canvas
    check(st.nonCanvas > floor && st.distinct > 200, String(format: "%@: %.0f%% of pixels drawn, %d distinct colours, brightest %d", name, st.nonCanvas * 100, st.distinct, st.maxLum))
    if name == "night_waterfall_low" {
        var reds = 0
        for i in stride(from: 0, to: px.count, by: 4) {
            let b = Int(px[i]), g = Int(px[i + 1]), rr = Int(px[i + 2])
            if rr > g + 30 && rr > b + 30 && rr > 140 { reds += 1 }
        }
        check(reds > 80, "night waterfall peaks are red-dominant (\(reds) pixels with R well above G and B)")
    }
}
// Orbit camera: the home orbit reproduces each preset exactly, clamping holds, and extreme angles still draw the ridges.
func reds(_ px: [UInt8]) -> Int {
    var n = 0
    for i in stride(from: 0, to: px.count, by: 4) { let b = Int(px[i]), g = Int(px[i + 1]), rr = Int(px[i + 2]); if rr > g + 30 && rr > b + 30 && rr > 140 { n += 1 } }
    return n
}
r.mode = .waterfall
for cam in WaterfallRenderer.Camera.allCases {
    r.camera = cam; r.orbit = nil
    let preset = r.renderOffscreen(width: 320, height: 180)!
    r.orbit = WaterfallRenderer.home(cam)
    let viaOrbit = r.renderOffscreen(width: 320, height: 180)!
    let diff = zip(preset, viaOrbit).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
    check(Double(diff) / Double(preset.count) < 0.5, String(format: "%@: the home orbit draws the same frame as the preset (mean diff %.3f)", cam.rawValue, Double(diff) / Double(preset.count)))
}
r.camera = .low; r.orbit = nil
let home = WaterfallRenderer.home(.low)
r.orbit = .init(yaw: 9, pitch: -1, distance: 0.01)
check(r.orbit!.pitch == WaterfallRenderer.Orbit.pitchRange.lowerBound && r.orbit!.distance == WaterfallRenderer.Orbit.distanceRange.lowerBound && abs(r.orbit!.yaw) <= .pi,
      "out-of-range orbit clamps: pitch to the floor limit, distance to the nearest zoom, yaw wrapped to ±180°")
r.orbit = .init(yaw: 0, pitch: 3, distance: 99)
check(r.orbit!.pitch == WaterfallRenderer.Orbit.pitchRange.upperBound && r.orbit!.distance == WaterfallRenderer.Orbit.distanceRange.upperBound, "pitch stops short of straight down; distance stops at the farthest zoom")
r.orbit = .init(yaw: .nan, pitch: .infinity, distance: .nan)
check(r.orbit!.yaw.isFinite && r.orbit!.pitch.isFinite && r.orbit!.distance.isFinite, "non-finite input never reaches the camera")
let deg: Float = .pi / 180
for (name, o) in [("yaw_plus60", WaterfallRenderer.Orbit(yaw: home.yaw + 60 * deg, pitch: home.pitch, distance: home.distance)),
                  ("yaw_minus60", .init(yaw: home.yaw - 60 * deg, pitch: home.pitch, distance: home.distance)),
                  ("pitch15", .init(yaw: home.yaw, pitch: 15 * deg, distance: home.distance)),
                  ("pitch70", .init(yaw: home.yaw, pitch: 70 * deg, distance: home.distance)),
                  ("nearest", .init(yaw: home.yaw, pitch: home.pitch, distance: WaterfallRenderer.Orbit.distanceRange.lowerBound)),
                  ("farthest", .init(yaw: home.yaw, pitch: home.pitch, distance: WaterfallRenderer.Orbit.distanceRange.upperBound))] {
    r.orbit = o
    guard let px = r.renderOffscreen(width: W, height: H) else { check(false, "orbit \(name) rendered"); continue }
    png(px, W, H, "night_orbit_" + name)
    let st = stats(px, canvas: (0x1a, 0x1b, 0x26)), red = reds(px)
    // At the nearest zoom the camera sits inside the ridges and the tips fall outside the frame, so only the drawn fraction is asserted there.
    check(st.nonCanvas > 0.04 && (name == "nearest" || red > 20), String(format: "orbit %@: %.0f%% drawn, %d red peak pixels", name, st.nonCanvas * 100, red))
}
// A fling turns the view and comes to rest within 0.6 s; a double-click ease returns exactly to the preset.
r.orbit = home; r.advance(now: 100); r.fling([3, 0]); r.advance(now: 100.016)
let moved = r.currentOrbit.yaw
var t = 100.016; while t < 100.62 { t += 1.0 / 60; r.advance(now: t) }
let rest = r.currentOrbit.yaw; t += 0.1; r.advance(now: t)
check(moved != home.yaw && r.currentOrbit.yaw == rest, "a fling turns the view, then stops within 0.6 s")
r.resetOrbit(animated: true, now: t); r.advance(now: t + 0.15)
let midway = r.orbit; r.advance(now: t + 0.31)
check(midway != nil && r.orbit == nil && r.currentOrbit == home, "double-click eases back to the preset in 0.3 s")
r.orbit = nil
// Day theme
r.canvasHex = 0xe1e2e7; r.rampHex = [0xd0d5e3, 0x92a6d5, 0x2e7de9, 0x007197, 0x587539, 0x8c6c3e, 0xb15c00, 0xf52a65]
for (mode, name) in [(WaterfallRenderer.Mode.waterfall, "day_waterfall_low"), (.flat, "day_flat")] {
    r.mode = mode; r.camera = .low
    guard let px = r.renderOffscreen(width: W, height: H) else { continue }
    png(px, W, H, name); let st = stats(px, canvas: (0xe1, 0xe2, 0xe7))
    check(st.nonCanvas > 0.08 && st.distinct > 200, String(format: "%@: %.0f%% drawn", name, st.nonCanvas * 100))
}
// All 7 visualizer modes render cleanly in both opaque and seeThrough modes.
r.canvasHex = 0x1a1b26; r.rampHex = [0x16161e, 0x394b70, 0x7aa2f7, 0x7dcfff, 0x9ece6a, 0xe0af68, 0xff9e64, 0xf7768e]
r.camera = .low; r.orbit = nil
for mode in WaterfallRenderer.Mode.allCases {
    r.mode = mode; r.seeThrough = false
    guard let opaquePx = r.renderOffscreen(width: W, height: H) else { check(false, "\(mode.rawValue) opaque failed"); continue }
    if mode == .phase { png(opaquePx, W, H, "night_phase"); print("  saved \(outDir)/night_phase.png") }
    let st = stats(opaquePx, canvas: (0x1a, 0x1b, 0x26))
    let minDraw = (mode == .phase) ? 0.015 : 0.04
    check(st.nonCanvas > minDraw && st.distinct > 60,
          String(format: "mode '%@' opaque: %.1f%% drawn, %d distinct colours", mode.rawValue, st.nonCanvas * 100, st.distinct))
    r.seeThrough = true
    guard let clearPx = r.renderOffscreen(width: W, height: H) else { check(false, "\(mode.rawValue) seeThrough failed"); continue }
    let visibleAlpha = stride(from: 3, to: clearPx.count, by: 4).filter { clearPx[$0] > 8 }.count
    check(visibleAlpha > 500, "mode '\(mode.rawValue)' seeThrough emits non-zero premultiplied alpha (\(visibleAlpha) pixels)")
}
// 3D Phase & Aurora interactivity, pan clamping, and backwards-compatible Orbit JSON decode.
check(WaterfallRenderer.Mode.phase.isInteractive3D && WaterfallRenderer.Mode.aurora.isInteractive3D && !WaterfallRenderer.Mode.flat.isInteractive3D,
      "Phase and Aurora are interactive 3D while Spectrum + History stays 2D")
if let legacy = #"{"yaw":0.5,"pitch":0.4,"distance":3.0}"#.data(using: .utf8),
   let decoded = try? JSONDecoder().decode(WaterfallRenderer.Orbit.self, from: legacy) {
    check(decoded.panX == 0 && decoded.panY == 0 && decoded.yaw == 0.5, "legacy 3-field Orbit JSON decodes with zero pan")
} else { check(false, "legacy 3-field Orbit JSON decode failed") }
r.orbit = .init(yaw: 0, pitch: 0.4, distance: 3.0, panX: 9, panY: -9)
check(r.orbit!.panX == WaterfallRenderer.Orbit.panRange.upperBound && r.orbit!.panY == WaterfallRenderer.Orbit.panRange.lowerBound,
      "orbit pan clamps cleanly to panRange")
r.orbit = .init(yaw: 0, pitch: 0.4, distance: 3.0, panX: .nan, panY: .infinity)
check(r.orbit!.panX == 0 && r.orbit!.panY == 0, "non-finite pan values sanitize to 0")
r.seeThrough = false; r.camera = .low
for mode in [WaterfallRenderer.Mode.phase, .aurora] {
    r.mode = mode; r.orbit = nil
    guard let basePx = r.renderOffscreen(width: 480, height: 270) else { check(false, "\(mode.rawValue) base render failed"); continue }
    r.rotate(yaw: 0.7, pitch: 0.35); r.pan(dx: 0.2, dy: -0.15)
    guard let pannedPx = r.renderOffscreen(width: 480, height: 270) else { check(false, "\(mode.rawValue) orbited/panned failed"); continue }
    let delta = zip(basePx, pannedPx).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) } / max(basePx.count, 1)
    let st = stats(pannedPx, canvas: (0x1a, 0x1b, 0x26))
    check(delta > 1 && st.nonCanvas > 0.015, "3D \(mode.rawValue) responds to orbit & pan cleanly (mean diff \(delta))")
    r.resetOrbit(animated: true, now: 200); r.advance(now: 200.35)
    check(r.orbit == nil && r.currentOrbit.panX == 0 && r.currentOrbit.panY == 0, "\(mode.rawValue) resetOrbit clears yaw, pitch, and pan")
}
r.orbit = nil
r.seeThrough = false; r.mode = .waterfall; r.camera = .low

// Frame cost: push + draw 300 frames at 1400x760 in the waterfall.
r.canvasHex = 0x1a1b26; r.rampHex = [0x16161e, 0x394b70, 0x7aa2f7, 0x7dcfff, 0x9ece6a, 0xe0af68, 0xff9e64, 0xf7768e]; r.mode = .waterfall; r.camera = .low

// Cover-art palette extraction & animated ramp easing.
func solidImage(r: CGFloat, g: CGFloat, b: CGFloat) -> CGImage {
    let ctx = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 256,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
    return ctx.makeImage()!
}
func rgbComponents(_ hex: UInt32) -> (Int, Int, Int) { (Int((hex >> 16) & 255), Int((hex >> 8) & 255), Int(hex & 255)) }
let warmRamp = CoverPalette.ramp(from: solidImage(r: 0.92, g: 0.25, b: 0.12), isDark: true)
let coolRamp = CoverPalette.ramp(from: solidImage(r: 0.08, g: 0.55, b: 0.92), isDark: true)
let grayRamp = CoverPalette.ramp(from: solidImage(r: 0.50, g: 0.50, b: 0.50), isDark: true)
let warmDay = CoverPalette.ramp(from: solidImage(r: 0.92, g: 0.25, b: 0.12), isDark: false)
check(warmRamp.count == 8 && coolRamp.count == 8 && grayRamp.count == 8 && warmDay.count == 8, "cover palette returns 8-stop ramps")
let warmMid = rgbComponents(warmRamp[4]), coolMid = rgbComponents(coolRamp[4]), grayMid = rgbComponents(grayRamp[4])
check(warmMid.0 > warmMid.2 + 40, "warm cover art yields warm visualizer stops (\(warmMid))")
check(coolMid.2 > coolMid.0 + 40, "cool cover art yields cool visualizer stops (\(coolMid))")
check(abs(grayMid.0 - grayMid.2) < 40, "monochrome cover art stays neutral (\(grayMid))")
func luma(_ h: UInt32) -> Int { let (r, g, b) = rgbComponents(h); return max(r, g, b) }
check(luma(warmRamp[0]) < luma(warmRamp[4]) && luma(warmRamp[4]) <= luma(warmRamp[7]), "dark cover ramp rises monotonically in brightness")
check(luma(warmDay[0]) > luma(warmDay[4]) && luma(warmDay[4]) >= luma(warmDay[7]), "light cover ramp falls monotonically for contrast on light ground")
r.setRamp(warmRamp, animated: true, now: 10)
r.advance(now: 10.175)
r.advance(now: 10.40)
check(r.rampHex == warmRamp, "animated setRamp completes transition to cover palette")
if let px = r.renderOffscreen(width: W, height: H) {
    let st = stats(px, canvas: (0x1a, 0x1b, 0x26))
    check(st.nonCanvas > 0.08 && st.distinct > 200, "offscreen render works with cover-art palette")
}
r.canvasHex = 0x1a1b26; r.rampHex = [0x16161e, 0x394b70, 0x7aa2f7, 0x7dcfff, 0x9ece6a, 0xe0af68, 0xff9e64, 0xf7768e]; r.mode = .waterfall; r.camera = .low
var times: [Double] = []
for i in 0..<300 { let t0 = Date(); r.push(spectrum(Double(i) / 5)); _ = r.renderOffscreen(width: W, height: H); times.append(Date().timeIntervalSince(t0) * 1000) }
times.sort(); print(String(format: "  frame time at %dx%d incl. CPU readback: median %.2f ms, p95 %.2f ms (this is offscreen on the M5 Max, not a display trace)", W, H, times[150], times[285]))
print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
