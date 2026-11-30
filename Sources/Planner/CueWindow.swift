import Foundation

/// Mixxx "Full Intro + Outro" cue-window baseline (spec section 5). All values are RENDERED
/// seconds: source spans already divided by playback rate.
enum CueWindow {
    struct Overlap: Equatable {
        /// Seconds into the outgoing outro at which the incoming track starts.
        var outgoingOffset: Double
        /// Seconds into the incoming intro at which the outgoing outro ends.
        var incomingOffset: Double
        var length: Double
    }

    /// Overlap for the SHORTER span. Outro shorter: align the starts (incoming starts when the
    /// outro starts). Intro shorter: align the ends (outro ends when the intro ends).
    static func overlap(outroSeconds: Double, introSeconds: Double) -> Overlap? {
        guard outroSeconds > 0, introSeconds > 0 else { return nil }
        if outroSeconds <= introSeconds {
            return Overlap(outgoingOffset: 0, incomingOffset: 0, length: outroSeconds)
        }
        // Intro shorter: the incoming intro ends exactly when the outgoing outro ends.
        return Overlap(outgoingOffset: outroSeconds - introSeconds, incomingOffset: 0, length: introSeconds)
    }

    /// Spans from a validated CueSet in source frames at `rate` source-sec per output-sec.
    static func spans(_ c: CueSet, sampleRate: Int, totalFrames: Int64, rate: Double = 1) -> (intro: Double?, outro: Double?)? {
        guard c.isValid, rate > 0 else { return nil }
        let sr = Double(sampleRate)
        var intro: Double?, outro: Double?
        if let a = c.introStart, let b = c.introEnd { intro = Double(b - a) / sr / rate }
        if let a = c.outroStart, let b = c.outroEnd ?? Optional(totalFrames) { outro = Double(b - a) / sr / rate }
        return (intro, outro)
    }
}
