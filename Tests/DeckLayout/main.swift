import Foundation
import AVFoundation
import AppKit
import SwiftUI
setvbuf(stdout, nil, _IOLBF, 0)
_ = NSApplication.shared
var failures = 0
func check(_ ok: Bool, _ message: String) { if ok { print("  ok: \(message)") } else { print("  FAIL: \(message)"); failures += 1 } }

let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mpr-decklayout-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
func tone(_ name: String, _ hz: Double) -> Asset {
    let url = dir.appendingPathComponent(name)
    do {
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let file = try! AVAudioFile(forWriting: url, settings: fmt.settings)
        let n = 48000 * 20
        let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n))!
        buffer.frameLength = AVAudioFrameCount(n)
        for i in 0..<n { let v = Float(0.1 * sin(2 * Double.pi * hz * Double(i) / 48000)); buffer.floatChannelData![0][i] = v; buffer.floatChannelData![1][i] = v }
        try! file.write(from: buffer)
    }
    return try! Indexer.probe(url)
}

/// Renders `view` in an on-screen window and returns its bitmap and the pixels per point.
@MainActor func render<V: View>(_ view: V, width: Double, height: Double) -> (rep: NSBitmapImageRep, scale: Double) {
    let host = NSHostingView(rootView: view)
    host.frame = NSRect(x: 0, y: 0, width: width, height: height)
    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    window.orderFront(nil)
    RunLoop.main.run(until: Date().addingTimeInterval(0.8))
    let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: rep)
    window.close()
    return (rep, Double(rep.pixelsWide) / width)
}

/// The right edge, in points from the window's left, of the glyphs in each horizontal band that has any in the button strip,
/// scanning from `belowY` down. A pixel is a glyph when it differs from the pixel just right of the strip in the same row,
/// which is panel background on a deck and on a row. The reference must not sit inside the strip: on a deck its left end is
/// the middle of the fold button.
func glyphRightEdges(_ rep: NSBitmapImageRep, scale: Double, stripFrom: Double, stripTo: Double, belowY: Double) -> [Double] {
    let x0 = Int(stripFrom * scale), x1 = Int(stripTo * scale)
    func colour(_ x: Int, _ y: Int) -> (Double, Double, Double) {
        let c = rep.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
        return (Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent))
    }
    var runs: [(first: Int, last: Int, right: Int)] = []
    for y in Int(belowY * scale)..<rep.pixelsHigh {
        let background = colour(x1 + Int(4 * scale), y)
        var right = -1
        for x in x0..<x1 {
            let c = colour(x, y)
            if abs(c.0 - background.0) + abs(c.1 - background.1) + abs(c.2 - background.2) > 0.12 { right = x }
        }
        guard right >= 0 else { continue }
        if let last = runs.last, y - last.last <= Int(4 * scale) { runs[runs.count - 1] = (last.first, y, max(last.right, right)) }
        else { runs.append((y, y, right)) }
    }
    // A button is about 11 pt tall. A panel's 1 pt border crosses the strip too and is not a button.
    let buttons = runs.filter { Double($0.last - $0.first + 1) / scale >= 6 }
    return buttons.map { Double($0.right + 1) / scale }
}

