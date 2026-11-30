import Foundation

/// Resolves the ending of a session into audible seconds. The clock and time zone are
/// injected so the 23:40 Perth fixture, midnight rollover and DST are testable.
enum ClockPolicy {
    struct Resolution: Equatable {
        var seconds: Double
        var deadline: Date?
        var timeZoneID: String?
        /// Set when the local time repeats (DST end) or does not exist (DST start).
        var warning: String?
    }

    /// Resolves a bare clock time to its next local occurrence after `now`.
    static func nextOccurrence(hour: Int, minute: Int, after now: Date, timeZone: TimeZone) -> (date: Date, warning: String?)? {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let comps = DateComponents(hour: hour, minute: minute, second: 0)
        guard let d = cal.nextDate(after: now, matching: comps, matchingPolicy: .nextTime,
                                   repeatedTimePolicy: .first, direction: .forward) else { return nil }
        var warning: String?
        let got = cal.dateComponents([.hour, .minute], from: d)
        if got.hour != hour || got.minute != minute {
            warning = String(format: "%02d:%02d does not exist on that date; using %02d:%02d", hour, minute, got.hour ?? 0, got.minute ?? 0)
        } else {
            // Repeated time: an hour earlier or later has the same wall-clock reading.
            for off in [-3600.0, 3600.0] {
                let o = cal.dateComponents([.hour, .minute], from: d.addingTimeInterval(off))
                if o.hour == hour && o.minute == minute { warning = String(format: "%02d:%02d occurs twice that night; using the first", hour, minute) }
            }
        }
        return (d, warning)
    }

    static func resolve(_ rule: EndingRule, now: Date) -> Resolution {
        switch rule {
        case .duration(let s):
            return Resolution(seconds: max(0, s), deadline: nil, timeZoneID: nil, warning: nil)
        case .deadline(let instant, let tz):
            return Resolution(seconds: max(0, instant.timeIntervalSince(now)), deadline: instant, timeZoneID: tz, warning: nil)
        case .earliest(let s, let instant, let tz):
            let d = max(0, instant.timeIntervalSince(now))
            return Resolution(seconds: min(max(0, s), d), deadline: instant, timeZoneID: tz, warning: nil)
        }
    }

    /// Remaining audible seconds after a pause. Duration requests consume only audible time;
    /// deadline requests are measured against the wall clock, so pause time is consumed.
    static func remaining(_ rule: EndingRule, audibleElapsed: Double, now: Date) -> Double {
        switch rule {
        case .duration(let s): return max(0, s - audibleElapsed)
        case .deadline(let i, _): return max(0, i.timeIntervalSince(now))
        case .earliest(let s, let i, _): return min(max(0, s - audibleElapsed), max(0, i.timeIntervalSince(now)))
        }
    }
}
