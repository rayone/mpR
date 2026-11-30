import Foundation

/// Pure bucketing and sorting engine that turns a flat list of filtered `Asset`s and a
/// `Grouping` into ordered `GroupSection`s. Computes library-relative percentile edges once
/// per call over the tracks in scope.
enum GroupBucketer {
    static let missingTitle = "— No value"
    static let uncertainKeyTitle = "Key uncertain"

    /// 12 geometric 6% BPM lane boundaries starting at 75 BPM (`75 × 1.06^i`).
    static let tempoLaneEdges: [Double] = (0...12).map { 75.0 * pow(1.06, Double($0)) }

    /// Optional column sort override from clicking a table column header.
    struct ColumnSortOverride: Equatable, Sendable {
        let key: String
        let ascending: Bool
    }

    /// Builds top-level (and optional nested level-2) sections for `assets`.
    static func sections(assets: [Asset], grouping: Grouping, sortOverride: ColumnSortOverride? = nil) -> [GroupSection] {
        let primaryBuckets = partition(assets: assets, level: grouping.level1,
                                       showMissing: grouping.showMissing, hideEmpty: grouping.hideEmpty)
        return primaryBuckets.enumerated().map { idx, bucket in
            let headerID = "0::\(bucket.key)"
            if let level2 = grouping.level2 {
                let subBuckets = partition(assets: bucket.assets, level: level2,
                                           showMissing: grouping.showMissing, hideEmpty: grouping.hideEmpty)
                let children = subBuckets.enumerated().map { subIdx, sub -> GroupSection in
                    let sorted = sortTracks(sub.assets, grouping: grouping, override: sortOverride, groupRank: subIdx + 1)
                    let subID = "\(headerID)/1::\(sub.key)"
                    let header = makeHeader(id: subID, title: sub.title, depth: 1, tracks: sorted,
                                            camelotCode: sub.camelotCode, isTempoLane: isTempo(level2.bucketing))
                    return GroupSection(header: header, tracks: sorted, children: [])
                }
                let allTracks = children.flatMap(\.tracks)
                let header = makeHeader(id: headerID, title: bucket.title, depth: 0, tracks: allTracks,
                                        camelotCode: bucket.camelotCode, isTempoLane: isTempo(grouping.level1.bucketing))
                return GroupSection(header: header, tracks: [], children: children)
            } else {
                let sorted = sortTracks(bucket.assets, grouping: grouping, override: sortOverride, groupRank: idx + 1)
                let header = makeHeader(id: headerID, title: bucket.title, depth: 0, tracks: sorted,
                                        camelotCode: bucket.camelotCode, isTempoLane: isTempo(grouping.level1.bucketing))
                return GroupSection(header: header, tracks: sorted, children: [])
            }
        }
    }

    /// Returns the eligible tracks in displayed order for an exact Camelot key plus its distance-1 neighbours.
    static func neighbourAssets(for camelotCode: String, in sections: [GroupSection]) -> [Asset] {
        let allowed = CamelotKey.neighbours(of: camelotCode)
        guard !allowed.isEmpty else { return [] }
        var result: [Asset] = []
        for section in sections {
            if let code = section.header.camelotCode, allowed.contains(code) {
                result.append(contentsOf: section.tracks.filter { $0.isAvailable && $0.hasPlanningAnalysis })
            }
            for child in section.children {
                if let code = child.header.camelotCode, allowed.contains(code) {
                    result.append(contentsOf: child.tracks.filter { $0.isAvailable && $0.hasPlanningAnalysis })
                }
            }
        }
        return result
    }

    // MARK: Partitioning

    private struct RawBucket {
        let key: String
        let title: String
        let order: Int
        let camelotCode: String?
        var assets: [Asset]
    }

    private static func isTempo(_ b: Bucketing) -> Bool {
        if case .tempoLanes = b { return true }
        return false
    }

