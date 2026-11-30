import SwiftUI

/// The playlist falls into the player: queued tracks sit over the live waterfall with the soonest at the
/// bottom, directly above the Next deck, which hands off into On Air. Everything is full width.
struct MixWorkspace: View {
    let library: LibraryStore
    let session: SessionModel
    /// Extra space before the queue header when the Library is hidden, so it clears the window's traffic lights.
    var titleInset: CGFloat = 0
    @Environment(\.palette) private var p
    /// Shows or hides the list of tracks after Next. The waterfall and the decks stay.
    @AppStorage("queueListVisible") private var listVisible = true
    /// Shows or hides the live visualizer behind the queue. Hidden, the view is not drawn at all.
    @AppStorage("queueVizVisible") private var vizVisible = true
    /// Active Metal visualizer animation mode, cycled with V / ⇧V or the View menu.
    @AppStorage("queueVizMode") private var vizModeRaw = WaterfallRenderer.Mode.waterfall.rawValue
    /// Shows or hides the cover art of the song on air, drawn under the waterfall. Independent of the waterfall's own toggle.
    @AppStorage("queueCoverVisible") private var coverVisible = true
    @State private var vizBadgeSerial = 0
    @State private var showVizBadge = false

    private var vizMode: WaterfallRenderer.Mode { WaterfallRenderer.Mode(rawValue: vizModeRaw) ?? .waterfall }
    /// The on-air song's embedded cover, once loaded; nil when it has none.
    @State private var cover: CGImage?
    /// Dark and light 8-stop ramps derived from `cover`, or nil when there is no cover.
    @State private var coverRamps: (dark: [UInt32], light: [UInt32])?
    /// Each deck can shrink to one line so the queue gets the room. Kept across launches.
    @AppStorage("deckNextCollapsed") private var nextCollapsed = false
    @AppStorage("deckOnAirCollapsed") private var onAirCollapsed = false
    @State private var draggingID: UUID?
    @State private var dragStartY: CGFloat = 0
    static var tips: [String] { HelpGuide.queueTips }
    @State private var tipIndex = 0

    var body: some View {
        VStack(spacing: Self.spacing) {
            queueSection.frame(maxHeight: .infinity)
            DeckPanel(slot: 1, info: session.deck(1), library: library, handoff: session.handoffIntoNext(), mark: session.handoff(forSlot: 1),
                      onSeek: { _ in }, onActivate: { session.skip() }, collapsed: $nextCollapsed,
                      onReveal: { if let asset = session.deck(1)?.asset { session.revealInLibrary(asset.id) } },
                      onRemove: { removeDeckTrack(1) }, canRemove: canRemoveDeckTrack(1))
                .frame(height: nextCollapsed ? Self.collapsedDeckHeight : Self.nextDeckHeight)
            DeckPanel(slot: 0, info: session.deck(0), library: library, mark: session.handoff(forSlot: 0),
                      onSeek: { session.seekInCurrent($0) }, onActivate: { session.toggle() }, collapsed: $onAirCollapsed,
                      onReveal: { if let asset = session.deck(0)?.asset { session.revealInLibrary(asset.id) } },
                      onRemove: { removeDeckTrack(0) }, canRemove: canRemoveDeckTrack(0),
                      removeHelp: session.hasTransport ? "Stop playback and remove from queue" : "Remove from queue")
                .frame(height: onAirCollapsed ? Self.collapsedDeckHeight : Self.onAirDeckHeight)
        }
        .padding(Self.padding)
        .modalPopup(isPresented: Binding(get: { session.isDesignerOpen }, set: { session.isDesignerOpen = $0 })) {
            SetDesignerView(session: session, library: library) { session.isDesignerOpen = false }
                .frame(width: 920)
                .frame(minHeight: 460, maxHeight: 720)
        }
    }


