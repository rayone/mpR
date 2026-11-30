import AppKit
import SwiftUI

/// One workspace, filling its window: Library pane, queue and decks, one transport. No header row.
/// The theme follows the system appearance; there is no picker.
struct RootView: View {
    let library: LibraryStore
    let session: SessionModel
    /// Width of the Library pane. It is one view, not two: sliding the handle wider turns the compact list into the
    /// full table with its toolbar and inspector, and all the way across it covers the queue; 0 hides it.
    /// -1 until the listener first moves the divider. Until then the pane sits at the square stop (cover art 1:1), which depends
    /// on the window and the deck folds, so it cannot be a fixed default.
    @AppStorage("libraryWidth") private var storedLibraryWidth = -1.0
    static let defaultLibraryWidth = 300.0
    /// From this width the Library shows its full toolbar and the inspector.
    static let fullLibraryWidth = 980.0
    /// The queue is laid out at least this wide and clipped, so covering it never gives the Metal view a zero size.
    static let minQueueWidth = 480.0
    /// Deck folds change the queue panel's height, so the square stop follows them.
    @AppStorage("deckNextCollapsed") private var nextCollapsed = false
    @AppStorage("deckOnAirCollapsed") private var onAirCollapsed = false
    @AppStorage("queueVizVisible") private var vizVisible = true
    @AppStorage("queueVizMode") private var vizModeRaw = WaterfallRenderer.Mode.waterfall.rawValue
    @AppStorage("queueCoverVisible") private var coverVisible = true

    /// Stops the divider's chevrons step between, left to right:
    /// 0 (Playlist 100%), first visible Library column width (Playlist 100% − first column),
    /// squareStop (Cover art 100% 1:1 square), and total (Library 100%).
    static func splitStops(total: Double, squareLibraryWidth: Double?, firstColumnWidth: Double = defaultLibraryWidth) -> [Double] {
        var stops: [Double] = [0, total]
        let upperLimit = squareLibraryWidth ?? total
        let firstCol = min(max(firstColumnWidth, 90), total - 60)
        if firstCol > 24, firstCol < upperLimit - 24 { stops.append(firstCol) }
        if let square = squareLibraryWidth, square > 24, square < total - 24 { stops.append(square) }
        return Array(Set(stops)).sorted()
    }
    @Environment(\.palette) private var p

    /// The width the Library pane has now: the listener's, or the square stop on a clean launch (the compact list when there is none).
    static func effectiveLibraryWidth(stored: Double, squareStop: Double?) -> Double {
        stored >= 0 ? stored : (squareStop ?? defaultLibraryWidth)
    }

