import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Data-first library: one toolbar, a dense sortable table, a technical inspector, and a clean-up tool.
struct LibraryView: View {
    let library: LibraryStore
    let session: SessionModel
    /// The narrow pane beside the queue has one scrollable toolbar row and no inspector. Sliding the divider
    /// wider reveals more columns and, past `RootView.fullLibraryWidth`, the inspector.
    var compact = false
    @State private var query = LibraryQuery()
    @State private var selection = Set<Asset.ID>()
    /// The library shown here is the library planR plans from: one value, owned by the session.
    private var selectedLibrary: Library.ID? {
        get { session.selectedLibrary }
        nonmutating set { session.selectedLibrary = newValue }
    }
    @State private var libraryEditor: LibraryEditorMode?
    @State private var confirmRemove = false
    @State private var trashReport: String?
    @State private var showFilters = false
    @State private var showGroupings = false
    @State private var showCleanup = false
    @State private var showColumns = false
    /// Unsaved grouping started from a column header right-click.
    @State private var adHocGrouping: Grouping?
    /// Grouping currently open in the editor sheet.
    @State private var editingGrouping: Grouping?
    /// Collapsed group header IDs keyed by grouping UUID string, persisted in UserDefaults.
    @State private var collapsedByGrouping: [String: Set<String>] = Self.loadCollapsedState()
    /// Undo info for the most recent 1-click group queue action.
    @State private var groupQueueUndo: GroupQueueUndo?
    @AppStorage("libraryActiveGroupingID") private var activeGroupingID = ""
    /// The column whose filter the header menu asked for; its box is listed first in the Filters panel.
    @State private var filterFocus: String?
    /// Bumped to make the table drop its column sort and show the default order again.
    @State private var defaultOrderSerial = 0
    /// Bumped to make the table move its columns back to the order they ship in.
    @State private var columnOrderSerial = 0
    /// Why the last double-click edit was refused, shown until dismissed.
    @State private var editMessage: String?
    /// The filter boxes as they were before the last clear, kept for the Undo toast.
    @State private var clearedFilters: [String: String]?
    @State private var revealed: RevealRequest?
    @FocusState private var searchFocused: Bool
    @AppStorage("showInspector") private var showInspector = true
    @AppStorage("libraryVisibleColumnsV3") private var visibleColumns = LibraryTable.defaultColumns.joined(separator: ",")
    @AppStorage("libraryShowSongBench") private var showSongBench = true
    @Environment(\.palette) private var p

    private var scoped: [Asset] { library.assets(in: selectedLibrary) }
    private var rows: [Asset] { scoped.filter(query.predicate()) }

    private var activeGrouping: Grouping? {
        if let adHoc = adHocGrouping, activeGroupingID == adHoc.id.uuidString { return adHoc }
        guard let uuid = UUID(uuidString: activeGroupingID) else { return nil }
        return library.grouping(for: uuid)
    }

    private var activeCollapsed: Set<String> {
        guard let g = activeGrouping else { return [] }
        return collapsedByGrouping[g.id.uuidString] ?? []
    }

    struct GroupQueueUndo: Equatable {
        let id = UUID()
        let title: String
        let count: Int
        let queuedIDs: [UUID]
    }

    /// The queue's colours and numbers for each queued recording, so the Library reads like the queue.
    private var marks: [Asset.ID: LibraryTable.Mark] {
        session.queueMarks().mapValues { m in
            LibraryTable.Mark(number: m.index.map { $0 + 1 }, color: p.trackColor(m.index), dimmed: m.state == .played, live: m.state == .onAir)
        }
    }
    private var selectedRows: [Asset] { rows.filter { selection.contains($0.id) } }

