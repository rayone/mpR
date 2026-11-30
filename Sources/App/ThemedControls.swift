import AppKit
import SwiftUI

// Replacements for system sliders, switches, segmented controls, popovers and inline editors.
// The system versions draw with the macOS accent and material, so they ignored the TokyoNight palette.

struct ThemedSlider: View {
    @Binding var value: Double
    var tint: Color? = nil
    /// Called once when a drag or click ends, so a caller can save the final value instead of every value along the way.
    var onEnd: (() -> Void)? = nil
    @Environment(\.palette) private var p
    var body: some View {
        GeometryReader { g in
            let f = min(max(value, 0), 1)
            ZStack(alignment: .leading) {
                Capsule().fill(p.element).frame(height: 4)
                Capsule().fill(tint ?? p.accent).frame(width: g.size.width * f, height: 4)
                Circle().fill(p.foreground).frame(width: 11, height: 11).offset(x: g.size.width * f - 5.5)
            }
            .frame(height: g.size.height).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value = min(max($0.location.x / g.size.width, 0), 1) }
                .onEnded { _ in onEnd?() })
        }.frame(height: 18)
    }
}

struct ThemedToggle<Label: View>: View {
    @Binding var isOn: Bool
    @ViewBuilder var label: Label
    @Environment(\.palette) private var p
    var body: some View {
        Button { isOn.toggle() } label: {
            HStack(spacing: 10) {
                label.frame(maxWidth: .infinity, alignment: .leading)
                // The app's one on/off rule: green when on, neutral hairline/foreground when off (red stays reserved for destructive actions).
                ZStack(alignment: isOn ? .trailing : .leading) {
                    Capsule().fill(isOn ? p.green : p.hairline).frame(width: 34, height: 20)
                    Circle().fill(isOn ? p.canvas : p.foreground).frame(width: 14, height: 14).padding(3)
                }
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

struct SegmentedControl<T: Hashable>: View {
    let options: [(T, String)]
    @Binding var selection: T
    @Environment(\.palette) private var p
    var body: some View {
        HStack(spacing: 2) {
            ForEach(options.indices, id: \.self) { i in
                let value = options[i].0
                Button { selection = value } label: {
                    Text(options[i].1).font(.system(size: 11.5, weight: .medium)).frame(maxWidth: .infinity).frame(height: 24)
                        .background(selection == value ? p.selection : .clear, in: RoundedRectangle(cornerRadius: 5))
                        .foregroundStyle(selection == value ? p.accent : p.secondary)
                }.buttonStyle(.plain)
            }
        }.padding(2).background(p.element, in: RoundedRectangle(cornerRadius: 7))
    }
}

struct ThemedField: View {
    @Binding var text: String
    let prompt: String
    @Environment(\.palette) private var p
    var body: some View {
        TextField(prompt, text: $text).textFieldStyle(.plain).font(.system(size: 12.5))
            .padding(.horizontal, 10).frame(height: 28).background(p.element, in: RoundedRectangle(cornerRadius: 7))
    }
}

struct PanelChrome<Content: View>: View {
    @Environment(\.palette) private var p
    @ViewBuilder var content: Content
    var body: some View {
        content.background(p.panel, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(p.hairline, lineWidth: 1))
            .shadow(color: .black.opacity(0.35), radius: 16, y: 6)
    }
}

// MARK: Shared Inline Edit (red I-beam pointer + double-click borderless editor with red blinking caret)

@MainActor
enum InlineEdit {
    private static let nightCursor = makeIBeamCursor(fill: NSColor(Palette.night.red), halo: NSColor(Palette.night.well).withAlphaComponent(0.9))
    private static let dayCursor = makeIBeamCursor(fill: NSColor(Palette.day.red), halo: NSColor.white.withAlphaComponent(0.92))
    private static let nightQueueCursor = makeQueueCursor(fill: NSColor(Palette.night.green), halo: NSColor(Palette.night.well).withAlphaComponent(0.95))
    private static let dayQueueCursor = makeQueueCursor(fill: NSColor(Palette.day.green), halo: NSColor.white.withAlphaComponent(0.95))

    /// Red I-beam pointer shown when hovering over any double-click-editable field (Library cells and Saved Set titles).
    static func cursor(for palette: Palette) -> NSCursor {
        palette.isDark ? nightCursor : dayCursor
    }

    /// Green pointing-hand cursor shown when hovering over the first Library column to queue a track.
    static func queueCursor(for palette: Palette) -> NSCursor {
        palette.isDark ? nightQueueCursor : dayQueueCursor
    }

    /// Focuses `field`, sets its blinking insertion caret to `palette.red`, and places the caret at the double-click point (or end if nil).
    static func activate(_ field: NSTextField, in window: NSWindow?, palette: Palette, clickLocationInWindow: NSPoint? = nil) {
        window?.makeFirstResponder(field)
        guard let textView = field.currentEditor() as? NSTextView else { return }
        textView.insertionPointColor = NSColor(palette.red)
        field.layoutSubtreeIfNeeded()
        if let container = textView.textContainer {
            textView.layoutManager?.ensureLayout(for: container)
        }
        let length = (textView.string as NSString).length
        let location: Int
        if let clickLocationInWindow {
            let local = textView.convert(clickLocationInWindow, from: nil)
            let raw = textView.characterIndexForInsertion(at: local)
            location = raw == NSNotFound ? length : min(max(raw, 0), length)
        } else {
            location = length
        }
        let range = NSRange(location: location, length: 0)
        textView.selectedRange = range
        textView.scrollRangeToVisible(range)
        textView.updateInsertionPointStateAndRestartTimer(true)
    }

    /// Restores the window's shared field editor caret colour before tearing down an inline editor.
    static func deactivate(_ field: NSTextField) {
        (field.currentEditor() as? NSTextView)?.insertionPointColor = nil
    }

    private static func makeQueueCursor(fill: NSColor, halo: NSColor) -> NSCursor {
        let size = NSSize(width: 22, height: 22)
        let image = NSImage(size: size, flipped: true) { rect in
            let outline = NSImage(systemSymbolName: "hand.point.up.left", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 16, weight: .bold).applying(.init(paletteColors: [halo])))
            let hand = NSImage(systemSymbolName: "hand.point.up.left.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 16, weight: .regular).applying(.init(paletteColors: [fill])))
            if let outline, let hand {
                let drawRect = NSRect(x: 2, y: 1, width: rect.width - 3, height: rect.height - 2)
                for dx in [-1.0, 1.0, 0.0] {
                    for dy in [-1.0, 1.0, 0.0] where dx != 0 || dy != 0 {
                        outline.draw(in: drawRect.offsetBy(dx: dx, dy: dy))
                    }
                }
                hand.draw(in: drawRect)
                return true
            }
            // Fallback clean green pointing hand silhouette.
            fill.setFill()
            NSBezierPath(ovalIn: NSRect(x: 4, y: 2, width: 10, height: 14)).fill()
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: 6, y: 3))
    }

    private static func makeIBeamCursor(fill: NSColor, halo: NSColor) -> NSCursor {
        let size = NSSize(width: 16, height: 18)
        let image = NSImage(size: size, flipped: true) { _ in
            let path = NSBezierPath()
            path.move(to: NSPoint(x: 8, y: 3))
            path.line(to: NSPoint(x: 8, y: 15))
            path.move(to: NSPoint(x: 5, y: 3))
            path.line(to: NSPoint(x: 11, y: 3))
            path.move(to: NSPoint(x: 5, y: 15))
            path.line(to: NSPoint(x: 11, y: 15))
            path.lineCapStyle = .round
            path.lineWidth = 3.0
            halo.setStroke()
            path.stroke()
            path.lineWidth = 1.6
            fill.setStroke()
            path.stroke()
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: 8, y: 9))
    }
}

/// Single-line label matching `LibraryTable`'s inline edit interaction:
/// hover changes pointer to the red I-beam, single-click selects, double-click opens borderless edit mode with a red blinking caret.
struct InlineEditableLabel: NSViewRepresentable {
    var text: String
    var palette: Palette
    var isEditable = true
    var maxLength: Int? = nil
    var onSelect: () -> Void
    var onCommit: (String) -> Void

    func makeNSView(context: Context) -> HostView {
        let view = HostView()
        view.configure(text: text, palette: palette, isEditable: isEditable, maxLength: maxLength, onSelect: onSelect, onCommit: onCommit)
        return view
    }

    func updateNSView(_ nsView: HostView, context: Context) {
        nsView.configure(text: text, palette: palette, isEditable: isEditable, maxLength: maxLength, onSelect: onSelect, onCommit: onCommit)
    }

    @MainActor
    final class HostView: NSView, NSTextFieldDelegate {
        private let label = NSTextField(labelWithString: "")
        private var editor: NSTextField?
        private var pendingClick: DispatchWorkItem?
        private var editCancelled = false
        private var currentText = ""
        private var palette = Palette.night
        private var isEditable = true
        private var maxLength: Int?
        private var onSelect: () -> Void = {}
        private var onCommit: (String) -> Void = { _ in }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            label.translatesAutoresizingMaskIntoConstraints = false
            label.font = .systemFont(ofSize: 12.5)
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: leadingAnchor),
                label.trailingAnchor.constraint(equalTo: trailingAnchor),
                label.centerYAnchor.constraint(equalTo: centerYAnchor)
            ])
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        func configure(text: String, palette: Palette, isEditable: Bool, maxLength: Int?, onSelect: @escaping () -> Void, onCommit: @escaping (String) -> Void) {
            self.currentText = text
            self.palette = palette
            self.isEditable = isEditable
            self.maxLength = maxLength
            self.onSelect = onSelect
            self.onCommit = onCommit
            label.stringValue = text
            label.textColor = NSColor(palette.foreground)
            editor?.textColor = NSColor(palette.foreground)
        }

