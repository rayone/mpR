import SwiftUI
import AppKit

/// Native selection, keyboard navigation and sorting; every row surface is explicitly themed.
/// AppKit's accent-colour selection must never sit behind palette-coloured text.
struct LibraryTable: NSViewRepresentable {
    var assets: [Asset]
    @Binding var selection: Set<Asset.ID>
    var palette: Palette
    var nowPlaying: String
    var play: (Asset) -> Void
    var analyse: (Set<Asset.ID>) -> Void
    var remove: (Set<Asset.ID>) -> Void
    var enqueue: ((Asset) -> Void)? = nil
    var trash: ((Set<Asset.ID>) -> Void)? = nil
    /// Called when a double-click on an editable cell (Title, Artist, Album, Genre, Year, Track, Comment, Score) is committed.
    var edit: ((Asset, String, String) -> Void)? = nil
    /// The right-click "Set … for selected" menu: one value for several recordings, in display order.
    var editMany: (([Asset.ID], String, String) -> Void)? = nil
    /// A double-click on an editable column that cannot be edited for that recording (a WAV's title, say): the reason, to show.
    var onEditRefused: ((String) -> Void)? = nil
    /// The header's "Filter…" menu item: open the filter for this column.
    var onFilterColumn: ((String) -> Void)? = nil
    /// The header's "Group by…" menu item: start an ad-hoc grouping on this column.
    var onGroupByColumn: ((String, String) -> Void)? = nil
    /// Optional active grouping; nil shows the flat table.
    var grouping: Grouping? = nil
    /// Collapsed group header IDs for the active grouping.
    var collapsedGroups: Set<String> = []
    /// Called when a group disclosure button is clicked (`groupID`, `toggleAll`).
    var onToggleGroup: ((String, Bool) -> Void)? = nil
    /// Called from the group context menu to collapse every other group.
    var onCollapseOthers: ((String) -> Void)? = nil
    /// Called when a group's 1-click `[+]` or `+ neighbours` action fires (`header`, `eligibleAssets`, `includeNeighbours`).
    var onEnqueueGroup: ((GroupHeader, [Asset], Bool) -> Void)? = nil
    /// Changes when the listener asks for the default order again, so the table drops its column sort.
    var defaultOrderSerial = 0
    /// Changes when the listener asks for the default column order, so the table moves its columns back.
    var columnOrderSerial = 0
    /// Where a recording sits in the queue, so the Library colours it exactly as the queue does. Absent: not queued.
    var marks: [Asset.ID: Mark] = [:]
    /// Scroll this recording into view when the request changes. The selection itself stays with the caller.
    var reveal: RevealRequest? = nil
    var visibleColumns: Set<String> = Set(LibraryTable.defaultColumns)
    var onFirstColumnWidthChange: ((Double) -> Void)? = nil
    var columnAutosaveName = "LibraryColumnsV2"
    var energyBounds: (lo: Double, hi: Double) = (0, 1)


    struct Mark: Equatable {
        /// 1-based queue position; nil for a single file played from the Library that is not queued.
        var number: Int?
        var color: Color
        /// Already played: drawn muted.
        var dimmed = false
        /// On air: drawn in its colour and bold.
        var live = false
    }

    private static let columnSpecs: [String: (title: String, width: CGFloat)] = [
        "name": ("File name", 220), "title": ("Title", 150), "artist": ("Artist", 130), "album": ("Album", 130),
        "genre": ("Genre", 110), "track": ("Track", 56), "year": ("Year", 56), "comment": ("Comment", 180),
        "mood": ("Mood", 130), "duration": ("Length", 64), "plays": ("Plays", 58), "modified": ("Modified", 130), "created": ("Created", 130),
        "bpm": ("BPM", 58), "bpmConfidence": ("BPM confidence", 110), "gridStability": ("Grid stability", 96), "meter": ("Meter", 56),
        "key": ("Key", 80), "keyCorrelation": ("Key correlation", 108), "tonal": ("Tonal", 60), "tuning": ("Tuning (cents)", 100),
        "vocals": ("Vocals", 90), "vocalGender": ("Vocal gender", 100), "vocalPct": ("Vocal %", 70),
        "firstVocal": ("First vocal (s)", 100), "lastVocal": ("Last vocal (s)", 100),
        "style": ("Style", 120), "primaryGenre": ("Analysed genre", 110), "texture": ("Texture", 90), "timbre": ("Timbre", 80),
        "acoustic": ("Acoustic", 76), "electronic": ("Electronic", 84), "bright": ("Brightness", 84),
        "moodAggressive": ("Aggressive", 88), "moodHappy": ("Happy", 68), "moodParty": ("Party", 64),
        "moodRelaxed": ("Relaxed", 76), "moodSad": ("Sad", 58),
        "approachability": ("Approachability", 110), "engagement": ("Engagement", 92),
        "energyBand": ("Energy band", 90), "danceBand": ("Dance band", 90),
        "intro": ("Intro", 90), "ending": ("Ending", 90), "leadSilence": ("Lead silence (s)", 110), "trailSilence": ("Trail silence (s)", 110),
        "lufs": ("LUFS", 64), "lufsBody": ("LUFS body", 80), "samplePeak": ("Sample peak", 90), "clipped": ("Clipped samples", 110),
        "songbench": ("SongBench", 90),
        "sb_melody": ("SB melody", 84), "sb_arrangement": ("SB arrangement", 108), "sb_musicality": ("SB musicality", 100),
        "sb_vocal": ("SB vocal", 76), "sb_instrumental": ("SB instrumental", 112), "sb_mixing": ("SB mixing", 84),
        "sb_structure": ("SB structure", 96), "rating": ("Score", 72),
        "energy": ("Energy", 64), "dance": ("Dance", 64), "danceML": ("Danceability ML", 116), "format": ("Format", 160), "size": ("Size", 76),
        "rate": ("Sample rate", 100), "channels": ("Channels", 75), "bits": ("Bit depth", 75),
        "bitrate": ("kbps", 64), "peak": ("True peak", 85), "range": ("LRA", 64),
        "beats": ("Beats", 64), "onsets": ("Onsets / s", 85), "centroid": ("Centroid Hz", 100),
        "path": ("Locations", 220), "tags": ("Embedded tags", 220)
    ]

    /// Shipped table columns in the exact order of `ColumnValues.sourceGroups`, so the table matches the Columns panel group by group.
    static let columns: [(String, String, CGFloat)] = ColumnValues.sourceGroups
        .flatMap(\.keys)
        .compactMap { key in columnSpecs[key].map { (key, $0.title, $0.width) } }

