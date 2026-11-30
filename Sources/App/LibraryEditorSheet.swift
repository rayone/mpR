import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Palette badge colours available for libraries. Red is omitted so it stays reserved for destructive actions.
enum LibraryBadgeColor: String, CaseIterable, Identifiable {
    case blue, green, cyan, purple, orange, yellow
    var id: String { rawValue }

    func color(in p: Palette) -> Color {
        switch self {
        case .blue: p.blue
        case .green: p.green
        case .cyan: p.cyan
        case .purple: p.purple
        case .orange: p.orange
        case .yellow: p.yellow
        }
    }

    static func color(for key: String?, in p: Palette) -> Color? {
        guard let key, let match = Self(rawValue: key) else { return nil }
        return match.color(in: p)
    }
}

enum LibraryEditorMode: Identifiable, Equatable {
    case create
    case edit(Library)

    var id: String {
        switch self {
        case .create: "create"
        case .edit(let lib): "edit-\(lib.id.uuidString)"
        }
    }
}

/// TokyoNight-styled modal popup for creating or editing a Library with title, folder/file browser, and metadata.
struct LibraryEditorSheet: View {
    struct Entry: Identifiable, Equatable {
        let id: String
        let url: URL
        let isFolder: Bool
        let isExisting: Bool
    }

    let mode: LibraryEditorMode
    let library: LibraryStore
    let onComplete: (Library.ID) -> Void
    let onCancel: () -> Void

    @State private var name: String
    @State private var notes: String
    @State private var colorTag: String?
    @State private var autoRescanOnLaunch: Bool
    @State private var entries: [Entry]
    @State private var removedExistingPaths = Set<String>()
    @Environment(\.palette) private var p

    init(mode: LibraryEditorMode, library: LibraryStore,
         onComplete: @escaping (Library.ID) -> Void, onCancel: @escaping () -> Void) {
        self.mode = mode
        self.library = library
        self.onComplete = onComplete
        self.onCancel = onCancel
        if case .edit(let existing) = mode {
            _name = State(initialValue: existing.name)
            _notes = State(initialValue: existing.notes)
            _colorTag = State(initialValue: existing.colorTag)
            _autoRescanOnLaunch = State(initialValue: existing.autoRescanOnLaunch)
            _entries = State(initialValue: existing.sources.map {
                Entry(id: $0.path, url: URL(fileURLWithPath: $0.path), isFolder: $0.isFolder, isExisting: true)
            })
        } else {
            _name = State(initialValue: "")
            _notes = State(initialValue: "")
            _colorTag = State(initialValue: nil)
            _autoRescanOnLaunch = State(initialValue: true)
            _entries = State(initialValue: [])
        }
    }

