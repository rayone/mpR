import SwiftUI

// Shared controls, so every view is built from the same themed parts instead of system chrome.

struct Hairline: View {
    @Environment(\.palette) private var p
    var vertical = false
    var body: some View { Rectangle().fill(p.hairline.opacity(0.55)).frame(width: vertical ? 1 : nil, height: vertical ? nil : 1) }
}

struct SectionLabel: View {
    let text: String
    @Environment(\.palette) private var p
    init(_ t: String) { text = t }
    var body: some View { Text(text.uppercased()).font(.system(size: 10.5, weight: .semibold)).tracking(0.8).foregroundStyle(p.muted) }
}

/// The heading of a floating panel (Cast, Filters, Columns), so they read as one family.
struct PanelTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text.uppercased()).font(.system(size: 13, weight: .bold)).tracking(1.5) }
}

struct Card<Content: View>: View {
    @Environment(\.palette) private var p
    var padding: CGFloat = 14
    @ViewBuilder var content: Content
    var body: some View {
        content.padding(padding).frame(maxWidth: .infinity, alignment: .leading)
            .background(p.panel, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(p.hairline.opacity(0.35), lineWidth: 1))
    }
}

struct FlatButtonStyle: ButtonStyle {
    enum Kind { case plain, prominent, quiet }
    var kind: Kind = .plain
    func makeBody(configuration: Configuration) -> some View { Inner(config: configuration, kind: kind) }
    private struct Inner: View {
        let config: ButtonStyleConfiguration
        let kind: Kind
        @Environment(\.palette) private var p
        @Environment(\.isEnabled) private var enabled
        @State private var hover = false
        var body: some View {
            let bg: Color = switch kind {
            case .prominent: p.accent.opacity(hover ? 0.88 : 1)
            case .plain: hover ? p.hairline.opacity(0.7) : p.element
            case .quiet: hover ? p.element : .clear
            }
            config.label.font(.system(size: 12, weight: .medium))
                .foregroundStyle(kind == .prominent ? p.canvas : p.foreground)
                .padding(.horizontal, 11).frame(height: 28)
                .background(bg, in: RoundedRectangle(cornerRadius: 7))
                .opacity(enabled ? (config.isPressed ? 0.75 : 1) : 0.4)
                .onHover { hover = $0 }
        }
    }
}
extension ButtonStyle where Self == FlatButtonStyle {
    static var flat: FlatButtonStyle { .init() }
    static var flatProminent: FlatButtonStyle { .init(kind: .prominent) }
    static var flatQuiet: FlatButtonStyle { .init(kind: .quiet) }
}

struct IconButton: View {
    let system: String
    var size: CGFloat = 14
    var help: String = ""
    var action: () -> Void
    @Environment(\.palette) private var p
    @Environment(\.isEnabled) private var enabled
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: system).font(.system(size: size, weight: .semibold)).frame(width: 30, height: 30)
                .background(hover ? p.element : .clear, in: RoundedRectangle(cornerRadius: 7))
        }.buttonStyle(.plain).onHover { hover = $0 }.help(help).accessibilityLabel(help).opacity(enabled ? 1 : 0.35)
    }
}

/// Search box in the element colour.
struct SearchField: View {
    @Binding var text: String
    let prompt: String
    var focus: FocusState<Bool>.Binding? = nil
    @Environment(\.palette) private var p
    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(p.muted).font(.system(size: 12))
            Group {
                if let focus {
                    TextField(prompt, text: $text).focused(focus)
                } else {
                    TextField(prompt, text: $text)
                }
            }.textFieldStyle(.plain).font(.system(size: 13))
            if !text.isEmpty { Button { text = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).foregroundStyle(p.muted) }
        }
        .padding(.horizontal, 10).frame(height: 30)
        .background(p.element, in: RoundedRectangle(cornerRadius: 8))
    }
}

/// A removable chip.
struct Chip: View {
    let label: String
    var remove: (() -> Void)?
    @Environment(\.palette) private var p
    var body: some View {
        HStack(spacing: 5) {
            Text(label).lineLimit(1)
            if let remove { Button(action: remove) { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }.buttonStyle(.plain) }
        }
        .font(.system(size: 11, weight: .medium)).padding(.horizontal, 9).frame(height: 22)
        .background(p.selection, in: Capsule()).foregroundStyle(p.accent)
    }
}

/// Toggle chip used in the filter popover.
struct ToggleChip: View {
    let label: String
    let on: Bool
    var action: () -> Void
    @Environment(\.palette) private var p
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Text(label).font(.system(size: 11.5, weight: .medium)).padding(.horizontal, 10).frame(height: 24)
                .background(hover ? p.hairline.opacity(0.6) : p.element, in: Capsule())
                .foregroundStyle(p.toggleColor(on))
        }.buttonStyle(.plain).onHover { hover = $0 }
    }
}

