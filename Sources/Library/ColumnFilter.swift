import Foundation

/// What a listener types into one filter box.
///
/// - A number field takes a comparison (`>5`, `>=5`, `<7.5`, `<=7.5`, `=120`, `!=120`), a range (`5-7`, `-14 to -9`, `5..7`, both
///   ends included) or a bare number, which means equals. Spaces are ignored. Length also reads `mm:ss` (`2:30-4:00`).
/// - A text field matches when the cell contains the text, ignoring case. Commas mean "or" (`ambient, drone`) and a leading `!` or
///   `-` excludes (`!instrumental`).
/// - A recording with no value in a number field (unanalysed, unrated) never matches a number expression, so `<5` on Score does not
///   list the songs that have no score at all.
/// - Text that is not a valid expression for its field is `.invalid`: it filters nothing, and the panel says why next to the box.
enum ColumnFilter: Equatable {
    case contains(String)
    case terms(include: [String], exclude: [String])
    case compare(Operator, Double)
    case range(Double, Double)
    case invalid(String)

    enum Operator: String { case less = "<", lessOrEqual = "<=", greater = ">", greaterOrEqual = ">=", equal = "=", notEqual = "!=" }

    /// nil for an empty box, which filters nothing. `time` lets a number field read `mm:ss` (the Length field).
    static func parse(_ raw: String, numeric: Bool, time: Bool = false) -> ColumnFilter? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        guard numeric else { return parseText(text) }
        let compact = text.replacingOccurrences(of: " ", with: "")
        let hint = time ? "Not a number. Try >180, 2:30-4:00 or =3:00." : "Not a number. Try <5, 5-7, -14 to -9 or =120."
        for op in [Operator.lessOrEqual, .greaterOrEqual, .notEqual, .less, .greater, .equal] where compact.hasPrefix(op.rawValue) {
            if let value = number(compact.dropFirst(op.rawValue.count), time: time) { return .compare(op, value) }
            return .invalid(hint)
        }
        if let value = number(compact, time: time) { return .compare(.equal, value) }
        let lower = text.lowercased()
        for separator in [" to ", ".."] {
            guard let at = lower.range(of: separator) else { continue }
            let low = number(lower[..<at.lowerBound].replacingOccurrences(of: " ", with: ""), time: time)
            let high = number(lower[at.upperBound...].replacingOccurrences(of: " ", with: ""), time: time)
            if let low, let high { return .range(min(low, high), max(low, high)) }
            return .invalid(hint)
        }
        // "5-7": two numbers split at a dash that is not the leading minus sign.
        if let dash = compact.dropFirst().firstIndex(of: "-"),
           let low = number(compact[..<dash], time: time), let high = number(compact[compact.index(after: dash)...], time: time) {
            return .range(min(low, high), max(low, high))
        }
        return .invalid(hint)
    }

    /// A finite number, or `mm:ss` / `h:mm:ss` in seconds when `time` is on.
    static func number(_ text: some StringProtocol, time: Bool) -> Double? {
        if time, text.contains(":") {
            let parts = text.split(separator: ":", omittingEmptySubsequences: false).map { Double($0) }
            guard parts.count <= 3, parts.allSatisfy({ $0 != nil && $0! >= 0 }) else { return nil }
            return parts.reduce(0) { $0 * 60 + $1! }
        }
        guard let value = Double(text), value.isFinite else { return nil }
        return value
    }

    private static func parseText(_ text: String) -> ColumnFilter {
        var include: [String] = [], exclude: [String] = []
        for part in text.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !part.isEmpty {
            if (part.hasPrefix("!") || part.hasPrefix("-")), part.count > 1 {
                exclude.append(part.dropFirst().trimmingCharacters(in: .whitespaces).lowercased())
            } else { include.append(part.lowercased()) }
        }
        return exclude.isEmpty && include.count == 1 ? .contains(include[0]) : .terms(include: include, exclude: exclude)
    }

    /// Why the typed text is not a valid expression, or nil when it is (or the box is empty).
    var problem: String? { if case .invalid(let why) = self { return why } else { return nil } }

    /// Whether a row passes. `shown` is the cell's text, `number` its value (nil when it has none), `tolerance` how far a value may
    /// sit from a typed number and still count as equal to it.
    func matches(shown: String, number: Double?, tolerance: Double) -> Bool {
        switch self {
        case .contains(let needle):
            return shown.lowercased().contains(needle)
        case .terms(let include, let exclude):
            let hay = shown.lowercased()
            if exclude.contains(where: { hay.contains($0) }) { return false }
            return include.isEmpty || include.contains { hay.contains($0) }
        case .invalid:
            return true
        case .compare(let op, let target):
            guard let number else { return false }
            switch op {
            case .less: return number < target - tolerance
            case .lessOrEqual: return number <= target + tolerance
            case .greater: return number > target + tolerance
            case .greaterOrEqual: return number >= target - tolerance
            case .equal: return abs(number - target) <= tolerance
            case .notEqual: return abs(number - target) > tolerance
            }
        case .range(let low, let high):
            guard let number else { return false }
            return number >= low - tolerance && number <= high + tolerance
        }
    }
}