    static func cycleVisualizerState(visible: Bool, mode: WaterfallRenderer.Mode, forward: Bool) -> (visible: Bool, mode: WaterfallRenderer.Mode) {
        let all = WaterfallRenderer.Mode.allCases
        if !visible { return (true, forward ? (all.first ?? .waterfall) : (all.last ?? .waterfall)) }
        guard let idx = all.firstIndex(of: mode) else { return (true, .waterfall) }
        if forward {
            return idx + 1 < all.count ? (true, all[idx + 1]) : (false, mode)
        }
        return idx > 0 ? (true, all[idx - 1]) : (false, mode)
    }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { g in
                let total = g.size.width, handle = SplitHandle.thickness
                let square = Self.squareLibraryWidth(total: total, height: g.size.height, nextCollapsed: nextCollapsed, onAirCollapsed: onAirCollapsed)
                let libraryWidth = Self.effectiveLibraryWidth(stored: storedLibraryWidth, squareStop: square)
                let widthBinding = Binding(get: { min(libraryWidth, total) }, set: { storedLibraryWidth = $0 })
                let stops = Self.splitStops(total: total, squareLibraryWidth: square, firstColumnWidth: session.libraryFirstColumnWidth)
                // Both panes stay mounted at every width: hiding the Library keeps its selection, search and filters,
                // and covering the queue does not tear down the visualizer or the Auto DJ sheet.
                let libraryW = min(max(libraryWidth, 0), total - handle)
                let queueW = max(total - libraryW - handle, 0)
                HStack(spacing: 0) {
                    LibraryView(library: library, session: session, compact: libraryW < Self.fullLibraryWidth)
                        .frame(width: libraryW)
                        .opacity(libraryW > 0 ? 1 : 0).allowsHitTesting(libraryW > 0)
                        .zIndex(1)     // the filter panel opens over the queue
                    SplitHandle(width: widthBinding, total: total, stops: stops)
                        .zIndex(2)
                    MixWorkspace(library: library, session: session, titleInset: libraryW < 80 ? 70 : 0)
                        .frame(width: max(queueW, Self.minQueueWidth), alignment: .leading)
                        .frame(width: queueW, alignment: .leading)
                        .clipped().allowsHitTesting(queueW > 0)
                }
            }
            Hairline()
            NowPlayingBar(session: session, library: library)
                .onChange(of: session.playing) { _, _ in session.refreshEnergy(library: library) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea(.container, edges: .top)   // the title-bar row holds the Library header and the queue header
        .background(p.canvas)
        .background(WindowFiller(hasLibrarySelection: { session.hasLibrarySelection },
                                 isDesignerOpen: { session.isDesignerOpen }) { action in
            handleShortcut(action)
        })
        .panelHost()
        // Every library folder with autoRescanOnLaunch is checked on launch: unchanged complete files stay fast, while
        // newly found, unanalysed, previously failed, or missing-metric recordings are queued when analyzeR is installed.
        .task {
            for l in library.libraries where l.autoRescanOnLaunch { library.rescan(l.id) }
            library.analyzeMissingIfInstalled()
        }
        // "Show in Library" must be seen: a hidden or very narrow Library opens to its default width.
        .onChange(of: session.revealRequest) { _, _ in
            if storedLibraryWidth >= 0, storedLibraryWidth < Self.defaultLibraryWidth { storedLibraryWidth = Self.defaultLibraryWidth }
        }
        // Unified modern first-use confirmation splash for any plugin (analyzeR, planR, streamR, Pedalboard, SongBench).
        // Registered after child modalPopups so if triggered from inside Set Designer it layers cleanly on top of it.
        .pluginSetupOverlay(library: library)
        .modalPopupHost()
    }

    private func handleShortcut(_ action: TransportShortcut) {
        switch action {
        case .togglePlayPause:
            if session.canTogglePlayback { session.toggle() }
        case .scanTimeline(let delta):
            session.scanTimeline(by: delta)
        case .stepQueue(let forward):
            session.stepQueue(forward: forward)
        case .cycleVisualizer(let forward):
            let current = WaterfallRenderer.Mode(rawValue: vizModeRaw) ?? .waterfall
            let next = Self.cycleVisualizerState(visible: vizVisible, mode: current, forward: forward)
            vizVisible = next.visible
            vizModeRaw = next.mode.rawValue
        case .focusSearch:
            if storedLibraryWidth == 0 { storedLibraryWidth = Self.defaultLibraryWidth }
            session.focusLibrarySearch()
        case .revealOnAir:
            if let asset = session.deck(0)?.asset { session.revealInLibrary(asset.id) }
            else { NSSound.beep() }
        case .openInFinder:
            session.requestOpenInFinder()
        case .toggleDesigner:
            if session.isDesignerOpen { session.isDesignerOpen = false }
            else if library.plugins.isCapabilityActive("dj.interpret") { session.isDesignerOpen = true }
            else { library.promptPlanR { session.isDesignerOpen = true } }
        case .toggleCoverArt:
            coverVisible.toggle()
        }
    }