    private var existingLibrary: Library? {
        if case .edit(let lib) = mode { return lib }
        return nil
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar
            Hairline()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    detailsCard
                    sourcesCard
                    indexingCard
                }.padding(20)
            }
            Hairline()
            footerBar
        }
        .frame(width: 560, height: 520)
        .background(p.canvas).foregroundStyle(p.foreground)
    }

    private var headerBar: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(existingLibrary == nil ? "New Library" : "Edit Library").font(.system(size: 18, weight: .semibold))
            Text("Index folders or audio files in place without moving them on disk.")
                .font(.system(size: 12)).foregroundStyle(p.secondary)
        }.padding(18)
    }

    private var detailsCard: some View {
        Card(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                SectionLabel("Details")
                fieldRow(label: "Title") { ThemedField(text: $name, prompt: "e.g. Deep House, Vinyl Rips") }
                fieldRow(label: "Notes") { ThemedField(text: $notes, prompt: "Optional notes, vibe, venue or source info") }
                fieldRow(label: "Colour") { colourSwatches }
            }
        }
    }

    private func fieldRow<Content: View>(label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 10) {
            Text(label).font(.system(size: 12, weight: .medium)).foregroundStyle(p.secondary).frame(width: 64, alignment: .leading)
            content()
        }
    }

    private var colourSwatches: some View {
        HStack(spacing: 8) {
            Button("None") { colorTag = nil }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(colorTag == nil ? p.accent : p.muted)
                .padding(.horizontal, 8).frame(height: 22)
                .background(colorTag == nil ? p.selection : p.element, in: Capsule())
            ForEach(LibraryBadgeColor.allCases) { swatch in
                let selected = colorTag == swatch.rawValue
                Button { colorTag = swatch.rawValue } label: {
                    Circle().fill(swatch.color(in: p)).frame(width: 16, height: 16)
                        .overlay(Circle().stroke(selected ? p.foreground : .clear, lineWidth: 2).padding(-2))
                }.buttonStyle(.plain).help(swatch.rawValue.capitalized)
            }
            Spacer()
        }
    }

    private var sourcesCard: some View {
        Card(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    SectionLabel("Folders & Files")
                    Spacer()
                    Button { pickFolders() } label: {
                        Label("Browse folder…", systemImage: "folder.badge.plus")
                    }.buttonStyle(.flat)
                    Button { pickFiles() } label: {
                        Label("Add files…", systemImage: "music.note")
                    }.buttonStyle(.flatQuiet)
                }
                if entries.isEmpty {
                    Text("No folders or files chosen yet. Browse above or drop folders here.")
                        .font(.system(size: 12)).foregroundStyle(p.muted).padding(.vertical, 6)
                } else {
                    VStack(spacing: 6) {
                        ForEach(entries) { entryRow($0) }
                    }
                }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            appendURLs(urls)
            return !urls.isEmpty
        }
    }

    private func entryRow(_ entry: Entry) -> some View {
        let shortPath = (entry.url.path as NSString).abbreviatingWithTildeInPath
        return HStack(spacing: 8) {
            Image(systemName: entry.isFolder ? "folder.fill" : "waveform")
                .font(.system(size: 12)).foregroundStyle(entry.isFolder ? p.accent : p.secondary).frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.url.lastPathComponent).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text(shortPath).font(.system(size: 10.5)).foregroundStyle(p.muted).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Button { removeEntry(entry) } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(p.muted).frame(width: 22, height: 22)
            }.buttonStyle(.plain).help("Remove from this library")
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(p.element.opacity(0.65), in: RoundedRectangle(cornerRadius: 7))
    }

    private var indexingCard: some View {
        Card(padding: 14) {
            VStack(alignment: .leading, spacing: 8) {
                SectionLabel("Indexing")
                ThemedToggle(isOn: $autoRescanOnLaunch) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Rescan folders on launch").font(.system(size: 12.5, weight: .medium))
                        Text("Turn off for libraries stored on external or network drives.")
                            .font(.system(size: 11)).foregroundStyle(p.muted)
                    }
                }
                if let lib = existingLibrary {
                    Hairline().padding(.vertical, 2)
                    Text(metadataSummary(for: lib)).font(.system(size: 11)).foregroundStyle(p.secondary)
                }
            }
        }
    }

    private func metadataSummary(for lib: Library) -> String {
        let folders = entries.filter(\.isFolder).count
        var parts = ["\(lib.assetIDs.count) recordings", "\(folders) folder\(folders == 1 ? "" : "s")"]
        if let created = lib.createdAt {
            parts.append("Created \(created.formatted(date: .abbreviated, time: .omitted))")
        }
        return parts.joined(separator: "  ·  ")
    }

    private var footerBar: some View {
        HStack {
            Text(footerSummary).font(.system(size: 12)).foregroundStyle(p.secondary)
            Spacer()
            Button("Cancel", action: onCancel).buttonStyle(.flat).keyboardShortcut(.cancelAction)
            Button(existingLibrary == nil ? "Create Library" : "Save", action: submit)
                .buttonStyle(.flatProminent)
                .disabled(trimmedName.isEmpty)
                .keyboardShortcut(.defaultAction)
        }.padding(16)
    }

    private var footerSummary: String {
        let added = entries.filter { !$0.isExisting }.count
        if existingLibrary == nil {
            if entries.isEmpty { return "You can add folders later from the Library menu" }
            return "\(entries.count) source\(entries.count == 1 ? "" : "s") ready to index"
        }
        if added > 0 { return "Will index \(added) new source\(added == 1 ? "" : "s")" }
        return "\(entries.count) source\(entries.count == 1 ? "" : "s") configured"
    }

    private func pickFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Select"
        panel.begin { response in
            if response == .OK { appendURLs(panel.urls) }
        }
    }

    private func pickFiles() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = AudioFiles.extensions.sorted().compactMap { UTType(filenameExtension: $0) }
        panel.prompt = "Add"
        panel.begin { response in
            if response == .OK { appendURLs(panel.urls) }
        }
    }

    private func appendURLs(_ urls: [URL]) {
        for url in urls {
            let path = url.standardizedFileURL.path
            let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? url.hasDirectoryPath
            guard isFolder || AudioFiles.isAudio(url) else { continue }
            removedExistingPaths.remove(path)
            guard !entries.contains(where: { $0.id == path }) else { continue }
            entries.append(Entry(id: path, url: url.standardizedFileURL, isFolder: isFolder, isExisting: false))
            if trimmedName.isEmpty && isFolder { name = url.lastPathComponent }
        }
    }

    private func removeEntry(_ entry: Entry) {
        if entry.isExisting { removedExistingPaths.insert(entry.id) }
        entries.removeAll { $0.id == entry.id }
    }

    private func submit() {
        guard !trimmedName.isEmpty else { return }
        let addedRoots = entries.filter { !$0.isExisting }.map(\.url)
        if let existing = existingLibrary {
            library.updateLibrary(existing.id, name: trimmedName, notes: notes, colorTag: colorTag,
                                  autoRescanOnLaunch: autoRescanOnLaunch, addedRoots: addedRoots,
                                  removedSourcePaths: removedExistingPaths)
            onComplete(existing.id)
        } else {
            let id = library.createLibrary(name: trimmedName, notes: notes, colorTag: colorTag,
                                           autoRescanOnLaunch: autoRescanOnLaunch, roots: addedRoots)
            onComplete(id)
        }
    }
}
