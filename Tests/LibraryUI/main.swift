import AppKit
import SwiftUI

setvbuf(stdout, nil, _IOLBF, 0)
_ = NSApplication.shared

func require(_ condition: Bool, _ message: String) {
    if !condition { print("FAIL: \(message)"); exit(1) }
    print("PASS: \(message)")
}
func table(in view: NSView) -> NSTableView? {
    if let table = view as? NSTableView { return table }
    return view.subviews.compactMap { table(in: $0) }.first
}
MainActor.assumeIsolated {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("mpr-trash-ui-\(UUID().uuidString)")
    try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let store = try! Store(directory: dir.appendingPathComponent("index"))
    let assets = ["Alpha-\(UUID().uuidString)", "Beta-\(UUID().uuidString)"].map { name -> Asset in
        let file = dir.appendingPathComponent("\(name).wav")
        try! Data([0]).write(to: file)
        return Asset(audioRevision: name, name: name, duration: 120, sampleRate: 48000, channels: 2,
                     locations: [Location(path: file.path, size: 1, modified: .distantPast)])
    }
    for asset in assets { try! store.upsert(asset) }
    try! store.upsert(Library(name: "Fixture", assetIDs: Set(assets.map(\.id))))
    let library = LibraryStore(directory: dir.appendingPathComponent("index"))
    let session = SessionModel()
    let host = NSHostingView(rootView: LibraryView(library: library, session: session).themed(force: .dark).ignoresSafeArea(.container, edges: .top))
    let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 1200, height: 700),
                          styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.contentView = host
    window.appearance = NSAppearance(named: .darkAqua)
    window.orderFront(nil)
    RunLoop.main.run(until: Date().addingTimeInterval(0.5))
    // The Library's controls must sit on the traffic-light row. Read the pixels: along that row the header draws its buttons and fields
    // in the `element` fill, so wide element-coloured runs are there; 30 pt lower, below the header, none are. (Reading the text with
    // Vision OCR here once hung a run for 600 s, so no text recognition is used.)
    host.layoutSubtreeIfNeeded()
    guard let shot = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { fatalError("no bitmap for the Library") }
    host.cacheDisplay(in: host.bounds, to: shot)
    let scale = Double(shot.pixelsWide) / Double(host.bounds.width)
    guard let elementFill = NSColor(Palette.night.element).usingColorSpace(shot.colorSpace) else { fatalError("no colour space") }
    func isElement(_ x: Int, _ y: Int) -> Bool {
        guard let c = shot.colorAt(x: x, y: y) else { return false }
        return abs(c.redComponent - elementFill.redComponent) < 0.02 && abs(c.greenComponent - elementFill.greenComponent) < 0.02
            && abs(c.blueComponent - elementFill.blueComponent) < 0.02
    }
    func wideRuns(atY yPoints: Double) -> Int {
        let y = Int(yPoints * scale), minimum = Int(40 * scale)
        var runs = 0, length = 0
        for x in 0..<shot.pixelsWide {
            if isElement(x, y) { length += 1 } else { if length >= minimum { runs += 1 }; length = 0 }
        }
        return runs + (length >= minimum ? 1 : 0)
    }
    let close = window.standardWindowButton(.closeButton)
    let trafficTop = close.flatMap { $0.superview?.convert($0.frame, to: nil).midY }.map { Double(host.bounds.height) - $0 }
    let onRow = trafficTop.map { wideRuns(atY: $0) } ?? -1
    let lower = trafficTop.map { wideRuns(atY: $0 + 30) } ?? -1
    print("  header scan: traffic-light row at \(trafficTop.map { String(format: "%.1f", $0) } ?? "?") pt from the top, \(onRow) wide fills on it, \(lower) 30 pt lower")
    require(trafficTop != nil && onRow >= 2 && lower == 0, "Library controls share the traffic-light row")
    guard let table = table(in: host), let coordinator = table.delegate as? LibraryTable.Coordinator else {
        fatalError("Library table was not rendered")
    }
    let sibling = dir.appendingPathComponent(assets[0].name + "_raw.wav")
    try! Data([0]).write(to: sibling)
    defer {
        for asset in assets {
            let discarded = fm.homeDirectoryForCurrentUser.appendingPathComponent(".Trash").appendingPathComponent(URL(fileURLWithPath: asset.locations[0].path).lastPathComponent)
            try? fm.removeItem(at: discarded)
        }
    }
    table.selectRowIndexes(IndexSet([0, 1]), byExtendingSelection: false)
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    coordinator.trashSelected()
    RunLoop.main.run(until: Date().addingTimeInterval(0.5))
    require(window.attachedSheet == nil && assets.allSatisfy { !fm.fileExists(atPath: $0.locations[0].path) }
            && fm.fileExists(atPath: sibling.path) && library.assets.isEmpty,
            "Trash immediately moves only selected recordings without presenting a sheet")
    window.close()

    // A long name with no spaces ("song_20260922_213252_mastered.mp3") must be cut with a middle ellipsis inside its column, queued
    // or not. Two defects hid it. The attributed name had no paragraph style, so it wrapped by words: an unqueued name lost its
    // tail and a queued one moved to a hidden second line, leaving only the queue number. And the label's intrinsic width beat
    // its trailing constraint, so it grew past the cell and the column clipped it without an ellipsis (measured: 245 and 266 pt
    // in a 220 pt cell before the fix, 206 pt after).
    for number in [Int?.none, 24] {
        let row = number == nil ? "unqueued" : "queued"
        let cell = LibraryTextCell(frame: NSRect(x: 0, y: 0, width: 220, height: 28))
        cell.palette = .night
        cell.isName = true
        cell.value = "song_20260922_213252_mastered.mp3"
        cell.mark = number.map { LibraryTable.Mark(number: $0, color: .pink) }
        cell.update(selected: false)
        cell.layoutSubtreeIfNeeded()
        let style = cell.label.attributedStringValue.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        require(style?.lineBreakMode == .byTruncatingMiddle, "a long unbroken file name in a \(row) row is set to truncate in the middle")
        require(cell.label.frame.maxX <= cell.bounds.width, "a long unbroken file name in a \(row) row stays inside its column (label ends at \(cell.label.frame.maxX) of \(cell.bounds.width) pt)")
    }

    // What the queue panel shows is decided by `QueuePanelLayout`, a pure function of the panel's height and the queue. It is
    // tested with numbers. Reading the rendered text with Vision was tried first and was intermittent, so it is not used here.
    let rowStep = QueuePanelLayout.rowHeight + 1
    let idle = QueuePanelLayout.make(height: 600, queuedCount: 2, listVisible: true, tipAllowed: true)
    require(idle.showsRows && idle.showsTip && idle.rowsHeight == 2 * rowStep,
            "paused with two queued tracks: the rows take their own height and the instructions show above them")
    let crowded = QueuePanelLayout.make(height: 600, queuedCount: 24, listVisible: true, tipAllowed: true)
    require(crowded.showsRows && !crowded.showsTip && crowded.rowsHeight == 600 - QueuePanelLayout.chrome - 6,
            "instructions disappear when queued rows fill the available space, and the rows fill what is left")
    require(!QueuePanelLayout.make(height: 600, queuedCount: 2, listVisible: true, tipAllowed: false).showsTip,
            "no instructions while playing or with the waterfall off")
    let hidden = QueuePanelLayout.make(height: 600, queuedCount: 5, listVisible: false, tipAllowed: true)
    require(!hidden.showsRows && hidden.rowsHeight == 0 && hidden.showsTip, "a hidden queue list takes no room and leaves the instructions")
    let band = QueuePanelLayout.chrome + QueuePanelLayout.minTipBand
    require(QueuePanelLayout.make(height: band, queuedCount: 0, listVisible: true, tipAllowed: true).showsTip
            && !QueuePanelLayout.make(height: band - 1, queuedCount: 0, listVisible: true, tipAllowed: true).showsTip,
            "instructions need one full band: shown at exactly that height, hidden one point below it")
    require(QueuePanelLayout.make(height: 10, queuedCount: 3, listVisible: true, tipAllowed: true).rowsHeight == 0,
            "a panel too short for its header never gets a negative row height")
    let count = MixWorkspace.tips.count
    var reachable = true, neverRepeats = true
    for current in 0..<count {
        let next = (0..<(count - 1)).map { QueuePanelLayout.nextTip(after: current, count: count, roll: $0) }
        if next.contains(current) || next.contains(where: { !(0..<count).contains($0) }) { neverRepeats = false }
        if Set(next) != Set(0..<count).subtracting([current]) { reachable = false }
    }
    require(neverRepeats && reachable, "the next instruction is never the same one, and every other one can come up")
    require(QueuePanelLayout.tipSeconds == 10, "instructions rotate every ten seconds")
}