/// Wrapping layout for chips.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = proposal.width ?? 320
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0
        for s in subviews {
            let d = s.sizeThatFits(.unspecified)
            if x + d.width > w, x > 0 { x = 0; y += row + spacing; row = 0 }
            x += d.width + spacing; row = max(row, d.height)
        }
        return CGSize(width: w, height: y + row)
    }
    func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = b.minX, y = b.minY, row: CGFloat = 0
        for s in subviews {
            let d = s.sizeThatFits(.unspecified)
            if x + d.width > b.maxX, x > b.minX { x = b.minX; y += row + spacing; row = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(d))
            x += d.width + spacing; row = max(row, d.height)
        }
    }
}

/// Dropdown in the same flat style as the buttons.
struct MenuButton<Content: View>: View {
    let label: String
    var icon: String?
    var dotColor: Color? = nil
    @ViewBuilder var content: Content
    @Environment(\.palette) private var p
    @State private var hover = false
    var body: some View {
        ThemedMenu {
            content
        } label: {
            HStack(spacing: 6) {
                if let dotColor { Circle().fill(dotColor).frame(width: 7, height: 7) }
                else if let icon { Image(systemName: icon).font(.system(size: 11)) }
                Text(label).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(p.muted)
            }
            .font(.system(size: 12, weight: .medium)).padding(.horizontal, 11).frame(height: 28)
            .background(hover ? p.hairline.opacity(0.7) : p.element, in: RoundedRectangle(cornerRadius: 7))
        }
        .fixedSize().onHover { hover = $0 }
    }
}

/// Horizontal scrub / progress bar with a thumb. Optional marks (for example where each track of a set
/// starts) are drawn as coloured ticks with a hover label. With an energy profile it also draws the whole
/// timeline's energy as the same smoothed line graph as the Auto DJ curve, heat-coloured per point (blue quiet,
/// red peak) with a faint fill below, brighter for what has played, so the listener can see where the set builds.
struct ScrubBar: View {
    struct Mark { let position: Double; let color: Color; let label: String }
    let value: Double
    let total: Double
    var tint: Color?
    var marks: [Mark] = []
    /// Calibrated energy per second of the timeline, 0...1. Empty draws the plain rail.
    var energy: [Double] = []
    var onSeek: (Double) -> Void
    @Environment(\.palette) private var p
    @State private var drag: Double?
    @State private var smoothedEnergy: [Double] = []
    var body: some View {
        let hasEnergy = !energy.isEmpty && total > 0
        GeometryReader { g in
            let h = g.size.height, w = g.size.width
            let frac = total > 0 ? min(max((drag ?? value) / total, 0), 1) : 0
            let railMid = hasEnergy ? 4.0 : h / 2          // rail centre, measured up from the bottom
            ZStack(alignment: .topLeading) {
                if hasEnergy {
                    Canvas { ctx, size in
                        let cols = EnergyProfile.columns(smoothedEnergy.isEmpty ? energy : smoothedEnergy, count: max(Int(size.width / 2), 2))
                        guard cols.count > 1 else { return }
                        let floor: CGFloat = 9, room = size.height - floor - 3
                        let dx = size.width / CGFloat(cols.count - 1), base = size.height - floor
                        func point(_ i: Int) -> CGPoint { CGPoint(x: CGFloat(i) * dx, y: base - CGFloat(min(max(cols[i], 0), 1)) * room) }
                        for i in 1..<cols.count {
                            let a = point(i - 1), b = point(i)
                            let played = Double(i) / Double(cols.count - 1) <= frac
                            let color = p.energyColor((cols[i - 1] + cols[i]) / 2)
                            var fill = Path(); fill.move(to: CGPoint(x: a.x, y: base)); fill.addLine(to: a); fill.addLine(to: b); fill.addLine(to: CGPoint(x: b.x, y: base)); fill.closeSubpath()
                            ctx.fill(fill, with: .color(color.opacity(played ? 0.30 : 0.12)))
                            var seg = Path(); seg.move(to: a); seg.addLine(to: b)
                            ctx.stroke(seg, with: .color(color.opacity(played ? 1 : 0.55)), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        }
                    }.allowsHitTesting(false)
                }
                Capsule().fill(p.element).frame(width: w, height: 4).position(x: w / 2, y: h - railMid)
                Capsule().fill(tint ?? p.accent).frame(width: max(w * frac, 0.001), height: 4).position(x: w * frac / 2, y: h - railMid)
                ForEach(Array(marks.enumerated()), id: \.offset) { _, m in
                    let x = total > 0 ? w * min(max(m.position / total, 0), 1) : 0
                    Capsule().fill(m.color).frame(width: 3, height: hasEnergy ? h : 14).position(x: x, y: h / 2).help(m.label)
                }
                Circle().fill(p.foreground).frame(width: 11, height: 11).position(x: w * frac, y: h - railMid)
                    .opacity(total > 0 ? 1 : 0)
            }
            .frame(width: w, height: h).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { drag = min(max($0.location.x / w, 0), 1) * total }
                .onEnded { _ in if let d = drag { onSeek(d) }; drag = nil })
        }.frame(height: hasEnergy ? 36 : 18)
        .onChange(of: energy, initial: true) { _, next in
            smoothedEnergy = next.isEmpty ? [] : EnergyProfile.smoothed(next)
        }
    }
}

