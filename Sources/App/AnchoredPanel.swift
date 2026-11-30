import SwiftUI

// The system's menus and popovers draw with the system's material and arrow, which ignores the TokyoNight palette. Everything that
// opens from a control (menus, the volume and rating sliders, Filters, Columns) is one themed panel instead, placed from the
// control's own bounds so it can never drift away from its icon.

/// Where a panel sits relative to the control that opened it.
enum PanelPlacement {
    case belowLeading, belowTrailing, aboveCenter, aboveTrailing

    /// Top-left corner of a panel of `size` for a control at `rect`, before it is kept inside the window.
    fileprivate func origin(of rect: CGRect, size: CGSize, gap: CGFloat) -> CGPoint {
        switch self {
        case .belowLeading: CGPoint(x: rect.minX, y: rect.maxY + gap)
        case .belowTrailing: CGPoint(x: rect.maxX - size.width, y: rect.maxY + gap)
        case .aboveCenter: CGPoint(x: rect.midX - size.width / 2, y: rect.minY - gap - size.height)
        case .aboveTrailing: CGPoint(x: rect.maxX - size.width, y: rect.minY - gap - size.height)
        }
    }
}

/// One open panel, reported up the view tree by the control that opened it and drawn by the nearest `panelHost()`.
struct OpenPanel {
    let anchor: Anchor<CGRect>
    let placement: PanelPlacement
    let dimBackground: Bool
    let content: AnyView
    let dismiss: () -> Void
}

struct OpenPanelsKey: PreferenceKey {
    static var defaultValue: [OpenPanel] { [] }
    static func reduce(value: inout [OpenPanel], nextValue: () -> [OpenPanel]) { value += nextValue() }
}

private struct DismissPanelKey: EnvironmentKey { nonisolated(unsafe) static let defaultValue: () -> Void = {} }
extension EnvironmentValues {
    /// Closes the panel this view is inside. Menu items call it after their action.
    var dismissPanel: () -> Void { get { self[DismissPanelKey.self] } set { self[DismissPanelKey.self] = newValue } }
}

extension View {
    /// Shows `panel` under or over this view while `isPresented` is on.
    func anchoredPanel<Panel: View>(isPresented: Binding<Bool>, placement: PanelPlacement = .belowLeading,
                                    dimBackground: Bool = false,
                                    @ViewBuilder panel: @escaping () -> Panel) -> some View {
        anchorPreference(key: OpenPanelsKey.self, value: .bounds) { anchor in
            guard isPresented.wrappedValue else { return [] }
            let close = { isPresented.wrappedValue = false }
            return [OpenPanel(anchor: anchor, placement: placement, dimBackground: dimBackground,
                              content: AnyView(panel().environment(\.dismissPanel, close)), dismiss: close)]
        }
    }

    /// Draws the panels opened below this view, over everything in it, with a click-away layer and Esc to close. Put it once near the
    /// top of a window (and once inside a modal popup). A host hides what it draws from hosts above it.
    func panelHost() -> some View { modifier(PanelHost()) }

    /// Presents a centered modal popup over a greyed-out full-window backdrop where clicking outside (or pressing Esc) closes it.
    /// Emitted from a background leaf view so parent or chained `.modalPopup` modifiers combine via `ModalPopupsKey.reduce`
    /// instead of overwriting child popups.
    func modalPopup<Popup: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Popup) -> some View {
        background {
            Color.clear.preference(key: ModalPopupsKey.self, value: isPresented.wrappedValue ? [
                ModalPopup(
                    id: "bool-\(ObjectIdentifier(Popup.self))",
                    content: AnyView(LiveModalContent(build: content)),
                    dismiss: { isPresented.wrappedValue = false }
                )
            ] : [])
        }
    }

    /// Item-driven centered modal popup over a greyed-out full-window backdrop where clicking outside (or pressing Esc) closes it.
    func modalPopup<Item: Identifiable, Popup: View>(item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> Popup) -> some View {
        background {
            Color.clear.preference(key: ModalPopupsKey.self, value: item.wrappedValue.map { current in [
                ModalPopup(
                    id: "item-\(current.id)",
                    content: AnyView(LiveModalContent { content(current) }),
                    dismiss: { item.wrappedValue = nil }
                )
            ] } ?? [])
        }
    }

    /// Mount once at the root window to grey out the entire window behind any active modal popup and close on outside click or Esc.
    func modalPopupHost() -> some View { modifier(ModalPopupHost()) }
}