    private static func partition(assets: [Asset], level: GroupLevel, showMissing: Bool, hideEmpty: Bool) -> [RawBucket] {
        let tierEdges = percentileEdges(for: assets, level: level)
        var byKey: [String: RawBucket] = seedEmptyBuckets(level: level, hideEmpty: hideEmpty)
        for asset in assets {
            let slot = bucketSlot(for: asset, level: level, tierEdges: tierEdges)
            if slot.isMissing && !showMissing { continue }
            if var existing = byKey[slot.key] {
                existing.assets.append(asset)
                byKey[slot.key] = existing
            } else {
                byKey[slot.key] = RawBucket(key: slot.key, title: slot.title, order: slot.order,
                                            camelotCode: slot.camelotCode, assets: [asset])
            }
        }
        let ordered = byKey.values
            .filter { !hideEmpty || !$0.assets.isEmpty }
            .sorted { a, b in
                let aTrailing = a.order >= 900_000, bTrailing = b.order >= 900_000
                if aTrailing != bTrailing { return !aTrailing }
                if a.order != b.order {
                    return (level.ascending || aTrailing) ? (a.order < b.order) : (a.order > b.order)
                }
                let cmp = a.title.localizedStandardCompare(b.title)
                return level.ascending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
            }
        return ordered
    }

    private struct Slot {
        let key: String
        let title: String
        let order: Int
        let camelotCode: String?
        let isMissing: Bool
    }

    private static func percentileEdges(for assets: [Asset], level: GroupLevel) -> [Double] {
        guard case .libraryTiers(let labels) = level.bucketing, labels.count >= 2 else { return [] }
        let values = assets.compactMap { ColumnValues.number($0, level.field) }.sorted()
        guard values.count >= labels.count else { return [] }
        return (1..<labels.count).map { i in
            let pos = Double(values.count - 1) * (Double(i) / Double(labels.count))
            return values[Int(pos.rounded())]
        }
    }

    private static func seedEmptyBuckets(level: GroupLevel, hideEmpty: Bool) -> [String: RawBucket] {
        guard !hideEmpty else { return [:] }
        var map: [String: RawBucket] = [:]
        switch level.bucketing {
        case .camelotExact(let order):
            for (i, code) in CamelotKey.orderedCodes(order).enumerated() {
                map[code] = RawBucket(key: code, title: code, order: i, camelotCode: code, assets: [])
            }
        case .camelotQuadrants:
            for (i, title) in ["Minor 1A–6A", "Minor 7A–12A", "Major 12B–7B", "Major 6B–1B"].enumerated() {
                map["q\(i)"] = RawBucket(key: "q\(i)", title: title, order: i, camelotCode: nil, assets: [])
            }
        case .camelotZones:
            for i in 0..<6 {
                let lo = i * 2 + 1, hi = lo + 1
                let title = "Zone \(i + 1) (\(lo)A–\(hi)A)"
                map["z\(i)"] = RawBucket(key: "z\(i)", title: title, order: i, camelotCode: nil, assets: [])
            }
        case .fixedRanges(_, let labels):
            for (i, label) in labels.enumerated() {
                map["r\(i)"] = RawBucket(key: "r\(i)", title: label, order: i, camelotCode: nil, assets: [])
            }
        case .libraryTiers(let labels):
            for (i, label) in labels.enumerated() {
                map["t\(i)"] = RawBucket(key: "t\(i)", title: label, order: i, camelotCode: nil, assets: [])
            }
        default: break
        }
        return map
    }

    private static func bucketSlot(for asset: Asset, level: GroupLevel, tierEdges: [Double]) -> Slot {
        switch level.bucketing {
        case .eachValue:
            return eachValueSlot(asset: asset, field: level.field)
        case .fixedRanges(let edges, let labels):
            return numericRangeSlot(asset: asset, field: level.field, edges: edges, labels: labels, prefix: "r")
        case .libraryTiers(let labels):
            return numericRangeSlot(asset: asset, field: level.field, edges: tierEdges, labels: labels, prefix: "t")
        case .camelotExact(let order):
            return camelotSlot(asset: asset, mode: .exact(order))
        case .camelotQuadrants:
            return camelotSlot(asset: asset, mode: .quadrants)
        case .camelotZones:
            return camelotSlot(asset: asset, mode: .zones)
        case .tempoLanes:
            return tempoLaneSlot(asset: asset)
        case .datePeriod(let period):
            return dateSlot(asset: asset, field: level.field, period: period)
        case .firstLetter:
            return firstLetterSlot(asset: asset, field: level.field)
        case .libraryHealth:
            return healthSlot(asset: asset)
        }
    }

