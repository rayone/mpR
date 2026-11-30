import SwiftUI

/// Saved sets dropdown menu (used in both the Set Designer top bar and the main Queue header).
/// Follows the Queue + Library conventions:
/// - Click a set's title to select/load it.
/// - Hover over a set's title (cursor changes to red I-beam) and double-click to edit its name inline (red blinking cursor).
/// - Set names are capped to `SessionModel.maxSavedSetNameLength` so the end-of-line red cursor is always visible inside the box.
/// - Click the red `×` on the right to delete it (no secondary delete menu).
struct SavedSetsMenu: View {
    let session: SessionModel
    let library: LibraryStore
    var showsTitle = false
    /// When true (Queue header), clicking with an unsaved queue saves it first; clicking again (or when empty) opens saved playlists.
    var saveQueueFirst = false
    var placement: PanelPlacement = .belowLeading
    @Environment(\.palette) private var palette
    @State private var hover = false
    @State private var open = false
    @State private var justSaved = false

    private var shouldSaveOnClick: Bool {
        saveQueueFirst && !session.queue.isEmpty && !session.isCurrentQueueSaved
    }

    var body: some View {
        Button {
            if shouldSaveOnClick {
                if session.saveCurrentQueue(library: library) != nil {
                    justSaved = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.2))
                        justSaved = false
                    }
                }
            } else {
                session.refreshSavedSets(library: library)
                open.toggle()
            }
        } label: {
            menuTriggerLabel
        }
        .buttonStyle(.plain)
        .anchoredPanel(isPresented: $open, placement: placement) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if session.savedSets.isEmpty {
                        MenuNote("No saved playlists yet. Add tracks to the queue and click this button to save a playlist.")
                            .frame(width: 360, alignment: .leading)
                    } else {
                        ForEach(session.savedSets) { set in
                            SavedSetRow(set: set, session: session, library: library)
                                .frame(width: 380)
                        }
                    }
                }
                .padding(6)
            }
            .frame(minWidth: 210, maxHeight: 420)
            .fixedSize(horizontal: false, vertical: true)
        }
        .fixedSize()
        .onHover { hover = $0 }
        .help(triggerHelp)
        .task { session.refreshSavedSets(library: library) }
    }

    private var triggerHelp: String {
        if justSaved { return "Playlist saved. Click again to view saved playlists" }
        if shouldSaveOnClick { return "Save current playlist (click again to view saved playlists)" }
        return "Saved playlists: click to load, double-click title to rename, × to delete"
    }

    @ViewBuilder private var menuTriggerLabel: some View {
        if showsTitle {
            HStack(spacing: 8) {
                Image(systemName: "clock.arrow.circlepath").font(.system(size: 11.5)).foregroundStyle(palette.accent)
                Text(session.savedSets.isEmpty
                     ? "Saved sets (0)"
                     : "Saved sets (\(session.savedSets.count)) · \(session.savedSets[0].name)")
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .bold)).foregroundStyle(palette.muted)
            }
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 12)
            .frame(width: 340, height: 30)
            .background(hover ? palette.hairline.opacity(0.7) : palette.element, in: RoundedRectangle(cornerRadius: 7))
            .foregroundStyle(palette.foreground)
        } else {
            let icon = justSaved ? "checkmark" : (shouldSaveOnClick ? "square.and.arrow.down" : "clock.arrow.circlepath")
            let tint = (justSaved || shouldSaveOnClick) ? palette.green : palette.secondary
            Image(systemName: icon)
                .font(.system(size: 12, weight: justSaved ? .bold : .regular))
                .frame(width: 30, height: 28)
                .background(hover ? palette.element : .clear, in: RoundedRectangle(cornerRadius: 7))
                .foregroundStyle(tint)
        }
    }
}

/// One row inside `SavedSetsMenu`: click to load, hover (red I-beam) + double-click to edit inline, red `×` to delete.
struct SavedSetRow: View {
    let set: SessionModel.SavedSet
    let session: SessionModel
    let library: LibraryStore
    @Environment(\.palette) private var p
    @Environment(\.dismissPanel) private var dismiss
    @State private var hover = false
    @State private var hoverDelete = false
    @State private var expanded = false

    var body: some View {
        let displayName = SessionModel.clampSavedSetName(set.name)
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: "music.note.list")
                    .font(.system(size: 11))
                    .foregroundStyle(p.accent)
                    .padding(.leading, 4)
                    .onTapGesture { selectSet() }
                InlineEditableLabel(
                    text: displayName,
                    palette: p,
                    isEditable: !session.planning,
                    maxLength: SessionModel.maxSavedSetNameLength,
                    onSelect: selectSet,
                    onCommit: { renamed in session.renameSavedSet(set.id, to: renamed, library: library) }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if session.hasTransport {
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(p.muted)
                }
                deleteButton
            }
            .padding(.horizontal, 6)
            .frame(height: 28)
            .background(hover ? p.selection : .clear, in: RoundedRectangle(cornerRadius: 6))
            .onHover { hover = $0 }
            .opacity(session.planning ? 0.45 : 1)

            if expanded && session.hasTransport {
                transportChoices
            }
        }
    }

    private func selectSet() {
        guard !session.planning else { return }
        if session.hasTransport {
            expanded.toggle()
        } else {
            session.loadSavedSet(set.id, library: library)
            dismiss()
        }
    }

    private var deleteButton: some View {
        Button {
            session.deleteSavedSet(set.id, library: library)
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(p.red)
                .frame(width: 22, height: 22)
                .background(hoverDelete ? p.red.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .onHover { hoverDelete = $0 }
        .help("Delete this saved set")
    }

    private var transportChoices: some View {
        VStack(alignment: .leading, spacing: 2) {
            MenuItem(title: "Queue after current", icon: "text.append") {
                session.queueSavedSetAfter(set.id, library: library)
                expanded = false
            }
            MenuItem(title: "Replace & play now", icon: "play.fill") {
                if session.loadSavedSet(set.id, library: library, replacePlaying: true) { session.play() }
                expanded = false
            }
            MenuItem(title: "Load into designer", icon: "slider.horizontal.3") {
                session.loadSavedSet(set.id, library: library, replacePlaying: false)
                expanded = false
            }
        }
        .padding(.leading, 16)
        .disabled(session.planning)
    }
}
