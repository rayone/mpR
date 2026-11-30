import AppKit
import SwiftUI

setvbuf(stdout, nil, _IOLBF, 0)
_ = NSApplication.shared
var failures = 0
func check(_ ok: Bool, _ message: String, line: Int = #line) {
    if ok { print("  ok: \(message)") } else { print("  FAIL (line \(line)): \(message)"); failures += 1 }
}

func allViews(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(allViews) }
func table(in view: NSView) -> NSTableView? { allViews(view).compactMap { $0 as? NSTableView }.first }

/// Writes what the view draws to a PNG, so a person can look at it. The folder is `FILTERUI_PICTURES` when set, else the temp folder.
@MainActor func snapshot(_ view: NSView, named name: String) {
    view.layoutSubtreeIfNeeded()
    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
    view.cacheDisplay(in: view.bounds, to: rep)
    let folder = ProcessInfo.processInfo.environment["FILTERUI_PICTURES"] ?? NSTemporaryDirectory()
    let url = URL(fileURLWithPath: folder).appendingPathComponent("filterui-\(name).png")
    try? rep.representation(using: .png, properties: [:])?.write(to: url)
    print("  picture: \(url.path)")
}

/// Songs with scores on both sides of 5, one unscored, in a known default order.
func song(_ name: String, artist: String, album: String, track: Int, rating: Double?, bpm: Double) -> Asset {
    var tech = Tech(codec: "MP3", formatID: ".mp3", bitrateKbps: 320, frames: 100,
                    tags: ["TIT2": name, "title": name, "TPE1": artist, "artist": artist, "TALB": album, "album": album, "TRCK": "\(track)"],
                    tagReaderVersion: 2)
    tech.userRating = rating
    tech.userRatingScale = rating == nil ? nil : Tech.ratingScale
    var asset = Asset(audioRevision: "rev-\(name)", name: name, duration: 200, sampleRate: 48000, channels: 2,
                      locations: [Location(path: "/m/\(name).mp3", size: 4_000_000, modified: Date(timeIntervalSince1970: 0),
                                           created: Date(timeIntervalSince1970: ["Noon": 100, "Night": 200, "Dawn": 300, "Dusk": 400][name] ?? 500))], tech: tech)
    var measures = Measures(); measures.revision = asset.audioRevision; measures.version = Measures.minimumVersion
    measures.bpm = bpm
    asset.measures = measures
    return asset
}
let library = [song("Dawn", artist: "Ana", album: "Morning", track: 1, rating: 3.2, bpm: 100),
               song("Noon", artist: "Ana", album: "Morning", track: 2, rating: 5.0, bpm: 120),
               song("Dusk", artist: "Bo", album: "Evening", track: 1, rating: 8.4, bpm: 140),
               song("Night", artist: "Bo", album: "Evening", track: 2, rating: nil, bpm: 90)]

/// Reports what the boxes wrote, for the test to read.
final class Box: @unchecked Sendable { var filters: [String: String] = [:] }

/// Holds the filters in `@State`, as `LibraryView` holds its query, so the panel redraws after every edit. A binding onto a plain class
/// would never invalidate the view and the boxes would show stale text.
struct PanelHarness: View {
    let box: Box
    let columns: [(key: String, title: String)]
    @State private var filters: [String: String] = [:]
    var body: some View {
        ColumnFilterPanel(filters: $filters, fields: columns, initiallyShown: columns.map(\.key))
            .onChange(of: filters) { _, new in box.filters = new }
    }
}