    private static func eachValueSlot(asset: Asset, field: String) -> Slot {
        var raw = ColumnValues.text(asset, field).trimmingCharacters(in: .whitespacesAndNewlines)
        if field == "genre" {
            if raw == "—" || raw.isEmpty {
                raw = asset.current?.primaryStyle ?? ""
            } else if let first = raw.split(separator: ",").first {
                raw = String(first).trimmingCharacters(in: .whitespaces)
            }
        }
        if raw.isEmpty || raw == "—" || raw == "Unknown" {
            return Slot(key: "__missing", title: missingTitle, order: 999_999, camelotCode: nil, isMissing: true)
        }
        return Slot(key: raw.lowercased(), title: raw, order: 0, camelotCode: nil, isMissing: false)
    }

    private static func numericRangeSlot(asset: Asset, field: String, edges: [Double], labels: [String], prefix: String) -> Slot {
        guard let value = ColumnValues.number(asset, field), !labels.isEmpty else {
            return Slot(key: "__missing", title: missingTitle, order: 999_999, camelotCode: nil, isMissing: true)
        }
        var idx = edges.count
        for (i, edge) in edges.enumerated() where value < edge {
            idx = i; break
        }
        let clamped = min(idx, labels.count - 1)
        return Slot(key: "\(prefix)\(clamped)", title: labels[clamped], order: clamped, camelotCode: nil, isMissing: false)
    }

    private enum CamelotMode { case exact(CamelotKey.CycleOrder), quadrants, zones }

    private static func camelotSlot(asset: Asset, mode: CamelotMode) -> Slot {
        let trusted = asset.tech?.userKey != nil || (asset.current?.keyIsConfident == true)
        let code = asset.camelot
        if !trusted, let m = asset.current, m.keyName != nil {
            return Slot(key: "__uncertain", title: uncertainKeyTitle, order: 999_000, camelotCode: nil, isMissing: false)
        }
        guard trusted, let parsed = CamelotKey.parse(code) else {
            return Slot(key: "__missing", title: missingTitle, order: 999_999, camelotCode: nil, isMissing: true)
        }
        switch mode {
        case .exact(let order):
            let r = CamelotKey.rank(parsed.code, order: order) ?? 99
            return Slot(key: parsed.code, title: parsed.code, order: r, camelotCode: parsed.code, isMissing: false)
        case .quadrants:
            let q = CamelotKey.uTurnQuadrant(parsed.code)!
            return Slot(key: "q\(q.index)", title: q.title, order: q.index, camelotCode: nil, isMissing: false)
        case .zones:
            let z = CamelotKey.zipperZone(parsed.code)!
            return Slot(key: "z\(z.index)", title: z.title, order: z.index, camelotCode: nil, isMissing: false)
        }
    }

    private static func tempoLaneSlot(asset: Asset) -> Slot {
        guard let bpm = asset.current?.bpm, bpm > 0 else {
            return Slot(key: "__missing", title: missingTitle, order: 999_999, camelotCode: nil, isMissing: true)
        }
        let edges = tempoLaneEdges
        var lane = edges.count - 2
        for i in 0..<(edges.count - 1) where bpm < edges[i + 1] {
            lane = i; break
        }
        let lo = Int(edges[lane].rounded())
        let hi = Int(edges[lane + 1].rounded())
        let title = lane == 0 && bpm < edges[0] ? "<\(hi) BPM" : "\(lo)–\(hi) BPM"
        return Slot(key: "bpm\(lane)", title: title, order: lane, camelotCode: nil, isMissing: false)
    }

