import Foundation

/// Read-only built-in Library groupings aligned with mpR's analysis measurements and planner rules.
/// Listeners can duplicate any built-in grouping to customize it.
enum BuiltinGroupings {
    // Deterministic UUIDs so active grouping selection and collapse state survive relaunch.
    static let all: [Grouping] = [
        Grouping(
            id: UUID(uuidString: "00000000-0000-4000-8000-000000000001")!,
            name: "Energy → Harmonic",
            isBuiltin: true,
            level1: GroupLevel(field: "energy", bucketing: .libraryTiers(labels: ["Warm-up", "Groove", "Peak"])),
            sort: GroupSort(primaryField: "camelotZipper", primaryDirection: .ascending, secondaryField: "bpm", secondaryDirection: .ascending)
        ),
        Grouping(
            id: UUID(uuidString: "00000000-0000-4000-8000-000000000002")!,
            name: "Harmonic Quadrants (U-Turn)",
            isBuiltin: true,
            level1: GroupLevel(field: "key", bucketing: .camelotQuadrants),
            sort: GroupSort(primaryField: "camelotUTurn", primaryDirection: .ascending, secondaryField: "energy", secondaryDirection: .wave)
        ),
        Grouping(
            id: UUID(uuidString: "00000000-0000-4000-8000-000000000003")!,
            name: "Harmonic Zones (Zipper)",
            isBuiltin: true,
            level1: GroupLevel(field: "key", bucketing: .camelotZones),
            sort: GroupSort(primaryField: "camelotZipper", primaryDirection: .ascending, secondaryField: "energy", secondaryDirection: .wave)
        ),
        Grouping(
            id: UUID(uuidString: "00000000-0000-4000-8000-000000000004")!,
            name: "Tempo Lanes → Harmonic",
            isBuiltin: true,
            level1: GroupLevel(field: "bpm", bucketing: .tempoLanes),
            sort: GroupSort(primaryField: "camelotZipper", primaryDirection: .ascending, secondaryField: "energy", secondaryDirection: .wave)
        ),
        Grouping(
            id: UUID(uuidString: "00000000-0000-4000-8000-000000000005")!,
            name: "Exact Camelot Key",
            isBuiltin: true,
            level1: GroupLevel(field: "key", bucketing: .camelotExact(order: .zipper)),
            sort: GroupSort(primaryField: "energy", primaryDirection: .wave, secondaryField: "bpm", secondaryDirection: .ascending)
        ),
        Grouping(
            id: UUID(uuidString: "00000000-0000-4000-8000-000000000006")!,
            name: "Vocals",
            isBuiltin: true,
            level1: GroupLevel(field: "vocals", bucketing: .eachValue),
            sort: GroupSort(primaryField: "energy", primaryDirection: .ascending, secondaryField: "bpm", secondaryDirection: .ascending)
        ),
        Grouping(
            id: UUID(uuidString: "00000000-0000-4000-8000-000000000007")!,
            name: "Genre",
            isBuiltin: true,
            level1: GroupLevel(field: "genre", bucketing: .eachValue),
            sort: GroupSort(primaryField: "bpm", primaryDirection: .ascending, secondaryField: "camelotZipper", secondaryDirection: .ascending)
        ),
        Grouping(
            id: UUID(uuidString: "00000000-0000-4000-8000-000000000008")!,
            name: "Style (analysed)",
            isBuiltin: true,
            level1: GroupLevel(field: "style", bucketing: .eachValue),
            sort: GroupSort(primaryField: "bpm", primaryDirection: .ascending, secondaryField: "energy", secondaryDirection: .ascending)
        ),
        Grouping(
            id: UUID(uuidString: "00000000-0000-4000-8000-000000000009")!,
            name: "Mood",
            isBuiltin: true,
            level1: GroupLevel(field: "mood", bucketing: .eachValue),
            sort: GroupSort(primaryField: "energy", primaryDirection: .ascending, secondaryField: "bpm", secondaryDirection: .ascending)
        ),
        Grouping(
            id: UUID(uuidString: "00000000-0000-4000-8000-000000000010")!,
            name: "Openers & Closers",
            isBuiltin: true,
            level1: GroupLevel(field: "ending", bucketing: .eachValue),
            sort: GroupSort(primaryField: "energy", primaryDirection: .descending, secondaryField: "bpm", secondaryDirection: .ascending)
        ),
        Grouping(
            id: UUID(uuidString: "00000000-0000-4000-8000-000000000011")!,
            name: "My Favourites",
            isBuiltin: true,
            level1: GroupLevel(field: "rating", bucketing: .fixedRanges(edges: [5.0, 7.0, 8.5], labels: ["< 5", "5–7", "7–8.5", "8.5+"]), ascending: false),
            sort: GroupSort(primaryField: "rating", primaryDirection: .descending, secondaryField: "name", secondaryDirection: .ascending)
        ),
        Grouping(
            id: UUID(uuidString: "00000000-0000-4000-8000-000000000012")!,
            name: "Fresh (by Plays)",
            isBuiltin: true,
            level1: GroupLevel(field: "plays", bucketing: .fixedRanges(edges: [1.0, 3.0], labels: ["Never played", "1–2 plays", "3+ plays"])),
            sort: GroupSort(primaryField: "created", primaryDirection: .descending, secondaryField: "name", secondaryDirection: .ascending)
        ),
        Grouping(
            id: UUID(uuidString: "00000000-0000-4000-8000-000000000013")!,
            name: "Artist / Album",
            isBuiltin: true,
            level1: GroupLevel(field: "artist", bucketing: .eachValue),
            level2: GroupLevel(field: "album", bucketing: .eachValue),
            sort: GroupSort(primaryField: "track", primaryDirection: .ascending, secondaryField: "title", secondaryDirection: .ascending)
        ),
        Grouping(
            id: UUID(uuidString: "00000000-0000-4000-8000-000000000014")!,
            name: "Library Health",
            isBuiltin: true,
            level1: GroupLevel(field: "status", bucketing: .libraryHealth),
            sort: GroupSort(primaryField: "name", primaryDirection: .ascending)
        )
    ]

    /// Quick ad-hoc grouping created when right-clicking a column header -> "Group by this column".
    static func quickGrouping(for field: String, title: String) -> Grouping {
        let bucketing: Bucketing
        let sort: GroupSort
        switch field {
        case "key":
            bucketing = .camelotExact(order: .zipper)
            sort = GroupSort(primaryField: "energy", primaryDirection: .wave, secondaryField: "bpm", secondaryDirection: .ascending)
        case "bpm":
            bucketing = .tempoLanes
            sort = GroupSort(primaryField: "camelotZipper", primaryDirection: .ascending, secondaryField: "energy", secondaryDirection: .wave)
        case "created", "modified":
            bucketing = .datePeriod(.month)
            sort = GroupSort(primaryField: field, primaryDirection: .descending)
        case "year":
            bucketing = .datePeriod(.decade)
            sort = GroupSort(primaryField: "year", primaryDirection: .descending)
        case let f where ColumnValues.isNumeric(f):
            bucketing = .libraryTiers(labels: ["Low", "Mid", "High"])
            sort = GroupSort(primaryField: f, primaryDirection: .ascending)
        default:
            bucketing = .eachValue
            sort = GroupSort(primaryField: "name", primaryDirection: .ascending)
        }
        return Grouping(id: UUID(), name: "By \(title)", isBuiltin: false,
                        level1: GroupLevel(field: field, bucketing: bucketing), sort: sort)
    }
}
