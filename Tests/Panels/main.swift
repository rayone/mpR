import AppKit
import SwiftUI

setvbuf(stdout, nil, _IOLBF, 0)
_ = NSApplication.shared
var failures = 0
func check(_ ok: Bool, _ message: String, line: Int = #line) {
    if ok { print("  ok: \(message)") } else { print("  FAIL (line \(line)): \(message)"); failures += 1 }
}
func allViews(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(allViews) }

let windowSize = CGSize(width: 600, height: 400)
let anchorSize = CGSize(width: 100, height: 30)
let contentSize = CGSize(width: 140, height: 60)
let inset: CGFloat = 10          // padding inside the panel, around the red block

/// A blue block (the "icon") anywhere in the window, and a panel of known size opened from it. The panel's content is a red block
/// with 10 pt of padding, so the panel's own rectangle is the red block grown by 10 pt on every side.
struct Scene: View {
    let placement: PanelPlacement
    let corner: Alignment
    var dimBackground: Bool = false
    var backdrop: Color = .clear
    @State private var open = true
    var body: some View {
        ZStack(alignment: corner) {
            backdrop
            Color(red: 0, green: 0, blue: 1).frame(width: anchorSize.width, height: anchorSize.height)
                .anchoredPanel(isPresented: $open, placement: placement, dimBackground: dimBackground) {
                    Color(red: 1, green: 0, blue: 0).frame(width: contentSize.width, height: contentSize.height).padding(inset)
                }
                .padding(40)
        }
        .frame(width: windowSize.width, height: windowSize.height).panelHost().themed(force: .dark)
    }
}

/// Where a pure sRGB colour sits in a bitmap, in points (the window's own coordinates, y down), or nil when it is absent. The bitmap
/// is in the display's colour space, so the colour is converted into it first: pure sRGB red is not (1, 0, 0) there.
func box(of colour: (r: Double, g: Double, b: Double), in rep: NSBitmapImageRep) -> CGRect? {
    guard let want = NSColor(srgbRed: colour.r, green: colour.g, blue: colour.b, alpha: 1).usingColorSpace(rep.colorSpace) else { return nil }
    let scale = Double(rep.pixelsWide) / windowSize.width
    var minX = Int.max, maxX = -1, minY = Int.max, maxY = -1
    for y in 0..<rep.pixelsHigh { for x in 0..<rep.pixelsWide {
        guard let c = rep.colorAt(x: x, y: y) else { continue }
        let distance = abs(c.redComponent - want.redComponent) + abs(c.greenComponent - want.greenComponent) + abs(c.blueComponent - want.blueComponent)
        if distance < 0.12 { minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y) }
    } }
    guard maxX >= 0 else { return nil }
    return CGRect(x: Double(minX) / scale, y: Double(minY) / scale, width: Double(maxX - minX + 1) / scale, height: Double(maxY - minY + 1) / scale)
}

struct Shot { let rep: NSBitmapImageRep; let anchor: CGRect?; let panel: CGRect? }

@MainActor func show(_ placement: PanelPlacement, at corner: Alignment, dimBackground: Bool = false, backdrop: Color = .clear) -> (window: NSWindow, host: NSHostingView<Scene>) {
    let host = NSHostingView(rootView: Scene(placement: placement, corner: corner, dimBackground: dimBackground, backdrop: backdrop))
    let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: 80, y: 80), size: windowSize), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.appearance = NSAppearance(named: .darkAqua)
    window.makeKeyAndOrderFront(nil)
    RunLoop.main.run(until: Date().addingTimeInterval(0.5))
    return (window, host)
}

@MainActor func shoot(_ host: NSView) -> Shot {
    host.layoutSubtreeIfNeeded()
    let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: rep)
    let anchor = box(of: (0, 0, 1), in: rep)
    let content = box(of: (1, 0, 0), in: rep)
    let panel = content.map { $0.insetBy(dx: -inset, dy: -inset) }
    return Shot(rep: rep, anchor: anchor, panel: panel)
}

func near(_ a: CGFloat, _ b: CGFloat, _ tolerance: CGFloat = 2) -> Bool { abs(a - b) <= tolerance }

