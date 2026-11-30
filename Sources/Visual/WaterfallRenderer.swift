import Foundation
import Metal
import MetalKit
import simd

/// Metal renderer for all 7 visualizer animations driven by one lock-free ring buffer (`SpectrumAnalyzer`).
final class WaterfallRenderer: NSObject, MTKViewDelegate {
    enum Mode: String, CaseIterable, Identifiable {
        case waterfall = "3D Waterfall"
        case orbital = "Orbital Tunnel"
        case towers = "3D EQ Towers"
        case phase = "Stereo Phase"
        case aurora = "Harmonic Aurora"
        case mirror = "Mirrored Horizon"
        case flat = "Spectrum + History"
        var id: String { rawValue }
        var isInteractive3D: Bool {
            switch self {
            case .waterfall, .orbital, .towers, .mirror, .phase, .aurora: true
            case .flat: false
            }
        }
        func next(forward: Bool = true) -> Mode {
            let all = Self.allCases
            guard let i = all.firstIndex(of: self) else { return .waterfall }
            return all[(i + (forward ? 1 : all.count - 1)) % all.count]
        }
    }

    enum Camera: String, CaseIterable, Identifiable {
        case low = "Low angle", overhead = "Overhead", front = "Front"
        var id: String { rawValue }
    }

    /// A camera on a sphere around the preset's target; yaw is wrapped to ±π, pitch, distance, and pan are clamped.
    struct Orbit: Codable, Equatable {
        var yaw: Float
        var pitch: Float
        var distance: Float
        var panX: Float = 0
        var panY: Float = 0
        static let pitchRange: ClosedRange<Float> = (1 * .pi / 180)...(88 * .pi / 180)
        static let distanceRange: ClosedRange<Float> = 1.3...7.0
        static let panRange: ClosedRange<Float> = -1.8...1.8

        enum CodingKeys: String, CodingKey { case yaw, pitch, distance, panX, panY }

        init(yaw: Float, pitch: Float, distance: Float, panX: Float = 0, panY: Float = 0) {
            self.yaw = yaw; self.pitch = pitch; self.distance = distance; self.panX = panX; self.panY = panY
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            yaw = try c.decode(Float.self, forKey: .yaw)
            pitch = try c.decode(Float.self, forKey: .pitch)
            distance = try c.decode(Float.self, forKey: .distance)
            panX = try c.decodeIfPresent(Float.self, forKey: .panX) ?? 0
            panY = try c.decodeIfPresent(Float.self, forKey: .panY) ?? 0
        }

        func clamped() -> Orbit {
            var y = yaw.isFinite ? yaw.truncatingRemainder(dividingBy: 2 * .pi) : 0
            if y > .pi { y -= 2 * .pi } else if y < -.pi { y += 2 * .pi }
            let p = pitch.isFinite ? pitch : Self.pitchRange.lowerBound
            let d = distance.isFinite ? distance : Self.distanceRange.lowerBound
            let px = panX.isFinite ? panX : 0
            let py = panY.isFinite ? panY : 0
            return Orbit(yaw: y, pitch: min(max(p, Self.pitchRange.lowerBound), Self.pitchRange.upperBound),
                         distance: min(max(d, Self.distanceRange.lowerBound), Self.distanceRange.upperBound),
                         panX: min(max(px, Self.panRange.lowerBound), Self.panRange.upperBound),
                         panY: min(max(py, Self.panRange.lowerBound), Self.panRange.upperBound))
        }
    }

    private static func preset(_ c: Camera) -> (eye: SIMD3<Float>, target: SIMD3<Float>, fov: Float) {
        switch c {
        case .low:      ([0, 0.62, 1.55], [0, 0.12, -1.25], 0.72)
        case .overhead: ([0, 3.4, -0.9], [0, 0, -1.55], 0.70)
        case .front:    ([0, 0.48, 2.25], [0, 0.42, -0.2], 0.62)
        }
    }