    /// SongBench's seven component scores, as the plugin reports them. Each is a column named `sb_<score>`.
    static let songBenchComponents = ["melody", "arrangement", "musicality", "vocal", "instrumental", "mixing", "structure"]
    /// Columns that stay hidden until the listener turns them on.
    static let optionalColumns: Set<String> = Set(songBenchComponents.map { "sb_" + $0 } + ["modified", "created", "comment", "vocalGender", "texture", "timbre", "energyBand", "danceBand"]
        + ["bpmConfidence", "gridStability", "meter", "keyCorrelation", "tonal", "tuning", "vocalPct", "firstVocal", "lastVocal",
           "primaryGenre", "acoustic", "electronic", "bright", "moodAggressive", "moodHappy", "moodParty", "moodRelaxed", "moodSad",
           "approachability", "engagement", "danceML", "intro", "ending",
           "leadSilence", "trailSilence", "lufsBody", "samplePeak", "clipped"])
    static var defaultColumns: [String] { columns.map(\.0).filter { !optionalColumns.contains($0) } }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        // macOS 14+ leaves NSView.clipsToBounds false by default; without explicit clipping,
        // full-width NSTableView group rows (spanning all columns) bleed over the adjacent Queue pane.
        scroll.clipsToBounds = true
        scroll.wantsLayer = true
        scroll.layer?.masksToBounds = true
        scroll.contentView.clipsToBounds = true
        let table = LibraryNSTableView()
        table.clipsToBounds = true
        table.headerView = LibraryHeaderView()
        table.rowHeight = 28
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.style = .plain
        table.selectionHighlightStyle = .regular
        table.usesAlternatingRowBackgroundColors = false
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.allowsColumnReordering = true
        for (key, title, width) in Self.columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(key))
            let header = LibraryHeaderCell(textCell: title)
            header.alignment = .left
            column.headerCell = header
            column.title = title
            column.width = width
            column.minWidth = 48
            column.maxWidth = 360
            column.sortDescriptorPrototype = NSSortDescriptor(key: key, ascending: true)
            table.addTableColumn(column)
        }
        table.autosaveName = NSTableView.AutosaveName(columnAutosaveName)
        table.autosaveTableColumns = true
        for column in table.tableColumns where column.width > 360 { column.width = 360 }
        table.delegate = context.coordinator
        table.dataSource = context.coordinator
        table.target = context.coordinator
        table.onNameClick = { [weak c = context.coordinator] row in c?.enqueueRow(row) }
        table.onDoubleClick = { [weak c = context.coordinator] row in c?.playRow(row) }
        table.onDelete = { [weak c = context.coordinator] in c?.showRemovalMenu() }
        table.onReturn = { [weak c = context.coordinator] in c?.enqueueSelected() }
        table.onEditCell = { [weak c = context.coordinator] row, key, point in c?.beginEdit(row: row, key: key, clickLocationInWindow: point) }
        if let header = table.headerView as? LibraryHeaderView {
            header.onFilter = { [weak c = context.coordinator] key in c?.parent.onFilterColumn?(key) }
            header.onGroupBy = { [weak c = context.coordinator] key, title in c?.parent.onGroupByColumn?(key, title) }
            header.onDefaultOrder = { [weak c = context.coordinator] in c?.resetOrder() }
            header.onDefaultColumnOrder = { [weak c = context.coordinator] in c?.resetColumnOrder() }
        }
        // Right-click menus are themed (ContextMenu.swift), not an NSMenu: the table and its header open them themselves.
        table.menu = nil
        table.onRevealCell = { [weak c = context.coordinator] row in c?.revealRow(row) }
        table.canQueueRow = { [weak c = context.coordinator] row in c?.canQueueRow(row) ?? false }
        table.canEditCell = { [weak c = context.coordinator] row, key in c?.canEditCell(row: row, key: key) ?? false }
        table.onContextMenu = { [weak c = context.coordinator] row, point in c?.showContextMenu(row: row, at: point) }
        scroll.documentView = table
        context.coordinator.table = table
        updateNSView(scroll, context: context)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        if defaultOrderSerial != c.lastOrderSerial { c.lastOrderSerial = defaultOrderSerial; c.table?.sortDescriptors = [] }
        if columnOrderSerial != c.lastColumnOrderSerial { c.lastColumnOrderSerial = columnOrderSerial; c.resetColumnOrder() }
        let previous = c.parent
        c.parent = self
        guard let table = c.table else { return }
        let sortKey = table.sortDescriptors.first?.key
        let sortAsc = table.sortDescriptors.first?.ascending ?? true
        let needsRebuild = c.tableRows.isEmpty && !assets.isEmpty
            || c.lastBuiltAssets != assets
            || c.lastBuiltGrouping != grouping
            || c.lastBuiltCollapsed != collapsedGroups
            || c.lastBuiltSortKey != sortKey
            || c.lastBuiltSortAsc != sortAsc
        var rowsChanged = false
        if needsRebuild {
            let (updatedRows, updatedSections) = c.buildRows(assets)
            rowsChanged = updatedRows != c.tableRows
            c.sections = updatedSections
            c.tableRows = updatedRows
            c.lastBuiltAssets = assets
            c.lastBuiltGrouping = grouping
            c.lastBuiltCollapsed = collapsedGroups
            c.lastBuiltSortKey = sortKey
            c.lastBuiltSortAsc = sortAsc
        }
        let appearanceChanged = previous.marks != marks || previous.palette.isDark != palette.isDark || previous.energyBounds != energyBounds
        scroll.backgroundColor = NSColor(palette.canvas)
        table.backgroundColor = NSColor(palette.canvas)
        (table as? LibraryNSTableView)?.palette = palette
        for column in table.tableColumns { (column.headerCell as? LibraryHeaderCell)?.tint = NSColor(palette.green) }
        (table.headerView as? LibraryHeaderView)?.palette = palette
        table.headerView?.needsDisplay = true
        for column in table.tableColumns {
            column.isHidden = column.identifier.rawValue != "name" && !visibleColumns.contains(column.identifier.rawValue)
        }
        c.updating = true
        if rowsChanged {
            c.fitColumns(in: table)
            table.reloadData()
            c.repositionEditor()
        } else if appearanceChanged {
            table.enumerateAvailableRowViews { rowView, row in
                guard c.tableRows.indices.contains(row) else { return }
                switch c.tableRows[row] {
                case .group(let h):
                    if let rv = rowView as? LibraryGroupRowView { rv.palette = palette; rv.needsDisplay = true }
                    if rowView.numberOfColumns > 0, let cell = rowView.view(atColumn: 0) as? LibraryGroupCell {
                        cell.configure(header: h, collapsed: collapsedGroups.contains(h.id), palette: palette)
                    }
                case .track(let asset):
                    if let rv = rowView as? LibrarySelectionRow {
                        rv.palette = palette
                        rv.mark = marks[asset.id]
                        rv.needsDisplay = true
                    }
                    let isSelected = table.selectedRowIndexes.contains(row)
                    for col in 0..<rowView.numberOfColumns {
                        guard let cell = rowView.view(atColumn: col) as? LibraryTextCell else { continue }
                        cell.palette = palette
                        cell.mark = marks[asset.id]
                        cell.update(selected: isSelected)
                    }
                }
            }
        }
        let desired = IndexSet(c.tableRows.indices.filter {
            if case .track(let a) = c.tableRows[$0] { return selection.contains(a.id) }
            return false
        })
        if table.selectedRowIndexes != desired {
            table.selectRowIndexes(desired, byExtendingSelection: false)
        }
        if let reveal, reveal != c.lastReveal {
            c.lastReveal = reveal
            // Next turn: when the Library was hidden a moment ago, the table has no size yet and cannot scroll.
            if let row = c.tableRows.firstIndex(where: { if case .track(let a) = $0 { return a.id == reveal.assetID }; return false }) {
                DispatchQueue.main.async { [weak table] in table?.scrollRowToVisible(row) }
            }
        }
        c.updating = false
        c.reportFirstColumnWidth(table)
    }

    enum LibraryRow: Equatable {
        case group(GroupHeader)
        case track(Asset)
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
        var parent: LibraryTable
        weak var table: NSTableView?
        var tableRows: [LibraryRow] = []
        /// Track rows in displayed order (preserves compatibility with flat-table callers and tests).
        var rows: [Asset] {
            get { tableRows.compactMap { if case .track(let a) = $0 { return a }; return nil } }
            set { tableRows = newValue.map { .track($0) } }
        }
        var sections: [GroupSection] = []
        var updating = false
        var lastReveal: RevealRequest?
        var lastOrderSerial = 0
        var lastColumnOrderSerial = 0
        var lastBuiltAssets: [Asset] = []
        var lastBuiltGrouping: Grouping?
        var lastBuiltCollapsed: Set<String> = []
        var lastBuiltSortKey: String?
        var lastBuiltSortAsc = true
        /// The in-cell editor while a double-click edit is open, and what it is editing.
        var editor: NSTextField?
        var editing: (id: Asset.ID, revision: String, key: String)?
        var editCancelled = false
        var manualWidths: Set<String>
        struct FitKey: Equatable {
            let id: Asset.ID
            let name: String
            let path: String?
            let tags: [String: String]?
        }
        var fittedRows: [FitKey]?
        var pendingClicks: [Asset.ID: DispatchWorkItem] = [:]
        init(_ parent: LibraryTable) {
            self.parent = parent
            lastOrderSerial = parent.defaultOrderSerial
            lastColumnOrderSerial = parent.columnOrderSerial
            manualWidths = Set(UserDefaults.standard.stringArray(forKey: parent.columnAutosaveName + ".manualWidths") ?? [])
        }

        func asset(at row: Int) -> Asset? {
            guard tableRows.indices.contains(row), case .track(let a) = tableRows[row] else { return nil }
            return a
        }

        func groupHeader(at row: Int) -> GroupHeader? {
            guard tableRows.indices.contains(row), case .group(let h) = tableRows[row] else { return nil }
            return h
        }

        func buildRows(_ assets: [Asset]) -> ([LibraryRow], [GroupSection]) {
            guard let grouping = parent.grouping else {
                return (sorted(assets).map { .track($0) }, [])
            }
            let override: GroupBucketer.ColumnSortOverride? = table?.sortDescriptors.first.flatMap { s in
                s.key.map { GroupBucketer.ColumnSortOverride(key: $0, ascending: s.ascending) }
            }
            let built = GroupBucketer.sections(assets: assets, grouping: grouping, sortOverride: override)
            var flat: [LibraryRow] = []
            for section in built {
                flat.append(.group(section.header))
                guard !parent.collapsedGroups.contains(section.header.id) else { continue }
                if !section.children.isEmpty {
                    for child in section.children {
                        flat.append(.group(child.header))
                        guard !parent.collapsedGroups.contains(child.header.id) else { continue }
                        flat.append(contentsOf: child.tracks.map { .track($0) })
                    }
                } else {
                    flat.append(contentsOf: section.tracks.map { .track($0) })
                }
            }
            return (flat, built)
        }

        func fitColumns(in table: NSTableView) {
            let sample = tableRows.compactMap { row -> Asset? in
                if case .track(let a) = row { return a }
                return nil
            }.prefix(500)
            let keys = sample.map { FitKey(id: $0.id, name: $0.name, path: $0.locations.first?.path, tags: $0.tech?.tags) }
            guard keys != fittedRows else { return }
            fittedRows = keys
            let cellFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            let headerFont = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .small))
            for column in table.tableColumns where !column.isHidden {
                let key = column.identifier.rawValue
                guard !manualWidths.contains(key) else { continue }
                var width = (column.title as NSString).size(withAttributes: [.font: headerFont]).width
                for asset in sample {
                    let value = text(asset, key)
                    if !value.isEmpty {
                        width = max(width, (value as NSString).size(withAttributes: [.font: cellFont]).width)
                        if width >= 340 { break }
                    }
                }
                column.width = min(column.maxWidth, max(column.minWidth, ceil(width) + 24))
            }
        }

        func tableViewColumnDidResize(_ notification: Notification) {
            guard !updating, let column = notification.userInfo?["NSTableColumn"] as? NSTableColumn else { return }
            let key = column.identifier.rawValue
            guard LibraryTable.columns.contains(where: { $0.0 == key }) else { return }
            manualWidths.insert(key)
            UserDefaults.standard.set(Array(manualWidths), forKey: parent.columnAutosaveName + ".manualWidths")
            if let table { reportFirstColumnWidth(table) }
        }

        func tableViewColumnDidMove(_ notification: Notification) {
            guard !updating, let table else { return }
            reportFirstColumnWidth(table)
        }

        private var lastReportedFirstWidth: Double = 0
        func reportFirstColumnWidth(_ table: NSTableView) {
            guard let col = table.tableColumns.first(where: { !$0.isHidden }) else { return }
            let width = Double(col.width + table.intercellSpacing.width) + 10
            guard abs(width - lastReportedFirstWidth) >= 1 else { return }
            lastReportedFirstWidth = width
            let notify = parent.onFirstColumnWidthChange
            DispatchQueue.main.async { notify?(width) }
        }

        func sorted(_ assets: [Asset]) -> [Asset] {
            // No column chosen: the default order, by artist, album, track, title and file name.
            guard let sort = table?.sortDescriptors.first, let key = sort.key else { return LibraryOrder.sorted(assets) }
            let asc = sort.ascending
            switch key {
            case "modified":
                let keyed = assets.map { (asset: $0, key: $0.modified, id: $0.id.uuidString) }
                return keyed.sorted { $0.key == $1.key ? $0.id < $1.id : (asc ? $0.key < $1.key : $0.key > $1.key) }.map(\.asset)
            case "created":
                let keyed = assets.map { (asset: $0, key: $0.created ?? .distantPast, id: $0.id.uuidString) }
                return keyed.sorted { $0.key == $1.key ? $0.id < $1.id : (asc ? $0.key < $1.key : $0.key > $1.key) }.map(\.asset)
            case let column where ColumnValues.isNumeric(column):
                let keyed = assets.map { (asset: $0, key: ColumnValues.number($0, column) ?? -.infinity, id: $0.id.uuidString) }
                return keyed.sorted { $0.key == $1.key ? $0.id < $1.id : (asc ? $0.key < $1.key : $0.key > $1.key) }.map(\.asset)
            default:
                let keyed = assets.map { (asset: $0, key: text($0, key), id: $0.id.uuidString) }
                return keyed.sorted {
                    let order = $0.key.localizedStandardCompare($1.key)
                    if order == .orderedSame { return $0.id < $1.id }
                    return order == (asc ? .orderedAscending : .orderedDescending)
                }.map(\.asset)
            }
        }

        func text(_ a: Asset, _ key: String) -> String { ColumnValues.text(a, key) }

        /// Drops the column sort and shows the default order again.
        func resetOrder() {
            guard let table else { return }
            let selected = parent.selection
            updating = true
            table.sortDescriptors = []
            let (builtRows, builtSections) = buildRows(parent.assets)
            tableRows = builtRows
            sections = builtSections
            table.reloadData()
            table.selectRowIndexes(rowIndexes(for: selected), byExtendingSelection: false)
            updating = false
        }

        private func rowIndexes(for ids: Set<Asset.ID>) -> IndexSet {
            IndexSet(tableRows.indices.filter {
                if case .track(let a) = tableRows[$0] { return ids.contains(a.id) }
                return false
            })
        }

        /// Moves the columns back to the order they ship in (`LibraryTable.columns`). Which ones show, their widths and the row order
        /// are left alone. The new order is saved by the table's own autosave.
        func resetColumnOrder() {
            guard let table else { return }
            for (target, spec) in LibraryTable.columns.enumerated() {
                guard let current = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == spec.0 }), current != target else { continue }
                table.moveColumn(current, toColumn: target)
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { tableRows.count }

        func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
            groupHeader(at: row) != nil
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            asset(at: row) != nil
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            if let h = groupHeader(at: row) { return h.depth == 0 ? 30 : 26 }
            return 28
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            if let h = groupHeader(at: row) {
                let view = LibraryGroupRowView()
                view.palette = parent.palette
                view.depth = h.depth
                return view
            }
            let view = LibrarySelectionRow()
            view.palette = parent.palette
            view.alternate = row % 2 != 0
            view.mark = asset(at: row).flatMap { parent.marks[$0.id] }
            return view
        }
        private static let cellIdentifier = NSUserInterfaceItemIdentifier("LibraryTextCell")
        private static let groupCellIdentifier = NSUserInterfaceItemIdentifier("LibraryGroupCell")

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            if let header = groupHeader(at: row) {
                let cell = (tableView.makeView(withIdentifier: Self.groupCellIdentifier, owner: self) as? LibraryGroupCell) ?? {
                    let fresh = LibraryGroupCell()
                    fresh.identifier = Self.groupCellIdentifier
                    return fresh
                }()
                cell.configure(header: header, collapsed: parent.collapsedGroups.contains(header.id), palette: parent.palette)
                cell.onToggle = { [weak self] id, all in self?.parent.onToggleGroup?(id, all) }
                cell.onEnqueue = { [weak self] h, nbrs in self?.enqueueGroup(h, includeNeighbours: nbrs) }
                cell.onSelectGroup = { [weak self] h, extend in self?.selectGroup(h, extend: extend) }
                return cell
            }
            guard let currentAsset = asset(at: row), let key = tableColumn?.identifier.rawValue else { return nil }
            let cell = (tableView.makeView(withIdentifier: Self.cellIdentifier, owner: self) as? LibraryTextCell) ?? {
                let fresh = LibraryTextCell()
                fresh.identifier = Self.cellIdentifier
                return fresh
            }()
            cell.palette = parent.palette
            cell.isName = key == "name"
            cell.mark = parent.marks[currentAsset.id]
            cell.available = currentAsset.isAvailable && currentAsset.hasPlanningAnalysis
            cell.value = text(currentAsset, key)
            if key == "key", currentAsset.tech?.userKey == nil,
               let measured = currentAsset.current, measured.keyName != nil, !measured.keyIsConfident {
                cell.toolTip = "\(cell.value) — uncertain audio estimate; \(AppNames.setBuilder) does not use it for harmonic matching unless confirmed."
            } else if key == "energy", let raw = currentAsset.current?.energy {
                let cal = EnergyScale.calibrate(raw, bounds: parent.energyBounds)
                cell.toolTip = String(format: "Calibrated %.0f%% in library (raw %.3f)", cal * 100, raw)
            } else {
                cell.toolTip = cell.value
            }
            cell.update(selected: tableView.selectedRowIndexes.contains(row))
            return cell
        }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let table else { return }
            parent.selection = Set(table.selectedRowIndexes.compactMap { asset(at: $0)?.id })
        }
        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            let selected = parent.selection
            updating = true
            let (builtRows, builtSections) = buildRows(parent.assets)
            tableRows = builtRows
            sections = builtSections
            tableView.reloadData()
            tableView.selectRowIndexes(rowIndexes(for: selected), byExtendingSelection: false)
            updating = false
        }
        // MARK: Context menu (themed, see ContextMenu.swift)

        /// A right-click on a row. A row outside the selection becomes the selection first, as in Finder, so the menu acts on what
        /// was clicked. Group rows show group-level actions instead.
        func showContextMenu(row: Int, at screenPoint: NSPoint) {
            guard let table, tableRows.indices.contains(row) else { return }
            let palette = parent.palette
            if let header = groupHeader(at: row) {
                let entries = groupContextMenuEntries(for: header)
                MainActor.assumeIsolated { ThemedContextMenu.show(entries, palette: palette, at: screenPoint) }
                return
            }
            if !table.selectedRowIndexes.contains(row) { table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
            let entries = contextMenuEntries()
            MainActor.assumeIsolated { ThemedContextMenu.show(entries, palette: palette, at: screenPoint) }
        }

        private func groupContextMenuEntries(for header: GroupHeader) -> [ContextMenuEntry] {
            let assets = assetsForGroup(header)
            let pending = Set(assets.filter { $0.isAvailable && $0.needsAnalysis }.map(\.id))
            let firstPlayable = assets.first { $0.isAvailable && $0.hasPlanningAnalysis }
            var entries: [ContextMenuEntry] = [
                .item("Add group to queue (\(header.eligibleCount))", icon: "text.badge.plus", enabled: header.eligibleCount > 0) { [weak self] in
                    self?.enqueueGroup(header, includeNeighbours: false)
                }
            ]
            if header.camelotCode != nil {
                entries.append(.item("Add group + neighbours", icon: "music.note.list", enabled: true) { [weak self] in
                    self?.enqueueGroup(header, includeNeighbours: true)
                })
            }
            entries.append(.item("Play first", icon: "play.fill", enabled: firstPlayable != nil) { [weak self] in
                if let firstPlayable { self?.parent.play(firstPlayable) }
            })
            if !pending.isEmpty {
                entries.append(.item("Analyse pending in group (\(pending.count))", icon: "waveform") { [weak self] in
                    self?.parent.analyse(pending)
                })
            }
            entries.append(.divider())
            entries.append(.item("Select tracks in group", icon: "checkmark.circle") { [weak self] in
                self?.selectGroup(header, extend: false)
            })
            entries.append(.item("Collapse other groups", icon: "rectangle.compress.vertical") { [weak self] in
                self?.parent.onCollapseOthers?(header.id)
            })
            entries.append(.item("Expand / collapse all", icon: "arrow.up.and.down") { [weak self] in
                self?.parent.onToggleGroup?(header.id, true)
            })
            return entries
        }

        private func assetsForGroup(_ header: GroupHeader) -> [Asset] {
            let byID = Dictionary(uniqueKeysWithValues: parent.assets.map { ($0.id, $0) })
            return header.assetIDs.compactMap { byID[$0] }
        }

        private func enqueueGroup(_ header: GroupHeader, includeNeighbours: Bool) {
            let eligible: [Asset]
            if includeNeighbours, let code = header.camelotCode {
                eligible = GroupBucketer.neighbourAssets(for: code, in: sections)
            } else {
                eligible = assetsForGroup(header).filter { $0.isAvailable && $0.hasPlanningAnalysis }
            }
            guard !eligible.isEmpty else { return }
            parent.onEnqueueGroup?(header, eligible, includeNeighbours)
        }

        private func selectGroup(_ header: GroupHeader, extend: Bool) {
            let ids = Set(header.assetIDs)
            parent.selection = extend ? parent.selection.union(ids) : ids
        }

        func contextMenuEntries() -> [ContextMenuEntry] {
            let hasSelection = !(table?.selectedRowIndexes.isEmpty ?? true)
            let fields = ["title", "artist", "album", "genre", "year", "track", "comment", "rating"].map { key in
                ContextMenuEntry.item(ColumnValues.label(key), enabled: hasSelection) { [weak self] in self?.applyToSelection(key: key) }
            }
            return [
                .item("Add to queue", icon: "text.badge.plus", enabled: hasSelection) { [weak self] in self?.enqueueSelected() },
                .item("Play", icon: "play.fill", enabled: hasSelection) { [weak self] in self?.playSelected() },
                .item("Analyse selected", icon: "waveform", enabled: hasSelection) { [weak self] in self?.analyseSelected() },
                .divider(),
                .item("Remove from Library", icon: "minus.circle", enabled: hasSelection) { [weak self] in self?.removeSelected() },
                .item("Send to Trash…", icon: "trash", destructive: true, enabled: hasSelection) { [weak self] in self?.trashSelected() },
                .divider(),
                .group("Set field for selected…", icon: "tag", fields, enabled: hasSelection)
            ]
        }

        // MARK: Double-click on the Locations cell

        /// Where a double-click on the Locations cell shows the file. Replaced in tests, which must not open Finder.
        var revealInFinder: ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }

        func canQueueRow(_ row: Int) -> Bool {
            guard let asset = asset(at: row) else { return false }
            return asset.isAvailable && asset.hasPlanningAnalysis
        }

        /// Existing on-disk URLs for the given assets (shared by Location double-click and ⌘O).
        static func existingFileURLs(for assets: [Asset]) -> [URL] {
            var seen = Set<String>()
            var urls: [URL] = []
            for asset in assets {
                for location in asset.locations {
                    let url = (try? location.resolvedURL()) ?? URL(fileURLWithPath: location.path)
                    let std = url.standardizedFileURL.path
                    if FileManager.default.fileExists(atPath: url.path), seen.insert(std).inserted { urls.append(url) }
                }
            }
            return urls
        }

        /// Shows the row's files in Finder, every copy that is still on disk, selected together. Nothing on disk is a beep, not a
        /// silent no-op: the listener asked for something and should know it did not happen.
        func revealRow(_ row: Int) {
            guard let current = asset(at: row) else { return }
            let found = Self.existingFileURLs(for: [current])
            if found.isEmpty { NSSound.beep() } else { revealInFinder(found) }
        }
        func enqueueRow(_ row: Int) {
            guard let asset = asset(at: row) else { return }
            guard asset.isAvailable && asset.hasPlanningAnalysis else { return }
            let id = asset.id
            pendingClicks[id]?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingClicks[id] = nil
                guard let current = self.parent.assets.first(where: { $0.id == id }),
                      current.isAvailable && current.hasPlanningAnalysis else { return }
                self.parent.enqueue?(current)
            }
            pendingClicks[id] = work
            DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
        }
        func playRow(_ row: Int) {
            guard let asset = asset(at: row) else { return }
            pendingClicks.removeValue(forKey: asset.id)?.cancel()
            if asset.isAvailable && asset.hasPlanningAnalysis { parent.play(asset) }
        }
        @objc func playSelected() {
            guard let table, let i = table.selectedRowIndexes.first, let current = asset(at: i) else { return }
            if current.isAvailable && current.hasPlanningAnalysis { parent.play(current) }
        }
        @objc func analyseSelected() { parent.analyse(parent.selection) }
        @objc func enqueueSelected() {
            guard let table else { return }
            for index in table.selectedRowIndexes {
                guard let current = asset(at: index) else { continue }
                if current.isAvailable && current.hasPlanningAnalysis { parent.enqueue?(current) }
            }
        }
        /// The Delete key: remove choices for the selection, in the themed menu, under the selected row.
        func showRemovalMenu() {
            guard let table, let window = table.window else { return }
            let rowIndex = table.selectedRow >= 0 ? table.selectedRow : (table.selectedRowIndexes.first ?? -1)
            guard rowIndex >= 0 else { return }
            let entries: [ContextMenuEntry] = [
                .item("Remove from Library", icon: "minus.circle") { [weak self] in self?.removeSelected() },
                .item("Send to Trash…", icon: "trash", destructive: true) { [weak self] in self?.trashSelected() }
            ]
            var row = table.rect(ofRow: rowIndex)
            if !table.visibleRect.intersects(row) {
                table.scrollRowToVisible(rowIndex)
                row = table.rect(ofRow: rowIndex)
            }
            let visible = table.visibleRect
            let anchorX = min(max(visible.minX + 24, row.minX + 24), max(visible.minX + 24, visible.maxX - 24))
            let anchorY = min(max(row.maxY, visible.minY + 24), max(visible.minY + 24, visible.maxY))
            let inWindow = table.convert(NSPoint(x: anchorX, y: anchorY), to: nil)
            let palette = parent.palette, point = window.convertPoint(toScreen: inWindow)
            // AppKit calls the table on the main thread; Swift cannot see that for a delegate object.
            MainActor.assumeIsolated { ThemedContextMenu.show(entries, palette: palette, at: point) }
        }
        @objc func removeSelected() { parent.remove(parent.selection) }
        @objc func trashSelected() { parent.trash?(parent.selection) }

        // MARK: One value for several selected recordings

        /// Asks for the value. Replaced in tests, which cannot click a modal alert. `initial` is the value every selected recording
        /// already shares, or empty when they differ.
        var promptForBulkValue: (_ key: String, _ count: Int, _ initial: String) -> String? = { key, count, initial in
            let alert = NSAlert()
            alert.messageText = "Set \(ColumnValues.label(key).lowercased()) for \(count) recording\(count == 1 ? "" : "s")"
            alert.informativeText = "Every selected recording gets this value. Leave it empty to remove it. Recordings that cannot take it (not MP3s, for the text fields) are skipped and reported."
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
            field.stringValue = initial
            alert.accessoryView = field
            alert.addButton(withTitle: "Set")
            alert.addButton(withTitle: "Cancel")
            alert.window.initialFirstResponder = field
            return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
        }

        /// Whether a double-click on this cell of this row opens an editor (it can be edited). The pointer over it is an I-beam then.
        /// A row whose file is not an MP3 cannot take a text edit, so the pointer stays an arrow there.
        func canEditCell(row: Int, key: String) -> Bool {
            guard let current = asset(at: row), parent.edit != nil, ColumnValues.editable.contains(key) else { return false }
            return ColumnValues.editBlocker(current, key) == nil
        }

        /// The selected recordings in the order the table shows them.
        var selectedAssets: [Asset] {
            tableRows.compactMap { row in
                guard case .track(let a) = row, parent.selection.contains(a.id) else { return nil }
                return a
            }
        }

        func applyToSelection(key: String) {
            let chosen = selectedAssets
            guard !chosen.isEmpty, parent.editMany != nil else { return }
            let shared = Set(chosen.map { ColumnValues.editText($0, key) })
            guard let text = promptForBulkValue(key, chosen.count, shared.count == 1 ? (shared.first ?? "") : "") else { return }
            parent.editMany?(chosen.map(\.id), key, text)
        }

        // MARK: In-cell editing: a double-click on an editable column

        func beginEdit(row: Int, key: String, clickLocationInWindow: NSPoint? = nil) {
            guard let table, parent.edit != nil, let asset = asset(at: row), ColumnValues.editable.contains(key),
                  let columnIndex = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == key }) else { return }
            finishEdit(commit: true)
            if let reason = ColumnValues.editBlocker(asset, key) { parent.onEditRefused?(reason); return }
            // Comment keeps its line breaks (Option-Return adds one, Return saves): generator comments are several lines long and
            // the planner reads them, so they are never flattened to one line.
            // The editor sits exactly where the cell draws its text, in the same font and colour, over the row's own background, and
            // the cell's label is hidden while it is open: the text does not move, change or double when editing starts.
            let cell = table.view(atColumn: columnIndex, row: row, makeIfNecessary: true) as? LibraryTextCell
            var frame = table.frameOfCell(atColumn: columnIndex, row: row)
            if let cell {
                cell.layoutSubtreeIfNeeded()
                frame = table.convert(cell.label.bounds, from: cell.label)
            }
            let field = NSTextField(frame: frame)
            field.stringValue = ColumnValues.editText(asset, key)
            field.font = cell?.label.font ?? .systemFont(ofSize: 12)
            field.textColor = cell?.label.textColor ?? NSColor(parent.palette.foreground)
            field.isBordered = false
            field.focusRingType = .none
            field.cell?.usesSingleLineMode = key != "comment"
            field.cell?.isScrollable = key != "comment"
            field.cell?.wraps = key == "comment"
            if key == "comment" {
                // Generator comments run to several lines, so this box grows below the row. It needs its own fill to stay readable
                // over the rows beneath; its first line still starts where the cell's text did.
                field.frame = NSRect(x: frame.minX, y: table.frameOfCell(atColumn: columnIndex, row: row).minY,
                                     width: max(frame.width, 280), height: 96)
                field.drawsBackground = true
                field.backgroundColor = NSColor(parent.palette.element)
            } else {
                field.drawsBackground = false
            }
            field.delegate = self
            table.addSubview(field)
            cell?.label.isHidden = true
            editor = field
            editing = (asset.id, asset.audioRevision, key)
            // Focus with red blinking insertion cursor at the double-click position (or end when triggered without a point).
            InlineEdit.activate(field, in: table.window, palette: parent.palette, clickLocationInWindow: clickLocationInWindow)
        }

        private func rowIndex(for assetID: Asset.ID) -> Int? {
            tableRows.firstIndex { if case .track(let a) = $0 { return a.id == assetID }; return false }
        }

        /// Shows the label of the cell that was being edited again. A reload builds new cells, so `repositionEditor` hides the new one.
        private func showEditedLabel() {
            guard let table, let context = editing,
                  let row = rowIndex(for: context.id),
                  let column = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == context.key }) else { return }
            (table.view(atColumn: column, row: row, makeIfNecessary: false) as? LibraryTextCell)?.label.isHidden = false
        }

        /// Closes the editor. With `commit`, hands the text to the owner, which checks it and writes it; a refused value is reported
        /// there. Esc and a click elsewhere differ only in that Esc discards.
        func finishEdit(commit: Bool) {
            guard let field = editor, let context = editing else { return }
            showEditedLabel()
            editor = nil; editing = nil
            let text = field.stringValue
            InlineEdit.deactivate(field)
            field.removeFromSuperview()
            table?.window?.makeFirstResponder(table)
            guard commit, let asset = parent.assets.first(where: { $0.id == context.id && $0.audioRevision == context.revision }) else { return }
            parent.edit?(asset, context.key, text)
        }

        /// After the rows reload (an analysis finished, a filter changed) the edited cell may have moved; follow it or close.
        func repositionEditor() {
            guard let table, let field = editor, let context = editing else { return }
            guard let row = rowIndex(for: context.id),
                  let column = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == context.key }) else { finishEdit(commit: false); return }
            if let cell = table.view(atColumn: column, row: row, makeIfNecessary: true) as? LibraryTextCell {
                cell.layoutSubtreeIfNeeded()
                let text = table.convert(cell.label.bounds, from: cell.label)
                field.frame.origin = context.key == "comment" ? NSPoint(x: text.minX, y: table.frameOfCell(atColumn: column, row: row).minY) : text.origin
                cell.label.isHidden = true
            }
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            let cancelled = editCancelled
            editCancelled = false
            finishEdit(commit: !cancelled)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard commandSelector == #selector(NSResponder.cancelOperation(_:)) else { return false }
            editCancelled = true
            table?.window?.makeFirstResponder(table)
            return true
        }
    }
}

