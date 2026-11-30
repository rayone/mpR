import Foundation

/// Decides when a recording has been heard long enough to count as played. Pure: the session feeds it the seconds the output moved
/// since the last tick and which recording was sounding, and it says the moment one more play should be recorded.
///
/// The rule is the one streaming services use: 30 seconds of listening, or half the recording when that is shorter. Listening is
/// counted from how far the output moved, so a pause adds nothing and a seek adds nothing (a jump of more than `longestStep` between
/// two ticks is a seek, not sound). A recording counts once for each time it is started: `reset` runs when playback stops.
struct PlayCounter {
    static let minimumSeconds = 30.0
    static let minimumFraction = 0.5
    /// The session ticks 20 times a second. A step larger than this is a seek.
    static let longestStep = 0.5

    private var heard: [String: Double] = [:]
    private var counted: Set<String> = []

    /// Seconds of listening that make a play for a recording this long.
    static func threshold(length: Double) -> Double {
        length > 0 ? min(minimumSeconds, length * minimumFraction) : minimumSeconds
    }

    /// Adds `step` seconds of listening to `key`. Returns the total heard at the moment this makes a play, else nil.
    mutating func hear(_ key: String, step: Double, length: Double) -> Double? {
        guard step > 0, step <= Self.longestStep, !counted.contains(key) else { return nil }
        let total = heard[key, default: 0] + step
        heard[key] = total
        guard total >= Self.threshold(length: length) else { return nil }
        counted.insert(key)
        return total
    }

    mutating func reset() { heard.removeAll(); counted.removeAll() }
}
