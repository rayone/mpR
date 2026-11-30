import Foundation

/// The Created and Modified boxes. A day, month or year (`2026-03-15`, `2026-03`, `2026`), a range (`2026-01..2026-03`), a side
/// (`>=2026-03-01`, `<2026`), a span back from now (`7d`, `2w`, `3m`, `1y`, `last 30 days`), or `today`, `yesterday`,
/// `this month`, `this year`.
struct DateFilter: Equatable {
    var from: Date?      // inclusive
    var until: Date?     // exclusive

    static let hint = "Not a date. Try 7d, today, 2026-03 or 2026-01..2026-03."

    func contains(_ date: Date) -> Bool { (from.map { date >= $0 } ?? true) && (until.map { date < $0 } ?? true) }

    /// nil when the text is not a date expression. The caller treats a blank box as no filter before asking.
    static func parse(_ raw: String, now: Date = Date(), calendar: Calendar = .current) -> DateFilter? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !text.isEmpty else { return nil }
        if let named = named(text, now: now, calendar: calendar) { return named }
        if let back = spanBack(text, now: now, calendar: calendar) { return back }
        for (op, makes) in sides {
            guard text.hasPrefix(op) else { continue }
            return span(String(text.dropFirst(op.count)), calendar).map(makes)
        }
        for separator in ["..", " to "] {
            guard let split = text.range(of: separator) else { continue }
            guard let low = span(String(text[..<split.lowerBound]), calendar),
                  let high = span(String(text[split.upperBound...]), calendar) else { return nil }
            return DateFilter(from: min(low.start, high.start), until: max(low.end, high.end))
        }
        return span(text, calendar).map { DateFilter(from: $0.start, until: $0.end) }
    }

    private typealias Span = (start: Date, end: Date)
    private static let sides: [(String, @Sendable (Span) -> DateFilter)] = [
        ("<=", { DateFilter(from: nil, until: $0.end) }), (">=", { DateFilter(from: $0.start, until: nil) }),
        ("<", { DateFilter(from: nil, until: $0.start) }), (">", { DateFilter(from: $0.end, until: nil) })
    ]

    private static func named(_ text: String, now: Date, calendar: Calendar) -> DateFilter? {
        let today = calendar.startOfDay(for: now)
        switch text {
        case "today": return calendar.date(byAdding: .day, value: 1, to: today).map { DateFilter(from: today, until: $0) }
        case "yesterday": return calendar.date(byAdding: .day, value: -1, to: today).map { DateFilter(from: $0, until: today) }
        case "this month": return calendar.dateInterval(of: .month, for: now).map { DateFilter(from: $0.start, until: nil) }
        case "this year": return calendar.dateInterval(of: .year, for: now).map { DateFilter(from: $0.start, until: nil) }
        default: return nil
        }
    }

    /// "7d", "2 weeks", "last 30 days": everything since that long before now.
    private static func spanBack(_ text: String, now: Date, calendar: Calendar) -> DateFilter? {
        let body = text.hasPrefix("last ") ? String(text.dropFirst(5)) : text
        let digits = body.prefix { $0.isNumber }
        guard let count = Int(digits), count > 0 else { return nil }
        let unit: Calendar.Component
        switch body.dropFirst(digits.count).trimmingCharacters(in: .whitespaces) {
        case "d", "day", "days": unit = .day
        case "w", "week", "weeks": unit = .weekOfYear
        case "m", "month", "months": unit = .month
        case "y", "year", "years": unit = .year
        default: return nil
        }
        return calendar.date(byAdding: unit, value: -count, to: now).map { DateFilter(from: $0, until: nil) }
    }

    /// The whole year, month or day a text names, as [start, end).
    private static func span(_ raw: String, _ calendar: Calendar) -> Span? {
        let parts = raw.trimmingCharacters(in: .whitespaces).split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
        guard (1...3).contains(parts.count), parts.allSatisfy({ $0 != nil }), let year = parts[0], (1000...9999).contains(year) else { return nil }
        let typed = DateComponents(year: year, month: parts.count > 1 ? parts[1] : 1, day: parts.count > 2 ? parts[2] : 1)
        // 2026-02-31 comes back from the calendar as March, so a date that does not survive the round trip is refused.
        guard let start = calendar.date(from: typed), calendar.dateComponents([.year, .month, .day], from: start) == typed else { return nil }
        let unit: Calendar.Component = parts.count == 3 ? .day : parts.count == 2 ? .month : .year
        return calendar.date(byAdding: unit, value: 1, to: start).map { (start, $0) }
    }
}
