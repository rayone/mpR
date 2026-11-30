import SwiftUI
import MetalKit

/// Metal waterfall driven by the post-effects master tap, drawn behind the play queue.
/// Drag to turn it like a 3D object, scroll or pinch to zoom, double-click to return to the preset view.
/// The orbit survives relaunch (UserDefaults "visualizerOrbit").
struct MetalVisualizer: NSViewRepresentable {
    let analyzer: SpectrumAnalyzer
    let palette: Palette
    let mode: WaterfallRenderer.Mode
    let camera: WaterfallRenderer.Camera
    let peak: Bool
    let decay: Float
    let playing: Bool
    var interactive: Bool = true
    /// Draw on a transparent background, so a cover behind this view shows through.
    var seeThrough: Bool = false
    /// Optional 8-stop cover-art ramp; falls back to `palette.rampHex` when nil.
    var rampHex: [UInt32]? = nil

    static let orbitKey = "visualizerOrbit"

    final class Coordinator { var renderer: WaterfallRenderer? }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> OrbitMTKView {
        let v = OrbitMTKView()
        v.device = MTLCreateSystemDefaultDevice()
        v.colorPixelFormat = .bgra8Unorm
        v.preferredFramesPerSecond = 60
        v.framebufferOnly = true
        if let dev = v.device, let r = WaterfallRenderer(device: dev) {
            r.camera = camera
            if let data = UserDefaults.standard.data(forKey: Self.orbitKey),
               let saved = try? JSONDecoder().decode(WaterfallRenderer.Orbit.self, from: data) { r.orbit = saved }
            v.delegate = r; v.renderer = r; context.coordinator.renderer = r
        }
        return v
    }

    func updateNSView(_ v: OrbitMTKView, context: Context) {
        v.interactive = interactive && mode.isInteractive3D
        guard let r = context.coordinator.renderer else { return }
        r.mode = mode; r.camera = camera; r.showPeak = peak
        r.autoOrbit = playing && mode.isInteractive3D
        r.seeThrough = seeThrough
        (v.layer as? CAMetalLayer)?.isOpaque = !seeThrough
        r.canvasHex = palette.canvasHex
        r.setRamp(rampHex ?? palette.rampHex, animated: true)
        if playing {
            v.isPaused = false
            let an = analyzer, dec = decay
            r.onFrame = { rr in rr.push(an.snapshot(decay: dec), peaks: an.peakHold, scope: an.scopePairs, audio: an.audioMetrics) } // a late display skips rows, never audio
        } else {
            // Pause the Metal draw loop while idle so GPU usage drops to zero; render one cleared frame.
            r.onFrame = nil
            r.clear()
            v.isPaused = true
            v.draw()
        }
    }
}

/// The MTKView that takes the orbit gestures. Events reach it only where no SwiftUI row covers it.
final class OrbitMTKView: MTKView {
    weak var renderer: WaterfallRenderer?
    var interactive = true { didSet { if interactive != oldValue { window?.invalidateCursorRects(for: self) } } }
    /// Radians of turn per point dragged, and pan sensitivity scaled by camera distance.
    static let dragGain: Float = 0.008
    static let panGain: Float = 0.0022
    private enum DragMode { case orbit, pan }
    private var dragMode: DragMode = .orbit
    private var lastDrag: (point: NSPoint, time: TimeInterval)?
    private var velocity = SIMD2<Float>.zero

    override var acceptsFirstResponder: Bool { interactive }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { interactive }
    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() {
        if interactive { addCursorRect(bounds, cursor: .openHand) }
    }

    override func mouseDown(with event: NSEvent) {
        guard interactive, let r = renderer else { return super.mouseDown(with: event) }
        if event.clickCount >= 2 { r.resetOrbit(animated: true); save(after: 0.35); return }
        beginDrag(with: event, mode: event.modifierFlags.contains(.shift) ? .pan : .orbit)
    }

    override func mouseDragged(with event: NSEvent) {
        if !continueDrag(with: event) { super.mouseDragged(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        if !endDrag(with: event) { super.mouseUp(with: event) }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard interactive, renderer != nil else { return super.rightMouseDown(with: event) }
        beginDrag(with: event, mode: .pan)
    }

    override func rightMouseDragged(with event: NSEvent) {
        if !continueDrag(with: event) { super.rightMouseDragged(with: event) }
    }

    override func rightMouseUp(with event: NSEvent) {
        if !endDrag(with: event) { super.rightMouseUp(with: event) }
    }

    private func beginDrag(with event: NSEvent, mode: DragMode) {
        renderer?.stopMotion()
        dragMode = mode
        lastDrag = (convert(event.locationInWindow, from: nil), event.timestamp)
        velocity = .zero
        NSCursor.closedHand.push()
    }

    private func continueDrag(with event: NSEvent) -> Bool {
        guard interactive, let r = renderer, let last = lastDrag else { return false }
        let p = convert(event.locationInWindow, from: nil)
        let dxPt = Float(p.x - last.point.x), dyPt = Float(p.y - last.point.y)
        if dragMode == .pan {
            r.pan(dx: -dxPt * Self.panGain, dy: -dyPt * Self.panGain)
        } else {
            // Dragging right turns the scene to the right; dragging up tilts the view down onto it.
            let dYaw = -dxPt * Self.dragGain, dPitch = -dyPt * Self.dragGain
            r.rotate(yaw: dYaw, pitch: dPitch)
            let dt = Float(max(event.timestamp - last.time, 1.0 / 240))
            velocity = velocity * 0.6 + SIMD2(dYaw, dPitch) / dt * 0.4
        }
        lastDrag = (p, event.timestamp)
        return true
    }

    private func endDrag(with event: NSEvent) -> Bool {
        guard interactive, let r = renderer, let last = lastDrag else { return false }
        NSCursor.pop()
        // Only a release that is still moving keeps turning; a stop-then-release does not.
        if dragMode == .orbit, event.timestamp - last.time < 0.06 { r.fling(velocity) }
        lastDrag = nil
        save(after: 0.7)
        return true
    }

    override func scrollWheel(with event: NSEvent) {
        guard interactive, let r = renderer else { return super.scrollWheel(with: event) }
        let dy = Float(event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 10)
        r.zoom(by: exp(-dy * 0.004))
        save(after: 0.3)
    }

    override func magnify(with event: NSEvent) {
        guard interactive, let r = renderer else { return super.magnify(with: event) }
        r.zoom(by: 1 / max(Float(1 + event.magnification), 0.2))
        save(after: 0.3)
    }

    private var saveWork: DispatchWorkItem?
    /// Saves after motion settles; the preset view is stored as "no orbit".
    private func save(after delay: TimeInterval) {
        saveWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let r = self?.renderer else { return }
            if let o = r.orbit, let data = try? JSONEncoder().encode(o) { UserDefaults.standard.set(data, forKey: MetalVisualizer.orbitKey) }
            else { UserDefaults.standard.removeObject(forKey: MetalVisualizer.orbitKey) }
        }
        saveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }
}
