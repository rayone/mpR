import AppKit
import SwiftUI

setvbuf(stdout, nil, _IOLBF, 0)
_ = NSApplication.shared
var failures = 0
func check(_ ok: Bool, _ message: String, line: Int = #line) {
    if ok { print("  ok: \(message)") } else { print("  FAIL (line \(line)): \(message)"); failures += 1 }
}

/// The sidecar's own `receivers` event, as it prints it, fed through the same code the app uses.
func receiversEvent(_ count: Int) -> Data {
    let list = (0..<count).map { n in
        #"{"id":"r\#(n)","name":"Receiver \#(n)","protocol":"heos","model":null,"host":"192.0.2.\#(n)","port":1255,"available":true,"volume":null,"volume_supported":true,"protocol_label":"HEOS"}"#
    }.joined(separator: ",")
    return Data(("{\"event\": \"receivers\", \"component\": \"netaudio\", \"level\": \"info\", \"receivers\": [" + list + "]}\n").utf8)
}

/// The panel is opened the way `NowPlayingBar` opens it: anchored above the right end of a 66 pt bar. The bar offers the panel almost
/// no height, so anything flexible inside it can collapse to nothing while the fixed rows still draw.
struct Bar: View {
    let session: SessionModel
    @Environment(\.palette) private var p
    var body: some View {
        VStack(spacing: 0) {
            Spacer()
            HStack {
                Spacer()
                Color.clear.frame(width: 34, height: 30)
                    .anchoredPanel(isPresented: .constant(true), placement: .aboveTrailing) { OutputPanel(session: session) }
            }
            .padding(.horizontal, 14).frame(height: 66).background(p.panel)
        }
        .panelHost()
    }
}

/// Rows of the receiver list are drawn in `element` and are about 50 pt tall; the address field is also `element` but 28 pt tall.
/// So the number of element-coloured vertical runs of 40 pt or more, read down one pixel column, is the number of receiver rows.
@MainActor func receiverRowsDrawn(count: Int) -> Int {
    let session = SessionModel()
    session.output.ingest(receiversEvent(count))
    let size = NSSize(width: 460, height: 900)
    let host = NSHostingView(rootView: Bar(session: session).themed(force: .dark))
    host.frame = NSRect(origin: .zero, size: size)
    let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = host
    window.appearance = NSAppearance(named: .darkAqua)
    window.orderFront(nil)
    RunLoop.main.run(until: Date().addingTimeInterval(0.6))
    guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return -1 }
    host.cacheDisplay(in: host.bounds, to: rep)
    if let dir = ProcessInfo.processInfo.environment["MPR_SNAPSHOT_DIR"] {
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir + "/cast-\(count).png"))
    }
    // Compare in the bitmap's own colour space: converting its pixels to sRGB shifted them past any sensible tolerance.
    guard let expected = NSColor(Palette.night.element).usingColorSpace(rep.colorSpace) else { return -1 }
    func isElement(_ x: Int, _ y: Int) -> Bool {
        guard let c = rep.colorAt(x: x, y: y) else { return false }
        return abs(c.redComponent - expected.redComponent) < 0.02 && abs(c.greenComponent - expected.greenComponent) < 0.02
            && abs(c.blueComponent - expected.blueComponent) < 0.02
    }
    // The bitmap is drawn at the screen's scale, so points are converted to pixels. Sample near the rows' right edge, clear of their
    // text and icons and past the address field, and count runs at least 40 pt tall (rows are about 50 pt, the field 28 pt).
    let scale = Double(rep.pixelsWide) / Double(size.width)
    let x = Int((Double(size.width) - 50) * scale)
    let minimum = Int(40 * scale)
    var runs = 0, length = 0
    for y in 0..<rep.pixelsHigh {
        if isElement(x, y) { length += 1 } else { if length >= minimum { runs += 1 }; length = 0 }
    }
    return runs + (length >= minimum ? 1 : 0)
}


MainActor.assumeIsolated {
    let none = receiverRowsDrawn(count: 0), three = receiverRowsDrawn(count: 3)
    print("  measured: element-coloured rows with 0 receivers = \(none), with 3 receivers = \(three)")
    check(none == 0, "with no receivers no receiver row is drawn")
    check(three == 3, "three receivers in the panel on the 66 pt bar are drawn as three rows (saw \(three))")
    print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
}
