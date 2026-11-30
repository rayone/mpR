import AppKit
import SwiftUI

setvbuf(stdout, nil, _IOLBF, 0)
_ = NSApplication.shared
var failures = 0
func check(_ ok: Bool, _ message: String, line: Int = #line) {
    if ok { print("  ok: \(message)") } else { print("  FAIL (line \(line)): \(message)"); failures += 1 }
}

/// Renders the About view under each appearance and reads the pixels: the window must be the palette's canvas, not the system's grey.
@MainActor func render(_ scheme: ColorScheme, palette: Palette) -> (canvasShare: Double, ink: Int) {
    let facts = AboutView.Facts(version: "9.8.7", build: "654", revision: "abc1234")
    let host = NSHostingView(rootView: AboutView(facts: facts).themed(force: scheme))
    host.frame = NSRect(x: 0, y: 0, width: 360, height: 420)
    let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = host
    window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
    window.orderFront(nil)
    RunLoop.main.run(until: Date().addingTimeInterval(0.4))
    host.layoutSubtreeIfNeeded()
    let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: rep)
    if let folder = ProcessInfo.processInfo.environment["ABOUT_PICTURES"] {
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("about-\(scheme == .dark ? "night" : "day").png"))
    }
    let canvas = NSColor(palette.canvas).usingColorSpace(rep.colorSpace)!
    var onCanvas = 0, ink = 0
    for y in 0..<rep.pixelsHigh { for x in 0..<rep.pixelsWide {
        let c = rep.colorAt(x: x, y: y)!
        let distance = abs(c.redComponent - canvas.redComponent) + abs(c.greenComponent - canvas.greenComponent) + abs(c.blueComponent - canvas.blueComponent)
        if distance < 0.02 { onCanvas += 1 } else { ink += 1 }
    } }
    window.orderOut(nil)
    return (Double(onCanvas) / Double(rep.pixelsWide * rep.pixelsHigh), ink)
}

MainActor.assumeIsolated {
    for (scheme, palette, name) in [(ColorScheme.dark, Palette.night, "Night"), (.light, Palette.day, "Day")] {
        let result = render(scheme, palette: palette)
        check(result.canvasShare > 0.7, String(format: "About in %@: %.0f%% of the window is TokyoNight %@ canvas (limit 70%%)", name, result.canvasShare * 100, name))
        check(result.ink > 500, "About in \(name) draws its icon and text (\(result.ink) non-canvas pixels)")
    }
    check(AboutView.Facts.bundle.version.isEmpty == false, "the facts fall back to a readable value outside a bundle (\(AboutView.Facts.bundle.version))")
}
print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