/// Delete offers removal choices; Return adds the selection to the queue.
final class LibraryNSTableView: NSTableView {
    var onDelete: () -> Void = {}
    var onNameClick: (Int) -> Void = { _ in }
    var onDoubleClick: (Int) -> Void = { _ in }
    /// Row, column key, and click point (window coordinates) of a double-click on an editable column.
    var onEditCell: (Int, String, NSPoint?) -> Void = { _, _, _ in }
    /// A double-click on the Locations cell of a row: show that file in Finder.
    var onRevealCell: (Int) -> Void = { _ in }
    /// Whether a single click on the File name column adds this row to the queue.
    var canQueueRow: (Int) -> Bool = { _ in false }
    /// Whether a double-click on this cell opens an editor. It decides the pointer over the cell.
    var canEditCell: (Int, String) -> Bool = { _, _ in false }
    /// A right-click (or control-click) on a row, with the pointer's screen position. The menu is themed, not an `NSMenu`.
    var onContextMenu: (Int, NSPoint) -> Void = { _, _ in }
    var palette = Palette.night

    /// The row and column key under a point in the table's own coordinates. The column is found by what it is, not where it sits:
    /// the listener can drag any column to the left edge.
    private func cell(at point: NSPoint) -> (row: Int, key: String)? {
        let row = row(at: point), column = column(at: point)
        guard row >= 0, tableColumns.indices.contains(column) else { return nil }
        return (row, tableColumns[column].identifier.rawValue)
    }