    /// The Library width at which the queue panel is exactly as wide as it is tall, or nil when that panel would be narrower
    /// than the queue is laid out (`minQueueWidth`) or the Library would be no wider than the compact list. `height` is the
    /// workspace's height, the area above the transport bar.
    static func squareLibraryWidth(total: Double, height: Double, nextCollapsed: Bool, onAirCollapsed: Bool) -> Double? {
        let panelHeight = MixWorkspace.queueSectionHeight(inHeight: CGFloat(height), nextCollapsed: nextCollapsed, onAirCollapsed: onAirCollapsed)
        let queueWidth = Double(panelHeight + 2 * MixWorkspace.padding)
        let library = total - SplitHandle.thickness - queueWidth
        return queueWidth >= minQueueWidth && library > defaultLibraryWidth ? library : nil
    }
}

enum TransportShortcut: Equatable, Sendable {
    case togglePlayPause
    case scanTimeline(Double)
    case stepQueue(forward: Bool)
    case cycleVisualizer(forward: Bool)
    case focusSearch
    case revealOnAir
    case openInFinder
    case toggleDesigner
    case toggleCoverArt
}

/// Fill the screen's usable frame once and handle transport keyboard shortcuts; the app has a single Window scene.
struct WindowFiller: NSViewRepresentable {
    var hasLibrarySelection: () -> Bool = { false }
    var isDesignerOpen: () -> Bool = { false }
    var onShortcut: (TransportShortcut) -> Void = { _ in }

    @MainActor
    static func shortcut(for event: NSEvent, window: NSWindow?, hasLibrarySelection: Bool, isDesignerOpen: Bool = false) -> TransportShortcut? {
        guard let win = window, event.window === win,
              (!NSApp.isActive || win.isKeyWindow),
              win.attachedSheet == nil,
              !ThemedContextMenu.isOpen else { return nil }
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if event.keyCode == 2, mods == .command, !event.isARepeat, (isDesignerOpen || !ModalPopup.isOpen) {
            return .toggleDesigner
        }
        guard !ModalPopup.isOpen else { return nil }
        if event.keyCode == 3, mods == .command, !event.isARepeat { return .focusSearch }
        guard !(win.firstResponder is NSText), !(win.firstResponder is NSTextField) else { return nil }
        switch event.keyCode {
        case 49:
            guard !event.isARepeat, mods.isEmpty else { return nil }
            return .togglePlayPause
        case 123, 124:
            guard mods.isEmpty || mods == .shift else { return nil }
            let step = mods == .shift ? 30.0 : 5.0
            return .scanTimeline(event.keyCode == 124 ? step : -step)
        case 125, 126:
            guard !event.isARepeat, mods.isEmpty, !hasLibrarySelection, !(win.firstResponder is NSTableView) else { return nil }
            return .stepQueue(forward: event.keyCode == 125)
        case 9:
            guard !event.isARepeat, mods == .command || mods == [.command, .shift] else { return nil }
            return .cycleVisualizer(forward: !mods.contains(.shift))
        case 37:
            guard !event.isARepeat, mods == .command else { return nil }
            return .revealOnAir
        case 31:
            guard !event.isARepeat, mods == .command else { return nil }
            return .openInFinder
        case 34:
            guard !event.isARepeat, mods == .command else { return nil }
            return .toggleCoverArt
        default:
            return nil
        }
    }

    @MainActor
    static func shouldTogglePlayback(event: NSEvent, window: NSWindow?) -> Bool {
        shortcut(for: event, window: window, hasLibrarySelection: false) == .togglePlayPause
    }

    final class View: NSView {
        var hasLibrarySelection: () -> Bool = { false }
        var isDesignerOpen: () -> Bool = { false }
        var onShortcut: (TransportShortcut) -> Void = { _ in }
        private var configured = false
        private nonisolated(unsafe) var keyMonitor: Any?