MainActor.assumeIsolated {
    // MARK: typing into the real boxes of the filter panel
    let box = Box()
    let columns = LibraryTable.columns.filter { ["name", "title", "artist", "bpm", "rating"].contains($0.0) }.map { (key: $0.0, title: $0.1) }
    let panel = PanelHarness(box: box, columns: columns).themed()
    let host = NSHostingView(rootView: panel.frame(width: 380, height: 420))
    let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 380, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = host
    window.makeKeyAndOrderFront(nil)
    RunLoop.main.run(until: Date().addingTimeInterval(0.4))
    // SwiftUI does not pass an accessibility label down to the NSTextField it draws, so the boxes are found by position. The panel
    // lists its rows by group (`ColumnFilterPanel.grouped`), top to bottom, not in table order.
    let listed = ColumnFilterPanel.grouped(columns).flatMap(\.fields)
    let fields = allViews(host).compactMap { $0 as? NSTextField }.filter { $0.isEditable }
        .sorted { host.convert($0.bounds, from: $0).minY < host.convert($1.bounds, from: $1).minY }
    let topToBottom = host.isFlipped ? fields : fields.reversed()
    check(fields.count == columns.count, "the panel has one box per field it was asked to show (\(fields.count) boxes for \(columns.count) fields)")
    check(listed.map(\.key) == ["name", "title", "artist", "rating", "bpm"], "rows are grouped logically: track/tags, mpR, analyzeR (\(listed.map(\.key)))")
    // Every column belongs to a named source group, and LibraryTable's column order matches those groups identically.
    let everyField = LibraryTable.columns.map { (key: $0.0, title: $0.1) } + ColumnValues.filterOnly
    check(ColumnValues.grouped(everyField).allSatisfy { $0.title != "More fields" }, "every Library column sits in a source group")
    check(ColumnValues.grouped(everyField).map(\.title).filter { $0.hasPrefix("analyzeR") }.count == 4, "analyzeR's measurements are organized into 4 logical groups")
    let groupedOrder = ColumnValues.sourceGroups.flatMap(\.keys).filter { key in !ColumnValues.filterOnly.contains { $0.key == key } }
    check(LibraryTable.columns.map(\.0) == groupedOrder, "LibraryTable column order matches ColumnsPanel sourceGroups")
    var measured = song("Measured", artist: "Ana", album: "Morning", track: 1, rating: nil, bpm: 120)
    measured.measures?.bpmConfidence = 0.8
    measured.measures?.endingKind = "fade"
    measured.measures?.vocalPct = 0.62
    measured.measures?.danceabilityML = 0.74
    measured.measures?.moodAggressive = 0.25
    measured.measures?.moodHappy = 0.81
    measured.measures?.moodParty = 0.66
    measured.measures?.moodRelaxed = 0.14
    measured.measures?.moodSad = 0.09
    check(ColumnValues.text(measured, "vocalPct") == "62%" && ColumnValues.number(measured, "vocalPct") == 62, "Vocal % shows as a percent and filters on that percent")
    check(ColumnValues.text(measured, "danceML") == "74%" && ColumnValues.number(measured, "danceML") == 74, "Danceability ML shows as a percent and filters on that percent")
    check(ColumnValues.text(measured, "moodAggressive") == "25%" && ColumnValues.text(measured, "moodHappy") == "81%"
          && ColumnValues.text(measured, "moodParty") == "66%" && ColumnValues.text(measured, "moodRelaxed") == "14%"
          && ColumnValues.text(measured, "moodSad") == "9%" && ColumnValues.number(measured, "moodHappy") == 81,
          "all five mood-head columns format as percents and filter numerically")
    check(ColumnValues.text(measured, "bpmConfidence") == "80%" && ColumnValues.text(measured, "ending") == "Fade", "BPM confidence and ending kind read from the analysis")
    check(ColumnValues.text(library[0], "vocalPct") == "—" && ColumnValues.number(library[0], "vocalPct") == nil, "an unmeasured recording shows a dash and never satisfies a filter")
    check(ColumnValues.text(library[0], "moodHappy") == "—" && ColumnValues.number(library[0], "moodHappy") == nil, "an unmeasured mood head shows a dash and never satisfies a filter")
    func filterBox(_ title: String) -> NSTextField? {
        guard let index = listed.firstIndex(where: { $0.title == title }), topToBottom.indices.contains(index) else { return nil }
        return Array(topToBottom)[index]
    }
    func type(_ text: String, into title: String) {
        guard let field = filterBox(title) else { check(false, "found the \(title) box"); return }
        window.makeFirstResponder(field)
        // SwiftUI hands the field editor its text and binding on the next turn of the run loop; an edit before that is not published.
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        guard let editor = field.currentEditor() as? NSTextView else { check(false, "the \(title) box took focus"); return }
        // As typed: select what is there, then insert, or press Backspace to clear. Both go through the editor's own change path
        // (insertText and doCommand), which is what a keystroke does, so the binding sees them. Calling deleteBackward directly skips it.
        editor.selectAll(nil)
        if text.isEmpty { editor.doCommand(by: #selector(NSResponder.deleteBackward(_:))) }
        else { editor.insertText(text, replacementRange: editor.selectedRange) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
    }
    type("<5", into: "Score")
    check(box.filters["rating"] == "<5", "typing <5 into the Score box sets the Score filter (\(box.filters))")
    var query = LibraryQuery(); query.columns = box.filters
    check(library.filter(query.matches).map(\.name) == ["Dawn"], "and that filter lists only the song scored 3.2: not 5.0, not 8.4, not the unscored one")
    type("ana", into: "Artist")
    check(box.filters["artist"] == "ana" && box.filters.count == 2, "a second box adds a second filter and keeps the first")
    query.columns = box.filters
    check(library.filter(query.matches).map(\.name) == ["Dawn"], "both filters apply together")
    type(">=100", into: "BPM")
    query.columns = box.filters
    check(library.filter(query.matches).map(\.name) == ["Dawn"], "a third filter on BPM still leaves Dawn (100 BPM)")
    if let field = filterBox("Score") {
        window.makeFirstResponder(field)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        let held = (field.currentEditor() as? NSTextView)?.string ?? "<no editor>"
        check(field.stringValue == "<5" && held == "<5", "returning to the Score box shows the filter it holds (field \"\(field.stringValue)\", editor \"\(held)\")")
    }
    type("", into: "Score")
    check(box.filters["rating"] == nil && box.filters.count == 2,
          "pressing Backspace over a box's text removes that filter instead of keeping an empty one (\(box.filters))")
    query.columns = box.filters
    check(library.filter(query.matches).map(\.name) == ["Dawn", "Noon"], "with Score cleared, Artist ana and BPM >=100 list Dawn and Noon")
    snapshot(host, named: "filter-panel")
    // End editing before the window goes: ordering out a window whose field editor is still active frees the field's cell during the
    // next display cycle and crashed this suite. The real panel never does that (Esc and click-away end editing first).
    window.makeFirstResponder(nil)
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    window.orderOut(nil)

    // The focused column's box is listed first.
    let ordered = ColumnFilterPanel.ordered(columns, focus: "rating").map(\.key)
    check(ordered.first == "rating" && ordered.dropFirst() == ["name", "title", "artist", "bpm"], "the column the header asked for is listed first, the others keep table order (\(ordered))")
    check(ColumnFilterPanel.ordered(columns, focus: "nope").map(\.key) == columns.map(\.key), "an unknown column leaves the order alone")

    // MARK: the header's right-click menu, and Default order
    var selected = Set<UUID>(), asked: [String] = []
    var serial = 0, columnSerial = 0
    func tableView() -> LibraryTable {
        LibraryTable(assets: library, selection: Binding(get: { selected }, set: { selected = $0 }), palette: .night, nowPlaying: "",
                     play: { _ in }, analyse: { _ in }, remove: { _ in }, edit: { _, _, _ in },
                     onFilterColumn: { asked.append($0) }, defaultOrderSerial: serial, columnOrderSerial: columnSerial,
                     visibleColumns: Set(LibraryTable.defaultColumns).union(["comment"]), columnAutosaveName: "FilterUI-\(UUID().uuidString)")
    }
    let view = tableView()
    let tableHost = NSHostingView(rootView: view.frame(width: 1400, height: 300))
    let tableWindow = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
    tableWindow.contentView = tableHost
    tableWindow.makeKeyAndOrderFront(nil)
    RunLoop.main.run(until: Date().addingTimeInterval(0.4))
    guard let nsTable = table(in: tableHost) as? LibraryNSTableView, let coordinator = nsTable.delegate as? LibraryTable.Coordinator,
          let header = nsTable.headerView as? LibraryHeaderView else { fatalError("table not rendered") }
    @MainActor func shown() -> [String] { coordinator.rows.map(\.name) }
    check(shown() == ["Dawn", "Noon", "Dusk", "Night"],
          "the library opens in the default order: Ana's album in track order, then Bo's (\(shown()))")

    // Right-click on the Score header: the menu offers Filter “Score”… and the two default orders, and the first calls back with that column.
    let scoreIndex = nsTable.column(withIdentifier: NSUserInterfaceItemIdentifier("rating"))
    let headerRect = header.headerRect(ofColumn: scoreIndex)
    let event = NSEvent.mouseEvent(with: .rightMouseDown, location: NSPoint(x: 5, y: 5), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                   windowNumber: tableWindow.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
    let point = NSPoint(x: headerRect.midX, y: headerRect.midY)
    let entries = header.menuEntries(at: point)
    let entryTitles = entries.map(\.title)
    check(entryTitles == ["Filter “Score”…", "Group by “Score”", "", "Default row order", "Default column order"] && entries[2].kind == .divider,
          "right-clicking the Score header offers Filter “Score”… , Group by “Score”, a divider, Default row order and Default column order (\(entryTitles))")
    entries[0].action()
    check(asked == ["rating"], "choosing Filter “Score”… asks the library to open the Score filter")

    // Sorting by a column, then back to the default order two ways.
    nsTable.sortDescriptors = [NSSortDescriptor(key: "rating", ascending: false)]
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    check(shown() == ["Dusk", "Noon", "Dawn", "Night"], "sorting by Score descending puts the best first and the unscored last (\(shown()))")
    nsTable.sortDescriptors = [NSSortDescriptor(key: "rating", ascending: true)]
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    check(shown() == ["Night", "Dawn", "Noon", "Dusk"], "ascending puts the unscored first, below every score (\(shown()))")
    entries[3].action()
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    check(shown() == ["Dawn", "Noon", "Dusk", "Night"] && nsTable.sortDescriptors.isEmpty, "the header's Default order drops the sort and restores the default order (\(shown()))")
    nsTable.sortDescriptors = [NSSortDescriptor(key: "bpm", ascending: false)]
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    check(shown() == ["Dusk", "Noon", "Dawn", "Night"], "sorting by BPM descending: 140, 120, 100, 90 (\(shown()))")
    // Created sorts by the file's creation date, not by name or by the default order. The fixture's dates run Noon, Night, Dawn, Dusk.
    nsTable.sortDescriptors = [NSSortDescriptor(key: "created", ascending: true)]
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    check(shown() == ["Noon", "Night", "Dawn", "Dusk"], "sorting by Created ascending lists the oldest file first (\(shown()))")
    nsTable.sortDescriptors = [NSSortDescriptor(key: "created", ascending: false)]
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    check(shown() == ["Dusk", "Dawn", "Night", "Noon"], "descending lists the newest file first (\(shown()))")
    check(coordinator.text(library.first { $0.name == "Dusk" }!, "created") == ColumnValues.text(library.first { $0.name == "Dusk" }!, "created")
          && ColumnValues.text(library.first { $0.name == "Dusk" }!, "created") != "\u{2014}", "the Created cell shows a date for a file that has one")
    nsTable.sortDescriptors = []
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    serial += 1
    tableHost.rootView = tableView().frame(width: 1400, height: 300)
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    check(shown() == ["Dawn", "Noon", "Dusk", "Night"] && nsTable.sortDescriptors.isEmpty, "the Columns panel's Default row order button does the same (\(shown()))")

    // MARK: Default column order really moves the columns, and leaves the rows and the visible set alone
    let shippedOrder = LibraryTable.columns.map(\.0)
    func columnOrder() -> [String] { nsTable.tableColumns.map { $0.identifier.rawValue } }
    check(columnOrder() == shippedOrder, "a new table lists its columns in the shipped order")
    nsTable.moveColumn(nsTable.column(withIdentifier: NSUserInterfaceItemIdentifier("bpm")), toColumn: 0)
    nsTable.moveColumn(nsTable.column(withIdentifier: NSUserInterfaceItemIdentifier("title")), toColumn: nsTable.numberOfColumns - 1)
    check(columnOrder() != shippedOrder && columnOrder().first == "bpm" && columnOrder().last == "title",
          "dragging BPM to the front and Title to the end changes the column order (\(columnOrder().prefix(3)) ... \(columnOrder().suffix(2)))")
    let widthBefore = nsTable.tableColumns.first { $0.identifier.rawValue == "artist" }!.width
    entries[4].action()
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    check(columnOrder() == shippedOrder, "the header's Default column order puts every column back in the shipped order (\(columnOrder().prefix(4)))")
    check(nsTable.tableColumns.first { $0.identifier.rawValue == "artist" }!.width == widthBefore && shown() == ["Dawn", "Noon", "Dusk", "Night"],
          "...without touching column widths or the row order")
    nsTable.moveColumn(nsTable.column(withIdentifier: NSUserInterfaceItemIdentifier("energy")), toColumn: 1)
    check(columnOrder() != shippedOrder, "a column dragged again leaves the shipped order")
    columnSerial += 1
    tableHost.rootView = tableView().frame(width: 1400, height: 300)
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    check(columnOrder() == shippedOrder, "the Columns panel's Default column order button does the same")

    // MARK: no corner mark on editable columns; the pointer says a cell can be edited
    func headerPicture(_ key: String) -> NSBitmapImageRep {
        let rect = header.headerRect(ofColumn: nsTable.column(withIdentifier: NSUserInterfaceItemIdentifier(key)))
        let rep = header.bitmapImageRepForCachingDisplay(in: rect)!
        header.cacheDisplay(in: rect, to: rep)
        return rep
    }
    func greenPixels(_ rep: NSBitmapImageRep) -> Int {
        var count = 0
        for y in 0..<rep.pixelsHigh { for x in 0..<rep.pixelsWide {
            let c = rep.colorAt(x: x, y: y)!
            if c.greenComponent > c.redComponent + 0.15 && c.greenComponent > c.blueComponent + 0.1 { count += 1 }
        } }
        return count
    }
    let marked = ColumnValues.editable.filter { greenPixels(headerPicture($0)) > 0 }
    check(marked.isEmpty, "no editable header carries a green mark (green pixels on: \(marked))")
    check(LibraryTable.columns.allSatisfy { key in nsTable.tableColumns.first { $0.identifier.rawValue == key.0 }?.headerToolTip == nil },
          "no header has a tooltip: the pointer is the cue")
    func spot(_ key: String, row: Int) -> NSPoint {
        NSPoint(x: nsTable.rect(ofColumn: nsTable.column(withIdentifier: NSUserInterfaceItemIdentifier(key))).midX, y: nsTable.rect(ofRow: row).midY)
    }
    let editCursor = InlineEdit.cursor(for: .night)
    let queueCursor = InlineEdit.queueCursor(for: .night)
    let editableCursors = ColumnValues.editable.filter { nsTable.cursor(at: spot($0, row: 0)) === editCursor }
    check(Set(editableCursors) == ColumnValues.editable, "the pointer is a red I-beam over every editable cell (\(editableCursors.sorted()))")
    check(nsTable.cursor(at: spot("name", row: 0)) === queueCursor,
          "the pointer is a green finger pointer over the first (File name) column for a queueable track")
    let arrowCursors = ["bpm", "key", "duration", "plays", "path", "energy"].filter { nsTable.cursor(at: spot($0, row: 0)) == .arrow }
    check(arrowCursors.count == 6, "...and an arrow over the measured and technical columns (\(arrowCursors))")
    check(nsTable.cursor(at: NSPoint(x: 5, y: nsTable.frame.height + 50)) == .arrow, "...and over empty space below the rows")
    // A cell that refuses an edit (a WAV's title) keeps the arrow: the pointer must not promise what a double-click will not do.
    var wav = library[0]; wav.locations[0].path = "/m/Dawn.wav"; wav.tech?.codec = "WAV"
    coordinator.rows = [wav]
    check(nsTable.cursor(at: spot("title", row: 0)) == .arrow && nsTable.cursor(at: spot("rating", row: 0)) === editCursor,
          "a WAV's title is an arrow (it cannot be edited) while its score is a red I-beam")
    var unanalysed = library[0]; unanalysed.measures = nil
    coordinator.rows = [unanalysed]
    check(nsTable.cursor(at: spot("name", row: 0)) == .arrow,
          "an unanalysed track shows an arrow on File name instead of a queue finger pointer")
    coordinator.rows = coordinator.sorted(library)
    nsTable.reloadData()
    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    coordinator.beginEdit(row: 0, key: "title")
    let caretColor = (coordinator.editor?.currentEditor() as? NSTextView)?.insertionPointColor?.usingColorSpace(.sRGB)
    let expectedRed = NSColor(Palette.night.red).usingColorSpace(.sRGB)!
    check(caretColor != nil && abs(caretColor!.redComponent - expectedRed.redComponent) < 0.02,
          "Library inline edit mode uses a red insertion cursor")
    coordinator.finishEdit(commit: false)

    // MARK: double-click on Locations shows the file in Finder
    let revealFile = FileManager.default.temporaryDirectory.appendingPathComponent("filterui-reveal-\(UUID().uuidString).mp3")
    try! Data([0]).write(to: revealFile)
    defer { try? FileManager.default.removeItem(at: revealFile) }
    var onDisk = library[0]; onDisk.locations[0].path = revealFile.path
    var copy = onDisk.locations[0]; copy.path = "/gone/elsewhere.mp3"; onDisk.locations.append(copy)
    var revealed: [[URL]] = []
    coordinator.revealInFinder = { revealed.append($0) }
    coordinator.rows = [onDisk]
    nsTable.reloadData()
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    func doubleClick(_ key: String, row: Int) {
        let point = nsTable.convert(spot(key, row: row), to: nil)
        for (number, count) in [(1, 1), (2, 2)] {
            NSApp.postEvent(NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: tableWindow.windowNumber, context: nil, eventNumber: number, clickCount: count, pressure: 0)!, atStart: false)
            nsTable.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: tableWindow.windowNumber, context: nil, eventNumber: number, clickCount: count, pressure: 1)!)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
    doubleClick("path", row: 0)
    check(revealed.count == 1 && revealed[0].map(\.path) == [revealFile.path],
          "double-clicking Locations shows the file that is on disk in Finder and leaves out the copy that is gone (\(revealed.map { $0.map(\.path) }))")
    revealed.removeAll()
    doubleClick("bpm", row: 0)
    check(revealed.isEmpty, "double-clicking another measured cell does not open Finder")
    var missing = library[0]; missing.locations[0].path = "/gone/none.mp3"
    coordinator.rows = [missing]
    coordinator.revealRow(0)
    check(revealed.isEmpty, "a recording with no file on disk does not open Finder (it beeps)")
    coordinator.rows = coordinator.sorted(library)
    nsTable.reloadData()

    // MARK: the right-click menus are the app's own, drawn in the palette
    check(nsTable.menu == nil && header.menu(for: event) == nil, "neither the table nor its header offers a system menu")
    let titles = coordinator.contextMenuEntries().filter { $0.kind != .divider }.map(\.title)
    check(titles == ["Add to queue", "Play", "Analyse selected", "Remove from Library", "Send to Trash…", "Set field for selected…"],
          "the row menu offers the same choices as before (\(titles))")
    check(coordinator.contextMenuEntries().last?.children.map(\.title) == ["Title", "Artist", "Album", "Genre", "Year", "Track", "Comment", "Score"],
          "...and the fields of 'Set field for selected…' are exactly the editable ones")
    nsTable.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
    let rightClick = NSEvent.mouseEvent(with: .rightMouseDown, location: nsTable.convert(spot("title", row: 1), to: nil), modifierFlags: [],
                                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: tableWindow.windowNumber, context: nil,
                                        eventNumber: 3, clickCount: 1, pressure: 1)!
    nsTable.rightMouseDown(with: rightClick)
    RunLoop.main.run(until: Date().addingTimeInterval(0.4))
    check(ThemedContextMenu.isOpen, "a right-click on a row opens the themed menu")
    if let content = ThemedContextMenu.openContent, let menuWindow = ThemedContextMenu.openWindow {
        content.layoutSubtreeIfNeeded()
        let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds)!
        content.cacheDisplay(in: content.bounds, to: rep)
        snapshot(content, named: "context-menu")
        let panelFill = NSColor(Palette.night.panel).usingColorSpace(rep.colorSpace)!
        let scale = Double(rep.pixelsWide) / Double(content.bounds.width)
        let inset = Double(ThemedContextMenu.shadowInset)
        let sample = rep.colorAt(x: Int((inset + 4) * scale), y: Int(Double(content.bounds.height) / 2 * scale))!
        let away = abs(sample.redComponent - panelFill.redComponent) + abs(sample.greenComponent - panelFill.greenComponent) + abs(sample.blueComponent - panelFill.blueComponent)
        check(away < 0.05, String(format: "the menu's fill is TokyoNight panel #16161e (%.3f away), not the system's grey material", away))
        check(menuWindow.frame.width > 200 && menuWindow.frame.height > 150, "the menu is sized to its rows (\(Int(menuWindow.frame.width)) x \(Int(menuWindow.frame.height)))")
    } else { check(false, "the menu has content to draw") }
    ThemedContextMenu.closeCurrent()
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    check(!ThemedContextMenu.isOpen, "closing it leaves no menu open")
    // The header's menu is the same themed menu.
    header.palette = .night
    header.rightMouseDown(with: NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: tableWindow.windowNumber, context: nil, eventNumber: 4, clickCount: 1, pressure: 1)!)
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    check(ThemedContextMenu.isOpen, "a right-click on a header opens the themed menu too")
    ThemedContextMenu.closeCurrent()
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))

    // Selection survives a sort and a reset, by identity.
    nsTable.selectRowIndexes(IndexSet(integer: coordinator.rows.firstIndex { $0.name == "Dusk" }!), byExtendingSelection: false)
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    nsTable.sortDescriptors = [NSSortDescriptor(key: "name", ascending: false)]
    coordinator.resetOrder()
    let dusk = library.first { $0.name == "Dusk" }!
    check(selected == [dusk.id] && coordinator.rows[nsTable.selectedRow].name == "Dusk", "the selected song stays selected through a sort and a reset")
    snapshot(tableHost, named: "table")
    snapshot(header, named: "header")
    header.layoutSubtreeIfNeeded()
    if let hRep = header.bitmapImageRepForCachingDisplay(in: header.bounds) {
        header.cacheDisplay(in: header.bounds, to: hRep)
        let panelFill = NSColor(Palette.night.panel).usingColorSpace(hRep.colorSpace)!
        let scale = Double(hRep.pixelsWide) / Double(max(header.bounds.width, 1))
        if let px = hRep.colorAt(x: min(hRep.pixelsWide - 2, Int(4 * scale)), y: min(hRep.pixelsHigh - 2, Int(3 * scale))) {
            let away = abs(px.redComponent - panelFill.redComponent) + abs(px.greenComponent - panelFill.greenComponent) + abs(px.blueComponent - panelFill.blueComponent)
            check(away < 0.04, String(format: "table header paints TokyoNight panel #16161e (%.3f away), not system grey", away))
        }
    }

    // The two panels as the Library shows them: the full filter list and the Columns panel, for a look at the pictures.
    let allColumns = LibraryTable.columns.filter { LibraryTable.defaultColumns.contains($0.0) && $0.0 != "tags" }.map { (key: $0.0, title: $0.1) } + ColumnValues.filterOnly
    let fullFilters = NSHostingView(rootView: PanelHarness(box: Box(), columns: allColumns).padding(16).frame(width: 380).background(Palette.night.panel).themed())
    fullFilters.frame = NSRect(x: 0, y: 0, width: 380, height: 560)
    let fullWindow = NSWindow(contentRect: fullFilters.frame, styleMask: [.titled], backing: .buffered, defer: false)
    fullWindow.contentView = fullFilters
    fullWindow.makeKeyAndOrderFront(nil)
    RunLoop.main.run(until: Date().addingTimeInterval(0.4))
    snapshot(fullFilters, named: "filters-full")
    check(allViews(fullFilters).compactMap { $0 as? NSTextField }.filter { $0.isEditable }.count == allColumns.count,
          "the full filter panel is boxes only: \(allColumns.count) fields, no chips or dropdowns")
    fullWindow.orderOut(nil)
    let columnsHost = NSHostingView(rootView: ColumnsPanel(columns: LibraryTable.columns.filter { $0.0 != "name" }.map { (key: $0.0, title: $0.1) },
                                                           isOn: { LibraryTable.defaultColumns.contains($0) }, setOn: { _, _ in },
                                                           onDefaultColumnOrder: {}, onDefaultRowOrder: {})
        .padding(16).frame(width: 540).background(Palette.night.panel).themed())
    columnsHost.frame = NSRect(x: 0, y: 0, width: 540, height: 520)
    let columnsWindow = NSWindow(contentRect: columnsHost.frame, styleMask: [.titled], backing: .buffered, defer: false)
    columnsWindow.contentView = columnsHost
    columnsWindow.makeKeyAndOrderFront(nil)
    RunLoop.main.run(until: Date().addingTimeInterval(0.4))
    snapshot(columnsHost, named: "columns-panel")
    columnsWindow.orderOut(nil)
    tableWindow.orderOut(nil)

    // MARK: speed. The table sorts on every update and the Library re-sorts to pick the cover, so both must be cheap.
    let big = (0..<3000).map { n in
        song("Track \(n)", artist: "Artist \(n % 150)", album: "Album \(n % 400)", track: n % 14 + 1, rating: n % 5 == 0 ? nil : Double(n % 100) / 10, bpm: Double(60 + n % 120))
    }
    var best = Double.infinity
    for _ in 0..<5 {
        let start = Date(); _ = LibraryOrder.sorted(big); best = min(best, Date().timeIntervalSince(start))
    }
    check(best < 0.25, String(format: "sorting 3000 recordings into the default order takes %.0f ms (limit 250)", best * 1000))
    var filterQuery = LibraryQuery(); filterQuery.columns = ["rating": "<5", "artist": "artist 1"]
    let filterStart = Date(); let kept = big.filter(filterQuery.matches).count; let filterTime = Date().timeIntervalSince(filterStart)
    check(filterTime < 0.25 && kept > 0, String(format: "two column filters over 3000 recordings take %.0f ms and keep %d (limit 250)", filterTime * 1000, kept))

    print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
}