    /// Green finger pointer over the File name queue column, red I-beam over editable cells, arrow elsewhere.
    func cursor(at point: NSPoint) -> NSCursor {
        guard !ModalPopup.isOpen, !ThemedContextMenu.isOpen else { return .arrow }
        guard let hit = cell(at: point) else { return .arrow }
        if hit.key == "name" { return canQueueRow(hit.row) ? InlineEdit.queueCursor(for: palette) : .arrow }
        return canEditCell(hit.row, hit.key) ? InlineEdit.cursor(for: palette) : .arrow
    }

    private var keyMonitor: Any?

    deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor); self.keyMonitor = nil }
        guard window != nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            nonisolated(unsafe) let ev = event
            let drop = MainActor.assumeIsolated { self.map { $0.interceptDeleteKey(ev) == nil } ?? false }
            return drop ? nil : event
        }
    }

    /// Catches Backspace / Forward Delete even when focus is on the scroll bar or SwiftUI wrapper, never when typing in a field.
    private func interceptDeleteKey(_ event: NSEvent) -> NSEvent? {
        guard event.keyCode == 51 || event.keyCode == 117,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let win = window, event.window === win, (!NSApp.isActive || win.isKeyWindow), win.attachedSheet == nil,
              !isHiddenOrHasHiddenAncestor, visibleRect.width > 0,
              !selectedRowIndexes.isEmpty,
              !(win.firstResponder is NSTextView), !(win.firstResponder is NSTextField),
              !ThemedContextMenu.isOpen, !ModalPopup.isOpen else { return event }
        onDelete()
        return nil
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { rightMouseDown(with: event); return }
        let location = convert(event.locationInWindow, from: nil)
        let row = row(at: location), column = column(at: location)
        let key = tableColumns.indices.contains(column) ? tableColumns[column].identifier.rawValue : ""
        let plain = event.modifierFlags.intersection([.shift, .command, .control, .option]).isEmpty
        if row >= 0, key == "name", plain {
            if event.clickCount == 2 {
                onDoubleClick(row)
            } else if event.clickCount == 1 {
                onNameClick(row)
            }
        }
        super.mouseDown(with: event)
        if row >= 0, !(window?.firstResponder is NSTextView), window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        if row >= 0, plain, event.clickCount == 2 {
            if ColumnValues.editable.contains(key) { onEditCell(row, key, event.locationInWindow) }
            if key == "path" { onRevealCell(row) }
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        let row = row(at: convert(event.locationInWindow, from: nil))
        guard row >= 0, let window else { return }
        onContextMenu(row, window.convertPoint(toScreen: event.locationInWindow))
    }
    /// The system menu is not used: it draws in the system's material and ignores the palette.
    override func menu(for event: NSEvent) -> NSMenu? { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.userInfo?["pointer"] != nil { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: ["pointer": true]))
    }
    override func mouseMoved(with event: NSEvent) {
        guard !ModalPopup.isOpen, !ThemedContextMenu.isOpen else { return }
        cursor(at: convert(event.locationInWindow, from: nil)).set()
    }
    override func cursorUpdate(with event: NSEvent) {
        guard !ModalPopup.isOpen, !ThemedContextMenu.isOpen else { return }
        cursor(at: convert(event.locationInWindow, from: nil)).set()
    }

    var onReturn: () -> Void = {}
    override func keyDown(with event: NSEvent) {
        if !selectedRowIndexes.isEmpty, event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            if event.keyCode == 51 || event.keyCode == 117 { onDelete(); return }
            if event.keyCode == 36 || event.keyCode == 76 { onReturn(); return }
        }
        super.keyDown(with: event)
    }
}