    var body: some View {
        VStack(spacing: 0) {
            header
            Hairline()
            if scoped.isEmpty { empty } else {
                GeometryReader { geo in
                    let inspectorW: CGFloat = geo.size.width >= 620 ? 330 : min(330, max(200, geo.size.width * 0.48))
                    HStack(spacing: 0) {
                        VStack(spacing: 0) {
                            if !query.activeFilters.isEmpty || !query.text.trimmingCharacters(in: .whitespaces).isEmpty { activeBar }
                            table
                                .clipped()
                                .overlay { if rows.isEmpty { noMatches } }
                                .overlay(alignment: .bottom) {
                                    if let undo = groupQueueUndo { groupQueueUndoToast(undo) }
                                    else if clearedFilters != nil { undoToast }
                                }
                        }
                        if showInspector {
                            Hairline(vertical: true)
                            InspectorView(assets: scoped.filter { selection.contains($0.id) }, session: session, library: library)
                                .frame(width: inspectorW)
                        }
                    }
                }
            }
            Hairline()
            statusBar
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let id = selectedLibrary else { return false }
            library.add(urls, to: id); return true
        }
        .onChange(of: session.revealRequest) { _, request in reveal(request) }
        // The queue panel shows the selected recording's cover while nothing plays. With several rows selected the topmost one in the
        // default order wins, so the picture does not jump about as the selection grows.
        .onChange(of: selection) { _, chosen in
            session.hasLibrarySelection = !chosen.isEmpty
            let chosenAssets = rows.filter { chosen.contains($0.id) }
            session.librarySelectionID = CoverChoice.firstSelected(in: LibraryOrder.sorted(chosenAssets), selection: chosen)
        }
        .onChange(of: session.clearLibrarySelectionSerial) { _, _ in
            if !selection.isEmpty { selection.removeAll() }
        }
        .onChange(of: session.focusSearchSerial) { _, _ in searchFocused = true }
        .onChange(of: session.openInFinderSerial) { _, _ in
            let targets = selectedRows.isEmpty ? (session.deck(0).map { [$0.asset] } ?? []) : selectedRows
            let urls = LibraryTable.Coordinator.existingFileURLs(for: targets)
            if urls.isEmpty { NSSound.beep() } else { NSWorkspace.shared.activateFileViewerSelecting(urls) }
        }
        .confirmationDialog("Remove this library?", isPresented: $confirmRemove) {
            Button("Remove Library", role: .destructive) { if let id = selectedLibrary { library.removeLibrary(id); selectedLibrary = nil } }
        } message: { Text("Files on disk are not touched.") }
        .alert("Some files could not be moved", isPresented: Binding(get: { trashReport != nil }, set: { if !$0 { trashReport = nil } })) {
            Button("OK") {}
        } message: { Text(trashReport ?? "") }
        .alert("That edit was not saved", isPresented: Binding(get: { editMessage != nil }, set: { if !$0 { editMessage = nil } })) {
            Button("OK") {}
        } message: { Text(editMessage ?? "") }
        .modalPopup(item: $libraryEditor) { mode in
            LibraryEditorSheet(mode: mode, library: library,
                               onComplete: { id in selectedLibrary = id; libraryEditor = nil },
                               onCancel: { libraryEditor = nil })
        }
        .modalPopup(isPresented: $showCleanup) { CleanupSheet(library: library, scope: scoped, dismiss: { showCleanup = false }) }
        .modalPopup(item: $editingGrouping) { target in
            GroupingEditor(initial: target, fields: filterFields, scope: rows, currentFilters: query.columns,
                           onSave: { saved in
                               library.saveGrouping(saved)
                               if adHocGrouping?.id == saved.id { adHocGrouping = nil }
                               selectGrouping(saved)
                               editingGrouping = nil
                           },
                           onCancel: { editingGrouping = nil })
        }
        .background {
            // ⇧⌘F opens and closes the Filters panel, ⇧⌘⌫ clears every filter. Esc closes a panel and leaves the filters on.
            Group {
                Button("") { openFilters() }.keyboardShortcut("f", modifiers: [.command, .shift])
                Button("") { clearFilters() }.keyboardShortcut(.delete, modifiers: [.command, .shift])
            }.opacity(0).frame(width: 0, height: 0).allowsHitTesting(false)
        }
    }

    // MARK: header

    /// Queue recordings, or stop active indexing/analysis. Analyse triggers live in the Library menu and row context menu.
    private var actionButtons: some View {
        HStack(spacing: 0) {
            IconButton(system: "text.badge.plus", help: "Add the selected recordings to the queue (Return)") {
                for a in selectedRows where a.isAvailable && a.hasPlanningAnalysis { session.enqueue(a) }
            }.disabled(!selectedRows.contains { $0.isAvailable && $0.hasPlanningAnalysis })
            if library.isAnalysing {
                IconButton(system: "stop.circle", help: "Stop analysis") { library.cancelAnalysis() }
            } else if library.isIndexing {
                IconButton(system: "stop.circle", help: "Stop indexing") { library.cancel() }
            }
        }
    }

    private var filterCount: Int { query.activeFilters.count }

