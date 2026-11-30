import SwiftUI

/// Single source of truth for rotating Queue tips and the searchable `Help ▸ mpR Help` guide window.
enum HelpGuide {
    struct Item: Identifiable, Sendable {
        let id: String
        let title: String
        var shortcut: String? = nil
        let detail: String
    }

    struct Section: Identifiable, Sendable {
        let id: String
        let title: String
        let icon: String
        let items: [Item]
    }

    static var sections: [Section] {
        [
            Section(id: "playback", title: "Playback & Transport", icon: "play.circle", items: [
                Item(id: "space", title: "Play or pause", shortcut: "Space", detail: "Starts, pauses, or resumes playback anywhere outside a text box or dialog."),
                Item(id: "skip", title: "Previous, Next & Stop", shortcut: "↑ · ↓", detail: "Click the bottom transport bar to clear Library selection, then press ↑/↓ to move Backward/Forward through queued tracks (or use the transport buttons)."),
                Item(id: "scrub", title: "Scan or scrub the timeline", shortcut: "← · → · ⇧← · ⇧→", detail: "Press ←/→ (±5 s) or ⇧←/⇧→ (±30 s) anywhere outside text boxes, or drag the timeline bar and energy curve to seek."),
                Item(id: "status-readout", title: "Dynamic transport status", detail: "The 2-line center transport readout displays active crossfade transitions and Camelot pairs, segue countdowns, session deadlines, Cast latency, active FX, SongBench progress, and pinned mute, underrun, or error alerts."),
                Item(id: "audition", title: "Audition without queueing", detail: "Double-click a recording's name in the Library to play it immediately without adding it to the queue."),
                Item(id: "rate", title: "Rate the On Air track", detail: "Click the stars beside the volume button to rate what is playing; ratings also sync with MP3 file tags."),
                Item(id: "volume-cast", title: "Volume & Cast / Stream", detail: "Click the speaker icon for local volume (scroll wheel works too), or AirPlay icon for streamR receivers."),
                Item(id: "effects", title: "Effects (Audio Unit & Pedalboard)", detail: "Click the puzzle-piece icon to insert a live macOS Audio Unit effect or inspect a VST3 with Spotify Pedalboard.")
            ]),
            Section(id: "queue", title: "Queue & Auto DJ", icon: "music.note.list", items: [
                Item(id: "quick-queue", title: "Quick-add one track", detail: "Click the first column in the Library (green hand pointer) to toggle a track in or out of the queue."),
                Item(id: "batch-queue", title: "Queue selected tracks", shortcut: "Return", detail: "Select one or more analysed tracks with ⇧ or ⌘ and press Return (or click the queue button)."),
                Item(id: "reorder", title: "Reorder queued tracks", detail: "Drag any queued track by its left colour bar to move it up or down in the playlist."),
                Item(id: "remove-deck", title: "Remove from Queue or On Air", detail: "Click × on any queued track, Next deck, or On Air deck (removing or trashing a playing On Air track while queued tracks remain advances directly to the next track)."),
                Item(id: "saved-sets", title: "Save & load playlists", detail: "Click the Sets clock button: saves the current queue when items are queued, or opens previously saved sets."),
                Item(id: "ai-set", title: "Build a timed AI set", shortcut: "⌘D · ⌘↩", detail: "Press ⌘D to open or close \(AppNames.setBuilder) (planR), describe your mix, and press ⌘↩ to build or rebuild harmonic transitions to a prompt or end time."),
                Item(id: "view-toggles", title: "Visualizer, Cover Art & Queue toggles", shortcut: "⌥⌘1 · ⌘I · ⌥⌘3", detail: "Toggle the visualizer (⌥⌘1), cover art backdrop (⌘I), and queue list (⌥⌘3) from the Queue header or View menu."),
                Item(id: "viz-mode", title: "Cycle & navigate 3D visualizers", shortcut: "⌘V · ⇧⌘V", detail: "Cycle forward or backward through 3D Waterfall, Orbital Tunnel, 3D EQ Towers, 3D Stereo Phase (translucent membrane sphere & gimbal rings), 3D Harmonic Aurora, Mirrored Horizon, Lava-Lamp Spectrum + History, and Off. In 3D modes: drag to orbit, ⇧-drag or right-drag to pan, scroll or pinch to zoom, and double-click to reset.")
            ]),
            Section(id: "library", title: "Library & Editing", icon: "books.vertical", items: [
                Item(id: "search-focus", title: "Focus Library search", shortcut: "⌘F", detail: "Jumps directly to the Library search field (revealing the Library if collapsed)."),
                Item(id: "reveal-finder", title: "Show On Air or open in Finder", shortcut: "⌘L · ⌘O", detail: "Press ⌘L to jump to the On Air track in the Library, or ⌘O to reveal selected (or On Air) files in Finder."),
                Item(id: "new-lib", title: "Create, switch & edit libraries", detail: "Open the Library menu at top-left to switch libraries, click New library… (+) with folders & metadata, or Edit library…."),
                Item(id: "add-drop", title: "Add folders in place", detail: "Use Add files or folders… in the Library menu or drag folders straight onto the Library table; files stay where they live."),
                Item(id: "inline-edit", title: "Edit cells inline", detail: "Double-click editable cells (where the red I-beam appears) to place the caret right where you clicked; edit multiple selected rows via right-click."),
                Item(id: "remove-trash", title: "Remove or Trash recordings", shortcut: "⌫", detail: "Press Backspace or Delete to remove selected rows from the Library without touching disk; right-click for Send to Trash… or Clean up…."),
                Item(id: "filters", title: "Filter by audio & tags", shortcut: "⇧⌘F · ⇧⌘⌫", detail: "Open Filters with ⇧⌘F or clear every filter with ⇧⌘⌫. Supports numeric ranges like 120..128, >=4, or clicking column headers."),
                Item(id: "grouping", title: "Group & 1-click queue", detail: "Use Group in the toolbar (or right-click a column header) to bucket tracks into tiers and queue an entire section at once."),
                Item(id: "columns-split", title: "Columns, Inspector & 4-stop divider", detail: "Toggle columns or reset order from the Columns icon, toggle the right Inspector, or use the centre divider < / > buttons (Full Library · 1:1 Cover Art · 1-column Library + Playlist · Full Playlist).")
            ]),
            Section(id: "plugins", title: "Help, Navigation & Optional Plugins", icon: "gearshape", items: [
                Item(id: "help-esc", title: "Open Help & dismiss popups", shortcut: "⌘? · Esc", detail: "Open this searchable mpR Help guide anytime with ⌘?; press Esc to close open panels, menus, or modal sheets."),
                Item(id: "settings", title: "Manage offline plugins", shortcut: "⌘,", detail: "Open mpR ▸ Settings to install, update, or remove analyzeR, planR, streamR, Pedalboard, and SongBench.")
            ])
        ]
    }

