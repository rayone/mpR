import SwiftUI

/// One full-width deck. The badge is the track's queue number in the track's own colour, and the background is drawn in that
/// colour too (`Palette.trackColor`), so a track looks the same in the queue, on the deck and on the set timeline. A hard line
/// in the OTHER track's colour marks the handoff: on deck A where it starts to leave for deck B, on deck B where it joins
/// deck A; a faint band in that colour covers the blend. The role label keeps the state colour (on air, next, mixing in).
///
/// The background is the whole deck: time runs left to right, each column's shade follows the track's energy and a brighter
/// band sits at its spectral centroid (high is bright). It is built from the stored analysis, not from a spectrogram of the
/// audio. Clicking it on the On Air deck seeks. Clicking the text plays or pauses (On Air) or plays now (Next).
///
/// The buttons sit at the right edge, where the queue rows put theirs.
struct DeckPanel: View {
    let slot: Int
    let info: SessionModel.DeckInfo?
    let library: LibraryStore
    var handoff: (technique: String, seconds: Double)? = nil
    /// Where this deck hands over to (deck A) or is joined by (deck B) the other deck, in this recording's own time.
    var mark: SessionModel.Handoff? = nil
    let onSeek: (Double) -> Void
    let onActivate: () -> Void
    /// Collapses the deck to one line. Kept by the owner so it survives a relaunch.
    @Binding var collapsed: Bool
    /// Show this deck's recording in the Library.
    let onReveal: () -> Void
    let onRemove: () -> Void
    /// The track on air cannot be taken out of the queue unless stopped first.
    var canRemove = true
    var removeHelp = "Remove from queue"
    @Environment(\.palette) private var p
    @State private var energy: [Double] = []
    @State private var centroid: [Double] = []
    @State private var sections: [Double] = []
    @State private var hover = false
    @State private var deckWidth: CGFloat = 0

    /// Distance from the panel's right edge to the buttons. The queue rows (14 pt of panel padding plus 8 pt of row padding)
    /// use the same value, so the buttons of every row and deck line up.
    static let actionInset: CGFloat = 22

    private var state: TrackState {
        guard let info else { return .queued }
        if slot == 0 { return info.live ? .onAir : .ready }
        return info.mixing ? .mixingIn : .next
    }
    private var stateColor: Color { info == nil ? p.hairline : p.color(state) }
    /// The track's own colour: badge, background, clock and border.
    private var tint: Color { info == nil ? p.hairline : p.trackColor(info?.index) }
    private var role: String {
        switch state {
        case .onAir: info?.playing == true ? "ON AIR" : "PAUSED"
        case .ready: "READY"
        case .mixingIn: "MIXING IN"
        case .next: "NEXT"
        default: slot == 0 ? "ON AIR" : "NEXT"
        }
    }

    var body: some View {
        content
            .padding(.leading, 12).padding(.trailing, Self.actionInset).padding(.vertical, collapsed ? 4 : 10)
            // One background, drawn bottom to top: the panel fill, the track's tint, then the scan bar. Separate `.background`
            // modifiers stack the other way, which put the opaque panel fill over the scan bar and hid it.
            .background {
                ZStack {
                    RoundedRectangle(cornerRadius: 10).fill(p.panel)
                    RoundedRectangle(cornerRadius: 10).fill(tint.opacity(info?.live == true || info?.mixing == true ? 0.10 : 0.0))
                    if !collapsed, let info { scrubber(info) }
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(tint.opacity(info == nil ? 0.5 : (hover ? 1 : 0.7)), lineWidth: slot == 0 && info?.live == true ? 2 : 1.2))
            .overlay(alignment: .bottom) { blendProgress }
            .onHover { hover = $0 }
            .task(id: info?.asset.id) { await loadDetail() }
            // The whole deck is the scan bar. It sits on the deck, not behind it: a gesture on a background never sees a click
            // that lands on text in front of it. The title and the badge row carry their own taps, which win over this one.
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { deckWidth = $0 }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onEnded { drag in
                guard slot == 0, let info, (info.live || info.elapsed > 0), !collapsed, deckWidth > 0 else { return }
                onSeek(min(max(drag.location.x / deckWidth, 0), 1) * info.asset.duration)
            })
            .help(mark.map { handoff in
                (slot == 0 ? "Hands over to track \(handoff.otherIndex + 1) at " : "Joins track \(handoff.otherIndex + 1) at ") + formatTime(handoff.start)
            } ?? (slot == 0 && info?.live == true && !collapsed ? "Click to jump within this track. Shade is energy; the bright band is the spectral centroid." : ""))
    }

    @ViewBuilder private var content: some View {
        if collapsed { compact } else { full }
    }

