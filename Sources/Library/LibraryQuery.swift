import Foundation

/// Search and filter state for the library table. Pure value type: no UI, no I/O.
struct LibraryQuery: Equatable {
    var text = ""
    /// What was typed into each filter box, by field key ("rating": "<5"). An empty box filters nothing. Every filter is one of
    /// these, so the panel has one kind of control: Length, BPM, Format, Sample rate and Key are their own columns, and Status and
    /// Analysis are two fields with no column (`ColumnValues.filterOnly`).
    var columns: [String: String] = [:]

    var isActive: Bool { self != LibraryQuery() }

    /// The boxes that hold something, in a stable order.
    var activeFilters: [(key: String, value: String)] {
        columns.keys.sorted().compactMap { key in
            let value = columns[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty ? nil : (key, value)
        }
    }

    /// Why a box's text is not a valid expression, by field key. A box in this list filters nothing until it is fixed.
    func problems(now: Date = Date()) -> [String: String] {
        var found: [String: String] = [:]
        for (key, raw) in activeFilters {
            switch Field.of(key) {
            case .key, .text: continue
            case .date: if DateFilter.parse(raw, now: now) == nil { found[key] = DateFilter.hint }
            case .number(let time): if let why = ColumnFilter.parse(raw, numeric: true, time: time)?.problem { found[key] = why }
            }
        }
        return found
    }

    /// How a field is read. Decided once per field, not once per row.
    private enum Field {
        case text, key, date, number(time: Bool)
        static func of(_ key: String) -> Field {
            if key == "key" { return .key }
            if key == "created" || key == "modified" { return .date }
            return ColumnValues.isNumeric(key) ? .number(time: key == "duration") : .text
        }
    }

    /// The test a recording must pass, compiled once from the boxes. Run it over every row: no parsing happens per recording.
    /// A box that is not a valid expression passes everything (the panel shows its problem).
    func predicate(now: Date = Date()) -> (Asset) -> Bool {
        var tests: [(Asset) -> Bool] = []
        for (key, raw) in activeFilters {
            switch Field.of(key) {
            case .key:
                guard let filter = KeyFilter(raw) else { continue }
                tests.append { filter.matches(camelot: $0.camelot, shown: ColumnValues.text($0, key)) }
            case .date:
                guard let filter = DateFilter.parse(raw, now: now) else { continue }
                tests.append { asset in ColumnValues.date(asset, key).map(filter.contains) ?? false }
            case .number(let time):
                guard let filter = ColumnFilter.parse(raw, numeric: true, time: time), filter.problem == nil else { continue }
                let tolerance = ColumnValues.tolerance(key)
                tests.append { filter.matches(shown: "", number: ColumnValues.number($0, key), tolerance: tolerance) }
            case .text:
                guard let filter = ColumnFilter.parse(raw, numeric: false) else { continue }
                tests.append { filter.matches(shown: ColumnValues.text($0, key), number: nil, tolerance: 0) }
            }
        }
        let terms = text.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        return { asset in
            for test in tests where !test(asset) { return false }
            guard !terms.isEmpty else { return true }
            // Every term must appear in the name, path, codec, compact tag values or audio revision. Large embedded documents stay
            // in the inspector, not the search index.
            var hay = [asset.name, asset.codec, asset.audioRevision]
            hay += asset.locations.map(\.path)
            hay += asset.tech?.tags.values.filter { $0.utf8.count <= 2048 } ?? []
            let joined = hay.joined(separator: "\n").lowercased()
            return terms.allSatisfy { joined.contains($0) }
        }
    }

    /// One recording against this query. For a list, compile once with `predicate()` and reuse it.
    func matches(_ asset: Asset) -> Bool { predicate()(asset) }
}