@MainActor func run() async {
    let tracks = [tone("a.wav", 220), tone("b.wav", 330), tone("c.wav", 440), tone("d.wav", 550)]
    let library = LibraryStore(directory: dir.appendingPathComponent("index"))
    let session = SessionModel()
    session.setMuted(true)
    for track in tracks { session.enqueue(track) }
    session.toggle(); session.setMuted(true)
    check(session.deck(0) != nil && session.deck(1) != nil, "two decks are filled and two more tracks wait in the queue")

    let width = 1000.0, height = 700.0
    // MixWorkspace pads 10 pt, then a deck pads 22 pt on the right: its buttons end 32 pt from the window's right edge.
    let stripFrom = width - 32 - 64, stripTo = width - 26
    for collapsed in [false, true] {
        let name = collapsed ? "folded decks" : "open decks"
        UserDefaults.standard.set(collapsed, forKey: "deckOnAirCollapsed")
        UserDefaults.standard.set(collapsed, forKey: "deckNextCollapsed")
        UserDefaults.standard.set(false, forKey: "queueVizVisible")
        UserDefaults.standard.set(true, forKey: "queueListVisible")
        UserDefaults.standard.set(false, forKey: "queueCoverVisible")
        let shot = render(MixWorkspace(library: library, session: session).themed(), width: width, height: height)
        let edges = glyphRightEdges(shot.rep, scale: shot.scale, stripFrom: stripFrom, stripTo: stripTo, belowY: 60)
        print("  \(name): button strips found at right edges \(edges) (points)")
        check(edges.count >= 4, "\(name): the two decks and the two queued rows each show buttons (found \(edges.count))")
        check(Set(edges).count == 1, "\(name): the buttons end at the same x on every deck and row")
    }

    // Control: the same detector over two rows of buttons, one of them pushed 20 pt to the left, must report two positions.
    struct Shifted: View {
        var body: some View {
            VStack(alignment: .trailing, spacing: 30) {
                TrackActions(onReveal: {}, onRemove: {})
                TrackActions(onReveal: {}, onRemove: {}).padding(.trailing, 20)
            }
            .padding(.trailing, 32).padding(.vertical, 20).frame(width: 1000, alignment: .trailing).themed()
        }
    }
    let control = render(Shifted(), width: 1000, height: 140)
    let controlEdges = glyphRightEdges(control.rep, scale: control.scale, stripFrom: 880, stripTo: 974, belowY: 0)
    print("  control (second row shifted 20 pt): right edges \(controlEdges)")
    check(controlEdges.count == 2 && controlEdges[0] != controlEdges[1], "the detector tells a shifted row from an aligned one, so the checks above can fail")

    // Clicking the On Air deck's Show in Library button posts a reveal request. Buttons are the one control this harness's
    // synthesised clicks reach, so this is a real click test of the deck's button, not of its scan bar.
    UserDefaults.standard.set(false, forKey: "deckOnAirCollapsed")
    UserDefaults.standard.set(false, forKey: "deckNextCollapsed")
    let host = NSHostingView(rootView: MixWorkspace(library: library, session: session).themed())
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = host
    window.makeKeyAndOrderFront(nil)
    RunLoop.main.run(until: Date().addingTimeInterval(0.8))
    let revealsBefore = session.revealRequest?.serial ?? 0
    // The deck is 118 pt tall at the bottom of the window, 10 pt up (AppKit y counts from the bottom). Its buttons end 32 pt from
    // the right edge; the reveal button is the middle one of three 24 pt slots.
    let revealPoint = NSPoint(x: width - 32 - 24 - 2 - 12, y: 10.0 + 59.0)
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        let event = NSEvent.mouseEvent(with: type, location: revealPoint, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
                                       pressure: type == .leftMouseDown ? 1 : 0)!
        window.sendEvent(event)
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    check((session.revealRequest?.serial ?? 0) == revealsBefore + 1 && session.revealRequest?.assetID == session.deck(0)?.asset.id,
          "a click on the On Air deck's Show in Library button posts a reveal request for the track on air")
    window.close()

    // The divider's square stop. `RootView.squareLibraryWidth` is the function the app runs. For each window size and deck
    // state, take its answer, lay the workspace out at the width that leaves, render it, and measure the queue panel from the
    // pixels: its edges are where the well colour stops. Width and height must agree.
    func extent(_ shot: (rep: NSBitmapImageRep, scale: Double), fromX x: Int, y: Int, horizontal: Bool) -> Double {
        func colour(_ px: Int, _ py: Int) -> [Double] {
            let c = shot.rep.colorAt(x: px, y: py)!.usingColorSpace(.sRGB)!
            return [Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent)]
        }
        let reference = colour(x, y)
        func same(_ px: Int, _ py: Int) -> Bool { zip(colour(px, py), reference).allSatisfy { abs($0 - $1) < 0.02 } }
        var low = horizontal ? x : y, high = low
        let limit = horizontal ? shot.rep.pixelsWide : shot.rep.pixelsHigh
        while low > 0, same(horizontal ? low - 1 : x, horizontal ? y : low - 1) { low -= 1 }
        while high < limit - 1, same(horizontal ? high + 1 : x, horizontal ? y : high + 1) { high += 1 }
        return Double(high - low + 1) / shot.scale
    }
    for (windowWidth, workspaceHeight) in [(1600.0, 860.0), (1440.0, 820.0), (2000.0, 1060.0)] {
        for folded in [false, true] {
            let label = "\(Int(windowWidth)) x \(Int(workspaceHeight)), decks \(folded ? "folded" : "open")"
            guard let square = RootView.squareLibraryWidth(total: windowWidth, height: workspaceHeight, nextCollapsed: folded, onAirCollapsed: folded) else {
                check(false, "\(label): the app offers a square stop"); continue
            }
            let stops = RootView.splitStops(total: windowWidth, squareLibraryWidth: square)
            check(stops.contains(square) && stops.first == 0 && stops.last == windowWidth && stops == stops.sorted()
                  && Set(stops).count == stops.count, "\(label): the stops run in order with the square one among them (\(stops.map { Int($0) }))")
            // Lay the workspace out in what the Library leaves, with two tracks queued and nothing behind the panel but its well.
            let queueWidth = windowWidth - Double(SplitHandle.thickness) - square
            UserDefaults.standard.set(folded, forKey: "deckOnAirCollapsed")
            UserDefaults.standard.set(folded, forKey: "deckNextCollapsed")
            UserDefaults.standard.set(false, forKey: "queueVizVisible")
            UserDefaults.standard.set(false, forKey: "queueCoverVisible")
            let pair = SessionModel()
            pair.setMuted(true); pair.enqueue(tracks[0]); pair.enqueue(tracks[1])
            let shot = render(MixWorkspace(library: library, session: pair).themed(), width: queueWidth, height: workspaceHeight)
            let centreX = Int(queueWidth / 2 * shot.scale), centreY = Int((10 + 0.5 * (workspaceHeight - 36 - (folded ? 76 : 210))) * shot.scale)
            let panelWidth = extent(shot, fromX: centreX, y: centreY, horizontal: true)
            // Height is read 8 pt inside the panel's left edge (the panel starts 10 pt in): inside the 14 pt padding, so left of the
            // header's "QUEUE" label (its Q starts at 24 pt), and past the 10 pt corner radius. The centre column is not used for
            // height: a header icon sits in it (a pink icon at y 33.5 to 37 pt in the 1600 pt render) and ended the colour run at
            // 586.5 pt for a 613 pt panel. Which icon lands there depends on how many header controls there are.
            let panelHeight = extent(shot, fromX: Int(18 * shot.scale), y: centreY, horizontal: false)
            if let dir = ProcessInfo.processInfo.environment["MPR_SNAPSHOT_DIR"] {
                try? shot.rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir + "/panel-\(label.replacingOccurrences(of: " ", with: "_")).png"))
            }
            print("  \(label): queue panel measured \(panelWidth) x \(panelHeight) pt at a Library width of \(Int(square))")
            check(abs(panelWidth - panelHeight) <= 3, "\(label): the rendered queue panel is square (within 3 pt)")
            // The check must be able to fail: with the Library 40 pt off the square stop, the same measurement says not square.
            let off = render(MixWorkspace(library: library, session: pair).themed(), width: queueWidth + 40, height: workspaceHeight)
            let offWidth = extent(off, fromX: Int((queueWidth + 40) / 2 * off.scale), y: centreY, horizontal: true)
            let offHeight = extent(off, fromX: Int(18 * off.scale), y: centreY, horizontal: false)
            check(abs(offWidth - offHeight) > 20, "\(label): 40 pt off the stop the measurement fails to call it square (\(offWidth) x \(offHeight))")
        }
    }
    check(RootView.squareLibraryWidth(total: 1600, height: 400, nextCollapsed: false, onAirCollapsed: false) == nil,
          "a window too short for a 480 pt panel offers no square stop")
    check(RootView.squareLibraryWidth(total: 700, height: 860, nextCollapsed: false, onAirCollapsed: false) == nil,
          "a window too narrow to leave the compact Library beside a square panel offers no square stop")
    check(RootView.effectiveLibraryWidth(stored: -1, squareStop: 655) == 655, "a clean launch puts the divider at the square (1:1 cover) stop")
    check(RootView.effectiveLibraryWidth(stored: -1, squareStop: nil) == 300, "a clean launch with no square stop uses the compact list")
    check(RootView.effectiveLibraryWidth(stored: 0, squareStop: 655) == 0 && RootView.effectiveLibraryWidth(stored: 420, squareStop: 655) == 420,
          "once the listener has moved the divider, that width wins, including hidden")
    check(RootView.splitStops(total: 1200, squareLibraryWidth: nil, firstColumnWidth: 210) == [0, 210, 1200],
          "with no square stop the stops are playlist 100%, playlist 100% - first column, and library 100%")
    check(RootView.splitStops(total: 1440, squareLibraryWidth: 816, firstColumnWidth: 160) == [0, 160, 816, 1440],
          "the 4 divider stops are playlist 100%, first-column edge, 1:1 square cover, and library 100%")

    try? FileManager.default.removeItem(at: dir)
    print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
}
Task { @MainActor in await run() }
RunLoop.main.run()
