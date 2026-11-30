import AppKit
import SwiftUI

/// Row background for `NSTableView` group rows, themed to match mpR's `Palette` and pinning cleanly while scrolling.
final class LibraryGroupRowView: NSTableRowView {
    var palette = Palette.night
    var depth = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func drawBackground(in dirtyRect: NSRect) {
        let fill = depth == 0 ? palette.panel : palette.canvas.opacity(0.95)
        NSColor(fill).setFill()
        dirtyRect.fill()
        NSColor(palette.hairline).withAlphaComponent(depth == 0 ? 0.55 : 0.3).setFill()
        NSRect(x: dirtyRect.minX, y: 0, width: dirtyRect.width, height: 1).fill()
        NSRect(x: dirtyRect.minX, y: bounds.height - 1, width: dirtyRect.width, height: 1).fill()
    }
}

/// Full-width header cell for a Library group row: disclosure chevron, 1-click `[+]` queue button,
/// optional `+ neighbours` pill for exact Camelot keys, group title, and live summary metrics.
final class LibraryGroupCell: NSTableCellView {
    private let disclosure = NSButton()
    private let queueButton = NSButton()
    private let neighboursButton = NSButton()
    private let titleLabel = NSTextField(labelWithString: "")
    private let summaryLabel = NSTextField(labelWithString: "")
    private let stack = NSStackView()
    private var leadingConstraint: NSLayoutConstraint!

    private var header: GroupHeader?
    var palette = Palette.night
    var onToggle: ((String, Bool) -> Void)?
    var onEnqueue: ((GroupHeader, Bool) -> Void)?
    var onSelectGroup: ((GroupHeader, Bool) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
        setupViews()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func setupViews() {
        disclosure.isBordered = false
        disclosure.bezelStyle = .inline
        disclosure.imagePosition = .imageOnly
        disclosure.target = self
        disclosure.action = #selector(toggleTapped)
        disclosure.setContentHuggingPriority(.required, for: .horizontal)

        queueButton.isBordered = false
        queueButton.bezelStyle = .inline
        queueButton.imagePosition = .imageOnly
        queueButton.image = NSImage(systemSymbolName: "text.badge.plus", accessibilityDescription: "Add group to queue")
        queueButton.target = self
        queueButton.action = #selector(enqueueTapped)
        queueButton.setContentHuggingPriority(.required, for: .horizontal)

        neighboursButton.isBordered = false
        neighboursButton.bezelStyle = .inline
        neighboursButton.title = "+ neighbours"
        neighboursButton.font = .systemFont(ofSize: 10.5, weight: .medium)
        neighboursButton.target = self
        neighboursButton.action = #selector(neighboursTapped)
        neighboursButton.setContentHuggingPriority(.required, for: .horizontal)

        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        summaryLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.maximumNumberOfLines = 1
        summaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        for v in [disclosure, queueButton, titleLabel, neighboursButton, summaryLabel] { stack.addArrangedSubview(v) }
        addSubview(stack)

        leadingConstraint = stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10)
        NSLayoutConstraint.activate([
            leadingConstraint,
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            disclosure.widthAnchor.constraint(equalToConstant: 16),
            queueButton.widthAnchor.constraint(equalToConstant: 20)
        ])
    }

    func configure(header: GroupHeader, collapsed: Bool, palette: Palette) {
        self.header = header
        self.palette = palette
        leadingConstraint.constant = header.depth == 0 ? 10 : 26

        let chevron = collapsed ? "chevron.right" : "chevron.down"
        disclosure.image = NSImage(systemSymbolName: chevron, accessibilityDescription: collapsed ? "Expand" : "Collapse")
        disclosure.contentTintColor = NSColor(palette.secondary)
        disclosure.toolTip = collapsed ? "Expand group (⌥-click for all)" : "Collapse group (⌥-click for all)"

        let canQueue = header.eligibleCount > 0
        queueButton.isEnabled = canQueue
        queueButton.contentTintColor = NSColor(canQueue ? palette.accent : palette.muted)
        queueButton.toolTip = queueTooltip(for: header)

        neighboursButton.isHidden = header.camelotCode == nil
        neighboursButton.contentTintColor = NSColor(palette.green)
        if let code = header.camelotCode {
            let nbrs = CamelotKey.neighbours(of: code).sorted().joined(separator: ", ")
            neighboursButton.toolTip = "Queue \(code) plus distance-1 compatible keys (\(nbrs))"
        }

        titleLabel.stringValue = header.title
        titleLabel.font = .systemFont(ofSize: header.depth == 0 ? 12.5 : 12, weight: header.depth == 0 ? .semibold : .medium)
        titleLabel.textColor = NSColor(header.depth == 0 ? palette.foreground : palette.secondary)

        summaryLabel.stringValue = formatSummary(header)
        summaryLabel.textColor = NSColor(palette.muted)
        summaryLabel.toolTip = header.skippedSummary.map { "Skipped on queue: \($0)" } ?? ""
    }

    private func queueTooltip(for h: GroupHeader) -> String {
        guard h.eligibleCount > 0 else {
            return h.skippedSummary.map { "No ready tracks to queue (\($0))" } ?? "No tracks to queue"
        }
        var base = "Add \(h.eligibleCount) track\(h.eligibleCount == 1 ? "" : "s") from \(h.title) to queue"
        if let skip = h.skippedSummary { base += " (skipping \(skip))" }
        if h.camelotCode != nil { base += " · ⌥-click to include neighbours" }
        return base
    }

    private func formatSummary(_ h: GroupHeader) -> String {
        var parts: [String] = []
        parts.append("\(h.trackCount) track\(h.trackCount == 1 ? "" : "s")")
        if h.totalDuration > 0 { parts.append(Self.formatDuration(h.totalDuration)) }
        if let bpm = h.bpmRange {
            let lo = Int(bpm.lowerBound.rounded()), hi = Int(bpm.upperBound.rounded())
            parts.append(lo == hi ? "\(lo) BPM" : "\(lo)–\(hi) BPM")
        }
        if let keys = h.keySummary, h.camelotCode == nil { parts.append(keys) }
        let skipped = h.trackCount - h.eligibleCount
        if skipped > 0 { parts.append("\(skipped) not ready") }
        if h.hasUntrustedGrid { parts.append("untrusted grid") }
        return parts.joined(separator: " · ")
    }

    private static func formatDuration(_ seconds: Double) -> String {
        let total = Int(max(0, seconds))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    @objc private func toggleTapped() {
        guard let header else { return }
        let all = NSApp.currentEvent?.modifierFlags.contains(.option) == true
        onToggle?(header.id, all)
    }

    @objc private func enqueueTapped() {
        guard let header, header.eligibleCount > 0 else { return }
        let neighbours = header.camelotCode != nil && (NSApp.currentEvent?.modifierFlags.contains(.option) == true)
        onEnqueue?(header, neighbours)
    }

    @objc private func neighboursTapped() {
        guard let header, header.camelotCode != nil else { return }
        onEnqueue?(header, true)
    }

    override func mouseDown(with event: NSEvent) {
        guard let header else { super.mouseDown(with: event); return }
        let extend = event.modifierFlags.contains(.command)
        onSelectGroup?(header, extend)
    }
}
