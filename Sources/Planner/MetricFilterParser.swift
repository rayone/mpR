import Foundation

/// Deterministic parser for track metric constraints in natural-language DJ prompts
/// (e.g. "Score above 6.5", "Danaceability High", "Approachability above 90%", "BPM > 125").
enum MetricFilterParser {
    private static let fieldAliases: [(pattern: String, field: MetricFilter.Field)] = [
        (#"(?:combined\s+|avg\s+|average\s+)?(?:score|rating)"#, .score),
        (#"dan[ae]?ce?ab(?:il(?:i|e)?ty|le)|danceability"#, .danceability),
        (#"app?roachab(?:il(?:i|e)?ty|le)"#, .approachability),
        (#"engag(?:ement|ing)"#, .engagement),
        (#"(?:bpm|tempo)"#, .bpm),
        (#"acoustic(?:ness)?"#, .acoustic),
        (#"bright(?:ness)?"#, .bright)
    ]

    private static let fieldPattern = fieldAliases.map(\.pattern).joined(separator: "|")

    private static let numOpRegex = try! NSRegularExpression(
        pattern: #"\b("# + fieldPattern + #")\s*(?:(?:is|of)\s+)?(>=|<=|>|<|above|over|more\s+than|greater\s+than|at\s+least|min(?:imum)?|below|under|less\s+than|at\s+most|max(?:imum)?)\s*(\d+(?:\.\d+)?)\s*(%?)(\+?)"#,
        options: .caseInsensitive
    )

    private static let plusSuffixRegex = try! NSRegularExpression(
        pattern: #"\b("# + fieldPattern + #")\s+(\d+(?:\.\d+)?)\s*(%?)\+"#,
        options: .caseInsensitive
    )

    private static let fieldBandRegex = try! NSRegularExpression(
        pattern: #"\b("# + fieldPattern + #")\s*(?::|\s+is|\s+level)?\s+(high|medium|mid|low)\b"#,
        options: .caseInsensitive
    )

    private static let bandFieldRegex = try! NSRegularExpression(
        pattern: #"\b(high|medium|mid|low)\s+(dan[ae]?ce?ab(?:il(?:i|e)?ty|le)|danceability|app?roachab(?:il(?:i|e)?ty|le)|engag(?:ement|ing))\b"#,
        options: .caseInsensitive
    )

    /// Extracts all metric constraints stated in `text`, in order of appearance, deduplicated.
    static func parse(in text: String) -> [MetricFilter] {
        var found: [(loc: Int, filter: MetricFilter)] = []
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)

        for m in numOpRegex.matches(in: text, range: full) {
            guard let field = matchField(ns.substring(with: m.range(at: 1))),
                  let op = parseOp(ns.substring(with: m.range(at: 2))),
                  let rawVal = Double(ns.substring(with: m.range(at: 3))) else { continue }
            let hasPct = !ns.substring(with: m.range(at: 4)).isEmpty
            let value = normalizeValue(rawVal, field: field, hasPercentSign: hasPct)
            found.append((m.range.location, MetricFilter(field: field, op: op, value: value, band: nil)))
        }

        for m in plusSuffixRegex.matches(in: text, range: full) {
            guard let field = matchField(ns.substring(with: m.range(at: 1))),
                  let rawVal = Double(ns.substring(with: m.range(at: 2))) else { continue }
            let hasPct = !ns.substring(with: m.range(at: 3)).isEmpty
            let value = normalizeValue(rawVal, field: field, hasPercentSign: hasPct)
            found.append((m.range.location, MetricFilter(field: field, op: .gte, value: value, band: nil)))
        }

        for m in fieldBandRegex.matches(in: text, range: full) {
            guard let field = matchField(ns.substring(with: m.range(at: 1))), field != .score, field != .bpm else { continue }
            let band = normalizeBand(ns.substring(with: m.range(at: 2)))
            found.append((m.range.location, MetricFilter(field: field, op: .band, value: nil, band: band)))
        }

        for m in bandFieldRegex.matches(in: text, range: full) {
            let band = normalizeBand(ns.substring(with: m.range(at: 1)))
            guard let field = matchField(ns.substring(with: m.range(at: 2))) else { continue }
            found.append((m.range.location, MetricFilter(field: field, op: .band, value: nil, band: band)))
        }

        return deduplicate(found.sorted { $0.loc < $1.loc }.map(\.filter))
    }

    /// Converts structured `metric_filters` emitted by `planR` (`dj.interpret`) into validated `MetricFilter` values.
    static func parse(raw: [InterpreterWorker.Extraction.MetricRule]) -> [MetricFilter] {
        var out: [MetricFilter] = []
        for rule in raw {
            guard let field = matchField(rule.field) else { continue }
            if let b = rule.band?.trimmingCharacters(in: .whitespacesAndNewlines), !b.isEmpty, field != .score, field != .bpm {
                out.append(MetricFilter(field: field, op: .band, value: nil, band: normalizeBand(b)))
            } else if let opStr = rule.op, let op = parseOp(opStr), let v = rule.value {
                let value = normalizeValue(v, field: field, hasPercentSign: false)
                out.append(MetricFilter(field: field, op: op, value: value, band: nil))
            }
        }
        return deduplicate(out)
    }

    private static func matchField(_ raw: String) -> MetricFilter.Field? {
        let lower = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if lower.contains("score") || lower.contains("rating") { return .score }
        if lower.hasPrefix("dan") { return .danceability }
        if lower.hasPrefix("ap") { return .approachability }
        if lower.hasPrefix("engag") { return .engagement }
        if lower == "bpm" || lower == "tempo" { return .bpm }
        if lower.hasPrefix("acoustic") { return .acoustic }
        if lower.hasPrefix("bright") { return .bright }
        return nil
    }

    private static func parseOp(_ raw: String) -> MetricFilter.Op? {
        let s = raw.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        switch s {
        case ">", "above", "over", "more than", "greater than": return .gt
        case ">=", "at least", "min", "minimum": return .gte
        case "<", "below", "under", "less than": return .lt
        case "<=", "at most", "max", "maximum": return .lte
        default: return nil
        }
    }

    private static func normalizeBand(_ raw: String) -> String {
        let lower = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return lower == "medium" ? "mid" : lower
    }

    private static func normalizeValue(_ raw: Double, field: MetricFilter.Field, hasPercentSign: Bool) -> Double {
        if field.isPercent, !hasPercentSign, raw > 0, raw <= 1.0 {
            return (raw * 100).rounded()
        }
        return raw
    }

    private static func deduplicate(_ list: [MetricFilter]) -> [MetricFilter] {
        var seen = Set<String>()
        var out: [MetricFilter] = []
        for item in list where seen.insert(item.id).inserted {
            out.append(item)
        }
        return out
    }
}
