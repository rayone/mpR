import Foundation

/// Reads the parts of a description that can be read reliably: how long, until when, genres to leave out, the
/// transition style and a repeat flag. The shape of the set (its parts, moods and energy) is not read here; that is
/// `SetSpec`, whose fields the user edits. Clock times use an injected clock and time zone. Nothing is invented: a
/// field the text does not state stays nil.
enum BriefParser {
    struct Reading {
        var ending: EndingRule?
        var warnings: [String] = []
        var ambiguousEnding = false
        var excludedGenres: [String] = []
        var transitions: SessionBrief.TransitionStyle?
        var allowRepeats = false
    }

    static let vibeWords = Genre.moodWords
    static let genreWords = ["trance", "techno", "house", "ambient", "electronic", "drum and bass", "jazz", "rock", "pop", "classical", "hip hop", "funk", "dub", "disco",
                             "trap", "synthwave", "electropop", "dubstep", "metal", "punk", "folk", "country", "reggae", "lo fi", "drill", "grime", "indie", "soul", "blues", "r&b", "edm", "garage", "downtempo",
                             "rap", "latin", "reggaeton", "gospel", "ska"]

    /// Words that start a new part of a set in a description: "start with", "lift with", "then", "settle into"...
    static let phaseCuePattern = #"\b(?:start(?:ing)?\s+(?:off\s+)?(?:with|on|in)|begin(?:ning)?\s+(?:with|on)|open(?:ing)?\s+(?:with|on)|lift(?:ing)?\s+(?:with|to|into)|build(?:ing)?\s+(?:to|into|with)|then|settle[sd]?\s+(?:with|into|on|to)|settling\s+(?:with|into|on|to)|end(?:ing)?\s+(?:with|on|in)|finish(?:ing)?\s+(?:with|on)|close\s+(?:with|on)|ease[sd]?\s+(?:into|to)|drop(?:s|ping)?\s+(?:into|to)|move[sd]?\s+(?:to|into)|go(?:es|ing)?\s+(?:fully?\s+|to\s+|into\s+)|return(?:s|ing)?\s+to|fade[sd]?\s+(?:into|to)|tails?\s+off\s+(?:into|to)|winds?\s+down\s+(?:into|to))\b"#

    // MARK: genres to leave out

