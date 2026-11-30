import AppKit
import SwiftUI

// The table and its header are AppKit views, so their right-click menus were `NSMenu`s, which draw in the system's material and
// ignore the palette. This is the same themed menu the SwiftUI controls use (`MenuItem`, `PanelChrome`), shown in a small borderless
// window at the pointer. A window is needed because an AppKit view cannot host a SwiftUI overlay of the window around it.

/// One line of a themed context menu.
struct ContextMenuEntry: Identifiable {
    enum Kind { case item, divider, group }
    let id = UUID()
    var kind = Kind.item
    var title = ""
    var icon: String?
    var destructive = false
    var enabled = true
    /// For `.group`: the choices, shown in place under the row when it is opened.
    var children: [ContextMenuEntry] = []
    var action: () -> Void = {}

    static func item(_ title: String, icon: String? = nil, destructive: Bool = false, enabled: Bool = true,
                     action: @escaping () -> Void) -> ContextMenuEntry {
        ContextMenuEntry(title: title, icon: icon, destructive: destructive, enabled: enabled, action: action)
    }
    static func divider() -> ContextMenuEntry { ContextMenuEntry(kind: .divider) }
    static func group(_ title: String, icon: String? = nil, _ children: [ContextMenuEntry], enabled: Bool = true) -> ContextMenuEntry {
        ContextMenuEntry(kind: .group, title: title, icon: icon, enabled: enabled, children: children)
    }
}

/// The menu itself: the app's panel with its rows. `close` runs before an action does, so an action that opens a dialog finds the
/// menu already gone.
struct ContextMenuView: View {
    let entries: [ContextMenuEntry]
    let close: () -> Void

    var body: some View {
        PanelChrome {
            VStack(alignment: .leading, spacing: 2) { ForEach(entries) { row($0) } }
                .padding(6).frame(minWidth: 210, alignment: .leading)
        }
        .environment(\.dismissPanel, close)
        .fixedSize()
    }

    @ViewBuilder private func row(_ entry: ContextMenuEntry) -> some View {
        switch entry.kind {
        case .divider:
            MenuDivider()
        case .item:
            button(entry)
        case .group:
            MenuGroup(title: entry.title, icon: entry.icon) { ForEach(entry.children) { button($0) } }
                .disabled(!entry.enabled)
        }
    }

    private func button(_ entry: ContextMenuEntry) -> some View {
        MenuItem(title: entry.title, icon: entry.icon, destructive: entry.destructive) {
            close()
            // After this click has finished: an action may open a dialog or rebuild the table the click came from.
            Task { @MainActor in entry.action() }
        }
        .disabled(!entry.enabled)
    }
}

/// Shows a `ContextMenuView` at a screen point. At most one is open: opening another, a click anywhere else, Esc, scrolling and
/// switching to another app all close it. It never takes the keyboard focus, so the table keeps its selection look underneath.
@MainActor
final class ThemedContextMenu {
    private static var current: ThemedContextMenu?
    /// Room around the menu for its shadow, which the window must not clip.
    static let shadowInset: CGFloat = 24
    static var isOpen: Bool { current != nil }
    /// The open menu's window frame, in screen coordinates (tests read it).
    static var openFrame: NSRect? { current?.panel.frame }
    /// The open menu's drawn view and window, so a test can render and click it.
    static var openContent: NSView? { current?.panel.contentView }
    static var openWindow: NSWindow? { current?.panel }

    static func show(_ entries: [ContextMenuEntry], palette: Palette, at screenPoint: NSPoint) {
        current?.close()
        let menu = ThemedContextMenu()
        current = menu
        menu.open(entries, palette: palette, at: screenPoint)
    }

    static func closeCurrent() { current?.close() }

    private final class MenuPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private let panel = MenuPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    private var monitors: [Any] = []
    private var resignObserver: NSObjectProtocol?

    private func open(_ entries: [ContextMenuEntry], palette: Palette, at point: NSPoint) {
        let inset = Self.shadowInset
        let host = NSHostingView(rootView: ContextMenuView(entries: entries, close: { Self.closeCurrent() })
            .padding(inset).environment(\.palette, palette))
        let size = host.fittingSize
        host.setFrameSize(size)
        panel.contentView = host
        panel.setContentSize(size)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .popUpMenu
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.transient, .ignoresCycle]

        // The menu's top-left corner sits at the pointer. Near the right or bottom edge of the screen it moves left or up to fit.
        let screen = NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) } ?? NSScreen.main
        var origin = NSPoint(x: point.x - inset, y: point.y - size.height + inset)
        if let visible = screen?.visibleFrame {
            let menuWidth = size.width - 2 * inset, menuHeight = size.height - 2 * inset
            if point.x + menuWidth > visible.maxX - 4 { origin.x = visible.maxX - 4 - menuWidth - inset }
            origin.x = max(origin.x, visible.minX + 4 - inset)
            if point.y - menuHeight < visible.minY + 4 { origin.y = point.y - inset }
            origin.y = min(origin.y, visible.maxY - size.height + inset - 4)
        }
        panel.setFrameOrigin(origin)
        panel.orderFrontRegardless()

        let local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]) { [weak self] event in
            guard let self else { return event }
            nonisolated(unsafe) let ev = event
            let drop = MainActor.assumeIsolated { self.handle(ev) == nil }
            return drop ? nil : event
        }
        if let local { monitors.append(local) }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown], handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }) { monitors.append(global) }
        resignObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
    }

    /// A click on the menu goes to its rows. A left click elsewhere only closes it (as a system menu does); a right click elsewhere
    /// closes it and goes on, so it can open the next menu.
    private func handle(_ event: NSEvent) -> NSEvent? {
        switch event.type {
        case .keyDown:
            guard event.keyCode == 53 else { return event }
            close(); return nil
        case .leftMouseDown:
            if event.window === panel { return event }
            close(); return nil
        case .rightMouseDown, .otherMouseDown:
            if event.window === panel { return event }
            close(); return event
        default:
            close(); return event
        }
    }

    private func close() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
        panel.orderOut(nil)
        if Self.current === self { Self.current = nil }
        // The click that closed the menu may still be running inside its view, so the view is released on the next turn, and this
        // object is kept until then.
        DispatchQueue.main.async { [self] in panel.contentView = nil }
    }
}