    /// The queue entry behind a deck. A recording played straight from the Library has none, and the track now playing
    /// cannot be taken out of the queue.
    private func deckQueueIndex(_ slot: Int) -> Int? {
        guard let index = session.deck(slot)?.index, session.queue.indices.contains(index) else { return nil }
        return index
    }
    private func canRemoveDeckTrack(_ slot: Int) -> Bool {
        if slot == 0 { return session.deck(0) != nil }
        guard let index = deckQueueIndex(slot) else { return false }
        return index != session.queueIndex
    }
    private func removeDeckTrack(_ slot: Int) {
        if slot == 0 { session.removeOnAir(); return }
        if let index = deckQueueIndex(slot) { session.removeQueued(session.queue[index].id) }
    }

    /// Upcoming tracks after Next, soonest at the bottom; played tracks are not repeated here.
    private var upcoming: [(index: Int, item: SessionModel.QueuedRecording)] {
        let start = session.upcomingStart
        guard start < session.queue.count else { return [] }
        return session.queue[start...].enumerated().map { (start + $0.offset, $0.element) }.reversed()
    }


    private var queueSection: some View {
        GeometryReader { g in
            let queued = upcoming
            let layout = QueuePanelLayout.make(height: g.size.height, queuedCount: queued.count, listVisible: listVisible,
                                               tipAllowed: !session.isPlaying && vizVisible)
            ZStack(alignment: .bottom) {
                p.well
                // Layer 1 (bottom): the cover. Layer 2: the spectrum, drawn see-through over it. Layer 3: the queue.
                if coverVisible, let cover {
                    CoverLayer(image: cover, size: g.size, opacity: Self.coverOpacity).transition(.opacity)
                }
                // Receives drags where no row covers it, so the visualizer can be turned like a 3D object.
                if vizVisible {
                    MetalVisualizer(analyzer: session.analyzer, palette: p, mode: vizMode, camera: .low, peak: true, decay: 0.8, playing: session.isPlaying,
                                    seeThrough: coverVisible && cover != nil,
                                    rampHex: (coverVisible && cover != nil) ? (p.isDark ? coverRamps?.dark : coverRamps?.light) : nil)
                    LinearGradient(colors: [p.well.opacity(0.85), .clear], startPoint: .top, endPoint: .init(x: 0.5, y: 0.22)).allowsHitTesting(false)
                }
                VStack(alignment: .leading, spacing: 6) {
                    header.padding(.leading, titleInset)
                    if layout.showsTip {
                        Text(Self.tips[tipIndex]).font(.system(size: 13)).foregroundStyle(p.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.horizontal, 18)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .clipped()
                            .allowsHitTesting(false)
                    } else {
                        Spacer(minLength: 0)
                    }
                    if layout.showsRows {
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(spacing: 1) {
                                    ForEach(queued, id: \.item.id) { index, item in row(index, item, queued: queued).id(item.id) }
                                }
                                .coordinateSpace(name: "queueList")
                            }
                            .defaultScrollAnchor(.bottom)
                            .frame(height: layout.rowsHeight)
                            .onChange(of: session.queueIndex) { _, _ in if let last = queued.last { withAnimation { proxy.scrollTo(last.item.id, anchor: .bottom) } } }
                        }
                    }
                }.padding(.horizontal, 14).padding(.vertical, 10)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(p.hairline.opacity(0.6), lineWidth: 1))
        .overlay(alignment: .topTrailing) {
            if showVizBadge {
                HStack(spacing: 6) {
                    Image(systemName: "waveform.path.ecg").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(p.accent)
                    Text(vizVisible ? vizMode.rawValue : "Visualizer Off").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(p.foreground)
                    Text("⌘V").font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundStyle(p.muted)
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(p.panel.opacity(0.9), in: Capsule())
                .overlay(Capsule().stroke(p.hairline.opacity(0.7), lineWidth: 1))
                .padding(.top, 44).padding(.trailing, 14)
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.25), value: showVizBadge)
        .onChange(of: vizModeRaw) { _, _ in vizBadgeSerial += 1 }
        .onChange(of: vizVisible) { _, _ in vizBadgeSerial += 1 }
        .task(id: vizBadgeSerial) {
            guard vizBadgeSerial > 0 else { return }
            showVizBadge = true
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            if !Task.isCancelled { showVizBadge = false }
        }
        .animation(.easeOut(duration: 0.35), value: session.queueIndex)
        .task(id: session.isPlaying || !vizVisible) {
            guard !session.isPlaying, vizVisible else { return }
            tipIndex = Int.random(in: 0..<Self.tips.count)
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(QueuePanelLayout.tipSeconds)) } catch { return }
                guard !Task.isCancelled else { return }
                tipIndex = QueuePanelLayout.nextTip(after: tipIndex, count: Self.tips.count, roll: Int.random(in: 0..<(Self.tips.count - 1)))
            }
        }
        // The cover follows the song on air while music plays; when nothing plays it follows the recording selected in the Library
        // (`CoverChoice`). A recording without a picture shows none, and a change fades the old picture out.
        .task(id: CoverChoice.loadKey(coverAsset)) {
            guard let asset = coverAsset, let path = asset.playablePath else { cover = nil; coverRamps = nil; return }
            let loaded = await CoverArt.loadWithPalette(url: URL(fileURLWithPath: path), revision: asset.audioRevision, modified: asset.modified)
            guard !Task.isCancelled else { return }
            coverRamps = loaded.map { ($0.darkRamp, $0.lightRamp) }
            withAnimation(.easeInOut(duration: 0.4)) { cover = loaded?.image }
        }
    }

    /// The recording whose cover is drawn now.
    private var coverAsset: Asset? {
        let selected = session.librarySelectionID.flatMap { library.asset(for: $0) }
        return CoverChoice.asset(isPlaying: session.isPlaying, onAir: session.deck(0)?.asset, selected: selected)
    }

    /// How much of the cover shows through. Low enough that the waterfall and the queue rows stay legible over it.
    private static let coverOpacity = 0.55
    /// A deck folded to one line: its header row and a little padding.
    static let collapsedDeckHeight: CGFloat = 38
    static let nextDeckHeight: CGFloat = 92
    static let onAirDeckHeight: CGFloat = 118
    /// Space around the stack and between its parts. The queue panel's height follows from them (see `queueSectionHeight`).
    static let padding: CGFloat = 10
    static let spacing: CGFloat = 8

    /// The height of the queue panel in a workspace `height` points tall, whatever state the two decks are in. The panel is
    /// what is left after the padding, the two gaps and the two decks. A cover is shown at exactly 1:1 when the panel's width
    /// equals this.
    static func queueSectionHeight(inHeight height: CGFloat, nextCollapsed: Bool, onAirCollapsed: Bool) -> CGFloat {
        height - 2 * padding - 2 * spacing
            - (nextCollapsed ? collapsedDeckHeight : nextDeckHeight) - (onAirCollapsed ? collapsedDeckHeight : onAirDeckHeight)
    }


    private var header: some View {
        HStack(spacing: 10) {
            Text("QUEUE").font(.system(size: 11, weight: .heavy)).tracking(1.6).foregroundStyle(p.color(.queued))
            let rest = upcoming.count
            let countText = session.queue.isEmpty ? "empty" : "\(rest) waiting · \(session.queue.count) in set"
            Text(!listVisible && rest > 0 ? "\(countText) · hidden" : countText)
                .font(.system(size: 11)).foregroundStyle(p.secondary)
            if session.hasTransport {
                QueueRemainingLabel(session: session)
            }
            let played = session.queueIndex ?? session.resumeIndex
            if played > 0 { Text("\(min(played, session.queue.count)) played").font(.system(size: 11)).foregroundStyle(p.color(.played)) }
            Spacer()
            IconButton(system: "waveform", size: 12,
                       help: vizVisible ? "Visualizer on. Click to hide the waterfall" : "Visualizer off. Click to show the waterfall") { vizVisible.toggle() }
                .foregroundStyle(p.toggleColor(vizVisible))
            IconButton(system: coverVisible ? "photo.fill" : "photo", size: 12,
                       help: coverVisible ? "Cover art on. Click to hide the cover" : "Cover art off. Click to show the cover") { coverVisible.toggle() }
                .foregroundStyle(p.toggleColor(coverVisible))
            IconButton(system: "list.bullet", size: 12,
                       help: listVisible ? "Queue list shown. Click to hide the queued tracks (the decks stay)" : "Queue list hidden. Click to show the queued tracks") { listVisible.toggle() }
                .foregroundStyle(p.toggleColor(listVisible))
            if !session.queue.isEmpty {
                IconButton(system: "trash", size: 12, help: "Clear the whole queue") { session.clearQueue() }
                    .foregroundStyle(p.red)
            }
            SavedSetsMenu(session: session, library: library, saveQueueFirst: true)
            let spark = session.setBuilderState
            let djName = library.plugins.activeSetBuilderName
            let djInstalling: Bool = {
                if case .installing? = library.plugins.activity(forCapability: "dj.interpret") { return true }
                return false
            }()
            Button {
                if library.plugins.isCapabilityActive("dj.interpret") {
                    session.isDesignerOpen = true
                } else {
                    library.promptPlanR { session.isDesignerOpen = true }
                }
            } label: {
                Label(session.planning ? "Planning…" : (djInstalling ? "Installing \(djName)…" : djName),
                      systemImage: "wand.and.stars")
                    .foregroundStyle(p.setBuilderColor(spark))
            }
                .buttonStyle(.flatQuiet)
                .background(spark == .playingSet ? p.green.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 7))
                .help((spark == .playingSet ? "Playing the \(djName) set. " : spark == .playingOther ? "Something else is playing, not a \(djName) set. " : "Nothing is playing. ")
                      + (session.queue.isEmpty ? "Build a set from your library: choose its parts, length and transitions"
                                               : "Build a set from your queue: it keeps the tracks that fit, drops the rest and adds library tracks to reach the length"))
        }
    }

    /// No fill of its own: text over the waterfall, a left colour grab handle, and value chips in their colour scales. Every row
    /// carries its metadata on its one line, as the decks below do.
    private func row(_ index: Int, _ item: SessionModel.QueuedRecording, queued: [(index: Int, item: SessionModel.QueuedRecording)]) -> some View {
        let a = item.asset, m = a.current
        let isDragging = draggingID == item.id
        return HStack(alignment: .center, spacing: 10) {
            grabHandle(index: index, item: item, queued: queued)
            Text(String(format: "%02d", index + 1)).font(.system(size: 11, weight: .semibold).monospacedDigit()).foregroundStyle(p.trackColor(index)).frame(width: 22, alignment: .trailing)
            Button { session.playQueued(index) } label: {
                Text(a.name).font(.system(size: 13)).lineLimit(1).truncationMode(.middle).foregroundStyle(p.foreground)
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).help("Play this track now")
            let meta = TrackMeta.read(a.tech?.tags ?? [:])
            GenreChip(meta: meta)
            if a.hasPlanningAnalysis {
                ValueChip(text: m?.bpm.map { String(format: "%.0f", $0) } ?? "—", color: p.tempoColor(m?.bpm))
                ValueChip(text: a.camelot.isEmpty ? "—" : a.camelot, color: p.keyColor(a.camelot))
                EnergyBar(value: library.calibratedEnergy(m?.energy))
                if let score = a.combinedScore {
                    ValueChip(text: String(format: "%.1f", score), color: p.scoreColor(score)).help(a.scoreSummary)
                }
            } else {
                ValueChip(text: "not analysed", color: p.orange)
            }
            QueueRowTimeLabel(session: session, itemID: item.id, duration: a.duration)
            TrackActions(onReveal: { session.revealInLibrary(a.id) }, onRemove: { session.removeQueued(item.id) })
        }
        .padding(.horizontal, 8).frame(height: QueuePanelLayout.rowHeight)
        .background(isDragging ? p.element.opacity(0.65) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .overlay(alignment: .bottom) { Rectangle().fill(p.hairline.opacity(0.25)).frame(height: 1) }
        .shadow(color: p.well.opacity(0.9), radius: 3)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private func grabHandle(index: Int, item: SessionModel.QueuedRecording, queued: [(index: Int, item: SessionModel.QueuedRecording)]) -> some View {
        let isDragging = draggingID == item.id
        let pitch = QueuePanelLayout.rowHeight + 1
        return Capsule()
            .fill(p.trackColor(index).opacity(isDragging ? 1 : 0.9))
            .frame(width: isDragging ? 5 : 3.5, height: 18)
            .frame(width: 14, height: 26)
            .contentShape(Rectangle())
            .pointerStyle(isDragging ? .grabActive : .grabIdle)
            .help("Drag to reorder in queue")
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .named("queueList"))
                    .onChanged { drag in
                        if draggingID != item.id {
                            draggingID = item.id
                            dragStartY = drag.startLocation.y
                        }
                        guard !queued.isEmpty,
                              let currentIndex = session.queue.firstIndex(where: { $0.id == item.id }) else { return }
                        let visualTarget = min(max(Int(drag.location.y / pitch), 0), queued.count - 1)
                        let targetIndex = queued[visualTarget].index
                        if targetIndex != currentIndex {
                            withAnimation(.easeOut(duration: 0.14)) {
                                session.moveQueued(from: currentIndex, to: targetIndex)
                            }
                        }
                    }
                    .onEnded { _ in
                        draggingID = nil
                        dragStartY = 0
                    }
            )
    }
}