    private static func dateSlot(asset: Asset, field: String, period: Bucketing.DatePeriod) -> Slot {
        if field == "year" {
            guard let y = ColumnValues.number(asset, "year").map(Int.init) else {
                return Slot(key: "__missing", title: missingTitle, order: 999_999, camelotCode: nil, isMissing: true)
            }
            if period == .decade {
                let d = (y / 10) * 10
                return Slot(key: "\(d)s", title: "\(d)s", order: d, camelotCode: nil, isMissing: false)
            }
            return Slot(key: "\(y)", title: "\(y)", order: y, camelotCode: nil, isMissing: false)
        }
        guard let date = ColumnValues.date(asset, field) else {
            return Slot(key: "__missing", title: missingTitle, order: 999_999, camelotCode: nil, isMissing: true)
        }
        let comps = Calendar.current.dateComponents([.year, .month], from: date)
        let y = comps.year ?? 0, m = comps.month ?? 1
        switch period {
        case .month:
            let title = String(format: "%04d-%02d", y, m)
            return Slot(key: title, title: title, order: y * 100 + m, camelotCode: nil, isMissing: false)
        case .year:
            return Slot(key: "\(y)", title: "\(y)", order: y, camelotCode: nil, isMissing: false)
        case .decade:
            let d = (y / 10) * 10
            return Slot(key: "\(d)s", title: "\(d)s", order: d, camelotCode: nil, isMissing: false)
        }
    }

    private static func firstLetterSlot(asset: Asset, field: String) -> Slot {
        let raw = ColumnValues.text(asset, field).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let ch = raw.first, raw != "—" else {
            return Slot(key: "__missing", title: missingTitle, order: 999_999, camelotCode: nil, isMissing: true)
        }
        let up = String(ch).uppercased()
        if let scalar = up.unicodeScalars.first, CharacterSet.letters.contains(scalar) {
            return Slot(key: up, title: up, order: Int(scalar.value), camelotCode: nil, isMissing: false)
        }
        return Slot(key: "#", title: "#", order: 900_000, camelotCode: nil, isMissing: false)
    }

    private static func healthSlot(asset: Asset) -> Slot {
        if !asset.isAvailable { return Slot(key: "unavailable", title: "Unavailable", order: 3, camelotCode: nil, isMissing: false) }
        if asset.hasPlanningAnalysis { return Slot(key: "ready", title: "Ready", order: 0, camelotCode: nil, isMissing: false) }
        if asset.needsReanalysis { return Slot(key: "update", title: "Update needed", order: 2, camelotCode: nil, isMissing: false) }
        return Slot(key: "pending", title: "Pending", order: 1, camelotCode: nil, isMissing: false)
    }

    // MARK: In-group sorting (with serpentine Wave support, Schwartzian precomputation)

    private struct SortKeyValue {
        let num: Double?
        let text: String
    }

    private struct SortEntry {
        let asset: Asset
        let primary: SortKeyValue
        let secondary: SortKeyValue?
        let waveRank: Int
        let id: String
    }

    private static func sortTracks(_ tracks: [Asset], grouping: Grouping, override: ColumnSortOverride?, groupRank: Int) -> [Asset] {
        guard tracks.count > 1 else { return tracks }
        if let override {
            let entries = tracks.map { (asset: $0, key: sortValue($0, field: override.key), id: $0.id.uuidString) }
            return entries.sorted { a, b in
                let order = compareValues(a.key, b.key)
                if order == .orderedSame { return a.id < b.id }
                return override.ascending ? (order == .orderedAscending) : (order == .orderedDescending)
            }.map(\.asset)
        }
        let sort = grouping.sort
        let primaryAsc = resolveDirection(sort.primaryDirection, rank: groupRank)
        let entries: [SortEntry] = tracks.map { asset in
            let pVal = sortValue(asset, field: sort.primaryField)
            let sVal = sort.secondaryField.map { sortValue(asset, field: $0) }
            let wRank = harmonicRank(asset, field: sort.primaryField) ?? groupRank
            return SortEntry(asset: asset, primary: pVal, secondary: sVal, waveRank: wRank, id: asset.id.uuidString)
        }
        return entries.sorted { a, b in
            let pOrder = compareValues(a.primary, b.primary)
            if pOrder != .orderedSame {
                return primaryAsc ? (pOrder == .orderedAscending) : (pOrder == .orderedDescending)
            }
            if let sa = a.secondary, let sb = b.secondary {
                let secAsc = resolveDirection(sort.secondaryDirection, rank: a.waveRank)
                let sOrder = compareValues(sa, sb)
                if sOrder != .orderedSame {
                    return secAsc ? (sOrder == .orderedAscending) : (sOrder == .orderedDescending)
                }
            }
            return a.id < b.id
        }.map(\.asset)
    }