/// The divider between the Library and the queue. Drag it to slide the Library wider or narrower; the chevrons step to
/// the next stop (hidden, the compact list, the full table, covering the queue); double-click returns to the compact list.
/// The Library keeps one table throughout, so sliding only reveals or hides columns.
struct SplitHandle: View {
    static let thickness: CGFloat = 14
    @Binding var width: Double
    let total: Double
    /// Ascending widths the chevrons step between (the first is 0, the last the whole window).
    let stops: [Double]
    @Environment(\.palette) private var p
    @State private var start: Double?
    @State private var hover = false

    private func step(_ direction: Int) {
        if direction < 0 { width = stops.last { $0 < width - 1 } ?? stops.first ?? 0 }
        else { width = stops.first { $0 > width + 1 } ?? stops.last ?? total }
    }

    private var canStepLeft: Bool { stops.contains { $0 < width - 1 } }
    private var canStepRight: Bool { stops.contains { $0 > width + 1 } }

    var body: some View {
        ZStack {
            Rectangle().fill(hover || start != nil ? p.element : p.panel)
            HStack(spacing: 0) { Hairline(vertical: true); Spacer(minLength: 0); Hairline(vertical: true) }
            VStack(spacing: 4) {
                chevron("chevron.left", enabled: canStepLeft, help: "Narrower: expand the Playlist pane") { step(-1) }.disabled(!canStepLeft)
                Capsule().fill(p.muted).frame(width: 3, height: 26)
                chevron("chevron.right", enabled: canStepRight, help: "Wider: reveal more of the Library") { step(1) }.disabled(!canStepRight)
            }
        }
        .frame(width: Self.thickness).frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .onHover { inside in
            hover = inside
            if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
        }
        .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .onChanged { v in
                let s = start ?? width
                start = s
                width = min(max(s + v.translation.width, 0), total)
            }
            .onEnded { _ in
                start = nil
                if width < 80 { width = 0 }             // a sliver is not useful: snap shut
                if width > total - 60 { width = total } // and snap over the queue
                // Let go near a stop and it lands on it, so the square cover stop is reachable by hand as well as by the chevrons.
                if let near = stops.min(by: { abs($0 - width) < abs($1 - width) }), abs(near - width) < 16 { width = near }
            })
        .onTapGesture(count: 2) { width = stops.count >= 2 ? stops[stops.count - 2] : 300 }
    }

    private func chevron(_ name: String, enabled: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: name).font(.system(size: 9, weight: .bold)).frame(width: Self.thickness, height: 22).contentShape(Rectangle()) }
            .buttonStyle(.plain).foregroundStyle(enabled ? p.green : p.muted.opacity(0.35)).help(help)
    }
}

/// The buttons at a track's right edge, in fixed slots so they sit at the same x on every deck and queue row: fold (decks
/// only, an empty slot on a row), show in Library, remove. Nothing moves when a deck is folded.
struct TrackActions: View {
    /// Present on a deck; a queue row passes nil and keeps the slot empty.
    var collapsed: Binding<Bool>? = nil
    var canRemove = true
    var removeHelp = "Remove from queue"
    let onReveal: () -> Void
    let onRemove: () -> Void
    static let slot: CGFloat = 24

    var body: some View {
        HStack(spacing: 2) {
            if let collapsed {
                ActionButton(system: collapsed.wrappedValue ? "chevron.up" : "chevron.down",
                             help: collapsed.wrappedValue ? "Expand this deck" : "Minimize this deck to one line") {
                    withAnimation(.easeOut(duration: 0.2)) { collapsed.wrappedValue.toggle() }
                }
            } else {
                Color.clear.frame(width: Self.slot, height: 22)
            }
            ActionButton(system: "magnifyingglass", help: "Show in Library", action: onReveal)
            ActionButton(system: "xmark", help: removeHelp, action: onRemove)
                .disabled(!canRemove)
        }
    }
}

private struct ActionButton: View {
    let system: String
    let help: String
    let action: () -> Void
    @Environment(\.palette) private var p
    @Environment(\.isEnabled) private var enabled
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: system).font(.system(size: 11, weight: .semibold)).frame(width: TrackActions.slot, height: 22)
                .background(hover ? p.element : .clear, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain).onHover { hover = $0 }.help(help).accessibilityLabel(help).opacity(enabled ? 1 : 0.35)
    }
}