    private var filterButton: some View {
        Button { openFilters() } label: {
            Label(filterCount > 0 ? "Filters · \(filterCount)" : "Filters", systemImage: "line.3.horizontal.decrease")
                .foregroundStyle(p.toggleColor(filterCount > 0))
        }
        .buttonStyle(.flat)
        .help("Filter by tempo, key, loudness, dates and more (⇧⌘F). Clear all: ⇧⌘⌫")
        .anchoredPanel(isPresented: $showFilters, placement: .belowLeading) { filters }
    }

    /// Always docks beside the Library table whenever open (narrower beside the Queue when needed). Green when on, neutral foreground when off.
    private var inspectorButton: some View {
        IconButton(system: "sidebar.right", help: showInspector ? "Hide the inspector" : "Show the inspector") {
            showInspector.toggle()
        }
        .foregroundStyle(p.toggleColor(showInspector))
    }

    private var header: some View {
        GeometryReader { geometry in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    libraryMenu.fixedSize()
                    SearchField(text: $query.text, prompt: "Search", focus: $searchFocused).frame(width: compact ? 140 : 240)
                    if compact {
                        IconButton(system: "line.3.horizontal.decrease.circle", help: filterCount > 0 ? "\(filterCount) filters on. Click to change them" : "Filters off") { openFilters() }
                            .foregroundStyle(p.toggleColor(filterCount > 0))
                            .anchoredPanel(isPresented: $showFilters, placement: .belowLeading) { filters }
                        IconButton(system: "rectangle.3.group", help: activeGrouping.map { "Grouped by \($0.name)" } ?? "Group library") {
                            showFilters = false; showColumns = false; showGroupings.toggle()
                        }
                        .foregroundStyle(p.toggleColor(activeGrouping != nil))
                        .anchoredPanel(isPresented: $showGroupings, placement: .belowLeading) { groupingsPanel }
                    } else {
                        filterButton.fixedSize()
                        groupButton.fixedSize()
                    }
                    columnMenu
                    actionButtons.fixedSize()
                    Spacer(minLength: 8).contentShape(Rectangle()).gesture(WindowDragGesture())
                    inspectorButton
                }.frame(minWidth: geometry.size.width, alignment: .leading)
            }
        }
        .frame(height: 34).padding(.leading, 94).padding(.trailing, 14).padding(.top, 4).padding(.bottom, 6)
    }

    private var libraryMenu: some View {
        let current = selectedLibrary.flatMap { library.library($0) }
        return MenuButton(label: current?.name ?? "All libraries", icon: "books.vertical",
                          dotColor: current.flatMap { LibraryBadgeColor.color(for: $0.colorTag, in: p) }) {
            MenuItem(title: "All libraries", checked: selectedLibrary == nil) { selectedLibrary = nil }
            if !library.libraries.isEmpty { MenuDivider() }
            ForEach(library.libraries) { l in
                MenuItem(title: "\(l.name) (\(l.assetIDs.count))", dotColor: LibraryBadgeColor.color(for: l.colorTag, in: p),
                         checked: selectedLibrary == l.id) { selectedLibrary = l.id }
                    .help(l.notes)
            }
            MenuDivider()
            MenuItem(title: "New library…", icon: "plus") { libraryEditor = .create }
            if let current {
                MenuItem(title: "Add files or folders…", icon: "folder.badge.plus") { addTapped() }
                MenuItem(title: "Edit library…", icon: "pencil") { libraryEditor = .edit(current) }
            }
            MenuDivider()
            MenuItem(title: selectedLibrary == nil ? "Rescan all libraries" : "Rescan library", icon: "arrow.clockwise") {
                if let id = selectedLibrary { library.rescan(id, userInitiated: true) }
                else { for l in library.libraries { library.rescan(l.id, userInitiated: true) } }
                let ids = Set(scoped.map(\.id)); library.readEmbeddedTags(ids: ids); library.syncRatingsFromFiles(ids: ids)
            }
            if library.songBenchInstalled {
                MenuItem(title: "Score recordings missing SongBench", icon: "gauge.with.dots.needle.33percent") {
                    library.requestSongBenchScoring(ids: Set(scoped.map(\.id)))
                }
                if library.songBenchCurrentName != nil { MenuItem(title: "Stop SongBench scoring", icon: "stop.circle") { library.cancelSongBench() } }
            }
            if library.removedCount > 0 { MenuItem(title: "Restore removed recordings", icon: "arrow.uturn.backward") { library.restoreRemoved() } }
            MenuDivider()
            MenuItem(title: "Remove selected from Library", icon: "minus.circle", destructive: true) { library.remove(selection); selection.removeAll() }
                .disabled(selection.isEmpty)
            MenuItem(title: "Send selected to Trash…", icon: "trash", destructive: true) { trash(selection) }
                .disabled(selection.isEmpty)
            MenuItem(title: "Clean up…", icon: "wand.and.sparkles", destructive: true) { showCleanup = true }
            if selectedLibrary != nil {
                MenuItem(title: "Remove this library…", icon: "trash", destructive: true) { confirmRemove = true }
            }
        }
    }

    private var groupButton: some View {
        Button { showFilters = false; showColumns = false; showGroupings.toggle() } label: {
            Label(activeGrouping.map { "Group: \($0.name)" } ?? "Group", systemImage: "rectangle.3.group")
                .foregroundStyle(p.toggleColor(activeGrouping != nil))
        }
        .buttonStyle(.flat)
        .help("Group recordings into sections with 1-click queue")
        .anchoredPanel(isPresented: $showGroupings, placement: .belowLeading) { groupingsPanel }
    }

    private var groupingsPanel: some View {
        GroupingPanel(
            builtins: BuiltinGroupings.all,
            custom: library.customGroupings,
            adHoc: adHocGrouping,
            activeID: activeGrouping?.id,
            hasActiveFilters: !query.activeFilters.isEmpty,
            onSelect: { g in selectGrouping(g); showGroupings = false },
            onNew: { fromView in
                showGroupings = false
                let base = Grouping(id: UUID(), name: "",
                                    level1: GroupLevel(field: "energy", bucketing: .libraryTiers(labels: ["Warm-up", "Groove", "Peak"])),
                                    sort: GroupSort(primaryField: "camelotZipper", primaryDirection: .ascending, secondaryField: "bpm", secondaryDirection: .ascending),
                                    filters: fromView ? query.columns : nil)
                editingGrouping = base
            },
            onEdit: { g in showGroupings = false; editingGrouping = g },
            onDuplicate: { g in
                let copy = library.duplicateGrouping(g)
                showGroupings = false
                editingGrouping = copy
            },
            onDelete: { g in
                if activeGroupingID == g.id.uuidString { activeGroupingID = "" }
                library.deleteGrouping(g.id)
            }
        )
    }

    private func selectGrouping(_ g: Grouping?) {
        activeGroupingID = g?.id.uuidString ?? ""
        if let saved = g?.filters, !saved.isEmpty { query.columns = saved }
    }

    private func toggleGroup(_ id: String, all: Bool) {
        guard let g = activeGrouping else { return }
        let key = g.id.uuidString
        var set = collapsedByGrouping[key] ?? []
        if all {
            let allIDs = allGroupIDs(for: g)
            set = set.isEmpty ? allIDs : []
        } else if set.contains(id) {
            set.remove(id)
        } else {
            set.insert(id)
        }
        collapsedByGrouping[key] = set
        Self.saveCollapsedState(collapsedByGrouping)
    }

    private func collapseOtherGroups(keeping id: String) {
        guard let g = activeGrouping else { return }
        var allIDs = allGroupIDs(for: g)
        allIDs.remove(id)
        collapsedByGrouping[g.id.uuidString] = allIDs
        Self.saveCollapsedState(collapsedByGrouping)
    }

    private func allGroupIDs(for grouping: Grouping) -> Set<String> {
        let secs = GroupBucketer.sections(assets: rows, grouping: grouping)
        var ids = Set<String>()
        for s in secs {
            ids.insert(s.header.id)
            for c in s.children { ids.insert(c.header.id) }
        }
        return ids
    }

    private static let collapsedDefaultsKey = "libraryCollapsedGroupsV1"
    private static func loadCollapsedState() -> [String: Set<String>] {
        guard let raw = UserDefaults.standard.dictionary(forKey: collapsedDefaultsKey) as? [String: [String]] else { return [:] }
        return raw.mapValues(Set.init)
    }
    private static func saveCollapsedState(_ map: [String: Set<String>]) {
        UserDefaults.standard.set(map.mapValues(Array.init), forKey: collapsedDefaultsKey)
    }

    private var columnMenu: some View {
        Button { showFilters = false; showGroupings = false; showColumns.toggle() } label: {
            Image(systemName: "rectangle.split.3x1").frame(width: 30, height: 30)
        }
        .buttonStyle(.plain)
        .foregroundStyle(showColumns ? p.accent : p.foreground)
        .help("Show or hide Library columns, or put them back in the default order")
        .anchoredPanel(isPresented: $showColumns, placement: .belowLeading) { columnsPanel }
    }

    private func addTapped() {
        guard let id = selectedLibrary else { libraryEditor = .create; return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = AudioFiles.extensions.sorted().compactMap { UTType(filenameExtension: $0) }
        panel.begin { response in
            if response == .OK { library.add(panel.urls, to: id) }
        }
    }

    // MARK: filters

    /// Every field that can be filtered, hidden columns included: the panel's "Add filter" list offers them all.
    private var filterFields: [(key: String, title: String)] {
        LibraryTable.columns.filter { $0.0 != "tags" && $0.0 != "path" }.map { (key: $0.0, title: $0.1) } + ColumnValues.filterOnly
    }

    private func fieldTitle(_ key: String) -> String { filterFields.first { $0.key == key }?.title ?? key }

    private var filters: some View {
        ColumnFilterPanel(filters: $query.columns, fields: filterFields, focus: filterFocus, problems: query.problems(),
                          matchCount: rows.count, total: scoped.count, width: compact ? 300 : 400, onClearAll: clearFilters)
    }

    /// Opens the Filters panel, on one field when a chip or a header menu asked for it.
    private func openFilters(on key: String? = nil) {
        filterFocus = key
        showColumns = false
        showGroupings = false
        showFilters = key == nil ? !showFilters : true
    }

    /// Clears every filter box and keeps them for a few seconds so a wiped multi-field setup can be brought back.
    private func clearFilters() {
        guard !query.columns.isEmpty else { return }
        clearedFilters = query.columns
        query.columns = [:]
    }

    /// The Columns panel: which columns show, and the two ways back to the default layout.
    private var columnsPanel: some View {
        ColumnsPanel(
            columns: LibraryTable.columns.filter { $0.0 != "name" }.map { (key: $0.0, title: $0.1) },
            isOn: { key in key == "songbench" ? showSongBench : Set(visibleColumns.split(separator: ",").map(String.init)).contains(key) },
            setOn: { key, on in
                if key == "songbench" { showSongBench = on; return }
                var columns = Set(visibleColumns.split(separator: ",").map(String.init))
                if on { columns.insert(key) } else { columns.remove(key) }
                visibleColumns = LibraryTable.columns.map(\.0).filter { columns.contains($0) }.joined(separator: ",")
            },
            onDefaultColumnOrder: { columnOrderSerial += 1 },
            onDefaultRowOrder: { defaultOrderSerial += 1 }
        ).padding(16).frame(width: 540)
    }

    /// The bar above the table while anything filters it: one chip per rule (click to edit it, × to drop it), how many recordings
    /// pass, and Clear all.
    private var activeBar: some View {
        HStack(spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if !query.text.trimmingCharacters(in: .whitespaces).isEmpty {
                        Chip(label: "Search: \(query.text)") { query.text = "" }
                    }
                    ForEach(query.activeFilters, id: \.key) { filter in
                        Chip(label: "\(fieldTitle(filter.key)): \(filter.value)") { query.columns[filter.key] = nil }
                            .onTapGesture { openFilters(on: filter.key) }
                            .help("Edit this filter")
                    }
                }
            }
            Text("Showing \(rows.count.formatted()) of \(scoped.count.formatted())")
                .font(.system(size: 11.5).monospacedDigit()).foregroundStyle(p.secondary).fixedSize()
            Button("Clear all") { query.text = ""; clearFilters() }.buttonStyle(.flatQuiet).fixedSize()
        }
        .padding(.horizontal, 20).padding(.vertical, 6)
    }

    /// Shown in the table's place when the filters leave nothing: the rules that did it and one way out.
    private var noMatches: some View {
        VStack(spacing: 10) {
            Image(systemName: "line.3.horizontal.decrease.circle").font(.system(size: 26)).foregroundStyle(p.muted)
            Text("No recordings match").font(.system(size: 14, weight: .semibold))
            Text(([query.text.isEmpty ? nil : "Search: \(query.text)"] + query.activeFilters.map { "\(fieldTitle($0.key)): \($0.value)" })
                .compactMap { $0 }.joined(separator: "  ·  "))
                .font(.system(size: 11.5)).foregroundStyle(p.secondary).multilineTextAlignment(.center)
            Button("Reset filters") { query.text = ""; clearFilters() }.buttonStyle(.flatProminent)
        }
        .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity).background(p.canvas)
    }

    /// "Filters cleared. Undo", for four seconds after a clear.
    private var undoToast: some View {
        HStack(spacing: 12) {
            Text("Filters cleared").font(.system(size: 12.5))
            Button("Undo") { if let cleared = clearedFilters { query.columns = cleared }; clearedFilters = nil }
                .buttonStyle(.plain).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(p.accent)
        }
        .padding(.horizontal, 14).frame(height: 34)
        .background(p.element, in: Capsule()).overlay(Capsule().stroke(p.hairline.opacity(0.5), lineWidth: 1))
        .shadow(color: .black.opacity(0.3), radius: 8, y: 3).padding(.bottom, 14)
        .task(id: clearedFilters) {
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { clearedFilters = nil }
        }
    }

    private func groupQueueUndoToast(_ undo: GroupQueueUndo) -> some View {
        HStack(spacing: 12) {
            Text("Queued \(undo.count) track\(undo.count == 1 ? "" : "s") from \(undo.title)").font(.system(size: 12.5))
            Button("Undo") {
                session.removeQueuedBatch(undo.queuedIDs)
                groupQueueUndo = nil
            }
            .buttonStyle(.plain).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(p.accent)
        }
        .padding(.horizontal, 14).frame(height: 34)
        .background(p.element, in: Capsule()).overlay(Capsule().stroke(p.hairline.opacity(0.5), lineWidth: 1))
        .shadow(color: .black.opacity(0.3), radius: 8, y: 3).padding(.bottom, 14)
        .task(id: undo.id) {
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled, groupQueueUndo?.id == undo.id { groupQueueUndo = nil }
        }
    }

    // MARK: table

    private var table: some View {
        LibraryTable(assets: rows, selection: $selection, palette: p, nowPlaying: session.nowPlaying,
                     play: { session.audition($0) },
                     analyse: { library.analyzeRequested(ids: $0) },
                     remove: { library.remove($0); selection.subtract($0) }, enqueue: { session.enqueue($0) },
                     trash: { trash($0) },
                     edit: { asset, key, text in
                         if !library.setField(key, to: text, assetID: asset.id, revision: asset.audioRevision) { editMessage = library.fieldEditError }
                     },
                     editMany: { ids, key, text in
                         let result = library.setField(key, to: text, assetIDs: ids)
                         // A bad value or a skipped recording is reported; a clean run says nothing.
                         if let failure = result.failure { editMessage = failure }
                         else if !result.skipped.isEmpty {
                             let why = result.skipped.sorted { $0.key < $1.key }.map { "\($0.value) × \($0.key)" }.joined(separator: "\n")
                             editMessage = "Saved \(result.saved) of \(ids.count). Not saved:\n\(why)"
                         }
                     },
                     onEditRefused: { editMessage = $0 },
                     onFilterColumn: { key in filterFocus = key; showFilters = true },
                     onGroupByColumn: { key, title in
                         let quick = BuiltinGroupings.quickGrouping(for: key, title: title)
                         adHocGrouping = quick
                         activeGroupingID = quick.id.uuidString
                     },
                     grouping: activeGrouping,
                     collapsedGroups: activeCollapsed,
                     onToggleGroup: { id, all in toggleGroup(id, all: all) },
                     onCollapseOthers: { id in collapseOtherGroups(keeping: id) },
                     onEnqueueGroup: { header, eligible, includeNeighbours in
                         let ids = session.enqueueBatch(eligible)
                         guard !ids.isEmpty else { return }
                         let label = includeNeighbours ? "\(header.title) + neighbours" : header.title
                         groupQueueUndo = GroupQueueUndo(title: label, count: ids.count, queuedIDs: ids)
                     },
                     defaultOrderSerial: defaultOrderSerial, columnOrderSerial: columnOrderSerial, marks: marks, reveal: revealed,
                     visibleColumns: Set(visibleColumns.split(separator: ",").map(String.init)).subtracting(["songbench"]).union(showSongBench ? ["songbench"] : []),
                     onFirstColumnWidthChange: { session.libraryFirstColumnWidth = $0 },
                     energyBounds: library.energyBounds)
    }

    /// "Show in Library" from a deck or a queue row: leave the library or filters that hide the recording, select it and
    /// let the table scroll to it.
    private func reveal(_ request: RevealRequest?) {
        guard let request, let asset = library.asset(for: request.assetID) else { return }
        if let scope = selectedLibrary, library.library(scope)?.assetIDs.contains(asset.id) != true { selectedLibrary = nil }
        if !query.matches(asset) { query = LibraryQuery() }
        selection = [asset.id]
        revealed = request
    }

    /// Moves only the selected recordings' stored files. Same-name folder mates stay put.
    private func trash(_ ids: Set<Asset.ID>) {
        guard !ids.isEmpty else { return }
        let before = Set(library.assets.map(\.id))
        let results = library.moveToTrash(ids, planned: library.trashPlan(ids, siblings: false))
        selection.subtract(ids)
        let present = Set(library.assets.map(\.id))
        session.handleDeletedAssets(before.subtracting(present))
        let failed = results.filter { $0.error != nil }
        if !failed.isEmpty { trashReport = failed.prefix(5).map { URL(fileURLWithPath: $0.path).lastPathComponent + ": " + ($0.error ?? "") }.joined(separator: "\n") }
    }



    private var statusBar: some View {
        let shown = rows
        return HStack(spacing: 6) {
            Text(shown.count == scoped.count ? "\(shown.count) recordings" : "\(shown.count) of \(scoped.count) recordings")
            if library.isIndexing { Text("· Indexing \(library.scanned) / \(library.total)") }
            if library.isAnalysing { Text("· Analysing \(library.analysisDone) / \(library.analysisTotal)").help(library.analysisCurrentName ?? "") }
            if library.soundSearchAvailable, library.pendingEmbeddings > 0 {
                IconButton(system: "waveform.badge.magnifyingglass", size: 11,
                           help: library.isAnalysing ? "Sound analysis waits until track analysis finishes"
                                                     : "Analyse sound similarity for \(library.pendingEmbeddings) recordings so \(AppNames.setBuilder) can match them to descriptions") { library.embedPending() }
                    .disabled(library.isAnalysing)
            }
            if let failure = library.embeddingError { Text("· sound analysis failed").foregroundStyle(p.warning).help(failure) }
            if library.unavailableCount > 0 { Text("·"); Text("\(library.unavailableCount) unavailable").foregroundStyle(p.warning) }
            if !library.analysisFailures.isEmpty { Text("·"); Text("\(library.analysisFailures.count) analysis failed").foregroundStyle(p.warning).help(library.analysisFailures.prefix(20).joined(separator: "\n")) }
            if !library.failures.isEmpty { Text("·"); Text("\(library.failures.count) unreadable").foregroundStyle(p.warning).help(library.failures.prefix(20).joined(separator: "\n")) }
            if library.pendingTagWrites > 0 {
                Text("·")
                Text("\(library.pendingTagWrites) tag writes waiting")
                    .foregroundStyle(p.warning)
                    .help(library.pendingTagWriteReason.isEmpty ? "Waiting to write tags to MP3 files" : library.pendingTagWriteReason)
                Button("Retry") { library.retryTagWrites() }.buttonStyle(.plain).foregroundStyle(p.warning)
                Button("Dismiss") { library.clearTagWrites() }.buttonStyle(.plain).foregroundStyle(p.muted)
                    .help("Clear queued or blocked tag writes")
            }
            if library.songBenchInstalling { Text("· SongBench downloading") }
            if let name = library.songBenchCurrentName { Text("· SongBench: \(name)").lineLimit(1) }
            if library.requestedSongBenchNeedsModule {
                Button("· SongBench missing · Install…") {
                    library.promptSongBench(ids: library.requestedAnalysisIDs)
                }.buttonStyle(.plain).foregroundStyle(p.warning)
            } else if let notice = library.analysisNotice, !library.isAnalysing {
                Text("· \(notice)").lineLimit(1).help(notice)
            }
            if let error = library.songBenchError { Text("· SongBench failed").foregroundStyle(p.warning).help(error) }
            if let e = library.storeError { Text("·"); Text("Database: \(e)").foregroundStyle(p.error) }
            Spacer()
            if !selection.isEmpty { Text("\(selection.count) selected") }
        }
        .font(.system(size: 11.5)).foregroundStyle(p.muted).padding(.horizontal, 20).frame(height: 30).background(p.panel)
    }


    private var empty: some View {
        VStack(spacing: 14) {
            Image(systemName: "tray.and.arrow.down").font(.system(size: 38)).foregroundStyle(p.muted)
            Text(library.libraries.isEmpty ? "No libraries yet" : "This library is empty").font(.system(size: 16, weight: .semibold))
            Text("mpR only reads what you add. Drop files or folders here.").font(.system(size: 12.5)).foregroundStyle(p.secondary)
            Button(selectedLibrary == nil ? "Create a library" : "Add files or folders") {
                if selectedLibrary == nil { libraryEditor = .create } else { addTapped() }
            }.buttonStyle(.flatProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Finds duplicate recordings and junk, previews exactly what would go, then removes them from the library only.
struct CleanupSheet: View {
    let library: LibraryStore
    let scope: [Asset]
    let dismiss: () -> Void
    @Environment(\.palette) private var p
    @State private var keep = Cleanup.Keep.quality
    @State private var picked = Cleanup.suggested
    @State private var excluded = Set<Asset.ID>()

    private var result: Cleanup.Result { Cleanup.analyze(scope, keep: keep) }
    private var ids: Set<Asset.ID> {
        var s = Set<Asset.ID>(); for c in picked { s.formUnion(result.byCategory[c] ?? []) }; return s.subtracting(excluded)
    }

    var body: some View {
        let r = result
        let unchecked = scope.filter { ($0.tech?.tagReaderVersion ?? 0) < 1 }.count
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Clean up library").font(.system(size: 20, weight: .semibold))
                Text("Nothing is deleted from disk. Items are removed from this library only, and you can add them again.").font(.system(size: 12.5)).foregroundStyle(p.secondary)
                if unchecked > 0 {
                    Text("\(unchecked) recordings have unchecked tags and are excluded from missing-title and missing-artist results. Use Rescan library in the Library menu first.")
                        .font(.system(size: 11.5)).foregroundStyle(p.warning)
                }
            }.padding(22)
            Hairline()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(Cleanup.Category.allCases) { c in
                        let n = r.byCategory[c]?.count ?? 0
                        VStack(alignment: .leading, spacing: 8) {
                            ThemedToggle(isOn: Binding(get: { picked.contains(c) }, set: { if $0 { picked.insert(c) } else { picked.remove(c) } })) {
                                HStack { Text(c.rawValue).font(.system(size: 13, weight: .semibold)); Text("\(n)").foregroundStyle(p.muted); Spacer() }
                            }.disabled(n == 0)
                            Text(c.detail).font(.system(size: 11.5)).foregroundStyle(p.muted)
                            if c == .duplicates && n > 0 {
                                SegmentedControl(options: Cleanup.Keep.allCases.map { ($0, $0.rawValue) }, selection: $keep).frame(width: 280)
                                ForEach(r.groups.prefix(60)) { g in groupRow(g) }
                                if r.groups.count > 60 { Text("… and \(r.groups.count - 60) more groups").font(.system(size: 11.5)).foregroundStyle(p.muted) }
                            } else if n > 0 {
                                ForEach((scope.filter { (r.byCategory[c] ?? []).contains($0.id) }).prefix(12)) { a in
                                    itemRow(a, removing: !excluded.contains(a.id) && picked.contains(c))
                                }
                                if n > 12 { Text("… and \(n - 12) more").font(.system(size: 11.5)).foregroundStyle(p.muted) }
                            }
                        }
                        .padding(14).background(p.panel, in: RoundedRectangle(cornerRadius: 10))
                    }
                }.padding(22)
            }
            Hairline()
            HStack {
                Text("\(ids.count) recordings will be removed from the library").font(.system(size: 12.5)).foregroundStyle(p.secondary)
                Spacer()
                Button("Cancel") { dismiss() }.buttonStyle(.flat).keyboardShortcut(.cancelAction)
                Button("Remove \(ids.count)") { library.remove(ids); dismiss() }.buttonStyle(.flatProminent).disabled(ids.isEmpty).keyboardShortcut(.defaultAction)
            }.padding(16)
        }
        .frame(width: 720, height: 640).background(p.canvas).foregroundStyle(p.foreground)
    }

    private func groupRow(_ g: Cleanup.DuplicateGroup) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            itemRow(g.keep, keepMark: true, removing: false)
            ForEach(g.remove) { a in itemRow(a, removing: !excluded.contains(a.id)) }
        }.padding(.vertical, 4)
    }

    private func itemRow(_ a: Asset, keepMark: Bool = false, removing: Bool) -> some View {
        HStack(spacing: 8) {
            if keepMark { Image(systemName: "checkmark.circle.fill").foregroundStyle(p.success) }
            else { Button { if excluded.contains(a.id) { excluded.remove(a.id) } else { excluded.insert(a.id) } } label: {
                Image(systemName: removing ? "minus.circle.fill" : "circle").foregroundStyle(removing ? p.error : p.muted) }.buttonStyle(.plain).help(removing ? "Will be removed. Click to keep" : "Click to remove") }
            Text(a.name).lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
            Text("\(a.codec) \(a.bitrate > 0 ? "\(Int(a.bitrate.rounded())) kbps" : formatRate(a.sampleRate))").foregroundStyle(p.muted)
            Text(formatBytes(a.sizeBytes)).foregroundStyle(p.muted).frame(width: 64, alignment: .trailing)
        }.font(.system(size: 12))
    }
}