private struct QueueRemainingLabel: View {
    let session: SessionModel
    @Environment(\.palette) private var p
    var body: some View {
        Text("ends in " + formatTime(session.remainingSeconds))
            .font(.system(size: 11).monospacedDigit()).foregroundStyle(p.color(.ready))
    }
}

private struct QueueRowTimeLabel: View {
    let session: SessionModel
    let itemID: UUID
    let duration: Double
    @Environment(\.palette) private var p
    var body: some View {
        let start = session.startsIn(itemID)
        Text(start.map { "in " + formatTime($0) } ?? formatTime(duration))
            .font(.system(size: 11.5).monospacedDigit())
            .foregroundStyle(start == nil ? p.secondary : p.color(.queued))
            .frame(width: 58, alignment: .trailing)
    }
}

/// What the queue panel shows at a given height: how many queued rows fit, and whether the idle instructions have room above
/// them. Pure, so it is tested with numbers instead of by reading rendered text.
struct QueuePanelLayout: Equatable {
    var showsRows: Bool
    var rowsHeight: CGFloat
    var showsTip: Bool

    static let rowHeight: CGFloat = 30
    /// Vertical padding (10 + 10) plus the header row (icon buttons are 30 pt) and the 6 pt gap under it.
    static let chrome: CGFloat = 56
    /// One line of 13 pt text plus vertical breathing room. Shorter gaps stay empty.
    static let minTipBand: CGFloat = 36
    /// How long an instruction stays before the next one replaces it.
    static let tipSeconds = 10

    /// `tipAllowed` is true while nothing plays and the waterfall is on. Rows take the room they need, up to what the panel has
    /// left after its header; the instructions are shown only if a full band is still free.
    static func make(height: CGFloat, queuedCount: Int, listVisible: Bool, tipAllowed: Bool) -> QueuePanelLayout {
        let showsRows = listVisible && queuedCount > 0
        let chromeHeight = chrome + (showsRows ? 6 : 0)
        let rowsHeight = showsRows ? min(CGFloat(queuedCount) * (rowHeight + 1), max(height - chromeHeight, 0)) : 0
        return QueuePanelLayout(showsRows: showsRows, rowsHeight: rowsHeight,
                                showsTip: tipAllowed && height - chromeHeight - rowsHeight >= minTipBand)
    }

    /// The instruction after `current`: never the same one, and every other one is reachable. `roll` is in `0..<count - 1`.
    static func nextTip(after current: Int, count: Int, roll: Int) -> Int { roll >= current ? roll + 1 : roll }
}
