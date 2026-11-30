import Foundation

/// A saved Library grouping: 1 or 2 bucketing levels, an in-group sort (including serpentine
/// wave sorting on numeric secondary keys), optional saved filters, and display flags.
struct Grouping: Identifiable, Codable, Equatable, Sendable {
    static let currentVersion = 1

    var id: UUID
    var name: String
    var version: Int = Self.currentVersion
    var isBuiltin: Bool = false
    /// Primary grouping level.
    var level1: GroupLevel
    /// Optional second level for nested sub-groups (e.g. Artist → Album, Tempo Lane → Key).
    var level2: GroupLevel?
    /// Sort applied inside each leaf group when the user has not clicked a column header.
    var sort: GroupSort
    /// Optional column filters applied when this grouping is active (smart crate behaviour).
    var filters: [String: String]?
    /// Include a trailing "— No value" group for tracks missing the grouped field.
    var showMissing: Bool = true
    /// Hide groups that have zero matching tracks after filtering.
    var hideEmpty: Bool = true

    enum CodingKeys: String, CodingKey {
        case id, name, version, level1, level2, sort, filters, showMissing, hideEmpty
    }
}

/// One grouping level: a Library column key plus how its values are bucketed.
struct GroupLevel: Codable, Equatable, Sendable {
    var field: String
    var bucketing: Bucketing
    var ascending: Bool = true
}

/// How a column's values are turned into group buckets.
enum Bucketing: Codable, Equatable, Sendable {
    /// Distinct displayed values (Genre, Style, Mood, Vocals, Ending, Artist, Album).
    case eachValue
    /// Fixed numeric ranges defined by sorted ascending cut points (`edges.count + 1` labels).
    case fixedRanges(edges: [Double], labels: [String])
    /// Library-relative percentile tiers computed over the tracks currently in scope.
    case libraryTiers(labels: [String])
    /// Exact Camelot keys (1A…12B) ordered along a clash-free Hamiltonian cycle.
    case camelotExact(order: CamelotKey.CycleOrder)
    /// Four mood-split clash-free quadrants along the U-Turn cycle.
    case camelotQuadrants
    /// Six blended 4-key zones along the Zipper cycle.
    case camelotZones
    /// 6% wide BPM lanes matching the planner's beat-match tolerance (75 × 1.06^n).
    case tempoLanes
    /// Year, month, or decade buckets for date/year columns.
    case datePeriod(DatePeriod)
    /// Initial character bucket (A…Z, #) for text columns.
    case firstLetter
    /// Built-in Ready / Pending / Update needed / Unavailable housekeeping buckets.
    case libraryHealth

    enum DatePeriod: String, Codable, CaseIterable, Sendable {
        case month, year, decade
        var label: String {
            switch self {
            case .month: return "Month"
            case .year: return "Year"
            case .decade: return "Decade"
            }
        }
    }

    var displayName: String {
        switch self {
        case .eachValue: return "Each value"
        case .fixedRanges: return "Fixed ranges"
        case .libraryTiers: return "Library-relative tiers"
        case .camelotExact(let order): return order == .uTurn ? "Exact key (U-Turn)" : "Exact key (Zipper)"
        case .camelotQuadrants: return "4 Quadrants (U-Turn)"
        case .camelotZones: return "6 Zones (Zipper)"
        case .tempoLanes: return "6% Tempo lanes"
        case .datePeriod(let p): return "By \(p.label.lowercased())"
        case .firstLetter: return "First letter"
        case .libraryHealth: return "Library health"
        }
    }
}

/// Direction for sorting inside a group. `wave` alternates ascending/descending on odd vs. even
/// primary ranks (or group indices) to eliminate Energy/BPM cliffs across key boundaries.
enum SortDirection: String, Codable, CaseIterable, Sendable {
    case ascending, descending, wave

    var label: String {
        switch self {
        case .ascending: return "Asc"
        case .descending: return "Desc"
        case .wave: return "Wave"
        }
    }
}

/// Primary + optional secondary sort inside each leaf group.
/// Special field keys `"camelotUTurn"` and `"camelotZipper"` sort by 1–24 clash-free harmonic rank.
struct GroupSort: Codable, Equatable, Sendable {
    var primaryField: String
    var primaryDirection: SortDirection = .ascending
    var secondaryField: String?
    var secondaryDirection: SortDirection = .ascending
}

/// Metadata shown on a table group header row.
struct GroupHeader: Identifiable, Equatable, Sendable {
    /// Stable ID within the grouping (e.g. `"0::Peak"` or `"0::Artist/1::Album"`), used for collapse state.
    let id: String
    let title: String
    /// 0 for top-level groups, 1 for nested sub-groups.
    let depth: Int
    /// Total tracks in this group (including descendants for level-0 parent headers).
    let trackCount: Int
    /// Tracks that pass `isAvailable && hasPlanningAnalysis` and will be queued on 1-click `[+]`.
    let eligibleCount: Int
    /// Reasons skipped tracks cannot be queued, for tooltip display.
    let skippedSummary: String?
    let totalDuration: Double
    let bpmRange: ClosedRange<Double>?
    let keySummary: String?
    /// Non-nil for exact Camelot key groups (e.g. `"7A"`), enabling the "+ neighbours" action.
    let camelotCode: String?
    /// True when any track in a BPM lane lacks a trusted beat grid.
    let hasUntrustedGrid: Bool
    /// Ordered track IDs belonging to this group (in displayed order), for 1-click queue and selection.
    let assetIDs: [Asset.ID]
}

/// One top-level or nested group section produced by `GroupBucketer`.
struct GroupSection: Identifiable, Equatable, Sendable {
    var id: String { header.id }
    let header: GroupHeader
    /// Direct tracks for a 1-level group or level-2 leaf; empty for a level-0 parent when level 2 is active.
    let tracks: [Asset]
    /// Nested sub-sections when `level2` is configured.
    let children: [GroupSection]
}