    private static func resolveDirection(_ dir: SortDirection, rank: Int) -> Bool {
        switch dir {
        case .ascending: return true
        case .descending: return false
        case .wave: return rank % 2 == 1
        }
    }

    private static func harmonicRank(_ asset: Asset, field: String) -> Int? {
        switch field {
        case "camelotUTurn": return CamelotKey.rank(asset.camelot, order: .uTurn)
        case "camelotZipper": return CamelotKey.rank(asset.camelot, order: .zipper)
        default: return nil
        }
    }

    private static func sortValue(_ asset: Asset, field: String) -> SortKeyValue {
        switch field {
        case "camelotUTurn":
            return SortKeyValue(num: Double(CamelotKey.rank(asset.camelot, order: .uTurn) ?? 99), text: "")
        case "camelotZipper":
            return SortKeyValue(num: Double(CamelotKey.rank(asset.camelot, order: .zipper) ?? 99), text: "")
        case "modified":
            return SortKeyValue(num: asset.modified.timeIntervalSinceReferenceDate, text: "")
        case "created":
            return SortKeyValue(num: (asset.created ?? .distantPast).timeIntervalSinceReferenceDate, text: "")
        case let col where ColumnValues.isNumeric(col):
            return SortKeyValue(num: ColumnValues.number(asset, col) ?? -.infinity, text: "")
        default:
            return SortKeyValue(num: nil, text: ColumnValues.text(asset, field))
        }
    }

    private static func compareValues(_ a: SortKeyValue, _ b: SortKeyValue) -> ComparisonResult {
        if let na = a.num, let nb = b.num {
            return na == nb ? .orderedSame : (na < nb ? .orderedAscending : .orderedDescending)
        }
        return a.text.localizedStandardCompare(b.text)
    }

    // MARK: Header summary

    private static func makeHeader(id: String, title: String, depth: Int, tracks: [Asset],
                                   camelotCode: String?, isTempoLane: Bool) -> GroupHeader {
        var eligible = 0, unavailable = 0, unanalysed = 0
        var totalDuration = 0.0
        var minBPM: Double?, maxBPM: Double?
        var trustedKeys: [String] = []
        var untrustedGrid = false
        for t in tracks {
            totalDuration += t.duration
            if !t.isAvailable { unavailable += 1 }
            else if !t.hasPlanningAnalysis { unanalysed += 1 }
            else { eligible += 1 }
            if let bpm = t.current?.bpm, bpm > 0 {
                minBPM = min(minBPM ?? bpm, bpm)
                maxBPM = max(maxBPM ?? bpm, bpm)
            }
            if isTempoLane, let m = t.current {
                if (m.bpmConfidence ?? 0) < 0.5 || (m.beatStability ?? 0) < 0.9 { untrustedGrid = true }
            }
            if t.tech?.userKey != nil || (t.current?.keyIsConfident == true), let parsed = CamelotKey.parse(t.camelot) {
                trustedKeys.append(parsed.code)
            }
        }
        var reasons: [String] = []
        if unavailable > 0 { reasons.append("\(unavailable) unavailable") }
        if unanalysed > 0 { reasons.append("\(unanalysed) pending analysis") }
        let bpmRange = minBPM.flatMap { lo in maxBPM.map { lo...$0 } }
        let keySummary = summarizeKeys(trustedKeys)
        return GroupHeader(id: id, title: title, depth: depth, trackCount: tracks.count, eligibleCount: eligible,
                           skippedSummary: reasons.isEmpty ? nil : reasons.joined(separator: ", "),
                           totalDuration: totalDuration, bpmRange: bpmRange, keySummary: keySummary,
                           camelotCode: camelotCode, hasUntrustedGrid: untrustedGrid, assetIDs: tracks.map(\.id))
    }

    private static func summarizeKeys(_ codes: [String]) -> String? {
        let unique = Set(codes)
        guard !unique.isEmpty else { return nil }
        let ordered = unique.sorted { (CamelotKey.rank($0, order: .zipper) ?? 99) < (CamelotKey.rank($1, order: .zipper) ?? 99) }
        if ordered.count == 1 { return ordered[0] }
        return "\(ordered.first!)–\(ordered.last!)"
    }
}