/// A column header that draws its sort arrow in the palette green. The system draws that arrow white, which does not belong to
/// the palette.
final class LibraryHeaderCell: NSTableHeaderCell {
    /// The palette's green, set by the table whenever the palette changes. Kept as three plain numbers, not an `NSColor`: AppKit copies
    /// a cell with a bitwise copy, which does not retain a Swift object stored in it, and the copy and the original then both release
    /// it (a crash in `NSTextFieldCell dealloc`). Numbers are safe to copy.
    private var tintRed: CGFloat = 0.62, tintGreen: CGFloat = 0.81, tintBlue: CGFloat = 0.42
    var tint: NSColor {
        get { NSColor(srgbRed: tintRed, green: tintGreen, blue: tintBlue, alpha: 1) }
        set {
            let c = newValue.usingColorSpace(.sRGB) ?? newValue
            tintRed = c.redComponent; tintGreen = c.greenComponent; tintBlue = c.blueComponent
        }
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        drawCell(frame: cellFrame, in: controlView, highlighted: false)
    }

    override func highlight(_ flag: Bool, withFrame cellFrame: NSRect, in controlView: NSView) {
        drawCell(frame: cellFrame, in: controlView, highlighted: flag)
    }

    private func drawCell(frame cellFrame: NSRect, in controlView: NSView, highlighted: Bool) {
        let p = (controlView as? LibraryHeaderView)?.palette ?? .night
        NSColor(highlighted ? p.element : p.panel).setFill()
        cellFrame.fill()
        NSColor(p.hairline).withAlphaComponent(0.55).setFill()
        NSRect(x: cellFrame.minX, y: cellFrame.maxY - 1, width: cellFrame.width, height: 1).fill()

        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
            .foregroundColor: NSColor(p.secondary),
            .paragraphStyle: style
        ]
        let textRect = NSRect(x: cellFrame.minX + 8, y: cellFrame.midY - 7.5, width: max(cellFrame.width - 24, 0), height: 15)
        (title as NSString).draw(in: textRect, withAttributes: attrs)
    }

    override func drawSortIndicator(withFrame cellFrame: NSRect, in controlView: NSView, ascending: Bool, priority: Int) {
        let width: CGFloat = 8, height: CGFloat = 5
        let origin = NSPoint(x: cellFrame.maxX - width - 8, y: cellFrame.midY - height / 2)
        let up = ascending == controlView.isFlipped
        let arrow = NSBezierPath()
        arrow.move(to: NSPoint(x: origin.x, y: up ? origin.y + height : origin.y))
        arrow.line(to: NSPoint(x: origin.x + width / 2, y: up ? origin.y : origin.y + height))
        arrow.line(to: NSPoint(x: origin.x + width, y: up ? origin.y + height : origin.y))
        arrow.lineWidth = 1.6
        arrow.lineCapStyle = .round; arrow.lineJoinStyle = .round
        tint.setStroke()
        arrow.stroke()
    }
}

