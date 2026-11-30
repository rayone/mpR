import Foundation
import AppKit
import SwiftUI
setvbuf(stdout, nil, _IOLBF, 0)
var failures = 0
func check(_ ok: Bool, _ message: String) { if ok { print("  ok: \(message)") } else { print("  FAIL: \(message)"); failures += 1 } }

let fm = FileManager.default
let root = ProcessInfo.processInfo.environment["MPR_ROOT"] ?? fm.currentDirectoryPath
let runtime = ProcessInfo.processInfo.environment["MPR_RUNTIME"] ?? root + "/worker/runtime"
guard fm.isExecutableFile(atPath: runtime + "/python/bin/python3") else { print("SKIP: no bundled Python runtime at \(runtime)"); exit(0) }
let dir = fm.temporaryDirectory.appendingPathComponent("mpr-cover-\(UUID().uuidString)")
try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: dir) }

/// A 2000 x 1500 JPEG, wider than the 1024 px the loader keeps, with a left half and a right half of different colours.
func makeJPEG() -> Data {
    let w = 2000, h = 1500
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: w * 4, bitsPerPixel: 32)!
    for y in 0..<h { for x in 0..<w {
        let left = x < w / 2
        rep.bitmapData![(y * w + x) * 4 + 0] = left ? 220 : 20
        rep.bitmapData![(y * w + x) * 4 + 1] = 40
        rep.bitmapData![(y * w + x) * 4 + 2] = left ? 20 : 220
        rep.bitmapData![(y * w + x) * 4 + 3] = 255
    } }
    return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.9])!
}
let jpeg = makeJPEG()
let jpegURL = dir.appendingPathComponent("cover.jpg"); try! jpeg.write(to: jpegURL)

func python(_ code: String, _ args: [String]) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: runtime + "/python/bin/python3")
    p.environment = ProcessInfo.processInfo.environment.merging(["PYTHONPATH": runtime + "/site-packages"]) { _, new in new }
    p.arguments = ["-c", code] + args
    try! p.run(); p.waitUntilExit()
    return p.terminationStatus == 0
}
// Audio fixtures: MP3 and FLAC from soundfile, M4A from the system's afconvert. Each is written without a picture.
let wav = dir.appendingPathComponent("tone.wav")
check(python("""
import numpy as np, soundfile as sf, sys
t = np.arange(48000 * 2, dtype=np.float32) / 48000
x = 0.05 * np.sin(2 * np.pi * 440 * t)
sf.write(sys.argv[1], x, 48000)
sf.write(sys.argv[2], x, 48000, format="MP3", subtype="MPEG_LAYER_III")
sf.write(sys.argv[3], x, 48000, format="FLAC")
""", [wav.path, dir.appendingPathComponent("plain.mp3").path, dir.appendingPathComponent("plain.flac").path]), "MP3 and FLAC fixtures are generated")
let afconvert = Process()
afconvert.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
afconvert.arguments = ["-f", "m4af", "-d", "aac", wav.path, dir.appendingPathComponent("plain.m4a").path]
try! afconvert.run(); afconvert.waitUntilExit()
check(afconvert.terminationStatus == 0, "an M4A fixture is generated")

// The same three formats again, each carrying the cover.
for ext in ["mp3", "flac", "m4a"] {
    try! fm.copyItem(at: dir.appendingPathComponent("plain.\(ext)"), to: dir.appendingPathComponent("covered.\(ext)"))
}
check(python("""
import sys
from mutagen.id3 import ID3, APIC
from mutagen.flac import FLAC, Picture
from mutagen.mp4 import MP4, MP4Cover
data = open(sys.argv[1], "rb").read()
d = sys.argv[2]
tags = ID3(); tags.add(APIC(encoding=3, mime="image/jpeg", type=3, desc="Cover", data=data)); tags.save(d + "/covered.mp3")
f = FLAC(d + "/covered.flac"); p = Picture(); p.type = 3; p.mime = "image/jpeg"; p.data = data; f.add_picture(p); f.save()
m = MP4(d + "/covered.m4a"); m["covr"] = [MP4Cover(data, imageformat=MP4Cover.FORMAT_JPEG)]; m.save()
""", [jpegURL.path, dir.path]), "the cover is embedded as APIC, a FLAC PICTURE block and an MP4 covr atom")

func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int) {
    let rep = NSBitmapImageRep(cgImage: image)
    let c = rep.colorAt(x: x, y: y)!.usingColorSpace(.deviceRGB)!
    return (Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
}

/// A 1000 x 1000 square picture, the shape that broke the queue panel.
func squareImage() -> CGImage {
    let ctx = CGContext(data: nil, width: 1000, height: 1000, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 1000, height: 1000))
    return ctx.makeImage()!
}

/// The queue panel's stack in miniature: the cover at the bottom of a ZStack with a 30 pt red marker pinned to the bottom,
/// in a 900 x 300 window. `old` swaps `CoverLayer` for the layout that was in use before: a fill-mode image in a flexible frame.
@MainActor func panel(_ image: CGImage, old: Bool) -> NSBitmapImageRep {
    let root = GeometryReader { g in
        ZStack(alignment: .bottom) {
            if old {
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).opacity(0.5).clipped()
            } else {
                CoverLayer(image: image, size: g.size, opacity: 0.5)
            }
            Color(red: 1, green: 0, blue: 0).frame(height: 30)
        }
    }.frame(width: 900, height: 300)
    let host = NSHostingView(rootView: root)
    host.frame = NSRect(x: 0, y: 0, width: 900, height: 300)
    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    window.orderFront(nil)
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: rep)
    return rep
}