        deinit {
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor); self.keyMonitor = nil }
            guard let window else { return }
            if !configured {
                configured = true
                window.title = "mpR"
                window.titlebarAppearsTransparent = true
                if let screen = window.screen ?? NSScreen.main { window.setFrame(screen.visibleFrame, display: true) }
            }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                nonisolated(unsafe) let ev = event
                let drop = MainActor.assumeIsolated {
                    guard let self,
                          let action = WindowFiller.shortcut(for: ev, window: self.window,
                                                             hasLibrarySelection: self.hasLibrarySelection(),
                                                             isDesignerOpen: self.isDesignerOpen())
                    else { return false }
                    self.onShortcut(action)
                    return true
                }
                return drop ? nil : event
            }
        }
    }

    func makeNSView(context: Context) -> View {
        let view = View()
        view.hasLibrarySelection = hasLibrarySelection
        view.isDesignerOpen = isDesignerOpen
        view.onShortcut = onShortcut
        return view
    }

    func updateNSView(_ nsView: View, context: Context) {
        nsView.hasLibrarySelection = hasLibrarySelection
        nsView.isDesignerOpen = isDesignerOpen
        nsView.onShortcut = onShortcut
    }
}

/// Clears Library selection and resigns table/text focus when clicking anywhere in the bottom transport bar.
private struct BottomBarFocusTarget: NSViewRepresentable {
    var onClick: () -> Void

    final class View: NSView {
        var onClick: () -> Void = {}
        private nonisolated(unsafe) var mouseMonitor: Any?

        deinit {
            if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor); self.mouseMonitor = nil }
            guard window != nil else { return }
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                nonisolated(unsafe) let ev = event
                MainActor.assumeIsolated { self?.handleClick(ev) }
                return event
            }
        }

        private func handleClick(_ event: NSEvent) {
            guard let win = window, event.window === win,
                  (!NSApp.isActive || win.isKeyWindow),
                  win.attachedSheet == nil,
                  !ModalPopup.isOpen,
                  !ThemedContextMenu.isOpen else { return }
            let local = convert(event.locationInWindow, from: nil)
            guard bounds.contains(local) else { return }
            onClick()
            if win.firstResponder is NSTableView || win.firstResponder is NSText {
                win.makeFirstResponder(nil)
            }
        }
    }

    func makeNSView(context: Context) -> View {
        let view = View()
        view.onClick = onClick
        return view
    }

    func updateNSView(_ nsView: View, context: Context) {
        nsView.onClick = onClick
    }
}

/// The single transport: back and forward walk the play queue.
struct NowPlayingBar: View {
    let session: SessionModel
    let library: LibraryStore
    @Environment(\.palette) private var p
    @State private var outputs = false
    @State private var plugins = false
    @State private var showVolume = false