    /// "no r&b, rap", "without country", "avoid metal". The list after a negation runs to the end of the sentence,
    /// or to a word that starts a new thought ("only", "but", "can", "also").
    private static let negation = try! NSRegularExpression(pattern: #"\b(?:no|not|without|except|excluding|exclude|avoid|avoiding|never|skip)\s+([^.;!?]*)"#)
    private static let stopWords = try! NSRegularExpression(pattern: #"\b(?:but|only|also|can|may|plus|though|however|then|include|including)\b"#)

    static func excludedGenres(in t: String) -> [String] {
        let ns = t as NSString
        var out: [String] = []
        for m in negation.matches(in: t, range: NSRange(location: 0, length: ns.length)) {
            var tail = ns.substring(with: m.range(at: 1)) as NSString
            if let r = stopWords.firstMatch(in: tail as String, range: NSRange(location: 0, length: tail.length)) { tail = tail.substring(to: r.range.location) as NSString }
            for g in genreWords where Genre.containsWord(tail as String, g) && !out.contains(g) { out.append(g) }
        }
        return out
    }

    // MARK: duration and clock

    /// Spelled-out small numbers the interpreter may keep in a duration phrase ("two hours").
    private static let words: [String: Double] = ["a": 1, "an": 1, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
        "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12]

    static func parseMinutes(_ s: String) -> Double? {
        let lower = s.lowercased()
        // Idiomatic "half" phrases are checked on the original text, before worded-number substitution
        // rewrites "an"/"a" (so "an hour and a half" is not turned into "1 hour and a half" and missed).
        if lower.contains("an hour and a half") { return 90 }
        if lower.contains("half an hour") || lower.contains("half hour") { return 30 }
        var t = lower
        // Replace a spelled-out count before an hour/minute word so the digit grabs below see it.
        for (w, v) in words {
            t = t.replacingOccurrences(of: #"\b\#(w)\b(\s+(?:hrs?|hours?|mins?|minutes?))"#,
                                       with: "\(Int(v))$1", options: .regularExpression)
        }
        var total = 0.0, found = false
        let re = { (p: String) in try! NSRegularExpression(pattern: p) }
        func grab(_ p: String, _ mult: Double) {
            for m in re(p).matches(in: t, range: NSRange(t.startIndex..., in: t)) {
                if let r = Range(m.range(at: 1), in: t), let v = Double(t[r]) { total += v * mult; found = true }
            }
        }
        if let m = re(#"(\d+)\s*h\s*(\d+)\s*(?:m|min)?\b"#).firstMatch(in: t, range: NSRange(t.startIndex..., in: t)),
           let a = Range(m.range(at: 1), in: t), let b = Range(m.range(at: 2), in: t) { return Double(t[a])! * 60 + Double(t[b])! }
        grab(#"(\d+(?:\.\d+)?)\s*(?:hrs?|hours?|h)\b"#, 60)
        grab(#"(\d+(?:\.\d+)?)\s*(?:mins?|minutes?|m)\b"#, 1)
        if !found, t.contains("an hour") || t.contains("1 hour") { return 60 }
        return found ? total : nil
    }

    /// "until 00:30", "till 11:15pm", "by 7pm", "until midnight", "by noon". Returns (hour, minute).
    static func parseClock(_ s: String) -> (Int, Int)? {
        let t = s.lowercased()
        if t.range(of: #"\b(?:until|till|til|by|ending at|finish(?:ing)? at|to)\s+midnight\b"#, options: .regularExpression) != nil
            || t.range(of: #"^\s*midnight\b"#, options: .regularExpression) != nil { return (0, 0) }
        if t.range(of: #"\b(?:until|till|til|by|ending at|finish(?:ing)? at|to)\s+noon\b"#, options: .regularExpression) != nil
            || t.range(of: #"^\s*noon\b"#, options: .regularExpression) != nil { return (12, 0) }
        let re = try! NSRegularExpression(pattern: #"(?:until|till|til|by|ending at|finish(?:ing)? at)\s+(\d{1,2})(?::(\d{2}))?\s*(am|pm)?"#)
        guard let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)), let hr = Range(m.range(at: 1), in: t), var h = Int(t[hr]) else { return nil }
        let mi = Range(m.range(at: 2), in: t).flatMap { Int(t[$0]) } ?? 0
        if let ap = Range(m.range(at: 3), in: t).map({ String(t[$0]) }) { if ap == "pm" && h < 12 { h += 12 }; if ap == "am" && h == 12 { h = 0 } }
        guard (0...23).contains(h), (0...59).contains(mi) else { return nil }
        return (h, mi)
    }

    // MARK: entry point

    static func read(_ text: String, now: Date, timeZone: TimeZone) -> Reading {
        let t = text.lowercased()
        var r = Reading()
        let mins = parseMinutes(t)
        let clock = parseClock(t)
        let both = mins != nil && clock != nil
        let earliest = both && (t.contains("whichever") || t.contains("earliest") || t.contains("sooner") || t.contains("first"))
        var deadline: Date?
        if let c = clock, let (d, w) = ClockPolicy.nextOccurrence(hour: c.0, minute: c.1, after: now, timeZone: timeZone) {
            deadline = d; if let w { r.warnings.append(w) }
        }
        if let m = mins, let d = deadline, both {
            r.ending = .earliest(seconds: m * 60, instant: d, timeZoneID: timeZone.identifier)
            if !earliest { r.ambiguousEnding = true; r.warnings.append("Duration and deadline both given: ending is the earlier of \(Int(m)) min and the deadline. Edit the ending rule to choose one.") }
        } else if let d = deadline { r.ending = .deadline(instant: d, timeZoneID: timeZone.identifier) }
        else if let m = mins { r.ending = .duration(seconds: m * 60) }
        r.excludedGenres = excludedGenres(in: t)
        if t.contains("whole song") || t.contains("full song") || t.contains("complete song") { r.transitions = .wholeSongs }
        else if t.contains("subtle") || t.contains("gentle") { r.transitions = .subtle }
        else if t.contains("club") || t.contains("beatmatch") { r.transitions = .club }
        r.allowRepeats = (t.contains("allow repeats") || t.contains("repeats ok") || t.contains("can repeat")) && !t.contains("no repeat")
        return r
    }
}