/// The rows, in points from the top, in which the red marker appears at the window's left edge, or nil if none. The render
/// is at the display's backing scale (2x here), so pixel rows are divided by it. The rendered red is not exactly (1, 0, 0),
/// so the test is "clearly red", which the blue cover at half opacity never is.
func redRows(in rep: NSBitmapImageRep) -> ClosedRange<Int>? {
    let scale = Double(rep.pixelsHigh) / 300
    var rows: [Int] = []
    for y in 0..<rep.pixelsHigh {
        let c = rep.colorAt(x: 10, y: y)!.usingColorSpace(.sRGB)!
        if c.redComponent > 0.7 && c.greenComponent < 0.4 && c.blueComponent < 0.4 { rows.append(Int(Double(y) / scale)) }
    }
    return rows.first.flatMap { first in rows.last.map { first...$0 } }
}

let stamp = Date(timeIntervalSinceReferenceDate: 0)
Task { @MainActor in
    for ext in ["mp3", "flac", "m4a"] {
        let url = dir.appendingPathComponent("covered.\(ext)")
        let image = await CoverArt.load(url: url, revision: "rev-\(ext)", modified: stamp)
        check(image != nil, "\(ext): the embedded cover is read")
        guard let image else { continue }
        check(max(image.width, image.height) == CoverArt.maxPixels && image.width > image.height,
              "\(ext): downscaled to \(CoverArt.maxPixels) px on the long side, keeping the 4:3 shape (\(image.width) x \(image.height))")
        let left = pixel(image, 10, image.height / 2), right = pixel(image, image.width - 10, image.height / 2)
        check(left.r > 150 && left.b < 80 && right.b > 150 && right.r < 80, "\(ext): it is the same picture, not a placeholder")
        let plain = await CoverArt.load(url: dir.appendingPathComponent("plain.\(ext)"), revision: "plain-\(ext)", modified: stamp)
        check(plain == nil, "\(ext): a file with no picture gives no cover")
    }

    // The cache key is the audio revision plus the file's modification date: a second load with the file gone still
    // answers, while a changed date (a re-tagged cover) is a different entry.
    let url = dir.appendingPathComponent("cached.mp3")
    try! fm.copyItem(at: dir.appendingPathComponent("covered.mp3"), to: url)
    let first = await CoverArt.load(url: url, revision: "cached", modified: stamp)
    try! fm.removeItem(at: url)
    let second = await CoverArt.load(url: url, revision: "cached", modified: stamp)
    check(first != nil && second === first, "a second load of the same revision and date comes from the cache, not the file")
    let retagged = await CoverArt.load(url: url, revision: "cached", modified: stamp.addingTimeInterval(1))
    check(retagged == nil, "the same audio with a new modification date is read again, so a re-tagged cover is not stale")
    let missing = dir.appendingPathComponent("gone.mp3")
    check(await CoverArt.load(url: missing, revision: "gone", modified: stamp) == nil, "an unreadable file gives no cover and no crash")

    // A load cancelled before it finishes must not leave "no cover" behind for a recording that has one. Each task is
    // cancelled before it can run, so a nil result for a file that has a cover shows the cancelled path was taken.
    let coveredURL = dir.appendingPathComponent("covered.mp3")
    var cancelledToNil = 0
    for round in 0..<5 {
        let task = Task { await CoverArt.load(url: coveredURL, revision: "cancelled-\(round)", modified: stamp) }
        task.cancel()
        if await task.value == nil { cancelledToNil += 1 }
        let after = await CoverArt.load(url: coveredURL, revision: "cancelled-\(round)", modified: stamp)
        check(after != nil, "round \(round): cancelling a load does not hide the cover from the next one")
    }
    check(cancelledToNil == 5, "a load cancelled before it ran returns nothing and caches nothing (\(cancelledToNil) of 5)")

    check(CoverArt.downscaled(Data("not an image".utf8)) == nil, "bytes that are not an image give no cover")
    // Layout in a rectangular panel. A 1000 x 1000 cover sits in a 900 x 300 window with a red marker pinned to the bottom,
    // as the queue rows are. If the cover lays out at its own square size the stack grows taller than the window and the
    // marker leaves the visible area. Rendered, not computed: the marker's pixels must land in the bottom 30 points.
    let sq = squareImage()
    for (name, old) in [("CoverLayer", false), ("the earlier fill-in-a-flexible-frame layout (control)", true)] {
        let rows = redRows(in: panel(sq, old: old))
        print("  \(name): marker rows \(rows.map { "\($0.lowerBound)-\($0.upperBound)" } ?? "not visible")")
        let inPlace = rows.map { $0.lowerBound >= 268 && $0.upperBound <= 300 } ?? false
        if old {
            check(!inPlace, "the control layout loses the marker from the bottom of a wide window, so this check can fail")
        } else {
            check(inPlace, "with CoverLayer the marker sits at the bottom 30 points of a 900 x 300 window")
        }
    }
    print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
}
RunLoop.main.run()