final class LibraryHeaderView: NSTableHeaderView {
    var onFilter: (String) -> Void = { _ in }
    var onGroupBy: (String, String) -> Void = { _, _ in }
    var onDefaultOrder: () -> Void = {}
    var onDefaultColumnOrder: () -> Void = {}
    /// The palette the right-click menu is drawn in, set by the table.
    var palette = Palette.night

    /// The right-click menu for the header at a point in the header's coordinates: filter or group the column under it, and the two
    /// ways back to the default layout.
    func menuEntries(at point: NSPoint) -> [ContextMenuEntry] {
        var entries: [ContextMenuEntry] = []
        let index = column(at: point)
        if let columns = tableView?.tableColumns, columns.indices.contains(index) {
            let key = columns[index].identifier.rawValue
            let title = columns[index].title
            entries.append(.item("Filter “\(title)”…", icon: "line.3.horizontal.decrease") { [weak self] in self?.onFilter(key) })
            if key != "tags" && key != "path" {
                entries.append(.item("Group by “\(title)”", icon: "rectangle.3.group") { [weak self] in self?.onGroupBy(key, title) })
            }
            entries.append(.divider())
        }
        entries.append(.item("Default row order", icon: "arrow.up.arrow.down") { [weak self] in self?.onDefaultOrder() })
        entries.append(.item("Default column order", icon: "arrow.left.arrow.right") { [weak self] in self?.onDefaultColumnOrder() })
        return entries
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(palette.panel).setFill()
        bounds.fill()
        NSColor(palette.hairline).withAlphaComponent(0.55).setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
        super.draw(dirtyRect)
        guard let columns = tableView?.tableColumns else { return }
        var previousGroup: String?
        for (index, column) in columns.enumerated() where !column.isHidden {
            let group = ColumnValues.groupTitle(for: column.identifier.rawValue)
            if let previousGroup {
                let rect = headerRect(ofColumn: index)
                let changed = group != previousGroup
                NSColor(palette.hairline).withAlphaComponent(changed ? 0.85 : 0.25).setFill()
                let inset: CGFloat = changed ? 4 : 6
                NSRect(x: rect.minX, y: inset, width: 1, height: max(bounds.height - inset * 2 - 1, 4)).fill()
            }
            previousGroup = group
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let window else { return }
        let entries = menuEntries(at: convert(event.locationInWindow, from: nil))
        ThemedContextMenu.show(entries, palette: palette, at: window.convertPoint(toScreen: event.locationInWindow))
    }
    /// The system menu is not used: it draws in the system's material and ignores the palette.
    override func menu(for event: NSEvent) -> NSMenu? { nil }
}

final class LibrarySelectionRow: NSTableRowView {
    var palette = Palette.night
    var alternate = false
    var mark: LibraryTable.Mark? { didSet { if mark != oldValue { needsDisplay = true } } }
    override func prepareForReuse() {
        super.prepareForReuse()
        mark = nil
        alternate = false
    }
    override var isSelected: Bool { didSet { needsDisplay = true; refreshCells() } }
    override var isEmphasized: Bool { didSet { needsDisplay = true; refreshCells() } }
    private func refreshCells() {
        for cell in subviews.compactMap({ $0 as? LibraryTextCell }) { cell.update(selected: isSelected) }
    }
    override func drawBackground(in dirtyRect: NSRect) {
        NSColor(alternate ? palette.panel : palette.canvas).setFill()
        bounds.fill()
        // The queue's left status bar, in the track's own colour.
        if let m = mark {
            NSColor(m.color).withAlphaComponent(m.dimmed ? 0.35 : 0.9).setFill()
            NSRect(x: 0, y: 5, width: 3, height: max(bounds.height - 10, 4)).fill()
        }
    }
    override func drawSelection(in dirtyRect: NSRect) {
        NSColor(palette.selection).setFill()
        bounds.fill()
        // A visible edge and checkmark communicate selection without relying on colour alone.
        NSColor(palette.accent).setFill()
        NSRect(x: 0, y: 0, width: 3, height: bounds.height).fill()
        NSColor(palette.accent).withAlphaComponent(0.6).setStroke()
        NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5)).stroke()
    }
}

