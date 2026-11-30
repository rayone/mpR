import AppKit
import SwiftUI

setvbuf(stdout, nil, _IOLBF, 0)
_ = NSApplication.shared
var failures = 0
func check(_ ok: Bool, _ message: String, line: Int = #line) {
    if ok { print("  ok: \(message)") } else { print("  FAIL (line \(line)): \(message)"); failures += 1 }
}

/// The app's one on/off rule is `Palette.toggleColor`: green is on, neutral hairline/foreground is off (red is reserved for destructive/stop).
/// These tests draw the shared controls in both states and look at the pixels, so a control that goes back to red or accent blue fails here.
@MainActor func render<V: View>(_ view: V, width: CGFloat, height: CGFloat) -> NSBitmapImageRep? {
    let host = NSHostingView(rootView: view.themed(force: .dark).frame(width: width, height: height, alignment: .trailing))
    host.frame = NSRect(x: 0, y: 0, width: width, height: height)
    let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = host
    window.appearance = NSAppearance(named: .darkAqua)
    window.orderFront(nil)
    RunLoop.main.run(until: Date().addingTimeInterval(0.4))
    guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
    host.cacheDisplay(in: host.bounds, to: rep)
    return rep
}

@MainActor func near(_ rep: NSBitmapImageRep, x: Int, y: Int, _ color: Color) -> Bool {
    guard let expected = NSColor(color).usingColorSpace(rep.colorSpace), let got = rep.colorAt(x: x, y: y) else { return false }
    return abs(got.redComponent - expected.redComponent) < 0.02 && abs(got.greenComponent - expected.greenComponent) < 0.02
        && abs(got.blueComponent - expected.blueComponent) < 0.02
}

MainActor.assumeIsolated {
    let palette = Palette.night
    let width: CGFloat = 200, height: CGFloat = 30

    // ThemedToggle: the track is 34 x 20 pt at the right edge, with a 14 pt knob at the end that is not used. Sample the part of the
    // track the knob leaves free: its left end when on (knob right), its right end when off (knob left).
    for on in [true, false] {
        guard let rep = render(ThemedToggle(isOn: .constant(on)) { Text("Mute") }, width: width, height: height) else { check(false, "render failed"); continue }
        let scale = Double(rep.pixelsWide) / Double(width)
        let trackLeft = Double(width) - 34
        let x = Int((trackLeft + (on ? 6 : 28)) * scale), y = Int(Double(height) / 2 * scale)
        let expected = on ? palette.green : palette.hairline
        check(near(rep, x: x, y: y, expected), "ThemedToggle is drawn \(on ? "green when on" : "neutral hairline when off")")
        check(!near(rep, x: x, y: y, on ? palette.red : palette.green), "ThemedToggle is not drawn \(on ? "red" : "green") when \(on ? "on" : "off")")
        check(!near(rep, x: x, y: y, palette.red), "ThemedToggle is never red (reserved for destructive/stop)")
        check(!near(rep, x: x, y: y, palette.accent), "ThemedToggle \(on ? "on" : "off") is not the accent blue")
    }

    // ToggleChip: its label takes the state colour. Count label pixels that match green and neutral foreground.
    @MainActor func matches(_ rep: NSBitmapImageRep, _ color: Color) -> Int {
        var count = 0
        for y in 0..<rep.pixelsHigh { for x in 0..<rep.pixelsWide where near(rep, x: x, y: y, color) { count += 1 } }
        return count
    }
    for on in [true, false] {
        guard let rep = render(ToggleChip(label: "Available", on: on) {}, width: width, height: height) else { check(false, "render failed"); continue }
        let green = matches(rep, palette.green), fg = matches(rep, palette.foreground), red = matches(rep, palette.red)
        check(on ? green > 20 && red == 0 : fg > 20 && green == 0 && red == 0,
              "ToggleChip label is \(on ? "green when on" : "neutral foreground when off") (green \(green), fg \(fg), red \(red))")
    }

    // Sanity for the test itself: the green and red it looks for are different colours.
    check(!near(render(Color.clear, width: 4, height: 4)!, x: 1, y: 1, palette.green), "the detector does not match a blank background")
    print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
}