    var body: some View {
        let ready = session.deck(0)
        HStack(spacing: 12) {
            IconButton(system: "backward.end.fill", size: 15, help: "Previous track (restarts after 3 s; click bar + ↑)") { session.previous() }
                .disabled(!session.canGoPrevious)
            Button { session.toggle() } label: {
                Image(systemName: session.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 17, weight: .bold))
                    .frame(width: 42, height: 42).foregroundStyle(p.canvas).background(session.isPlaying ? p.orange : p.green, in: Circle())
            }.buttonStyle(.plain)
                .disabled(!session.canTogglePlayback)
                .help(session.isPlaying ? "Pause (Space)" : "Play (Space)")
            IconButton(system: "forward.end.fill", size: 15, help: "Next track in the queue (click bar + ↓)") { session.skip() }.disabled(!session.canGoNext)
            IconButton(system: "stop.fill", size: 12, help: "Stop") { session.stop() }.foregroundStyle(p.red).disabled(!session.hasTransport)
            NowPlayingStatusView(session: session, library: library)
            // A set of several tracks scrubs the whole set, with a tick in each track's colour where it starts.
            // A single track (or a single file from the library) scrubs just that track.
            NowPlayingTimelineView(session: session, ready: ready, onAir: ready.flatMap { $0.live ? $0 : nil })
            PlayerRating(library: library, asset: ready.flatMap { $0.live ? $0.asset : nil })
            volumeButton
            effectButton
            castButton
        }
        .padding(.horizontal, 16).frame(height: 66).background(p.panel)
        .background(BottomBarFocusTarget { session.clearLibrarySelection() })
    }

    private var volumeButton: some View {
        Button { showVolume.toggle() } label: {
            Image(systemName: session.localVolume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: 13)).frame(width: 30, height: 30)
        }.buttonStyle(.plain).help("Local volume")
            .anchoredPanel(isPresented: $showVolume, placement: .aboveCenter) {
                VStack(spacing: 8) {
                    Text("\(Int((session.localVolume * 100).rounded()))%").monospacedDigit()
                    ThemedSlider(value: Binding(get: { Double(session.localVolume) }, set: { session.localVolume = Float($0) }))
                        .frame(width: 120).rotationEffect(.degrees(-90)).frame(width: 30, height: 120)
                        .accessibilityLabel("Local volume")
                        .accessibilityValue("\(Int((session.localVolume * 100).rounded())) percent")
                        .accessibilityAdjustableAction { direction in
                            switch direction {
                            case .increment: session.localVolume = min(1, session.localVolume + 0.05)
                            case .decrement: session.localVolume = max(0, session.localVolume - 0.05)
                            @unknown default: break
                            }
                        }
                }.padding(14)
            }
    }

    private var effectButton: some View {
        // Plug-in: one live effect on the whole mix. Green while active, neutral foreground otherwise (`Palette.toggleColor`).
        let effectOn = session.plugins.info != nil && !session.plugins.bypassed
        return Button { plugins.toggle(); outputs = false } label: {
            Image(systemName: "puzzlepiece.extension").font(.system(size: 15, weight: .medium))
                .frame(width: 34, height: 30)
                .foregroundStyle(p.toggleColor(effectOn))
                .background(p.element, in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.plain)
            .help(session.plugins.info.map { "Plug-in: \($0.name)" + (session.plugins.bypassed ? " (bypassed)" : "") } ?? "Plug-in: put an Audio Unit effect on the whole mix (a VST3 runs through its Audio Unit twin)")
            .anchoredPanel(isPresented: $plugins, placement: .aboveTrailing, dimBackground: true) { PluginPanel(session: session, library: library) }
    }

    private var castButton: some View {
        // Cast is an icon so the timeline gets the room. Green while a receiver is playing, neutral foreground otherwise.
        Button { outputs.toggle(); plugins = false } label: {
            Image(systemName: "airplay.audio").font(.system(size: 15, weight: .medium))
                .frame(width: 34, height: 30)
                .foregroundStyle(p.toggleColor(session.output.isRouting))
                .background(p.element, in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.plain)
            .help(session.output.isRouting ? "Casting to \(session.output.activeName ?? "a receiver"). Click to change." : "Cast / Stream to AirPlay, DLNA, Google Cast or HEOS receivers")
            .anchoredPanel(isPresented: $outputs, placement: .aboveTrailing, dimBackground: true) { OutputPanel(session: session, library: library) }
    }
}

/// Isolates the 20 Hz `session.position` reads so `NowPlayingBar` buttons and menus stay idle while playing.
private struct NowPlayingTimelineView: View {
    let session: SessionModel
    let ready: SessionModel.DeckInfo?
    let onAir: SessionModel.DeckInfo?
    @Environment(\.palette) private var p

    var body: some View {
        let timeline = session.setTimeline
        let activeDeck = onAir ?? ready
        let value = timeline != nil ? session.position : (activeDeck?.elapsed ?? session.position)
        let total = timeline != nil ? session.playingTotal : (activeDeck?.asset.duration ?? session.playingTotal)
        let marks = (timeline ?? []).map { m in
            ScrubBar.Mark(position: m.start, color: p.trackColor(m.index), label: "Track \(m.index + 1) · \(session.queue[m.index].asset.name) · \(formatTime(m.start))")
        }
        Text(formatTime(value)).font(.system(size: 11).monospacedDigit()).foregroundStyle(session.hasTransport ? p.color(.onAir) : p.secondary)
        ScrubBar(value: value, total: total, tint: p.trackColor(ready?.index), marks: marks, energy: session.playingEnergy) { s in
            if !session.hasTransport { session.seekReady(toSeconds: s) }
            else if timeline != nil || onAir == nil { session.seek(toSeconds: s) }
            else { session.seekInCurrent(s) }
        }
        Text(formatTime(total)).font(.system(size: 11).monospacedDigit()).foregroundStyle(p.secondary)
    }
}
/// The listener's rating: 0.0 to 10.0 in steps of 0.1, or none (shown as a dash). It is separate from the SongBench score. For an MP3
/// it is also written into the file (a POPM frame) and read back from it when the library scans; see `LibraryStore.setUserRating`
/// and `LibraryStore.syncRatingsFromFiles`.
private struct PlayerRating: View {
    let library: LibraryStore
    let asset: Asset?
    @Environment(\.palette) private var p
    /// The saved rating. nil is none. 0.0 is a real score, so every test below is `== nil`, never "is it zero".
    @State private var rating: Double?
    /// The value under the thumb while it is being dragged. Nothing is saved until the drag ends, because every save also writes the file.
    @State private var draft: Double?
    @State private var editable = false
    @State private var open = false

    private var shown: Double? { draft ?? rating }

    var body: some View {
        Button { open.toggle() } label: {
            Image(systemName: rating == nil ? "star" : "star.fill")
                .font(.system(size: 13))
                .foregroundStyle(rating == nil ? p.secondary : p.yellow)
                .frame(width: 30, height: 30)
        }.buttonStyle(.plain)
            .help(rating.map { String(format: "Your rating %.1f of 10", $0) } ?? "Your rating, 0–10")
            .accessibilityLabel("Your rating")
            .accessibilityValue(rating.map { String(format: "%.1f out of 10", $0) } ?? "Not rated")
            .disabled(!editable)
            .anchoredPanel(isPresented: $open, placement: .aboveCenter) {
                VStack(spacing: 8) {
                    Text(Tech.ratingLabel(shown))
                        .font(.system(size: 11).monospacedDigit()).foregroundStyle(shown == nil ? p.muted : p.yellow)
                    ThemedSlider(value: Binding(
                        get: { (shown ?? 0) / 10 },
                        set: { draft = Double(Int(($0 * 100).rounded())) / 10 }          // whole tenths: 0.0, 0.1 ... 10.0
                    ), tint: p.yellow, onEnd: { if let value = draft { draft = nil; commit(value) } })
                        .frame(width: 120).rotationEffect(.degrees(-90)).frame(width: 30, height: 120)
                        .accessibilityLabel("Your rating")
                        .accessibilityValue(shown.map { String(format: "%.1f out of 10", $0) } ?? "Not rated")
                        .accessibilityAdjustableAction { direction in
                            switch direction {
                            case .increment: step(1)
                            case .decrement: step(-1)
                            @unknown default: break
                            }
                        }
                    Button { commit(nil) } label: { Image(systemName: "xmark.circle").foregroundStyle(p.muted) }
                        .buttonStyle(.plain).disabled(rating == nil)
                        .help("Clear your rating").accessibilityLabel("Clear your rating")
                }.padding(14)
            }
            // Keyed on the stored rating as well as the track, so a rating read from the file after the track loaded reaches the star.
            .task(id: "\(asset?.audioRevision ?? "")|\(library.assets.first { $0.id == asset?.id }?.tech?.ratingScore.map { String($0) } ?? "none")") {
                draft = nil
                guard let asset, let current = library.assets.first(where: { $0.id == asset.id && $0.audioRevision == asset.audioRevision }),
                      let tech = current.tech else {
                    rating = nil; editable = false
                    return
                }
                rating = tech.ratingScore
                editable = true
            }
    }

    /// One tenth up or down from the saved rating, in whole tenths so 5.3 + 0.1 is exactly 5.4.
    private func step(_ direction: Int) {
        guard rating != nil || direction > 0 else { return }
        let current = Tech.ratingTenths(rating) ?? 0
        let next = min(max(current + direction, 0), 100)
        if next != current || rating == nil { commit(Double(next) / 10) }
    }

    private func commit(_ value: Double?) {
        guard let asset, library.setUserRating(value, assetID: asset.id, revision: asset.audioRevision) else { return }
        rating = value
    }
}