        private var activeCursor: NSCursor {
            (isEditable && editor == nil) ? InlineEdit.cursor(for: palette) : .arrow
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            for area in trackingAreas where area.userInfo?["inlinePointer"] != nil { removeTrackingArea(area) }
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .cursorUpdate, .activeAlways, .inVisibleRect],
                                           owner: self, userInfo: ["inlinePointer": true]))
        }

        override func resetCursorRects() { addCursorRect(bounds, cursor: activeCursor) }
        override func mouseMoved(with event: NSEvent) { activeCursor.set() }
        override func cursorUpdate(with event: NSEvent) { activeCursor.set() }

        override func mouseDown(with event: NSEvent) {
            guard editor == nil else { super.mouseDown(with: event); return }
            let plain = event.modifierFlags.intersection([.shift, .command, .control, .option]).isEmpty
            guard plain else { super.mouseDown(with: event); return }
            if event.clickCount == 2, isEditable {
                pendingClick?.cancel()
                pendingClick = nil
                beginEdit(clickLocationInWindow: event.locationInWindow)
            } else if event.clickCount == 1 {
                pendingClick?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    self?.pendingClick = nil
                    self?.onSelect()
                }
                pendingClick = work
                DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
            }
        }

        private func beginEdit(clickLocationInWindow: NSPoint? = nil) {
            guard editor == nil else { return }
            layoutSubtreeIfNeeded()
            let initial = maxLength.map { String(currentText.prefix($0)) } ?? currentText
            let field = NSTextField(frame: NSRect(x: 0, y: label.frame.minY, width: max(bounds.width - 4, 120), height: max(label.frame.height, 18)))
            field.stringValue = initial
            field.font = label.font
            field.textColor = NSColor(palette.foreground)
            field.isBordered = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.cell?.usesSingleLineMode = true
            field.cell?.isScrollable = true
            field.delegate = self
            addSubview(field)
            label.isHidden = true
            editCancelled = false
            editor = field
            InlineEdit.activate(field, in: window, palette: palette, clickLocationInWindow: clickLocationInWindow)
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let limit = maxLength, let field = editor, field.stringValue.count > limit else { return }
            let clamped = String(field.stringValue.prefix(limit))
            field.stringValue = clamped
            if let tv = field.currentEditor() as? NSTextView {
                tv.string = clamped
                let end = NSRange(location: (clamped as NSString).length, length: 0)
                tv.selectedRange = end
                tv.scrollRangeToVisible(end)
            }
        }

        private func finishEdit(commit: Bool) {
            guard let field = editor else { return }
            editor = nil
            let updated = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            InlineEdit.deactivate(field)
            label.isHidden = false
            field.removeFromSuperview()
            if commit && !updated.isEmpty && updated != currentText {
                currentText = updated
                label.stringValue = updated
                onCommit(updated)
            }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil {
                pendingClick?.cancel()
                pendingClick = nil
                let cancelled = editCancelled
                editCancelled = false
                finishEdit(commit: !cancelled)
            }
            super.viewWillMove(toWindow: newWindow)
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            let cancelled = editCancelled
            editCancelled = false
            finishEdit(commit: !cancelled)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                finishEdit(commit: true)
                window?.makeFirstResponder(nil)
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                editCancelled = true
                finishEdit(commit: false)
                window?.makeFirstResponder(nil)
                return true
            }
            return false
        }
    }
}