    private var full: some View {
        HStack(alignment: .center, spacing: 14) {
            Capsule().fill(tint).frame(width: 4)
            VStack(alignment: .leading, spacing: 6) {
                // Play or pause from the badge row or the title only. The rest of the deck is the scan bar behind it, so a
                // click anywhere else, over the chips included, seeks.
                header
                    .contentShape(Rectangle())
                    .onTapGesture { if info != nil { onActivate() } }
                if let info {
                    Text(info.asset.name).font(.system(size: slot == 0 ? 18 : 14.5, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(p.foreground)
                        .contentShape(Rectangle())
                        .onTapGesture { onActivate() }
                        .help(slot == 0 ? "Click to play or pause" : "Click to play this track now")
                    chips(info.asset, full: slot == 0)
                } else {
                    Text(slot == 0 ? "Nothing on air" : "Nothing next").font(.system(size: 13, weight: .medium)).foregroundStyle(p.secondary)
                    Text("Click the first column in the Library, or press \(AppNames.setBuilder).").font(.system(size: 11)).foregroundStyle(p.muted)
                }
            }
            .frame(maxWidth: 560, alignment: .leading)
            Spacer(minLength: 0)
            if let info { clock(info).frame(width: 74, alignment: .trailing) }
            actions
        }
    }

    /// One line: state, name, time and the same buttons in the same place.
    private var compact: some View {
        HStack(spacing: 10) {
            Capsule().fill(tint).frame(width: 4, height: 18)
            header
            Text(info?.asset.name ?? (slot == 0 ? "Nothing on air" : "Nothing next"))
                .font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(info == nil ? p.secondary : p.foreground)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { if info != nil { onActivate() } }
            if let info {
                Text(formatTime(info.elapsed)).font(.system(size: 12, weight: .light, design: .rounded).monospacedDigit()).foregroundStyle(tint)
            }
            actions
        }
    }

    private var actions: some View {
        TrackActions(collapsed: $collapsed, canRemove: canRemove, removeHelp: removeHelp, onReveal: onReveal, onRemove: onRemove)
            .disabled(info == nil)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Group {
                if let i = info?.index { Text("\(i + 1)") }
                else { Image(systemName: info == nil ? "minus" : "music.note") }
            }
            .font(.system(size: 11, weight: .heavy).monospacedDigit()).padding(.horizontal, 5).frame(minWidth: 22, minHeight: 20)
            .background(tint, in: RoundedRectangle(cornerRadius: 5)).foregroundStyle(p.canvas)
            .help(info?.index.map { "Track \($0 + 1) in the queue" } ?? "Played from the library")
            Text(role).font(.system(size: 10.5, weight: .heavy)).tracking(1.4).foregroundStyle(stateColor)
            if slot == 0, info?.live == true, info?.playing == true { Circle().fill(p.red).frame(width: 7, height: 7) }
            if slot == 1, let s = info?.startsIn { Text("in " + formatTime(s)).font(.system(size: 11).monospacedDigit()).foregroundStyle(stateColor) }
            if slot == 1, info != nil, let h = handoff {
                ValueChip(text: techniqueLabel(h.technique) + (h.seconds > 0 ? String(format: " · %.0f s", h.seconds) : ""), color: p.magenta)
            }
        }
    }

    /// While the next track blends in, a bar along the deck's bottom edge fills over the planned blend.
    @ViewBuilder private var blendProgress: some View {
        if slot == 1, let info, info.mixing, let h = handoff, h.seconds > 0 {
            GeometryReader { g in
                Capsule().fill(p.color(.mixingIn)).frame(width: g.size.width * min(max(info.heard / h.seconds, 0), 1), height: 3)
            }.frame(height: 3).padding(.horizontal, 10).padding(.bottom, 2)
        }
    }
}

extension DeckPanel {
    /// Everything known about the recording. The On Air deck shows all of it; the Next deck leaves out mood and loudness.
    fileprivate func chips(_ a: Asset, full: Bool) -> some View {
        let m = a.current
        return FlowLayout(spacing: 6) {
            GenreChip(meta: TrackMeta.read(a.tech?.tags ?? [:]))
            if a.hasPlanningAnalysis {
                if full, let vibe = m?.vibe, !vibe.isEmpty {
                    ValueChip(text: vibe.sorted { $0.value > $1.value }.prefix(2).map(\.key).joined(separator: " · "), color: p.magenta)
                        .help("Mood, measured from the audio")
                }
                ValueChip(text: m?.bpm.map { String(format: "%.0f BPM", $0) } ?? "— BPM", color: p.tempoColor(m?.bpm))
                ValueChip(text: a.keyLabel.isEmpty ? (a.camelot.isEmpty ? "key ?" : a.camelot) : a.keyLabel + (a.camelot.isEmpty ? "" : " · " + a.camelot), color: p.keyColor(a.camelot))
                if full, let l = m?.lufs { Text(String(format: "%.1f LUFS", l)).font(.system(size: 10.5).monospacedDigit()).foregroundStyle(p.tertiary) }
            } else {
                ValueChip(text: a.current == nil ? "Not analysed" : "Analysis outdated", color: p.orange)
                IconButton(system: "waveform.badge.magnifyingglass", size: 12, help: "Analyse this recording") { library.analyzeRequested(ids: [a.id]) }.disabled(!library.runtimeAvailable)
            }
            if let score = a.combinedScore {
                ValueChip(text: String(format: "score %.1f", score), color: p.scoreColor(score)).help(a.scoreSummary)
            }
        }
    }