private struct LiveModalContent<Content: View>: View {
    let build: () -> Content
    var body: some View { build() }
}

struct ModalPopup: Equatable {
    @MainActor private static var openCount = 0
    /// True while any centered modal popup (e.g. `planR`, `PluginSetupSheet`, `CleanupSheet`) covers the window,
    /// so underlying AppKit views (`LibraryNSTableView`) do not bleed cursors or delete shortcuts through the overlay.
    @MainActor static var isOpen: Bool { openCount > 0 }
    @MainActor fileprivate static func didOpen() {
        openCount += 1
        NSCursor.arrow.set()
    }
    @MainActor fileprivate static func didClose() {
        openCount = max(0, openCount - 1)
    }

    let id: String
    let content: AnyView
    let dismiss: () -> Void
    static func == (lhs: ModalPopup, rhs: ModalPopup) -> Bool { lhs.id == rhs.id }
}

struct ModalPopupsKey: PreferenceKey {
    static var defaultValue: [ModalPopup] { [] }
    static func reduce(value: inout [ModalPopup], nextValue: () -> [ModalPopup]) { value += nextValue() }
}

private struct ModalPopupHost: ViewModifier {
    @Environment(\.palette) private var p
    func body(content: Content) -> some View {
        content
            .overlayPreferenceValue(ModalPopupsKey.self) { popups in
                if let top = popups.last {
                    ZStack {
                        Button { top.dismiss() } label: {
                            Color.black.opacity(0.56)
                                .ignoresSafeArea()
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        top.content
                            .panelHost()
                            .background(p.canvas, in: RoundedRectangle(cornerRadius: 14))
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                            .overlay(RoundedRectangle(cornerRadius: 14).stroke(p.hairline, lineWidth: 1))
                            .shadow(color: .black.opacity(0.5), radius: 28, y: 12)
                            .padding(28)
                        Button("") { top.dismiss() }
                            .keyboardShortcut(.cancelAction)
                            .opacity(0)
                            .frame(width: 0, height: 0)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onAppear { ModalPopup.didOpen() }
                    .onDisappear { ModalPopup.didClose() }
                }
            }
            .transformPreference(ModalPopupsKey.self) { $0 = [] }
    }
}

private struct PanelHost: ViewModifier {
    func body(content: Content) -> some View {
        content
            .overlayPreferenceValue(OpenPanelsKey.self) { panels in
                GeometryReader { geometry in
                    if !panels.isEmpty {
                        let dim = panels.contains(where: \.dimBackground)
                        ZStack(alignment: .topLeading) {
                            Color.black.opacity(dim ? 0.56 : 0.001)
                                .ignoresSafeArea()
                                .contentShape(Rectangle())
                                .onTapGesture { panels.forEach { $0.dismiss() } }
                            ForEach(panels.indices, id: \.self) { index in
                                PlacedPanel(panel: panels[index], rect: geometry[panels[index].anchor], bounds: geometry.size)
                            }
                            // Esc closes the panels and leaves what they set (the filters stay on).
                            Button("") { panels.forEach { $0.dismiss() } }
                                .keyboardShortcut(.cancelAction).opacity(0).frame(width: 0, height: 0)
                        }
                    }
                }
            }
            .transformPreference(OpenPanelsKey.self) { $0 = [] }
    }
}

private struct PlacedPanel: View {
    let panel: OpenPanel
    let rect: CGRect
    let bounds: CGSize
    @State private var size = CGSize.zero

    var body: some View {
        // The panel is measured, then hung from its control and kept 8 pt inside the window, so it follows its icon and never
        // runs off an edge. It is invisible for the one pass before its size is known.
        let origin = panel.placement.origin(of: rect, size: size, gap: 6)
        let x = min(max(8, origin.x), max(8, bounds.width - size.width - 8))
        let y = min(max(8, origin.y), max(8, bounds.height - size.height - 8))
        PanelChrome { panel.content }
            .fixedSize()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .offset(x: x, y: y)
            .opacity(size == .zero ? 0 : 1)
    }
}

// MARK: Menus

/// A drop-down list: a button that opens a themed panel of `MenuItem`s. It replaces SwiftUI's `Menu`, which draws the system menu.
struct ThemedMenu<Label: View, Content: View>: View {
    var placement: PanelPlacement = .belowLeading
    @ViewBuilder var content: () -> Content
    @ViewBuilder var label: () -> Label
    @State private var open = false

    var body: some View {
        Button { open.toggle() } label: { label() }
            .buttonStyle(.plain)
            .anchoredPanel(isPresented: $open, placement: placement) {
                // Sized to its rows, up to a limit, then it scrolls: a panel offers its list no height of its own.
                ScrollView { VStack(alignment: .leading, spacing: 2) { content() }.padding(6) }
                    .frame(minWidth: 210, maxHeight: 420).fixedSize(horizontal: false, vertical: true)
            }
    }
}

/// One row of a `ThemedMenu`: hover highlight in the palette, optional icon and check, closes the menu after its action unless it
/// `keepsOpen`. A destructive row is drawn in the palette's error colour.
struct MenuItem: View {
    let title: String
    var icon: String?
    var dotColor: Color? = nil
    var checked = false
    var destructive = false
    var keepsOpen = false
    let action: () -> Void
    @Environment(\.palette) private var palette
    @Environment(\.dismissPanel) private var dismiss
    @Environment(\.isEnabled) private var enabled
    @State private var hover = false

    var body: some View {
        Button {
            action()
            if !keepsOpen { dismiss() }
        } label: {
            HStack(spacing: 8) {
                if let dotColor { Circle().fill(dotColor).frame(width: 7, height: 7).frame(width: 16) }
                else if let icon { Image(systemName: icon).font(.system(size: 11.5)).frame(width: 16) }
                Text(title).lineLimit(1)
                Spacer(minLength: 12)
                if checked { Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(palette.accent) }
            }
            .font(.system(size: 12.5)).padding(.horizontal, 10).frame(height: 28).frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(destructive ? palette.error : palette.foreground)
            .background(hover && enabled ? palette.selection : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hover = $0 }.opacity(enabled ? 1 : 0.4)
    }
}

struct MenuDivider: View {
    @Environment(\.palette) private var palette
    var body: some View { Rectangle().fill(palette.hairline.opacity(0.55)).frame(height: 1).padding(.vertical, 4).padding(.horizontal, 6) }
}

/// A line of explanation inside a menu, not a choice.
struct MenuNote: View {
    let text: String
    @Environment(\.palette) private var palette
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 11.5)).foregroundStyle(palette.muted)
            .padding(.horizontal, 10).padding(.vertical, 6).frame(maxWidth: 260, alignment: .leading).fixedSize(horizontal: false, vertical: true)
    }
}

/// A submenu that opens in place: a row with a chevron that reveals its items under it. SwiftUI's nested `Menu` would open a system
/// menu, which is what the themed menus replace.
struct MenuGroup<Content: View>: View {
    let title: String
    var icon: String?
    @ViewBuilder var content: () -> Content
    @Environment(\.palette) private var palette
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            MenuItem(title: title, icon: icon, keepsOpen: true) { open.toggle() }
                .overlay(alignment: .trailing) {
                    Image(systemName: open ? "chevron.up" : "chevron.down").font(.system(size: 9, weight: .bold))
                        .foregroundStyle(palette.muted).padding(.trailing, 10)
                }
            if open { VStack(alignment: .leading, spacing: 2) { content() }.padding(.leading, 12) }
        }
    }
}
