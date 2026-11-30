import Foundation

/// Integer output-frame arithmetic, validation and gain curves for the portable plan.
enum PlanMath {
    enum Failure: Error, Equatable, CustomStringConvertible {
        case unknownMajor(Int), badRange(String), absolutePath(String), traversal(String)
        case unknownRef(String), nonIncreasingOffsets(String), endMismatch(Int64, Int64), emptyAssetID
        var description: String {
            switch self {
            case .unknownMajor(let v): "Unsupported plan version \(v)"
            case .badRange(let w): "Invalid range: \(w)"
            case .absolutePath(let p): "Absolute path not allowed in a portable plan: \(p)"
            case .traversal(let p): "Path escapes the export folder: \(p)"
            case .unknownRef(let r): "Unknown reference: \(r)"
            case .nonIncreasingOffsets(let w): "Automation offsets must strictly increase: \(w)"
            case .endMismatch(let a, let b): "endFrame \(a) does not equal last entry end \(b)"
            case .emptyAssetID: "Asset with empty id"
            }
        }
    }

    /// Spec section 3 validation. `portable` rejects absolute paths and traversal.
    static func validate(_ p: MixPlan, portable: Bool) throws {
        guard p.version == 1 else { throw Failure.unknownMajor(p.version) }
        let assetIDs = Set(p.assets.map(\.id))
        for a in p.assets {
            if a.id.isEmpty { throw Failure.emptyAssetID }
            if portable {
                if a.path.hasPrefix("/") || a.path.contains(":\\") { throw Failure.absolutePath(a.path) }
                if a.path.split(separator: "/").contains("..") { throw Failure.traversal(a.path) }
            }
        }
        var ids = Set<String>(); var lastEnd: Int64 = 0
        for e in p.entries {
            guard assetIDs.contains(e.asset) else { throw Failure.unknownRef(e.asset) }
            guard ids.insert(e.id).inserted else { throw Failure.badRange("duplicate entry \(e.id)") }
            guard e.sourceFrames.count == 2, e.sourceFrames[0] >= 0, e.sourceFrames[0] < e.sourceFrames[1] else { throw Failure.badRange("sourceFrames of \(e.id)") }
            guard e.outputFrames.count == 2, e.outputFrames[0] >= 0, e.outputFrames[0] < e.outputFrames[1] else { throw Failure.badRange("outputFrames of \(e.id)") }
            try checkOffsets(e.rate, "rate of \(e.id)", within: e.outputFrames[1] - e.outputFrames[0])
            if let g = e.gain { try checkOffsets(g, "gain of \(e.id)", within: e.outputFrames[1] - e.outputFrames[0]) }
            if let c = e.cues, !c.isValid { throw Failure.badRange("cues of \(e.id)") }
            lastEnd = max(lastEnd, e.outputFrames[1])
        }
        if !p.entries.isEmpty, p.endFrame != lastEnd { throw Failure.endMismatch(p.endFrame, lastEnd) }
        for t in p.transitions {
            guard ids.contains(t.from) else { throw Failure.unknownRef(t.from) }
            guard ids.contains(t.to) else { throw Failure.unknownRef(t.to) }
            guard t.outputFrames.count == 2, t.outputFrames[0] < t.outputFrames[1] else { throw Failure.badRange("transition \(t.from)->\(t.to)") }
            if t.curve == "explicit" {
                for c in [t.fromGain, t.toGain] { if let c { try checkOffsets(c, "transition gain", within: t.outputFrames[1] - t.outputFrames[0]) } }
            } else if t.curve != "equalPowerV1" { throw Failure.badRange("unknown curve \(t.curve)") }
        }
    }

    private static func checkOffsets(_ pts: [[Double]], _ what: String, within: Int64) throws {
        var last = -Double.infinity
        for pt in pts {
            guard pt.count == 2, pt[0].isFinite, pt[0] >= 0, pt[0] <= Double(within), pt[0] > last else {
                throw Failure.nonIncreasingOffsets(what)
            }
            last = pt[0]
        }
    }

    /// Linear interpolation, holding the last value beyond the final point.
    static func interpolate(_ pts: [[Double]], at x: Double, default d: Double) -> Double {
        guard let first = pts.first else { return d }
        if x <= first[0] { return first[1] }
        for i in 1..<max(pts.count, 1) where i < pts.count {
            let a = pts[i - 1], b = pts[i]
            if x <= b[0] { let u = (x - a[0]) / (b[0] - a[0]); return a[1] + (b[1] - a[1]) * u }
        }
        return pts[pts.count - 1][1]
    }

    /// equalPowerV1: outgoing cos(pi u/2), incoming sin(pi u/2), u in 0...1.
    static func equalPower(_ u: Double) -> (out: Double, inc: Double) {
        let c = min(max(u, 0), 1)
        return (cos(Double.pi * c / 2), sin(Double.pi * c / 2))
    }

    /// Output frames for a source span at constant rate (source seconds per output second).
    static func outputFrames(sourceFrames: Int64, sourceRate: Int, outputRate: Int, rate: Double) -> Int64 {
        Int64((Double(sourceFrames) / Double(sourceRate) / rate * Double(outputRate)).rounded())
    }

    /// Source frames consumed by the first `upTo` output frames of an entry (the whole entry
    /// when nil), integrating its piecewise-linear rate envelope exactly.
    static func sourceFramesConsumed(_ e: MixPlan.Entry, sourceRate: Int, outputRate: Int, upTo: Int64? = nil) -> Int64 {
        let n = min(upTo ?? (e.outputFrames[1] - e.outputFrames[0]), e.outputFrames[1] - e.outputFrames[0])
        var pts = e.rate.isEmpty ? [[0, 1.0]] : e.rate
        if pts[0][0] > 0 { pts.insert([0, pts[0][1]], at: 0) }
        var acc = 0.0
        for i in 0..<pts.count {
            let a = pts[i]
            let x0 = a[0]; if x0 >= Double(n) { break }
            if i + 1 < pts.count {
                let b = pts[i + 1]; let x1 = min(b[0], Double(n))
                let r1 = a[1] + (b[1] - a[1]) * ((x1 - x0) / (b[0] - x0))
                acc += (x1 - x0) * (a[1] + r1) / 2
            } else { acc += (Double(n) - x0) * a[1] }
        }
        return Int64((acc / Double(outputRate) * Double(sourceRate)).rounded())
    }

    /// Audible duration of a two-deck sequence: sum of rendered excerpts minus overlaps.
    static func audibleSeconds(excerpts: [Double], overlaps: [Double]) -> Double {
        excerpts.reduce(0, +) - overlaps.reduce(0, +)
    }
}