    fileprivate func clock(_ info: SessionModel.DeckInfo) -> some View {
        VStack(alignment: .trailing, spacing: 2) {
            Text(formatTime(info.elapsed)).font(.system(size: slot == 0 ? 20 : 15, weight: .light, design: .rounded).monospacedDigit()).foregroundStyle(tint)
            Text("-" + formatTime(max(info.asset.duration - info.elapsed, 0))).font(.system(size: 11).monospacedDigit()).foregroundStyle(p.muted)
        }
    }

    /// The deck's background and scrub bar. Each column is one analysis step: its shade follows the energy there and a
    /// brighter band marks the spectral centroid. What has been heard is full strength, the rest dimmed. The handoff is one
    /// hard line in the other track's colour, with a faint band of that colour over the blend.
    fileprivate func scrubber(_ info: SessionModel.DeckInfo) -> some View {
        GeometryReader { g in
            let duration = max(info.asset.duration, 1)
            let played = (info.live || info.mixing) ? min(max(info.elapsed / duration, 0), 1) : 0
            let other = mark.map { p.trackColor($0.otherIndex) }
            let tint = self.tint
            ZStack {
                Canvas { ctx, size in
                    let n = energy.count
                    for i in 0..<n {
                        let e = min(max(energy[i], 0), 1)
                        let heard = Double(i) / Double(n) <= played
                        let x = size.width * Double(i) / Double(n), w = size.width / Double(n) + 0.6
                        ctx.fill(Path(CGRect(x: x, y: 0, width: w, height: size.height)), with: .color(tint.opacity((0.10 + 0.22 * e) * (heard ? 1 : 0.55))))
                        let bright = centroid.indices.contains(i) ? Self.brightness(centroid[i]) : 0.5
                        let band = size.height * 0.24
                        let y = (size.height - band) * (1 - bright)
                        ctx.fill(Path(CGRect(x: x, y: y, width: w, height: band)),
                                 with: .color(p.energyColor(e).opacity((0.12 + 0.45 * e) * (heard ? 1 : 0.55))))
                    }
                    for s in sections {
                        var t = Path(); let x = size.width * s / duration
                        t.move(to: CGPoint(x: x, y: 0)); t.addLine(to: CGPoint(x: x, y: 6))
                        t.move(to: CGPoint(x: x, y: size.height - 6)); t.addLine(to: CGPoint(x: x, y: size.height))
                        ctx.stroke(t, with: .color(p.foreground.opacity(0.55)), lineWidth: 1)
                    }
                    if let m = mark, let other {
                        let x0 = size.width * min(max(m.start / duration, 0), 1), x1 = size.width * min(max(m.end / duration, 0), 1)
                        if x1 > x0 + 0.5 { ctx.fill(Path(CGRect(x: x0, y: 0, width: x1 - x0, height: size.height)), with: .color(other.opacity(0.16))) }
                        var line = Path(); line.move(to: CGPoint(x: x0, y: 0)); line.addLine(to: CGPoint(x: x0, y: size.height))
                        ctx.stroke(line, with: .color(other), lineWidth: 2)
                    }
                    if played > 0 {
                        var head = Path(); head.move(to: CGPoint(x: size.width * played, y: 0)); head.addLine(to: CGPoint(x: size.width * played, y: size.height))
                        ctx.stroke(head, with: .color(p.foreground), lineWidth: 1.5)
                    }
                }
                // Keeps the text readable over the background: the panel colour fades out towards the right.
                LinearGradient(colors: [p.panel.opacity(0.85), p.panel.opacity(0)], startPoint: .leading, endPoint: UnitPoint(x: 0.6, y: 0.5))
                    .allowsHitTesting(false)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    /// 0 (dark) to 1 (bright) on a log scale from 200 Hz to 8 kHz.
    fileprivate static func brightness(_ hz: Double) -> Double {
        guard hz > 0 else { return 0 }
        return min(max(log(hz / 200) / log(8000 / 200), 0), 1)
    }

    func loadDetail() async {
        energy = []; centroid = []; sections = []
        guard let asset = info?.asset else { return }
        let store = library.store, revision = asset.audioRevision, rate = asset.sampleRate
        let bounds = library.energyBounds
        let detail = await Task.detached { store.analysisDetail(revision: revision).flatMap { try? JSONDecoder().decode(AnalysisDetail.self, from: $0) } }.value
        guard info?.asset.id == asset.id else { return }
        energy = (detail?.series.energy ?? []).map { EnergyScale.calibrate($0, bounds: bounds) }
        centroid = detail?.series.centroidHz ?? []
        sections = (detail?.sections ?? []).dropFirst().map { Double($0.startFrame) / rate }
    }
}