MainActor.assumeIsolated {
    // MARK: placement against the icon
    do {
        let (window, host) = show(.belowLeading, at: .topLeading)
        let s = shoot(host)
        if let a = s.anchor, let p = s.panel {
            check(near(p.minX, a.minX) && near(p.minY, a.maxY + 6), String(format: "below-leading: panel corner (%.0f, %.0f) is 6 pt under the icon's lower-left (%.0f, %.0f)", p.minX, p.minY, a.minX, a.maxY))
        } else { check(false, "below-leading: icon and panel were drawn") }
        window.orderOut(nil)
    }
    do {
        let (window, host) = show(.belowTrailing, at: .topTrailing)
        let s = shoot(host)
        if let a = s.anchor, let p = s.panel {
            check(near(p.maxX, a.maxX) && near(p.minY, a.maxY + 6), String(format: "below-trailing: panel's right edge %.0f meets the icon's right edge %.0f, 6 pt below it", p.maxX, a.maxX))
        } else { check(false, "below-trailing: icon and panel were drawn") }
        window.orderOut(nil)
    }
    do {
        let (window, host) = show(.aboveCenter, at: .bottom)
        let s = shoot(host)
        if let a = s.anchor, let p = s.panel {
            check(near(p.midX, a.midX) && near(p.maxY, a.minY - 6), String(format: "above-centre: panel centred on the icon (%.0f vs %.0f), 6 pt over it", p.midX, a.midX))
        } else { check(false, "above-centre: icon and panel were drawn") }
        window.orderOut(nil)
    }
    do {
        let (window, host) = show(.aboveTrailing, at: .bottomTrailing)
        let s = shoot(host)
        if let a = s.anchor, let p = s.panel {
            check(near(p.maxX, a.maxX) && near(p.maxY, a.minY - 6), "above-trailing: panel's right edge meets the icon's, 6 pt over it")
        } else { check(false, "above-trailing: icon and panel were drawn") }
        window.orderOut(nil)
    }
    // A panel that would run off the window is pulled back inside it, 8 pt from the edge, and still touches its icon's column.
    do {
        let (window, host) = show(.belowLeading, at: .topTrailing)
        let s = shoot(host)
        if let a = s.anchor, let p = s.panel {
            check(p.maxX <= windowSize.width - 8 + 2 && p.minX >= 8 - 2, String(format: "clamped: a panel hung from an icon at the right edge stays inside the window (%.0f to %.0f of %.0f)", p.minX, p.maxX, windowSize.width))
            check(p.minX < a.maxX && p.maxX > a.minX, "...and is still next to its icon")
        } else { check(false, "clamped: icon and panel were drawn") }
        window.orderOut(nil)
    }

    // MARK: the panel is the palette's, not the system's
    do {
        let (window, host) = show(.belowLeading, at: .topLeading)
        let s = shoot(host)
        if let p = s.panel {
            // The fill must be the palette's panel colour. It is only 0.07 from the canvas colour, so it is judged by which of the two
            // it is nearer to, and the system's material (far from both) fails either way.
            let panelColour = NSColor(Palette.night.panel).usingColorSpace(s.rep.colorSpace)!
            let canvasColour = NSColor(Palette.night.canvas).usingColorSpace(s.rep.colorSpace)!
            let scale = Double(s.rep.pixelsWide) / windowSize.width
            let sample = s.rep.colorAt(x: Int((p.minX + 5) * scale), y: Int((p.minY + 5) * scale))!
            func away(_ c: NSColor) -> Double { abs(sample.redComponent - c.redComponent) + abs(sample.greenComponent - c.greenComponent) + abs(sample.blueComponent - c.blueComponent) }
            check(away(panelColour) < away(canvasColour) && away(panelColour) < 0.06,
                  String(format: "the panel's fill is nearer TokyoNight panel #16161e (%.3f away) than canvas #1a1b26 (%.3f away)", away(panelColour), away(canvasColour)))
        }
        window.orderOut(nil)
    }

    // MARK: dimBackground darkens the backdrop
    do {
        let backdrop = Color(red: 0, green: 1, blue: 0)
        @MainActor func greenChannel(dimBackground: Bool) -> Double {
            let (window, host) = show(.aboveTrailing, at: .bottomTrailing, dimBackground: dimBackground, backdrop: backdrop)
            defer { window.orderOut(nil) }
            let s = shoot(host)
            let scale = Double(s.rep.pixelsWide) / windowSize.width
            let sample = s.rep.colorAt(x: Int(20 * scale), y: Int(20 * scale))!
            return sample.greenComponent
        }
        let undimmed = greenChannel(dimBackground: false)
        let dimmed = greenChannel(dimBackground: true)
        check(undimmed > 0.85, String(format: "dimBackground false leaves backdrop bright (green %.3f)", undimmed))
        check(dimmed < 0.55 && dimmed < undimmed * 0.6, String(format: "dimBackground true darkens backdrop (green %.3f vs %.3f)", dimmed, undimmed))
    }

    // MARK: closing with Esc. (Click-away is a SwiftUI tap gesture; synthetic mouse events do not reach it, so it is checked by hand.)
    do {
        let (window, host) = show(.belowLeading, at: .topLeading)
        check(shoot(host).panel != nil, "the panel is open")
        NSApp.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                         isARepeat: false, keyCode: 53)!)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        check(shoot(host).panel == nil, "Esc closes the panel")
        window.orderOut(nil)
    }

    // MARK: a box being edited when the panel closes: the crash this suite was first written to catch
    for round in 1...4 {
        let host = NSHostingView(rootView: FilterHost())
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        let boxes = allViews(host).compactMap { $0 as? NSTextField }.filter { $0.isEditable }
        check(boxes.count == 2, "round \(round): the Filters panel shows its two boxes (\(boxes.count))")
        if let first = boxes.first {
            window.makeFirstResponder(first)
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            (first.currentEditor() as? NSTextView)?.insertText("<5", replacementRange: NSRange(location: 0, length: 0))
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        }
        NSApp.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                         isARepeat: false, keyCode: 53)!)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        window.orderOut(nil)
        window.contentView = nil
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
    }
    check(true, "four rounds of open, type, Esc and tear down did not crash")

    // MARK: RootView modalPopup integration — clicking DJ Spark opens SetDesignerView over greyed-out window, outside click closes it
    do {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("mpr-panels-modal-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let lib = LibraryStore(directory: tmpDir)
        let session = SessionModel()
        let host = NSHostingView(rootView: RootView(library: lib, session: session).themed())
        let window = NSWindow(contentRect: NSRect(x: 60, y: 60, width: 1280, height: 820), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        let editorsBefore = allViews(host).compactMap { $0 as? NSTextView }.count
        check(editorsBefore == 0, "before clicking DJ button, SetDesignerView prompt editor is not mounted (\(editorsBefore))")

        session.isDesignerOpen = true
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        let editorsOpen = allViews(host).compactMap { $0 as? NSTextView }.count
        check(editorsOpen >= 1, "opening DJ SetDesignerView mounts its prompt editor inside RootView even alongside pluginSetupOverlay (\(editorsOpen))")
        check(ModalPopup.isOpen, "ModalPopup.isOpen is true while planR is open so LibraryTable cursors do not bleed through")

        // Click outside on the dimmed left margin (outside the 920 pt centered popup) -> closes SetDesignerView.
        let outsidePt = NSPoint(x: 20, y: window.contentLayoutRect.midY)
        if let down = NSEvent.mouseEvent(with: .leftMouseDown, location: outsidePt, modifierFlags: [],
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                         context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
           let up = NSEvent.mouseEvent(with: .leftMouseUp, location: outsidePt, modifierFlags: [],
                                       timestamp: ProcessInfo.processInfo.systemUptime + 0.02, windowNumber: window.windowNumber,
                                       context: nil, eventNumber: 1, clickCount: 1, pressure: 0) {
            NSApp.postEvent(up, atStart: false)
            window.sendEvent(down)
            window.sendEvent(up)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        check(!session.isDesignerOpen && !ModalPopup.isOpen, "clicking outside on the greyed-out backdrop closes SetDesignerView and restores LibraryTable cursors")
        window.orderOut(nil)
        window.contentView = nil
    }

    // MARK: LibraryEditorSheet, Space bar play/pause guard, and HelpView
    do {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("mpr-panels-libed-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let lib = LibraryStore(directory: tmpDir)
        let host = NSHostingView(rootView: LibraryEditorHost(library: lib).themed())
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 720, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        let fields = allViews(host).compactMap { $0 as? NSTextField }.filter { $0.isEditable }
        check(fields.count >= 2 && ModalPopup.isOpen, "LibraryEditorSheet mounts Title and Notes fields inside modalPopupHost (\(fields.count))")
        if let field = fields.first {
            let plainSpace = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                              timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                              context: nil, characters: " ", charactersIgnoringModifiers: " ",
                                              isARepeat: false, keyCode: 49)!
            let repeatSpace = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                               context: nil, characters: " ", charactersIgnoringModifiers: " ",
                                               isARepeat: true, keyCode: 49)!
            let cmdSpace = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                            context: nil, characters: " ", charactersIgnoringModifiers: " ",
                                            isARepeat: false, keyCode: 49)!
            check(!WindowFiller.shouldTogglePlayback(event: plainSpace, window: window), "Space does not toggle playback while LibraryEditorSheet modal is open")
            check(!WindowFiller.shouldTogglePlayback(event: repeatSpace, window: window), "Repeating Space keyDown is ignored")
            check(!WindowFiller.shouldTogglePlayback(event: cmdSpace, window: window), "Cmd+Space is ignored")
            window.makeFirstResponder(field)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            check(!WindowFiller.shouldTogglePlayback(event: plainSpace, window: window), "Space inside an NSTextField is ignored")
        }
        NSApp.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                         windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                         isARepeat: false, keyCode: 53)!)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        window.orderOut(nil)
        window.contentView = nil
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        // Plain Space on a clean window with no modal or text focus triggers play/pause toggle.
        let bareWindow = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        bareWindow.isReleasedWhenClosed = false
        bareWindow.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let plainSpace = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: bareWindow.windowNumber,
                                          context: nil, characters: " ", charactersIgnoringModifiers: " ",
                                          isARepeat: false, keyCode: 49)!
        let leftArrow = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: bareWindow.windowNumber,
                                         context: nil, characters: "\u{f702}", charactersIgnoringModifiers: "\u{f702}",
                                         isARepeat: false, keyCode: 123)!
        let repeatRight = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: bareWindow.windowNumber,
                                           context: nil, characters: "\u{f703}", charactersIgnoringModifiers: "\u{f703}",
                                           isARepeat: true, keyCode: 124)!
        let shiftLeft = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .shift,
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: bareWindow.windowNumber,
                                         context: nil, characters: "\u{f702}", charactersIgnoringModifiers: "\u{f702}",
                                         isARepeat: false, keyCode: 123)!
        let cmdLeft = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                       timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: bareWindow.windowNumber,
                                       context: nil, characters: "\u{f702}", charactersIgnoringModifiers: "\u{f702}",
                                       isARepeat: false, keyCode: 123)!
        let upArrow = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                       timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: bareWindow.windowNumber,
                                       context: nil, characters: "\u{f700}", charactersIgnoringModifiers: "\u{f700}",
                                       isARepeat: false, keyCode: 126)!
        let downArrow = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: bareWindow.windowNumber,
                                         context: nil, characters: "\u{f701}", charactersIgnoringModifiers: "\u{f701}",
                                         isARepeat: false, keyCode: 125)!
        let repeatDown = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: bareWindow.windowNumber,
                                          context: nil, characters: "\u{f701}", charactersIgnoringModifiers: "\u{f701}",
                                          isARepeat: true, keyCode: 125)!
        check(!ModalPopup.isOpen && WindowFiller.shouldTogglePlayback(event: plainSpace, window: bareWindow),
              "Plain Space toggles playback on a clean main window")
        check(WindowFiller.shortcut(for: leftArrow, window: bareWindow, hasLibrarySelection: true) == .scanTimeline(-5)
              && WindowFiller.shortcut(for: repeatRight, window: bareWindow, hasLibrarySelection: true) == .scanTimeline(5)
              && WindowFiller.shortcut(for: shiftLeft, window: bareWindow, hasLibrarySelection: false) == .scanTimeline(-30)
              && WindowFiller.shortcut(for: cmdLeft, window: bareWindow, hasLibrarySelection: false) == nil,
              "Left/Right arrows scan timeline ±5 s (Shift ±30 s), ignoring Cmd")
        check(WindowFiller.shortcut(for: upArrow, window: bareWindow, hasLibrarySelection: false) == .stepQueue(forward: false)
              && WindowFiller.shortcut(for: downArrow, window: bareWindow, hasLibrarySelection: false) == .stepQueue(forward: true)
              && WindowFiller.shortcut(for: upArrow, window: bareWindow, hasLibrarySelection: true) == nil
              && WindowFiller.shortcut(for: repeatDown, window: bareWindow, hasLibrarySelection: false) == nil,
              "Up/Down arrows step queue only when Library selection is empty and not repeating")
        final class AcceptingTableView: NSTableView { override var acceptsFirstResponder: Bool { true } }
        let dummyTable = AcceptingTableView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        bareWindow.contentView?.addSubview(dummyTable)
        let focusedTable = bareWindow.makeFirstResponder(dummyTable)
        check(focusedTable && WindowFiller.shortcut(for: downArrow, window: bareWindow, hasLibrarySelection: false) == nil,
              "Up/Down arrows yield to NSTableView when it holds first responder")
        let cmdVKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                       timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: bareWindow.windowNumber,
                                       context: nil, characters: "v", charactersIgnoringModifiers: "v",
                                       isARepeat: false, keyCode: 9)!
        let shiftCmdVKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift],
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: bareWindow.windowNumber,
                                            context: nil, characters: "V", charactersIgnoringModifiers: "v",
                                            isARepeat: false, keyCode: 9)!
        let cmdFKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                       timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: bareWindow.windowNumber,
                                       context: nil, characters: "f", charactersIgnoringModifiers: "f",
                                       isARepeat: false, keyCode: 3)!
        let cmdLKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                       timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: bareWindow.windowNumber,
                                       context: nil, characters: "l", charactersIgnoringModifiers: "l",
                                       isARepeat: false, keyCode: 37)!
        let cmdOKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                       timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: bareWindow.windowNumber,
                                       context: nil, characters: "o", charactersIgnoringModifiers: "o",
                                       isARepeat: false, keyCode: 31)!
        let cmdDKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                       timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: bareWindow.windowNumber,
                                       context: nil, characters: "d", charactersIgnoringModifiers: "d",
                                       isARepeat: false, keyCode: 2)!
        let cmdIKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                       timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: bareWindow.windowNumber,
                                       context: nil, characters: "i", charactersIgnoringModifiers: "i",
                                       isARepeat: false, keyCode: 34)!
        check(WindowFiller.shortcut(for: cmdVKey, window: bareWindow, hasLibrarySelection: true) == .cycleVisualizer(forward: true)
              && WindowFiller.shortcut(for: shiftCmdVKey, window: bareWindow, hasLibrarySelection: true) == .cycleVisualizer(forward: false),
              "Cmd+V / Shift+Cmd+V cycle visualizer animations and off outside text fields")
        check(WindowFiller.shortcut(for: cmdFKey, window: bareWindow, hasLibrarySelection: true) == .focusSearch
              && WindowFiller.shortcut(for: cmdLKey, window: bareWindow, hasLibrarySelection: true) == .revealOnAir
              && WindowFiller.shortcut(for: cmdOKey, window: bareWindow, hasLibrarySelection: true) == .openInFinder
              && WindowFiller.shortcut(for: cmdDKey, window: bareWindow, hasLibrarySelection: true) == .toggleDesigner
              && WindowFiller.shortcut(for: cmdIKey, window: bareWindow, hasLibrarySelection: true) == .toggleCoverArt,
              "Cmd+F/L/O/D/I map to search focus, reveal On Air, reveal in Finder, DJ Spark, and Cover Art")
        let dummyField = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
        bareWindow.contentView?.addSubview(dummyField)
        bareWindow.makeFirstResponder(dummyField)
        check(WindowFiller.shortcut(for: cmdVKey, window: bareWindow, hasLibrarySelection: false) == nil
              && WindowFiller.shortcut(for: cmdFKey, window: bareWindow, hasLibrarySelection: false) == .focusSearch,
              "Cmd+V stays Paste inside text inputs while Cmd+F focuses search")
        dummyField.removeFromSuperview()
        let firstToSecond = RootView.cycleVisualizerState(visible: false, mode: .flat, forward: true)
        let wrappedOff = RootView.cycleVisualizerState(visible: true, mode: .flat, forward: true)
        let backToLast = RootView.cycleVisualizerState(visible: false, mode: .waterfall, forward: false)
        check(firstToSecond == (true, .waterfall) && wrappedOff == (false, .flat) && backToLast == (true, .flat),
              "cycleVisualizerState steps cleanly through Off <-> all 7 modes")
        dummyTable.removeFromSuperview()
        bareWindow.orderOut(nil)

        // SessionModel.scanTimeline & stepQueue behavior on idle queue.
        let sModel = SessionModel()
        let f1 = tmpDir.appendingPathComponent("q1.wav"), f2 = tmpDir.appendingPathComponent("q2.wav")
        try? Data([0]).write(to: f1); try? Data([0]).write(to: f2)
        sModel.enqueue(Asset(audioRevision: "q1", name: "Q1", duration: 120, sampleRate: 48000, channels: 2,
                             locations: [Location(path: f1.path, size: 1, modified: .distantPast)]))
        sModel.enqueue(Asset(audioRevision: "q2", name: "Q2", duration: 120, sampleRate: 48000, channels: 2,
                             locations: [Location(path: f2.path, size: 1, modified: .distantPast)]))
        sModel.scanTimeline(by: 15)
        check(abs(sModel.resumeSeconds - 15) < 0.01, "scanTimeline advances paused queue track position (\(sModel.resumeSeconds)s)")
        sModel.stepQueue(forward: false)
        check(sModel.resumeIndex == 0 && sModel.resumeSeconds == 0, "stepQueue(forward: false) restarts current track when >3s in")
        sModel.stepQueue(forward: true)
        check(sModel.resumeIndex == 1 && sModel.resumeSeconds == 0, "stepQueue(forward: true) advances to next queued track")
        sModel.stepQueue(forward: false)
        check(sModel.resumeIndex == 0 && sModel.resumeSeconds == 0, "stepQueue(forward: false) returns to previous queued track when <=3s")

        // HelpGuide & HelpView check.
        check(!HelpGuide.sections.isEmpty && HelpGuide.queueTips.count >= 12
              && HelpGuide.sections.flatMap(\.items).contains { $0.shortcut == "Space" },
              "HelpGuide defines sections, expanded queue tips, and Space shortcut")
        let helpHost = NSHostingView(rootView: HelpView().themed())
        let helpWindow = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 640, height: 620), styleMask: [.titled], backing: .buffered, defer: false)
        helpWindow.isReleasedWhenClosed = false
        helpWindow.contentView = helpHost
        helpWindow.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let hasHelpSearch = allViews(helpHost).compactMap { $0 as? NSTextField }.contains { $0.isEditable }
        check(hasHelpSearch, "HelpView renders cleanly with searchable field")
        helpWindow.orderOut(nil)
        helpWindow.contentView = nil

        // Dynamic, context-aware TransportStatus tests.
        let emptyStatus = TransportStatus.make(TransportStatus.Snapshot())
        check(emptyStatus.line1 == "Queue empty" && emptyStatus.line2 == "Add recordings or press ⌘?",
              "TransportStatus empty idle readout (\(emptyStatus.line1) / \(emptyStatus.line2))")

        let mixingStatus = TransportStatus.make(TransportStatus.Snapshot(
            hasTransport: true, isPlaying: true, queueCount: 5, queueIndex: 1,
            isMixing: true, nextTrackIndex: 2, currentCamelot: "7A", nextCamelot: "8A",
            handoffTechnique: "phraseBlend", handoffSeconds: 12
        ))
        check(mixingStatus.tone == .live && mixingStatus.pinned
              && mixingStatus.line1 == "Mixing → Track 3 of 5" && mixingStatus.line2 == "Phrase blend · 7A → 8A",
              "TransportStatus active crossfade pins transition and Camelot pair (\(mixingStatus.line1) / \(mixingStatus.line2))")

        let countdownStatus = TransportStatus.make(TransportStatus.Snapshot(
            hasTransport: true, isPlaying: true, queueCount: 4, queueIndex: 0,
            nextStartsIn: 11.4, currentCamelot: "8A", nextCamelot: "8B", handoffTechnique: "segue"
        ))
        check(countdownStatus.pinned && countdownStatus.line2 == "Segue in 12 s · 8A → 8B",
              "TransportStatus pins final 15 s countdown (\(countdownStatus.line2))")

        var perthCal = Calendar(identifier: .gregorian)
        perthCal.timeZone = TimeZone(identifier: "Australia/Perth")!
        let deadlineDate = perthCal.date(from: DateComponents(year: 2026, month: 11, day: 29, hour: 23, minute: 40))!
        let multiContext = TransportStatus.make(TransportStatus.Snapshot(
            hasTransport: true, isPlaying: true, queueCount: 5, queueIndex: 1,
            nextStartsIn: 45, currentCamelot: "7A", nextCamelot: "8A", handoffTechnique: "segue", handoffSeconds: 8,
            ending: .deadline(instant: deadlineDate, timeZoneID: "Australia/Perth"),
            isRouting: true, receiverName: "Living Room AVR", effectiveLeadSeconds: 0.24,
            effectName: "Reverb", songBenchCurrentName: "Track A"
        ))
        check(!multiContext.pinned
              && multiContext.items == ["Segue in 45 s · 7A → 8A", "Ends 23:40", "Casting · Living Room AVR · 240 ms", "FX · Reverb", "SongBench · Track A"],
              "TransportStatus rotates active context items cleanly (\(multiContext.items))")

        let mutedStatus = TransportStatus.make(TransportStatus.Snapshot(hasTransport: true, isPlaying: true, queueCount: 2, queueIndex: 0, localVolume: 0))
        check(mutedStatus.secondaryTone == .warning && mutedStatus.pinned && mutedStatus.line2 == "Local speakers muted",
              "TransportStatus pins local mute warning while playing")
        let underrunStatus = TransportStatus.make(TransportStatus.Snapshot(hasTransport: true, isPlaying: true, queueCount: 1, queueIndex: 0, underruns: 3))
        check(underrunStatus.secondaryTone == .warning && underrunStatus.pinned && underrunStatus.line2 == "3 audio underruns",
              "TransportStatus pins audio underruns")
        let tagWriteStatus = TransportStatus.make(TransportStatus.Snapshot(queueCount: 1, pendingTagWrites: 2))
        check(tagWriteStatus.secondaryTone == .warning && tagWriteStatus.pinned && tagWriteStatus.line2 == "2 tag writes waiting",
              "TransportStatus surfaces pending tag writes when idle")
        let calibratingStatus = TransportStatus.make(TransportStatus.Snapshot(calibrating: true, receiverName: "Living Room AVR"))
        check(calibratingStatus.tone == .warning && calibratingStatus.pinned
              && calibratingStatus.line1 == "Calibrating Living Room AVR…" && calibratingStatus.line2 == "Listening for test chirp…",
              "TransportStatus surfaces receiver calibration")
        let connectingStatus = TransportStatus.make(TransportStatus.Snapshot(isConnecting: true, receiverName: "Living Room AVR"))
        check(connectingStatus.tone == .warning && connectingStatus.line1 == "Connecting to Living Room AVR…",
              "TransportStatus surfaces connecting state")
        let errorStatus = TransportStatus.make(TransportStatus.Snapshot(hasTransport: true, error: "Device disconnected"))
        check(errorStatus.tone == .error && errorStatus.line1 == "Device disconnected",
              "TransportStatus surfaces errors")
    }

    print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
}

struct LibraryEditorHost: View {
    let library: LibraryStore
    @State private var mode: LibraryEditorMode? = .create
    var body: some View {
        Color.clear
            .frame(width: 720, height: 640)
            .modalPopup(item: $mode) { m in
                LibraryEditorSheet(mode: m, library: library, onComplete: { _ in mode = nil }, onCancel: { mode = nil })
            }
            .modalPopupHost()
    }
}

struct FilterHost: View {
    @State private var open = true
    @State private var filters: [String: String] = [:]
    var body: some View {
        HStack {
            Button("Filters") { open.toggle() }
                .anchoredPanel(isPresented: $open, placement: .belowLeading) {
                    ColumnFilterPanel(filters: $filters, fields: [(key: "bpm", title: "BPM"), (key: "title", title: "Title")], initiallyShown: ["bpm", "title"])
                }
            Spacer()
        }.padding(40).frame(width: 600, height: 400).panelHost().themed()
    }
}