    static var queueTips: [String] {
        [
            "Press Space anywhere to play or pause; use ←/→ (⇧ for 30 s) to scan the timeline.",
            "Click the bottom bar to clear Library selection, then press ↑/↓ to move Back/Forward in the queue.",
            "Click the first column in the Library to add a recording to the queue.",
            "Double-click a recording name to play it without adding it to the queue.",
            "Select recordings with ⇧ or ⌘, then press Return to queue them.",
            "Drag the left colour handle on a queued track to reorder the playlist.",
            "Double-click an editable Library cell to edit inline, or right-click to batch edit.",
            "Open Filters with ⇧⌘F (clear all with ⇧⌘⌫); try ranges like 120..128 or >=4.",
            "Use Group in the Library toolbar to queue whole tempo or energy sections in one click.",
            "Open the Library menu to create libraries (+), browse folders, or switch collections.",
            "Click the Sets icon to save the current queue or reload a previous playlist.",
            "Press ⌘D for \(AppNames.setBuilder) and ⌘↩ to build a timed harmonic mix from your library.",
            "Use View (⌥⌘1 / ⌘I / ⌥⌘3) to toggle the Visualizer, Cover Art, and Queue list.",
            "Press ⌘V (or ⇧⌘V) outside text boxes to cycle through 7 Metal visualizers and Off.",
            "Use ⌘F to search, ⌘L to reveal On Air in Library, ⌘O for Finder, and ⌘D for \(AppNames.setBuilder).",
            "Use the < / > divider buttons to step between Full Library, 1:1 Cover Art, and Full Playlist.",
            "Drag the timeline to seek through the mix, or use the speaker & Cast icons for output.",
            "Press ⌘? anytime for mpR Help (and Esc to dismiss any open panel or sheet)."
        ]
    }
}

/// Searchable offline manual opened from Help ▸ mpR Help (⌘?).
struct HelpView: View {
    @State private var query = ""
    @Environment(\.palette) private var p

    private var filteredSections: [HelpGuide.Section] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return HelpGuide.sections }
        return HelpGuide.sections.compactMap { section in
            if section.title.lowercased().contains(needle) { return section }
            let matched = section.items.filter {
                $0.title.lowercased().contains(needle)
                    || $0.detail.lowercased().contains(needle)
                    || ($0.shortcut?.lowercased().contains(needle) ?? false)
            }
            return matched.isEmpty ? nil : HelpGuide.Section(id: section.id, title: section.title, icon: section.icon, items: matched)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar
            Hairline()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if filteredSections.isEmpty {
                        Text("No help topics match “\(query)”.").font(.system(size: 13)).foregroundStyle(p.muted).padding(.top, 12)
                    } else {
                        ForEach(filteredSections) { sectionCard($0) }
                    }
                }.padding(20)
            }
        }
        .frame(minWidth: 560, idealWidth: 640, minHeight: 460, idealHeight: 620)
        .background(p.canvas).foregroundStyle(p.foreground)
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("mpR Help").font(.system(size: 18, weight: .semibold))
                Text("Keyboard shortcuts, library workflow, queue controls, and audio plugins.")
                    .font(.system(size: 12)).foregroundStyle(p.secondary)
            }
            Spacer(minLength: 12)
            SearchField(text: $query, prompt: "Search help").frame(width: 220)
        }.padding(18)
    }

    private func sectionCard(_ section: HelpGuide.Section) -> some View {
        Card(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 7) {
                    Image(systemName: section.icon).font(.system(size: 11, weight: .semibold)).foregroundStyle(p.accent)
                    SectionLabel(section.title)
                }
                ForEach(section.items) { itemRow($0) }
            }
        }
    }

    private func itemRow(_ item: HelpGuide.Item) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(item.title).font(.system(size: 12.5, weight: .semibold))
                if let shortcut = item.shortcut {
                    Text(shortcut).font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(p.accent).padding(.horizontal, 7).padding(.vertical, 2)
                        .background(p.element, in: RoundedRectangle(cornerRadius: 5))
                }
            }
            Text(item.detail).font(.system(size: 12)).foregroundStyle(p.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