    static func home(_ c: Camera) -> Orbit {
        let p = preset(c), d = p.eye - p.target
        return Orbit(yaw: atan2(d.x, d.z), pitch: atan2(d.y, (d.x * d.x + d.z * d.z).squareRoot()), distance: length(d))
    }

    static let bins = SpectrumAnalyzer.bins
    static let scopeCount = SpectrumAnalyzer.scopeCount
    static let rows = 160

    struct Uniforms {
        var mvp = matrix_identity_float4x4
        var ramp: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) = (.zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero)
        var canvas = SIMD4<Float>(0, 0, 0, 1)
        var grid = SIMD4<Float>(Float(bins), Float(rows), 0, 1.0)
        var params = SIMD4<Float>(0.30, 1, 0, 0)       // flatSplit, peakOn, seeThrough, time
        var audio = SIMD4<Float>(0, 0, 0.5, 0)          // bassPulse, energy, centroid, stereoWidth
        var eyePos = SIMD4<Float>(0, 0.62, 1.55, 0)     // xyz eye, w passFlag
    }

    private struct Pipelines {
        let water, peak, orbital, tower, phaseBg, phaseOrb, phaseGimbal, aurora, flat: MTLRenderPipelineState
        let depthWrite: MTLDepthStencilState
        let depthReadOnly: MTLDepthStencilState
    }

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private var pipes: Pipelines!
    private var depthTex: MTLTexture?
    private var histShadow: [Float]
    private var peakShadow: [Float]
    private var scopeShadow = [SIMD2<Float>](repeating: .zero, count: WaterfallRenderer.scopeCount)
    private var audioShadow = SIMD4<Float>(0, 0, 0.5, 0)
    private static let inflight = 3
    private let slots: [(history: MTLBuffer, peak: MTLBuffer, scope: MTLBuffer)]
    private var slotIndex = 0
    private let gate = DispatchSemaphore(value: WaterfallRenderer.inflight)
    private let indexBuf: MTLBuffer
    private let cubeBuf: MTLBuffer
    private let auroraIndexBuf: MTLBuffer
    private let orbIndexBuf: MTLBuffer
    private let indexCount: Int
    private let auroraIndexCount: Int
    private let orbIndexCount: Int
    private(set) var newest = 0

    var mode: Mode = .waterfall
    var camera: Camera = .low
    var autoOrbit = false
    var orbit: Orbit? { didSet { if let o = orbit, o != o.clamped() { orbit = o.clamped() } } }
    var currentOrbit: Orbit { orbit ?? Self.home(camera) }
    private var spin = SIMD2<Float>.zero
    private var easing: (from: Orbit, to: Orbit, start: Double)?
    private var lastAdvance: Double = 0
    private var elapsedTime: Float = 0
    var canvasHex: UInt32 = 0x1a1b26
    var seeThrough = false
    var rampHex: [UInt32] = [0x16161e, 0x394b70, 0x7aa2f7, 0x7dcfff, 0x9ece6a, 0xe0af68, 0xff9e64, 0xf7768e] {
        didSet {
            guard !updatingRamp else { return }
            rampEasing = nil
            displayedRamp = Self.unpackRamp(rampHex)
        }
    }
    private var displayedRamp: [SIMD4<Float>] = WaterfallRenderer.unpackRamp([0x16161e, 0x394b70, 0x7aa2f7, 0x7dcfff, 0x9ece6a, 0xe0af68, 0xff9e64, 0xf7768e])
    private var rampEasing: (from: [SIMD4<Float>], to: [SIMD4<Float>], start: Double)?
    private var updatingRamp = false
    var showPeak = true
    var onFrame: ((WaterfallRenderer) -> Void)?
    private(set) var lastError: String?

    init?(device: MTLDevice, pixelFormat: MTLPixelFormat = .bgra8Unorm) {
        self.device = device
        guard let q = device.makeCommandQueue() else { return nil }
        var made: [(history: MTLBuffer, peak: MTLBuffer, scope: MTLBuffer)] = []
        for _ in 0..<Self.inflight {
            guard let hb = device.makeBuffer(length: Self.rows * Self.bins * MemoryLayout<Float>.size, options: .storageModeShared),
                  let pb = device.makeBuffer(length: Self.bins * MemoryLayout<Float>.size, options: .storageModeShared),
                  let sb = device.makeBuffer(length: Self.scopeCount * MemoryLayout<SIMD2<Float>>.size, options: .storageModeShared) else { return nil }
            memset(hb.contents(), 0, hb.length); memset(pb.contents(), 0, pb.length); memset(sb.contents(), 0, sb.length)
            made.append((hb, pb, sb))
        }
        queue = q; slots = made
        histShadow = [Float](repeating: 0, count: Self.rows * Self.bins)
        peakShadow = [Float](repeating: 0, count: Self.bins)
        let idx = Self.makeGridIndices(cols: Self.bins, rows: Self.rows)
        indexCount = idx.count
        let aIdx = Self.makeGridIndices(cols: 128, rows: 16)
        auroraIndexCount = aIdx.count
        let oIdx = Self.makeGridIndices(cols: 193, rows: 129)
        orbIndexCount = oIdx.count
        let cubeData = Self.makeUnitCube()
        guard let ib = device.makeBuffer(bytes: idx, length: idx.count * 4, options: .storageModeShared),
              let ab = device.makeBuffer(bytes: aIdx, length: aIdx.count * 4, options: .storageModeShared),
              let ob = device.makeBuffer(bytes: oIdx, length: oIdx.count * 4, options: .storageModeShared),
              let cb = device.makeBuffer(bytes: cubeData, length: cubeData.count * MemoryLayout<Float>.size, options: .storageModeShared) else { return nil }
        indexBuf = ib; auroraIndexBuf = ab; orbIndexBuf = ob; cubeBuf = cb
        super.init()
        do { pipes = try Self.buildPipelines(device: device, pixelFormat: pixelFormat) }
        catch { lastError = "\(error)"; return nil }
    }

    private static func buildPipelines(device: MTLDevice, pixelFormat: MTLPixelFormat) throws -> Pipelines {
        let lib = try device.makeLibrary(source: VisualizerShaders.source, options: nil)
        func pipe(_ v: String, _ f: String, blend: Bool = false, additive: Bool = false) throws -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = lib.makeFunction(name: v); d.fragmentFunction = lib.makeFunction(name: f)
            let att = d.colorAttachments[0]!
            att.pixelFormat = pixelFormat
            if blend || additive {
                att.isBlendingEnabled = true
                att.rgbBlendOperation = .add; att.alphaBlendOperation = .add
                att.sourceRGBBlendFactor = .one
                att.destinationRGBBlendFactor = additive ? .one : .oneMinusSourceAlpha
                att.sourceAlphaBlendFactor = .one
                att.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            d.depthAttachmentPixelFormat = .depth32Float
            return try device.makeRenderPipelineState(descriptor: d)
        }
        let dsWrite = MTLDepthStencilDescriptor(); dsWrite.depthCompareFunction = .less; dsWrite.isDepthWriteEnabled = true
        let dsRead = MTLDepthStencilDescriptor(); dsRead.depthCompareFunction = .lessEqual; dsRead.isDepthWriteEnabled = false
        return Pipelines(
            water: try pipe("wf_vertex", "wf_fragment"),
            peak: try pipe("peak_vertex", "peak_fragment", additive: true),
            orbital: try pipe("orbital_vertex", "orbital_fragment", blend: true),
            tower: try pipe("tower_vertex", "tower_fragment", blend: true),
            phaseBg: try pipe("phase_bg_vertex", "phase_bg_fragment", blend: true),
            phaseOrb: try pipe("phase_orb_vertex", "phase_orb_fragment", blend: true),
            phaseGimbal: try pipe("phase_gimbal_vertex", "phase_gimbal_fragment", blend: true),
            aurora: try pipe("aurora_vertex", "aurora_fragment", blend: true),
            flat: try pipe("flat_vertex", "flat_fragment"),
            depthWrite: device.makeDepthStencilState(descriptor: dsWrite)!,
            depthReadOnly: device.makeDepthStencilState(descriptor: dsRead)!
        )
    }

    func push(_ levels: [Float], peaks: [Float]? = nil, scope: [SIMD2<Float>]? = nil, audio: SIMD4<Float> = .zero) {
        guard levels.count == Self.bins else { return }
        newest = (newest + 1) % Self.rows
        histShadow.replaceSubrange(newest * Self.bins..<(newest + 1) * Self.bins, with: levels)
        if let p = peaks, p.count == Self.bins { peakShadow = p }
        if let s = scope, s.count == Self.scopeCount { scopeShadow = s }
        audioShadow = audio
    }

    func clear() {
        histShadow.withUnsafeMutableBytes { _ = memset($0.baseAddress!, 0, $0.count) }
        peakShadow.withUnsafeMutableBytes { _ = memset($0.baseAddress!, 0, $0.count) }
        scopeShadow.withUnsafeMutableBytes { _ = memset($0.baseAddress!, 0, $0.count) }
        audioShadow = SIMD4(0, 0, 0.5, 0)
    }

    private func cameraView(aspect: Float) -> (mvp: float4x4, eye: SIMD3<Float>) {
        func persp(_ fov: Float, _ a: Float, _ n: Float, _ f: Float) -> float4x4 {
            let y = 1 / tan(fov / 2), x = y / a, z = f / (n - f)
            return float4x4(columns: (SIMD4(x, 0, 0, 0), SIMD4(0, y, 0, 0), SIMD4(0, 0, z, -1), SIMD4(0, 0, z * n, 0)))
        }
        func look(_ eye: SIMD3<Float>, _ at: SIMD3<Float>, _ up: SIMD3<Float>) -> float4x4 {
            let f = normalize(at - eye), s = normalize(cross(f, up)), u = cross(s, f)
            return float4x4(columns: (SIMD4(s.x, u.x, -f.x, 0), SIMD4(s.y, u.y, -f.y, 0), SIMD4(s.z, u.z, -f.z, 0),
                                       SIMD4(-dot(s, eye), -dot(u, eye), dot(f, eye), 1)))
        }
        let (baseTarget, fov): (SIMD3<Float>, Float) = switch mode {
        case .orbital: ([0, 0.12, -1.6], 0.84)
        case .phase:   ([0, 0.10, 0.0], 0.72)
        case .aurora:  ([0, 0.34, -0.45], 0.74)
        default:       (Self.preset(camera).target, Self.preset(camera).fov)
        }
        var o = currentOrbit
        if autoOrbit && orbit == nil && easing == nil && spin == .zero {
            o.yaw += sin(elapsedTime * 0.25) * 0.16
            o.pitch = min(max(o.pitch + cos(elapsedTime * 0.19) * 0.03, Orbit.pitchRange.lowerBound), Orbit.pitchRange.upperBound)
        }
        let cp = cos(o.pitch)
        var eye = baseTarget + o.distance * SIMD3(sin(o.yaw) * cp, sin(o.pitch), cos(o.yaw) * cp)
        if mode == .waterfall || mode == .mirror {
            let dx = max(abs(eye.x) - 1.6, 0), dz = max(eye.z, -3.2 - eye.z, 0)
            let outside = (dx * dx + dz * dz).squareRoot(), s = min(outside / 0.6, 1)
            eye.y = max(eye.y, 1.15 * (1 - s * s * (3 - 2 * s)))
        }
        let fwd = normalize(baseTarget - eye)
        let right = normalize(cross(fwd, SIMD3<Float>(0, 1, 0)))
        let camUp = cross(right, fwd)
        let panOffset = right * o.panX + camUp * o.panY
        let target = baseTarget + panOffset
        eye += panOffset
        return (persp(fov, aspect, 0.05, 30) * look(eye, target, [0, 1, 0]), eye)
    }

    func rotate(yaw: Float, pitch: Float) {
        easing = nil; spin = .zero
        var o = currentOrbit; o.yaw += yaw; o.pitch += pitch; orbit = o
    }

    func pan(dx: Float, dy: Float) {
        guard dx.isFinite, dy.isFinite else { return }
        easing = nil; spin = .zero
        var o = currentOrbit
        o.panX += dx * o.distance
        o.panY += dy * o.distance
        orbit = o
    }

    func zoom(by factor: Float) {
        guard factor.isFinite, factor > 0 else { return }
        easing = nil
        var o = currentOrbit; o.distance *= factor; orbit = o
    }

    func fling(_ velocity: SIMD2<Float>) {
        guard velocity.x.isFinite, velocity.y.isFinite else { return }
        spin = simd_clamp(velocity, SIMD2(repeating: -6), SIMD2(repeating: 6))
    }

    func stopMotion() { spin = .zero; easing = nil }

    func resetOrbit(animated: Bool, now: Double = ProcessInfo.processInfo.systemUptime) {
        spin = .zero
        if animated, orbit != nil { easing = (currentOrbit, Self.home(camera), now) } else { easing = nil; orbit = nil }
    }

    private static func unpackHex(_ h: UInt32) -> SIMD4<Float> {
        SIMD4(Float(h >> 16 & 255) / 255, Float(h >> 8 & 255) / 255, Float(h & 255) / 255, 1)
    }

    private static func unpackRamp(_ hex: [UInt32]) -> [SIMD4<Float>] {
        (0..<8).map { i in unpackHex(hex.isEmpty ? 0 : hex[min(i, hex.count - 1)]) }
    }

    func setRamp(_ hex: [UInt32], animated: Bool, now: Double = ProcessInfo.processInfo.systemUptime) {
        guard hex != rampHex else { return }
        updatingRamp = true; rampHex = hex; updatingRamp = false
        let target = Self.unpackRamp(hex)
        if animated { rampEasing = (displayedRamp, target, now) } else { rampEasing = nil; displayedRamp = target }
    }

    func advance(now: Double) {
        let dt = lastAdvance > 0 ? Float(min(max(now - lastAdvance, 0), 0.1)) : 0
        lastAdvance = now
        elapsedTime += dt
        if let re = rampEasing {
            let t = Float(min(max((now - re.start) / 0.35, 0), 1)), k = t * t * (3 - 2 * t)
            if t >= 1 { displayedRamp = re.to; rampEasing = nil }
            else { displayedRamp = zip(re.from, re.to).map { simd_mix($0, $1, SIMD4(repeating: k)) } }
        }
        if let e = easing {
            let t = Float(min(max((now - e.start) / 0.3, 0), 1)), k = t * t * (3 - 2 * t)
            var dy = e.to.yaw - e.from.yaw
            if dy > .pi { dy -= 2 * .pi } else if dy < -.pi { dy += 2 * .pi }
            if t >= 1 { easing = nil; orbit = nil; return }
            orbit = Orbit(yaw: e.from.yaw + dy * k, pitch: e.from.pitch + (e.to.pitch - e.from.pitch) * k,
                          distance: e.from.distance + (e.to.distance - e.from.distance) * k,
                          panX: e.from.panX + (e.to.panX - e.from.panX) * k,
                          panY: e.from.panY + (e.to.panY - e.from.panY) * k)
            return
        }
        guard spin != .zero, dt > 0 else { return }
        var o = currentOrbit; o.yaw += spin.x * dt; o.pitch += spin.y * dt; orbit = o
        spin *= exp(-dt / 0.12)
        if abs(spin.x) < 0.05 && abs(spin.y) < 0.05 { spin = .zero }
    }

    private func makeUniforms(aspect: Float) -> Uniforms {
        let cam = cameraView(aspect: aspect)
        var u = Uniforms()
        u.mvp = cam.mvp
        u.ramp = (displayedRamp[0], displayedRamp[1], displayedRamp[2], displayedRamp[3],
                  displayedRamp[4], displayedRamp[5], displayedRamp[6], displayedRamp[7])
        u.canvas = Self.unpackHex(canvasHex)
        u.grid = SIMD4(Float(Self.bins), Float(Self.rows), Float(newest), camera == .overhead ? 0.6 : 0.95)
        u.params = SIMD4(0.30, showPeak ? 1 : 0, seeThrough ? 1 : 0, elapsedTime)
        u.audio = audioShadow
        u.eyePos = SIMD4(cam.eye.x, cam.eye.y, cam.eye.z, 0)
        return u
    }

    @discardableResult
    func encode(into cb: MTLCommandBuffer, target: MTLTexture, wait: Bool = true) -> Bool {
        guard gate.wait(timeout: wait ? .distantFuture : .now()) == .success else { return false }
        let slot = slots[slotIndex]; slotIndex = (slotIndex + 1) % slots.count
        histShadow.withUnsafeBytes { _ = memcpy(slot.history.contents(), $0.baseAddress!, $0.count) }
        peakShadow.withUnsafeBytes { _ = memcpy(slot.peak.contents(), $0.baseAddress!, $0.count) }
        scopeShadow.withUnsafeBytes { _ = memcpy(slot.scope.contents(), $0.baseAddress!, $0.count) }
        ensureDepthTexture(matching: target)
        let pass = makePassDescriptor(target: target, uniforms: makeUniforms(aspect: Float(target.width) / Float(max(target.height, 1))))
        guard let enc = cb.makeRenderCommandEncoder(descriptor: pass) else { gate.signal(); return false }
        let gate = self.gate
        cb.addCompletedHandler { _ in gate.signal() }
        var u = makeUniforms(aspect: Float(target.width) / Float(max(target.height, 1)))
        encodeMode(encoder: enc, slot: slot, uniforms: &u)
        enc.endEncoding()
        return true
    }

    private func encodeMode(encoder e: MTLRenderCommandEncoder, slot: (history: MTLBuffer, peak: MTLBuffer, scope: MTLBuffer), uniforms u: inout Uniforms) {
        switch mode {
        case .waterfall, .mirror:
            e.setDepthStencilState(pipes.depthWrite)
            if mode == .mirror {
                u.eyePos.w = 1
                drawIndexedMesh(e, pipe: pipes.water, slot: slot, uniforms: &u)
                u.eyePos.w = 0
            }
            drawIndexedMesh(e, pipe: pipes.water, slot: slot, uniforms: &u)
            if showPeak { drawPeakRibbon(e, slot: slot, uniforms: &u) }
        case .orbital:
            e.setDepthStencilState(pipes.depthWrite)
            drawIndexedMesh(e, pipe: pipes.orbital, slot: slot, uniforms: &u)
        case .towers:
            encodeTowers(e, slot: slot, uniforms: &u)
        case .phase:
            e.setDepthStencilState(pipes.depthReadOnly)
            e.setRenderPipelineState(pipes.phaseBg)
            e.setVertexBytes(&u, length: MemoryLayout<Uniforms>.size, index: 0)
            e.setVertexBuffer(slot.history, offset: 0, index: 1)
            e.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.size, index: 0)
            e.setFragmentBuffer(slot.history, offset: 0, index: 1)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6 + Self.bins * 6)

            e.setRenderPipelineState(pipes.phaseOrb)
            e.setVertexBuffer(slot.history, offset: 0, index: 1)
            for passFlag in [Float(0), Float(1)] {
                u.eyePos.w = passFlag
                e.setVertexBytes(&u, length: MemoryLayout<Uniforms>.size, index: 0)
                e.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.size, index: 0)
                e.drawIndexedPrimitives(type: .triangle, indexCount: orbIndexCount, indexType: .uint32, indexBuffer: orbIndexBuf, indexBufferOffset: 0)
            }
            u.eyePos.w = 0

            e.setRenderPipelineState(pipes.phaseGimbal)
            e.setVertexBytes(&u, length: MemoryLayout<Uniforms>.size, index: 0)
            e.setVertexBuffer(slot.history, offset: 0, index: 1)
            e.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.size, index: 0)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 128 * 6, instanceCount: 3)
        case .aurora:
            e.setDepthStencilState(pipes.depthReadOnly)
            e.setRenderPipelineState(pipes.aurora)
            u.eyePos.w = u.eyePos.z < -0.45 ? 1 : 0
            e.setVertexBytes(&u, length: MemoryLayout<Uniforms>.size, index: 0)
            e.setVertexBuffer(slot.history, offset: 0, index: 1)
            e.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.size, index: 0)
            e.drawIndexedPrimitives(type: .triangle, indexCount: auroraIndexCount, indexType: .uint32, indexBuffer: auroraIndexBuf, indexBufferOffset: 0, instanceCount: 5)
            u.eyePos.w = 0
        case .flat:
            e.setDepthStencilState(pipes.depthWrite)
            drawFullScreen(e, pipe: pipes.flat, slot: slot, uniforms: &u)
        }
    }

    private func encodeTowers(_ e: MTLRenderCommandEncoder, slot: (history: MTLBuffer, peak: MTLBuffer, scope: MTLBuffer), uniforms u: inout Uniforms) {
        e.setRenderPipelineState(pipes.tower)
        e.setVertexBuffer(cubeBuf, offset: 0, index: 0)
        e.setVertexBuffer(slot.history, offset: 0, index: 2)
        e.setVertexBuffer(slot.peak, offset: 0, index: 3)
        e.setDepthStencilState(pipes.depthReadOnly)
        u.eyePos.w = 2
        e.setVertexBytes(&u, length: MemoryLayout<Uniforms>.size, index: 1)
        e.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.size, index: 0)
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 36, instanceCount: 48)
        e.setDepthStencilState(pipes.depthWrite)
        u.eyePos.w = 0
        e.setVertexBytes(&u, length: MemoryLayout<Uniforms>.size, index: 1)
        e.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.size, index: 0)
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 36, instanceCount: 48)
        if showPeak {
            u.eyePos.w = 1
            e.setVertexBytes(&u, length: MemoryLayout<Uniforms>.size, index: 1)
            e.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.size, index: 0)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 36, instanceCount: 48)
        }
    }

    private func drawIndexedMesh(_ e: MTLRenderCommandEncoder, pipe: MTLRenderPipelineState, slot: (history: MTLBuffer, peak: MTLBuffer, scope: MTLBuffer), uniforms u: inout Uniforms) {
        e.setRenderPipelineState(pipe)
        e.setVertexBytes(&u, length: MemoryLayout<Uniforms>.size, index: 0)
        e.setVertexBuffer(slot.history, offset: 0, index: 1)
        e.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.size, index: 0)
        e.drawIndexedPrimitives(type: .triangle, indexCount: indexCount, indexType: .uint32, indexBuffer: indexBuf, indexBufferOffset: 0)
    }

    private func drawPeakRibbon(_ e: MTLRenderCommandEncoder, slot: (history: MTLBuffer, peak: MTLBuffer, scope: MTLBuffer), uniforms u: inout Uniforms) {
        e.setDepthStencilState(pipes.depthReadOnly)
        e.setRenderPipelineState(pipes.peak)
        e.setVertexBytes(&u, length: MemoryLayout<Uniforms>.size, index: 0)
        e.setVertexBuffer(slot.peak, offset: 0, index: 1)
        e.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.size, index: 0)
        e.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: Self.bins * 2)
    }

    private func drawFullScreen(_ e: MTLRenderCommandEncoder, pipe: MTLRenderPipelineState, slot: (history: MTLBuffer, peak: MTLBuffer, scope: MTLBuffer), uniforms u: inout Uniforms) {
        e.setRenderPipelineState(pipe)
        e.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.size, index: 0)
        e.setFragmentBuffer(slot.history, offset: 0, index: 1)
        e.setFragmentBuffer(slot.peak, offset: 0, index: 2)
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    }

    private func ensureDepthTexture(matching target: MTLTexture) {
        guard depthTex == nil || depthTex!.width != target.width || depthTex!.height != target.height else { return }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: target.width, height: target.height, mipmapped: false)
        d.usage = .renderTarget; d.storageMode = .private
        depthTex = device.makeTexture(descriptor: d)
    }

    private func makePassDescriptor(target: MTLTexture, uniforms u: Uniforms) -> MTLRenderPassDescriptor {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear; pass.colorAttachments[0].storeAction = .store
        let c = u.canvas
        pass.colorAttachments[0].clearColor = seeThrough
            ? MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            : MTLClearColor(red: Double(c.x), green: Double(c.y), blue: Double(c.z), alpha: 1)
        pass.depthAttachment.texture = depthTex; pass.depthAttachment.loadAction = .clear; pass.depthAttachment.clearDepth = 1
        pass.depthAttachment.storeAction = .dontCare
        return pass
    }

    private static func makeGridIndices(cols: Int, rows: Int) -> [UInt32] {
        var idx = [UInt32](); idx.reserveCapacity((cols - 1) * (rows - 1) * 6)
        for r in 0..<(rows - 1) { for c in 0..<(cols - 1) {
            let a = UInt32(r * cols + c), b = a + 1, d = a + UInt32(cols), e = d + 1
            idx += [a, b, d, b, e, d]
        } }
        return idx
    }

    private static func makeUnitCube() -> [Float] {
        let faces: [(n: [Float], v: [[Float]])] = [
            ([0, 0, 1], [[-0.5, -0.5, 0.5], [0.5, -0.5, 0.5], [0.5, 0.5, 0.5], [-0.5, -0.5, 0.5], [0.5, 0.5, 0.5], [-0.5, 0.5, 0.5]]),
            ([0, 0, -1], [[0.5, -0.5, -0.5], [-0.5, -0.5, -0.5], [-0.5, 0.5, -0.5], [0.5, -0.5, -0.5], [-0.5, 0.5, -0.5], [0.5, 0.5, -0.5]]),
            ([-1, 0, 0], [[-0.5, -0.5, -0.5], [-0.5, -0.5, 0.5], [-0.5, 0.5, 0.5], [-0.5, -0.5, -0.5], [-0.5, 0.5, 0.5], [-0.5, 0.5, -0.5]]),
            ([1, 0, 0], [[0.5, -0.5, 0.5], [0.5, -0.5, -0.5], [0.5, 0.5, -0.5], [0.5, -0.5, 0.5], [0.5, 0.5, -0.5], [0.5, 0.5, 0.5]]),
            ([0, 1, 0], [[-0.5, 0.5, 0.5], [0.5, 0.5, 0.5], [0.5, 0.5, -0.5], [-0.5, 0.5, 0.5], [0.5, 0.5, -0.5], [-0.5, 0.5, -0.5]]),
            ([0, -1, 0], [[-0.5, -0.5, -0.5], [0.5, -0.5, -0.5], [0.5, -0.5, 0.5], [-0.5, -0.5, -0.5], [0.5, -0.5, 0.5], [-0.5, -0.5, 0.5]])
        ]
        return faces.flatMap { f in f.v.flatMap { $0 + f.n } }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    func draw(in view: MTKView) {
        advance(now: ProcessInfo.processInfo.systemUptime)
        onFrame?(self)
        guard let drawable = view.currentDrawable, let cb = queue.makeCommandBuffer() else { return }
        guard encode(into: cb, target: drawable.texture, wait: false) else { return }
        cb.present(drawable); cb.commit()
    }

    func renderOffscreen(width: Int, height: Int) -> [UInt8]? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]; d.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: d), let cb = queue.makeCommandBuffer() else { return nil }
        encode(into: cb, target: tex)
        cb.commit(); cb.waitUntilCompleted()
        guard cb.status == .completed else { lastError = "\(String(describing: cb.error))"; return nil }
        var out = [UInt8](repeating: 0, count: width * height * 4)
        tex.getBytes(&out, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        return out
    }
}
