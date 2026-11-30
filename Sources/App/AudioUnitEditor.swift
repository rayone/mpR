import Foundation
import AVFoundation
import AppKit
import CoreAudioKit

/// Shows a plug-in's own interface in a floating window, or says plainly that it has none.
@MainActor
final class AudioUnitEditorWindow {
    private var window: NSWindow?

    func show(for unit: AVAudioUnit, title: String) {
        if let w = window, w.isVisible, w.title == title { w.makeKeyAndOrderFront(nil); return }
        unit.auAudioUnit.requestViewController { [weak self] vc in
            Task { @MainActor in
                guard let self else { return }
                guard let vc else { self.noEditor(title); return }
                self.present(vc, title: title)
            }
        }
    }

    private func present(_ vc: NSViewController, title: String) {
        var size = vc.preferredContentSize
        if size.width < 50 || size.height < 50 { size = vc.view.frame.size }
        if size.width < 50 || size.height < 50 { size = vc.view.fittingSize }
        if size.width < 50 || size.height < 50 { size = NSSize(width: 640, height: 420) }
        let w = window ?? NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        w.title = title
        w.contentViewController = vc
        w.setContentSize(size)
        w.center()
        w.makeKeyAndOrderFront(nil)
        w.isReleasedWhenClosed = false
        window = w
    }

    private func noEditor(_ title: String) {
        let a = NSAlert()
        a.messageText = "\(title) has no editor of its own"
        a.informativeText = "This plug-in provides no window. It still processes the audio; use Bypass to compare."
        a.alertStyle = .informational
        a.runModal()
    }

    func close() { window?.close(); window = nil }
}
