import AppKit
import SwiftUI
setvbuf(stdout, nil, _IOLBF, 0)
_ = NSApplication.shared
func require(_ condition: Bool, _ message: String) {
    if !condition { print("FAIL: \(message)"); exit(1) }
    print("PASS: \(message)")
}
func table(in view: NSView) -> NSTableView? {
    if let view = view as? NSTableView { return view }
    return view.subviews.compactMap { table(in: $0) }.first
}
func rgb(_ color: NSColor) -> [Double] {
    let c = color.usingColorSpace(.sRGB)!
    return [c.redComponent, c.greenComponent, c.blueComponent]
}
func contrast(_ a: NSColor, _ b: NSColor) -> Double {
    func luminance(_ c: NSColor) -> Double {
        let v = rgb(c).map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
        return v[0] * 0.2126 + v[1] * 0.7152 + v[2] * 0.0722
    }
    let x = luminance(a), y = luminance(b)
    return (max(x, y) + 0.05) / (min(x, y) + 0.05)
}
let out = FileManager.default.temporaryDirectory.appendingPathComponent("mpr-selection-proof")
try! FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

MainActor.assumeIsolated {
    var assets = ["Analysed recording", "Unanalysed recording", "Another recording"].map {
        Asset(audioRevision: $0, name: $0, duration: 120, sampleRate: 48000, channels: 2,
              locations: [Location(path: "/fixture/\($0).wav", size: 100, modified: .distantPast)])
    }
    var m0 = Measures(); m0.revision = assets[0].audioRevision; m0.version = Measures.minimumVersion; assets[0].measures = m0
    var m2 = Measures(); m2.revision = assets[2].audioRevision; m2.version = Measures.minimumVersion; assets[2].measures = m2
    var uncertain = assets[0]
    uncertain.measures?.key = "C"
    uncertain.measures?.scale = "minor"
    uncertain.measures?.camelot = "5A"
    uncertain.measures?.keyConfident = false
    uncertain.measures?.keyCorrelation = 0.3
    require(uncertain.keyCell == "Cm? · 5A" && uncertain.keyLabel == "Cm?",
            "Library shows the audio key estimate with an uncertainty marker")
    uncertain.tech = Tech(codec: "MP3", formatID: ".mp3", bitrateKbps: 320, frames: 0, tags: [:])
    uncertain.tech?.userKey = UserKey(tonic: "C", minor: true)
    require(uncertain.keyCell == "Cm · 5A", "a confirmed key is displayed with its Camelot value")
    for (name, p) in [("Day", Palette.day), ("Night", Palette.night)] {
        var selected: Set<UUID> = [], queued: [UUID] = []
        let view = LibraryTable(assets: assets, selection: Binding(get: { selected }, set: { selected = $0 }),
                                palette: p, nowPlaying: "",
                                play: { _ in }, analyse: { _ in }, remove: { _ in }, enqueue: { queued.append($0.id) },
                                columnAutosaveName: "Selection-\(name)-\(UUID().uuidString)")
        let host = NSHostingView(rootView: view.frame(width: 1100, height: 300))
        let window = NSWindow(contentRect: NSRect(x: 50, y: 50, width: 1100, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        guard let table = table(in: host) else { fatalError("Table not rendered") }
        let coordinator = table.delegate as! LibraryTable.Coordinator
        // The default order is by artist, album, track, title and file name, so rows are found by recording, not by position.
        @MainActor func row(_ asset: Asset) -> Int { coordinator.rows.firstIndex { $0.id == asset.id }! }
        window.makeFirstResponder(table)
        table.selectRowIndexes(IndexSet([0, 1]), byExtendingSelection: false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        require(selected == Set(coordinator.rows.prefix(2).map(\.id)), "\(name): native multi-selection updates selected recording IDs")
        let cellBeforeUpdate = table.view(atColumn: 0, row: 0, makeIfNecessary: true)
        host.rootView = view.frame(width: 1100, height: 300)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        require(table.view(atColumn: 0, row: 0, makeIfNecessary: false) === cellBeforeUpdate,
                "\(name): selection-only updates do not reload the table")
        table.selectRowIndexes(IndexSet([row(assets[0]), row(assets[2])]), byExtendingSelection: false)
        table.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36)!)
        require(queued == [assets[0].id, assets[2].id], "\(name): Return queues every selected eligible recording in table order")
        table.selectRowIndexes(IndexSet([0, 1]), byExtendingSelection: false)
        for focus in [true, false] {
            window.makeFirstResponder(focus ? table : nil)
            for index in [0, 1] {
                let row = table.rowView(atRow: index, makeIfNecessary: true) as! LibrarySelectionRow
                row.isEmphasized = focus
                let cell = table.view(atColumn: 0, row: index, makeIfNecessary: true) as! LibraryTextCell
                // The name cell is attributed text, so read the ink from the string itself (textColor is stale then).
                let ink = cell.label.attributedStringValue.attribute(.foregroundColor, at: 0, effectiveRange: nil) as! NSColor
                require(contrast(ink, NSColor(p.selection)) >= 4.5,
                        "\(name): selected text meets 4.5:1 contrast, focus=\(focus)")
                row.layoutSubtreeIfNeeded()
                let image = row.bitmapImageRepForCachingDisplay(in: row.bounds)!
                row.cacheDisplay(in: row.bounds, to: image)
                // AppKit emits device-RGB values here. Compare their components directly to the
                // palette rather than converting the untagged bytes a second time via the monitor profile.
                let pixel = image.colorAt(x: min(150, image.pixelsWide - 4), y: image.pixelsHigh - 5)!
                let expected = NSColor(p.selection).usingColorSpace(.sRGB)!
                let difference = max(abs(pixel.redComponent - expected.redComponent),
                                     abs(pixel.greenComponent - expected.greenComponent),
                                     abs(pixel.blueComponent - expected.blueComponent))
                try! image.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent("\(name)-row.png"))
                require(difference < 0.03, "\(name): selected row actually paints the palette fill, not system blue")
            }
            let image = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
            host.cacheDisplay(in: host.bounds, to: image)
            try! image.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent("\(name)-\(focus ? "focused" : "unfocused").png"))
        }
        table.selectRowIndexes(IndexSet(integer: row(assets[2])), byExtendingSelection: false)
        require(selected == [assets[2].id], "\(name): replacing selection clears earlier rows")
        table.sortDescriptors = [NSSortDescriptor(key: "name", ascending: false)]
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        require(selected == [assets[2].id], "\(name): sorting retains selection by identity")
        window.orderOut(nil)
    }
    do {
        var selected: Set<UUID> = []
        let name = "SelectionColumns-\(UUID().uuidString)"
        let view = LibraryTable(assets: assets, selection: Binding(get: { selected }, set: { selected = $0 }),
                                palette: .night, nowPlaying: "",
                                play: { _ in }, analyse: { _ in }, remove: { _ in }, columnAutosaveName: name)
        let host = NSHostingView(rootView: view.frame(width: 900, height: 200))
        let window = NSWindow(contentRect: NSRect(x: 50, y: 50, width: 900, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        guard let first = table(in: host) else { fatalError("Table not rendered") }
        let optional = LibraryTable.optionalColumns
        require(first.tableColumns.filter { !optional.contains($0.identifier.rawValue) }.allSatisfy { !$0.isHidden },
                "all Library columns are visible by default except the optional ones")
        require(first.tableColumns.filter { optional.contains($0.identifier.rawValue) }.allSatisfy(\.isHidden)
                && optional.contains("modified") && optional.contains("sb_melody"),
                "the date and the seven SongBench scores are optional columns, hidden until turned on")
        require(first.columnAutoresizingStyle == .noColumnAutoresizing, "columns do not expand to fill the window")
        require(first.tableColumns.allSatisfy { $0.width <= 360 && $0.headerCell.alignment == .left },
                "default column widths are bounded and headers are left-aligned")
        let titleColumn = first.tableColumns.first { $0.identifier.rawValue == "title" }!
        let artistColumn = first.tableColumns.first { $0.identifier.rawValue == "artist" }!
        require(titleColumn.width <= 80 && artistColumn.width <= 80, "empty Title and Artist columns fit their headers")
        let energyColumn = first.tableColumns.first { $0.identifier.rawValue == "energy" }!
        let lraColumn = first.tableColumns.first { $0.identifier.rawValue == "range" }!
        require(energyColumn.width <= 80 && lraColumn.width <= 80, "numeric columns fit their headers and values")
        var taggedAssets = assets
        taggedAssets[0].tech = Tech(codec: "wav", formatID: "", bitrateKbps: 0, frames: 0,
                                    tags: ["title": "A substantially longer track title", "artist": "A Longer Artist Name"])
        var taggedView = view
        taggedView.assets = taggedAssets
        host.rootView = taggedView.frame(width: 900, height: 200)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        require(titleColumn.width > 80 && artistColumn.width > 80, "metadata columns expand to fit populated values")
        titleColumn.width = 110
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        host.rootView = view.frame(width: 900, height: 200)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        require(abs(titleColumn.width - 110) < 1, "manual metadata width survives data changes")
        require(first.allowsColumnReordering, "column headers can be reordered")
        first.moveColumn(1, toColumn: 0)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let restoredHost = NSHostingView(rootView: view.frame(width: 900, height: 200))
        window.contentView = restoredHost
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        guard let restored = table(in: restoredHost) else { fatalError("Restored table not rendered") }
        require(restored.tableColumns.first?.identifier.rawValue == "title", "column order survives recreating the table")
        window.orderOut(nil)
    }
    // Queue colours and the Delete key.
    do {
        var assets = ["Queued recording", "Plain recording"].map {
            Asset(audioRevision: $0, name: $0, duration: 120, sampleRate: 48000, channels: 2,
                  locations: [Location(path: "/fixture/\($0).wav", size: 100, modified: .distantPast)])
        }
        var queuedMeasures = Measures(); queuedMeasures.revision = assets[0].audioRevision; queuedMeasures.version = Measures.minimumVersion; assets[0].measures = queuedMeasures
        assets[0].tech = Tech(codec: "mp3", formatID: ".mp3", bitrateKbps: 320, frames: 100,
                              tags: ["TXXX:sb_score_overall": "6.322", "TXXX:sb_melody": "7.5"])
        require(assets[0].songBenchScore == 6.322, "SongBench score is parsed case-insensitively on its native scale")
        // The score shown on a deck and a queue row is the mean of the SongBench score and the listener's own rating.
        var rated = assets[0]
        rated.tech?.userRating = 9
        rated.tech?.userRatingScale = Tech.ratingScale
        require(abs((rated.combinedScore ?? 0) - (6.322 + 9) / 2) < 1e-9, "the combined score is the mean of SongBench and the listener's rating")
        require(assets[0].combinedScore == 6.322, "with no rating the combined score is the SongBench score alone")
        require(assets[1].combinedScore == nil, "a recording with neither has no score")
        var selected: Set<UUID> = [], trashed: Set<UUID> = [], removed: Set<UUID> = [], queued = 0, played = 0, removalMenus = 0
        var edits: [(UUID, String, String)] = []
        var refusals: [String] = []
        let marks = [assets[0].id: LibraryTable.Mark(number: 2, color: .red, dimmed: false, live: false)]
        let view = LibraryTable(assets: assets, selection: Binding(get: { selected }, set: { selected = $0 }),
                                palette: .night, nowPlaying: "",
                                play: { _ in played += 1 }, analyse: { _ in }, remove: { removed = $0 }, enqueue: { _ in queued += 1 },
                                trash: { trashed = $0 }, edit: { asset, key, text in edits.append((asset.id, key, text)) },
                                onEditRefused: { refusals.append($0) }, marks: marks,
                                columnAutosaveName: "SelectionQueue-\(UUID().uuidString)")
        require(view.makeCoordinator().text(assets[0], "songbench") == "6.32"
                && view.makeCoordinator().text(assets[1], "songbench") == "—",
                "SongBench column displays embedded scores and leaves missing scores unknown")
        let columnView = view.makeCoordinator()
        require(columnView.text(assets[0], "sb_melody") == "7.50" && columnView.text(assets[0], "sb_vocal") == "—"
                && columnView.text(assets[1], "sb_melody") == "—",
                "a SongBench component column shows its score and leaves missing scores unknown")
        require(columnView.text(assets[0], "modified") == "—",
                "an unknown file date is shown as unknown, not as the 1970 reference date")
        let host = NSHostingView(rootView: view.frame(width: 900, height: 200))
        let window = NSWindow(contentRect: NSRect(x: 50, y: 50, width: 900, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        guard let table = table(in: host) as? LibraryNSTableView else { fatalError("Table not rendered") }
        let coordinator = table.delegate as! LibraryTable.Coordinator
        @MainActor func rowOf(_ asset: Asset) -> Int { coordinator.rows.firstIndex { $0.id == asset.id }! }
        table.onDelete = { removalMenus += 1 }
        let marked = table.view(atColumn: 0, row: rowOf(assets[0]), makeIfNecessary: true) as! LibraryTextCell
        let plain = table.view(atColumn: 0, row: rowOf(assets[1]), makeIfNecessary: true) as! LibraryTextCell
        require(marked.label.stringValue == "02  Queued recording.wav", "a queued recording shows its queue number and file name")
        require(plain.label.stringValue == "Plain recording.wav", "a recording that is not queued shows its file name")
        require((table.rowView(atRow: rowOf(assets[0]), makeIfNecessary: true) as! LibrarySelectionRow).mark?.color == .red
                && (table.rowView(atRow: rowOf(assets[1]), makeIfNecessary: true) as! LibrarySelectionRow).mark == nil, "only the queued row carries the queue colour bar")
        func key(_ code: UInt16) {
            table.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                 context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!)
        }
        window.makeFirstResponder(table)
        key(51)
        require(removalMenus == 0, "Delete with nothing selected does nothing")
        table.selectRowIndexes(IndexSet([0, 1]), byExtendingSelection: false)
        key(51)
        require(removalMenus == 1, "Delete offers removal choices for the selection")
        // Even if focus is NOT on the table (e.g., on the window itself), Backspace still triggers the removal menu unless a text field has focus.
        func pumpBackspace() {
            let ev = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                      windowNumber: window.windowNumber, context: nil, characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: 51)!
            NSApp.postEvent(ev, atStart: true)
            if let next = NSApp.nextEvent(matching: .keyDown, until: Date().addingTimeInterval(0.03), inMode: .default, dequeue: true) {
                NSApp.sendEvent(next)
            }
        }
        window.makeFirstResponder(nil)
        pumpBackspace()
        require(removalMenus == 2, "Backspace triggers removal choices via the window monitor even without table focus")
        let dummyField = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 22))
        window.contentView?.addSubview(dummyField)
        window.makeFirstResponder(dummyField)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        pumpBackspace()
        require(removalMenus == 2, "Backspace inside an active text field does not open the removal menu")
        dummyField.removeFromSuperview()
        window.makeFirstResponder(table)
        let entries = coordinator.contextMenuEntries()
        guard let remove = entries.first(where: { $0.title == "Remove from Library" }),
              let trash = entries.first(where: { $0.title == "Send to Trash…" }) else { fatalError("Removal actions missing") }
        require(!remove.destructive, "Remove from Library uses the normal menu colour")
        require(trash.destructive, "Send to Trash is drawn in the error colour")
        remove.action()
        trash.action()
        require(removed == Set(assets.map(\.id)) && trashed == removed, "both removal choices target the whole selection")
        key(36)
        require(queued == 1, "Return queues the analysed recording but not the unanalysed recording")
        table.deselectAll(nil)
        let point = table.convert(NSPoint(x: 80, y: table.rect(ofRow: rowOf(assets[0])).midY), to: nil)
        let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0)!
        NSApp.postEvent(up, atStart: false)
        let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        table.mouseDown(with: down)
        RunLoop.main.run(until: Date().addingTimeInterval(NSEvent.doubleClickInterval + 0.1))
        require(queued == 2, "a single click on the analysed file name adds it to the queue")
        let unavailablePoint = table.convert(NSPoint(x: 80, y: table.rect(ofRow: rowOf(assets[1])).midY), to: nil)
        let up2 = NSEvent.mouseEvent(with: .leftMouseUp, location: unavailablePoint, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0)!
        NSApp.postEvent(up2, atStart: false)
        let down2 = NSEvent.mouseEvent(with: .leftMouseDown, location: unavailablePoint, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 1)!
        table.mouseDown(with: down2)
        require(queued == 2, "a single click cannot queue an unanalysed file")
        let doubleUp = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 3, clickCount: 1, pressure: 0)!
        NSApp.postEvent(doubleUp, atStart: false)
        table.mouseDown(with: down)
        let upSecond = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 4, clickCount: 2, pressure: 0)!
        NSApp.postEvent(upSecond, atStart: false)
        let downSecond = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 4, clickCount: 2, pressure: 1)!
        table.mouseDown(with: downSecond)
        require(played == 1, "double-click plays immediately")
        RunLoop.main.run(until: Date().addingTimeInterval(NSEvent.doubleClickInterval + 0.1))
        require(queued == 2, "double-click does not add to the queue")
        table.moveColumn(1, toColumn: 0)   // Title now leads and the file name is second
        @MainActor func doubleClick(atColumn column: Int, number: Int) {
            let spot = table.convert(NSPoint(x: table.rect(ofColumn: column).midX, y: table.rect(ofRow: rowOf(assets[0])).midY), to: nil)
            NSApp.postEvent(NSEvent.mouseEvent(with: .leftMouseUp, location: spot, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: number, clickCount: 2, pressure: 0)!, atStart: false)
            table.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: spot, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: number, clickCount: 2, pressure: 1)!)
        }
        // The file name column is found by what it is, not where it sits: dragged to second place it still plays on a double-click.
        doubleClick(atColumn: 1, number: 5)
        require(played == 2, "double-click on the file name plays wherever that column has been dragged to")
        // These fixtures are WAV files, and only an MP3's tags are written. A double-click on Title is refused with a reason, opens
        // no editor and does not play, even though Title is now the first column.
        doubleClick(atColumn: 0, number: 6)
        require(played == 2 && coordinator.editor == nil && edits.isEmpty && refusals.count == 1 && refusals[0].contains("not an MP3"),
                "double-click on a WAV's Title, now the first column, is refused with a reason, opens no editor and does not play (\(refusals))")
        // The score is kept in the library whatever the format, so its cell edits. Committing hands the text to the owner.
        let scoreColumn = table.column(withIdentifier: NSUserInterfaceItemIdentifier("rating"))
        doubleClick(atColumn: scoreColumn, number: 7)
        require(scoreColumn >= 0 && coordinator.editing?.key == "rating" && played == 2, "double-click on Score opens the score editor and does not play")
        coordinator.editor?.stringValue = "7.5"
        coordinator.finishEdit(commit: true)
        require(edits.count == 1 && edits[0].0 == assets[0].id && edits[0].1 == "rating" && edits[0].2 == "7.5" && coordinator.editor == nil,
                "committing the editor hands the new score to the owner and closes it")
        doubleClick(atColumn: scoreColumn, number: 8)
        coordinator.finishEdit(commit: false)
        require(edits.count == 1 && coordinator.editor == nil, "discarding the editor hands nothing over")
        // A measurement's cell does nothing on a double-click: no editor, and no alert either, because people double-click rows to
        // select them. (`LibraryStore.setField` still refuses a measured field with a reason if anything ever asks it to.)
        let bpmColumn = table.column(withIdentifier: NSUserInterfaceItemIdentifier("bpm"))
        doubleClick(atColumn: bpmColumn, number: 9)
        require(bpmColumn >= 0 && coordinator.editor == nil && edits.count == 1 && played == 2 && refusals.count == 1,
                "double-click on BPM, a measurement, opens no editor and raises no alert")
        window.orderOut(nil)
    }
    // Typing into the cell editor, and one value for several selected rows. MP3 fixtures: only an MP3's text fields take an edit.
    do {
        let songs = ["Alpha", "Beta", "Gamma"].map { name in
            Asset(audioRevision: "bulk-\(name)", name: name, duration: 120, sampleRate: 48000, channels: 2,
                  locations: [Location(path: "/fixture/\(name).mp3", size: 100, modified: .distantPast)],
                  tech: Tech(codec: "MP3", formatID: ".mp3", bitrateKbps: 320, frames: 100,
                             tags: ["TIT2": "Old \(name)", "title": "Old \(name)", "TPE1": "Artist", "artist": "Artist",
                                    "COMM:": "line one\nline two", "comments": "line one\nline two"], tagReaderVersion: 2))
        }
        var selected: Set<UUID> = [], edits: [(UUID, String, String)] = [], bulk: [([UUID], String, String)] = []
        let view = LibraryTable(assets: songs, selection: Binding(get: { selected }, set: { selected = $0 }), palette: .night, nowPlaying: "",
                                play: { _ in }, analyse: { _ in }, remove: { _ in },
                                edit: { asset, key, text in edits.append((asset.id, key, text)) },
                                editMany: { ids, key, text in bulk.append((ids, key, text)) },
                                visibleColumns: Set(LibraryTable.defaultColumns).union(["comment"]),
                                columnAutosaveName: "SelectionBulk-\(UUID().uuidString)")
        let host = NSHostingView(rootView: view.frame(width: 1400, height: 300))
        let window = NSWindow(contentRect: NSRect(x: 50, y: 50, width: 1400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        guard let table = table(in: host) as? LibraryNSTableView, let coordinator = table.delegate as? LibraryTable.Coordinator else { fatalError("Table not rendered") }
        @MainActor func rowOf(_ name: String) -> Int { coordinator.rows.firstIndex { $0.name == name }! }
        func column(_ key: String) -> Int { table.column(withIdentifier: NSUserInterfaceItemIdentifier(key)) }
        @MainActor func open(_ key: String, row name: String) {
            let spot = table.convert(NSPoint(x: table.rect(ofColumn: column(key)).midX, y: table.rect(ofRow: rowOf(name)).midY), to: nil)
            for (number, count) in [(1, 1), (2, 2)] {
                NSApp.postEvent(NSEvent.mouseEvent(with: .leftMouseUp, location: spot, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: number, clickCount: count, pressure: 0)!, atStart: false)
                table.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: spot, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: number, clickCount: count, pressure: 1)!)
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        @MainActor func fieldEditor() -> NSTextView? { coordinator.editor?.currentEditor() as? NSTextView }

        // Double-clicking inside text places the red caret near the click position, not forced to the end.
        do {
            let colIdx = column("title"), rIdx = rowOf("Alpha")
            let colRect = table.rect(ofColumn: colIdx)
            let rowRect = table.rect(ofRow: rIdx)
            let nearStart = table.convert(NSPoint(x: colRect.minX + 12, y: rowRect.midY), to: nil)
            for (number, count) in [(1, 1), (2, 2)] {
                NSApp.postEvent(NSEvent.mouseEvent(with: .leftMouseUp, location: nearStart, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: number, clickCount: count, pressure: 0)!, atStart: false)
                table.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: nearStart, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: number, clickCount: count, pressure: 1)!)
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let loc = fieldEditor()?.selectedRange.location ?? -1
            let len = fieldEditor()?.selectedRange.length ?? -1
            require(len == 0 && loc >= 0 && loc < ("Old Alpha" as NSString).length,
                    "double-clicking near the leading edge places the caret there instead of the end (loc=\(loc))")
            fieldEditor()?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }

        // Return commits what was typed.
        open("title", row: "Alpha")
        require(coordinator.editing?.key == "title" && coordinator.editor?.stringValue == "Old Alpha", "double-click on an MP3's Title opens the editor holding the current title")
        // The open editor must look like the cell it replaces: same font, colour, position, no highlight and no box. Compared on
        // pixels, because the first version drew a different size, a blue selection and a filled rectangle over the row.
        if let field = coordinator.editor,
           let cell = table.view(atColumn: column("title"), row: rowOf("Alpha"), makeIfNecessary: false) as? LibraryTextCell {
            let text = table.convert(cell.label.bounds, from: cell.label)
            require(field.font == cell.label.font && field.textColor == cell.label.textColor,
                    "the editor uses the cell's font and text colour (\(field.font?.pointSize ?? 0) pt, \(cell.label.font?.pointSize ?? 0) pt)")
            require(abs(field.frame.minX - text.minX) < 0.5 && abs(field.frame.midY - text.midY) < 1 && !field.drawsBackground,
                    "the editor sits where the cell's text sits and draws no box of its own")
            require(fieldEditor()?.selectedRange.length == 0, "the editor opens with a caret, not a highlighted selection")
            func picture() -> NSBitmapImageRep {
                let area = table.convert(cell.bounds, from: cell)
                let rep = table.bitmapImageRepForCachingDisplay(in: area)!
                table.cacheDisplay(in: area, to: rep)
                return rep
            }
            let editing = picture()
            fieldEditor()?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            let resting = picture()
            // A pixel counts as different only when nothing within one pixel of it in the other picture matches: the field and the
            // cell's label rasterise the same glyphs at slightly different sub-pixel offsets, which moves edge pixels but not the text.
            func close(_ x: Int, _ y: Int) -> Bool {
                guard let a = editing.colorAt(x: x, y: y) else { return true }
                for dy in -1...1 {
                    for dx in -1...1 {
                        guard let b = resting.colorAt(x: x + dx, y: y + dy) else { continue }
                        if abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent) + abs(a.blueComponent - b.blueComponent) <= 0.15 { return true }
                    }
                }
                return false
            }
            var different = 0
            for y in 0..<resting.pixelsHigh { for x in 0..<resting.pixelsWide where !close(x, y) { different += 1 } }
            let share = Double(different) / Double(max(1, resting.pixelsWide * resting.pixelsHigh))
            // Measured on the M5 Air: 1.87% with one pixel of tolerance. The field editor and the label anti-alias the glyph edges
            // slightly differently (777 against 848 ink pixels); position and size are identical. A box or a selection highlight would
            // change tens of percent, so 4% still catches the defect this test exists for.
            require(share < 0.04, String(format: "the open editor and the resting cell differ in %.2f%% of their pixels (limit 4%%)", share * 100))
            open("title", row: "Alpha")
        }
        fieldEditor()?.string = "Typed title"
        fieldEditor()?.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        require(edits.count == 1 && edits[0].1 == "title" && edits[0].2 == "Typed title" && coordinator.editor == nil,
                "typing a new title and pressing Return hands it to the owner and closes the editor (\(edits))")

        // Esc discards.
        open("title", row: "Beta")
        fieldEditor()?.string = "Never saved"
        fieldEditor()?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        require(edits.count == 1 && coordinator.editor == nil, "typing and pressing Esc hands nothing over and closes the editor")

        // Clicking elsewhere (the editor losing focus) commits, like Return.
        open("artist", row: "Gamma")
        fieldEditor()?.string = "New Artist"
        window.makeFirstResponder(table)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        require(edits.count == 2 && edits[1].1 == "artist" && edits[1].2 == "New Artist" && coordinator.editor == nil,
                "leaving the editor by clicking elsewhere saves what was typed")

        // Comment is a taller box that starts from all of the lines; Option-Return adds a line and Return saves all of it.
        open("comment", row: "Alpha")
        require(coordinator.editor?.stringValue == "line one\nline two" && (coordinator.editor?.frame.height ?? 0) >= 96,
                "the Comment editor is a tall box that starts from the full multi-line text")
        fieldEditor()?.selectedRange = NSRange(location: (fieldEditor()?.string as NSString?)?.length ?? 0, length: 0)
        fieldEditor()?.insertNewlineIgnoringFieldEditor(nil)
        fieldEditor()?.insertText("line three", replacementRange: fieldEditor()?.selectedRange ?? NSRange(location: 0, length: 0))
        require(coordinator.editor != nil && fieldEditor()?.string == "line one\nline two\nline three", "Option-Return adds a line and keeps the editor open")
        fieldEditor()?.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        require(edits.count == 3 && edits[2].1 == "comment" && edits[2].2 == "line one\nline two\nline three", "Return saves the whole three-line comment")

        // One value for the selected rows, in the order the table shows them.
        coordinator.promptForBulkValue = { key, count, initial in
            require(key == "album" && count == 3, "the prompt is asked for the album of three recordings")
            return "Shared"
        }
        table.selectRowIndexes(IndexSet(0..<3), byExtendingSelection: false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        coordinator.applyToSelection(key: "album")
        require(bulk.count == 1 && bulk[0].0 == coordinator.rows.map(\.id) && bulk[0].1 == "album" && bulk[0].2 == "Shared",
                "the bulk edit hands every selected recording, in table order, one value")
        var asked = "unset"
        coordinator.promptForBulkValue = { _, _, initial in asked = initial; return nil }
        coordinator.applyToSelection(key: "title")
        require(asked == "" && bulk.count == 1, "cancelling the prompt hands nothing over; titles that differ start the box empty")
        coordinator.applyToSelection(key: "artist")
        require(asked == "Artist" && bulk.count == 1, "an artist all three share starts the box with it")
        table.selectRowIndexes(IndexSet(integer: rowOf("Beta")), byExtendingSelection: false)
        coordinator.promptForBulkValue = { _, _, initial in asked = initial; return nil }
        coordinator.applyToSelection(key: "title")
        require(asked == "Old Beta", "with one row selected the box starts from its current value")
        table.deselectAll(nil)
        coordinator.applyToSelection(key: "title")
        require(bulk.count == 1, "with nothing selected the bulk edit does nothing")
        let bulkEntry = coordinator.contextMenuEntries().first { $0.title == "Set field for selected…" }
        require(bulkEntry?.kind == .group && bulkEntry?.children.map(\.title) == ["Title", "Artist", "Album", "Genre", "Year", "Track", "Comment", "Score"],
                "the right-click menu offers exactly the editable fields (\(bulkEntry?.children.map(\.title) ?? []))")
        window.orderOut(nil)
    }
    // Show in Library: a request scrolls a recording far down the list into view.
    do {
        let many = (0..<120).map {
            Asset(audioRevision: "r\($0)", name: String(format: "Recording %03d", $0), duration: 120, sampleRate: 48000, channels: 2,
                  locations: [Location(path: "/fixture/r\($0).wav", size: 100, modified: .distantPast)])
        }
        var selected: Set<UUID> = []
        let name = "SelectionReveal-\(UUID().uuidString)"
        func view(_ reveal: RevealRequest?) -> LibraryTable {
            LibraryTable(assets: many, selection: Binding(get: { selected }, set: { selected = $0 }), palette: .night, nowPlaying: "",
                         play: { _ in }, analyse: { _ in }, remove: { _ in }, reveal: reveal, columnAutosaveName: name)
        }
        let host = NSHostingView(rootView: view(nil).frame(width: 900, height: 200))
        let window = NSWindow(contentRect: NSRect(x: 50, y: 50, width: 900, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        guard let table = table(in: host) else { fatalError("Table not rendered") }
        let target = many[100]
        let coordinator = table.delegate as! LibraryTable.Coordinator
        let row = coordinator.rows.firstIndex { $0.id == target.id } ?? -1
        require(row >= 0 && !table.rows(in: table.visibleRect).contains(row), "a recording far down the list starts out of view")
        host.rootView = view(RevealRequest(assetID: target.id, serial: 1)).frame(width: 900, height: 200)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        require(table.rows(in: table.visibleRect).contains(row), "a show-in-Library request scrolls the recording into view")
        window.orderOut(nil)
    }

    // Grouped table clipping: full-width group rows must be clipped to the scroll view so they never bleed over the Queue pane.
    do {
        var selected: Set<UUID> = []
        let view = LibraryTable(assets: assets, selection: Binding(get: { selected }, set: { selected = $0 }),
                                palette: .night, nowPlaying: "", play: { _ in }, analyse: { _ in }, remove: { _ in },
                                grouping: BuiltinGroupings.all.first,
                                columnAutosaveName: "SelectionGroupClip-\(UUID().uuidString)")
        let host = NSHostingView(rootView: view.frame(width: 320, height: 220))
        let window = NSWindow(contentRect: NSRect(x: 50, y: 50, width: 320, height: 220),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        guard let table = table(in: host), let scroll = table.enclosingScrollView else { fatalError("Grouped table not rendered") }
        require(scroll.clipsToBounds && scroll.contentView.clipsToBounds && table.clipsToBounds && (scroll.layer?.masksToBounds == true),
                "grouped LibraryTable clips its scroll view, clip view, layer, and table to bounds")
        let rowView = table.rowView(atRow: 0, makeIfNecessary: true) as? LibraryGroupRowView
        require(rowView != nil && rowView!.clipsToBounds, "group row uses LibraryGroupRowView with clipsToBounds")
        window.orderOut(nil)
    }

    // Clearing queue marks clears row/cell marks across all available rows (including offscreen prepared rows).
    do {
        let many = (0..<60).map {
            Asset(audioRevision: "mark-\($0)", name: String(format: "Track %02d", $0), duration: 120, sampleRate: 48000, channels: 2,
                  locations: [Location(path: "/fixture/mark-\($0).wav", size: 100, modified: .distantPast)])
        }
        var selected: Set<UUID> = []
        let colName = "SelectionMarksClear-\(UUID().uuidString)"
        func makeMarksView(_ marks: [Asset.ID: LibraryTable.Mark]) -> LibraryTable {
            LibraryTable(assets: many, selection: Binding(get: { selected }, set: { selected = $0 }), palette: .night, nowPlaying: "",
                         play: { _ in }, analyse: { _ in }, remove: { _ in }, marks: marks, columnAutosaveName: colName)
        }
        let initialMarks = Dictionary(uniqueKeysWithValues: many.prefix(20).enumerated().map { idx, a in
            (a.id, LibraryTable.Mark(number: idx + 1, color: .green, dimmed: false, live: idx == 0))
        })
        let host = NSHostingView(rootView: makeMarksView(initialMarks).frame(width: 800, height: 180))
        let window = NSWindow(contentRect: NSRect(x: 50, y: 50, width: 800, height: 180), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        guard let table = table(in: host) else { fatalError("Marks table not rendered") }
        host.rootView = makeMarksView([:]).frame(width: 800, height: 180)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        var leftoverMarks = 0
        table.enumerateAvailableRowViews { rv, _ in
            if let sr = rv as? LibrarySelectionRow, sr.mark != nil { leftoverMarks += 1 }
            for col in 0..<rv.numberOfColumns {
                if let cell = rv.view(atColumn: col) as? LibraryTextCell, cell.mark != nil { leftoverMarks += 1 }
            }
        }
        require(leftoverMarks == 0, "clearing queue marks removes marks across all available rows and cells (leftover=\(leftoverMarks))")
        window.orderOut(nil)
    }
}
print("Selection screenshots: \(out.path)")
