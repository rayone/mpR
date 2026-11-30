import Foundation

/// RBJ biquad, direct form I, one channel of state per instance.
struct Biquad {
    var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0

    enum Kind { case lowShelf, peak, highShelf }

    static func make(_ kind: Kind, freq: Double, gainDb: Double, q: Double, rate: Double) -> Biquad {
        let A = pow(10, gainDb / 40), w0 = 2 * Double.pi * freq / rate
        let cw = cos(w0), sw = sin(w0), alpha = sw / (2 * q)
        var b0 = 1.0, b1 = 0.0, b2 = 0.0, a0 = 1.0, a1 = 0.0, a2 = 0.0
        switch kind {
        case .peak:
            b0 = 1 + alpha * A; b1 = -2 * cw; b2 = 1 - alpha * A
            a0 = 1 + alpha / A; a1 = -2 * cw; a2 = 1 - alpha / A
        case .lowShelf:
            let s = 2 * sqrt(A) * alpha
            b0 = A * ((A + 1) - (A - 1) * cw + s); b1 = 2 * A * ((A - 1) - (A + 1) * cw); b2 = A * ((A + 1) - (A - 1) * cw - s)
            a0 = (A + 1) + (A - 1) * cw + s; a1 = -2 * ((A - 1) + (A + 1) * cw); a2 = (A + 1) + (A - 1) * cw - s
        case .highShelf:
            let s = 2 * sqrt(A) * alpha
            b0 = A * ((A + 1) + (A - 1) * cw + s); b1 = -2 * A * ((A - 1) + (A + 1) * cw); b2 = A * ((A + 1) + (A - 1) * cw - s)
            a0 = (A + 1) - (A - 1) * cw + s; a1 = 2 * ((A - 1) - (A + 1) * cw); a2 = (A + 1) - (A - 1) * cw - s
        }
        var q = Biquad()
        q.b0 = b0 / a0; q.b1 = b1 / a0; q.b2 = b2 / a0; q.a1 = a1 / a0; q.a2 = a2 / a0
        return q
    }

    /// Keeps the filter state; only the coefficients change (per-block automation).
    mutating func setCoefficients(from o: Biquad) { b0 = o.b0; b1 = o.b1; b2 = o.b2; a1 = o.a1; a2 = o.a2 }

    @inline(__always) mutating func process(_ x: Double) -> Double {
        let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        x2 = x1; x1 = x; y2 = y1; y1 = y
        return y
    }
}

/// Three-band deck EQ (low shelf 200 Hz, mid peak 1 kHz, high shelf 4 kHz) for both channels.
/// Plain stored properties, no arrays: the renderer copies and mutates this on the audio path, so it must not allocate.
/// Coefficients are recomputed only when a band's gain or the rate changes, not on every block.
struct DeckEQ {
    private var lowL = Biquad(), lowR = Biquad(), midL = Biquad(), midR = Biquad(), highL = Biquad(), highR = Biquad()
    private(set) var active = false
    private var lastLow = Double.nan, lastMid = Double.nan, lastHigh = Double.nan, lastRate = Double.nan

    mutating func update(lowDb: Double, midDb: Double, highDb: Double, rate: Double) {
        let on = abs(lowDb) > 0.01 || abs(midDb) > 0.01 || abs(highDb) > 0.01
        active = on
        guard on, lowDb != lastLow || midDb != lastMid || highDb != lastHigh || rate != lastRate else { return }
        lastLow = lowDb; lastMid = midDb; lastHigh = highDb; lastRate = rate
        let l = Biquad.make(.lowShelf, freq: 200, gainDb: lowDb, q: 0.707, rate: rate)
        let m = Biquad.make(.peak, freq: 1000, gainDb: midDb, q: 0.707, rate: rate)
        let h = Biquad.make(.highShelf, freq: 4000, gainDb: highDb, q: 0.707, rate: rate)
        lowL.setCoefficients(from: l); lowR.setCoefficients(from: l)
        midL.setCoefficients(from: m); midR.setCoefficients(from: m)
        highL.setCoefficients(from: h); highR.setCoefficients(from: h)
    }

    /// One stereo frame through the three bands. Pass-through while every band is flat.
    @inline(__always) mutating func process(_ l: Double, _ r: Double) -> (Double, Double) {
        guard active else { return (l, r) }
        return (highL.process(midL.process(lowL.process(l))), highR.process(midR.process(lowR.process(r))))
    }
}

/// Master peak limiter: instant attack, exponential release, so output never exceeds the
/// ceiling. Deliberately simple; a lookahead true-peak limiter is a later refinement.
struct Limiter {
    var ceiling: Float = 0.98
    var gain: Float = 1
    let release: Float
    init(rate: Double, releaseSeconds: Double = 0.08) { release = Float(exp(-1 / (releaseSeconds * rate))) }
    @inline(__always) mutating func process(_ l: inout Float, _ r: inout Float) {
        let peak = max(abs(l), abs(r))
        let need: Float = peak > ceiling ? ceiling / peak : 1
        if need < gain { gain = need } else { gain = need + (gain - need) * release }
        l *= gain; r *= gain
    }
}