final class LibraryTextCell: NSTableCellView {
    let label = NSTextField(labelWithString: "")
    var palette = Palette.night
    var isName = false
    var mark: LibraryTable.Mark?
    var available = true
    var value = ""
    override func prepareForReuse() {
        super.prepareForReuse()
        mark = nil
        isName = false
        available = true
        value = ""
        toolTip = nil
    }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        label.lineBreakMode = .byTruncatingMiddle
        label.maximumNumberOfLines = 1
        // The field's intrinsic width is the whole text. At the default priority that beats the trailing constraint, so a long
        // name grows past the cell and the column clips it without an ellipsis. Low priority lets the constraint win.
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(label)
        NSLayoutConstraint.activate([label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
                                     label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
                                     label.centerYAnchor.constraint(equalTo: centerYAnchor)])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { update(selected: (superview as? NSTableRowView)?.isSelected ?? false) }
    }
    /// The name cell shows the queue number in the track's colour (as the queue does) and tints a played track muted
    /// and the one on air bold. Other cells are plain.
    func update(selected: Bool) {
        guard isName else {
            label.stringValue = value
            label.textColor = NSColor(selected ? palette.selectionText : (available ? palette.foreground : palette.muted))
            label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            return
        }
        let base = NSColor(selected ? palette.selectionText : !available ? palette.muted : mark.map { $0.dimmed ? palette.muted : ($0.live ? $0.color : palette.foreground) } ?? palette.foreground)
        let bold = selected || mark?.live == true
        let text = NSMutableAttributedString()
        if let m = mark, let n = m.number {
            text.append(NSAttributedString(string: String(format: "%02d  ", n), attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold),
                .foregroundColor: selected ? base : NSColor(m.color).withAlphaComponent(m.dimmed ? 0.55 : 1)]))
        }
        text.append(NSAttributedString(string: value, attributes: [.font: NSFont.systemFont(ofSize: 12.5, weight: bold ? .semibold : .regular), .foregroundColor: base]))
        // An attributed string without a paragraph style makes the field wrap by words, whatever `label.lineBreakMode` says. One
        // line with a long unbreakable name would then lose its tail (unqueued row) or move the whole name onto a hidden second
        // line behind the queue number (queued row). The style keeps the middle ellipsis the plain cells have.
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingMiddle
        text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
        label.attributedStringValue = text
    }
}
