import SwiftUI

/// Sheet to create or edit a Library grouping, with a live preview of group counts and durations.
struct GroupingEditor: View {
    let initial: Grouping
    let fields: [(key: String, title: String)]
    let scope: [Asset]
    let currentFilters: [String: String]
    let onSave: (Grouping) -> Void
    let onCancel: () -> Void

    @State private var name: String
    @State private var level1Field: String
    @State private var level1Kind: BucketKind
    @State private var level1Asc: Bool
    @State private var tierLabelsText: String
    @State private var rangeEdgesText: String
    @State private var rangeLabelsText: String

    @State private var useLevel2: Bool
    @State private var level2Field: String
    @State private var level2Kind: BucketKind
    @State private var level2Asc: Bool

    @State private var primarySort: String
    @State private var primaryDir: SortDirection
    @State private var secondarySort: String
    @State private var secondaryDir: SortDirection

    @State private var includeFilters: Bool
    @State private var showMissing: Bool
    @State private var hideEmpty: Bool
    @Environment(\.palette) private var p

    init(initial: Grouping, fields: [(key: String, title: String)], scope: [Asset],
         currentFilters: [String: String], onSave: @escaping (Grouping) -> Void, onCancel: @escaping () -> Void) {
        self.initial = initial
        self.fields = fields
        self.scope = scope
        self.currentFilters = currentFilters
        self.onSave = onSave
        self.onCancel = onCancel
        _name = State(initialValue: initial.name)
        _level1Field = State(initialValue: initial.level1.field)
        _level1Kind = State(initialValue: BucketKind.from(initial.level1.bucketing))
        _level1Asc = State(initialValue: initial.level1.ascending)
        if case .libraryTiers(let labels) = initial.level1.bucketing {
            _tierLabelsText = State(initialValue: labels.joined(separator: ", "))
        } else {
            _tierLabelsText = State(initialValue: "Warm-up, Groove, Peak")
        }
        if case .fixedRanges(let edges, let labels) = initial.level1.bucketing {
            _rangeEdgesText = State(initialValue: edges.map { Self.formatEdge($0) }.joined(separator: ", "))
            _rangeLabelsText = State(initialValue: labels.joined(separator: ", "))
        } else {
            _rangeEdgesText = State(initialValue: "0.35, 0.65")
            _rangeLabelsText = State(initialValue: "Low, Mid, High")
        }
        _useLevel2 = State(initialValue: initial.level2 != nil)
        _level2Field = State(initialValue: initial.level2?.field ?? "album")
        _level2Kind = State(initialValue: BucketKind.from(initial.level2?.bucketing ?? .eachValue))
        _level2Asc = State(initialValue: initial.level2?.ascending ?? true)
        _primarySort = State(initialValue: initial.sort.primaryField)
        _primaryDir = State(initialValue: initial.sort.primaryDirection)
        _secondarySort = State(initialValue: initial.sort.secondaryField ?? "")
        _secondaryDir = State(initialValue: initial.sort.secondaryDirection)
        _includeFilters = State(initialValue: !(initial.filters ?? [:]).isEmpty)
        _showMissing = State(initialValue: initial.showMissing)
        _hideEmpty = State(initialValue: initial.hideEmpty)
    }

    private var draft: Grouping {
        let b1 = level1Kind.toBucketing(tiers: tierLabelsText, edges: rangeEdgesText, labels: rangeLabelsText)
        let l1 = GroupLevel(field: level1Field, bucketing: b1, ascending: level1Asc)
        let l2: GroupLevel? = useLevel2 ? GroupLevel(field: level2Field, bucketing: level2Kind.toBucketing(), ascending: level2Asc) : nil
        let sort = GroupSort(primaryField: primarySort, primaryDirection: primaryDir,
                             secondaryField: secondarySort.isEmpty ? nil : secondarySort, secondaryDirection: secondaryDir)
        let savedFilters: [String: String]? = includeFilters
            ? (initial.filters?.isEmpty == false ? initial.filters : (currentFilters.isEmpty ? nil : currentFilters))
            : nil
        return Grouping(id: initial.id, name: name, version: Grouping.currentVersion, isBuiltin: false,
                        level1: l1, level2: l2, sort: sort, filters: savedFilters,
                        showMissing: showMissing, hideEmpty: hideEmpty)
    }

    private var previewSections: [GroupSection] {
        GroupBucketer.sections(assets: scope, grouping: draft)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar
            Hairline()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    nameSection
                    level1Section
                    level2Section
                    sortSection
                    optionsSection
                    previewSection
                }.padding(20)
            }
            Hairline()
            footerBar
        }
        .frame(width: 620, height: 620)
        .background(p.canvas).foregroundStyle(p.foreground)
    }

    private var headerBar: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(initial.name.isEmpty ? "New Grouping" : "Edit Grouping").font(.system(size: 18, weight: .semibold))
            Text("Group rows let you queue an entire bucket in one click, ordered by your sort rules.")
                .font(.system(size: 12)).foregroundStyle(p.secondary)
        }.padding(18)
    }

    private var nameSection: some View {
        HStack(spacing: 10) {
            Text("Name").font(.system(size: 12, weight: .medium)).foregroundStyle(p.secondary).frame(width: 82, alignment: .leading)
            ThemedField(text: $name, prompt: "e.g. Friday warm-up")
        }
    }

    private var level1Section: some View {
        Card(padding: 12) {
            VStack(alignment: .leading, spacing: 10) {
                SectionLabel("Group by")
                HStack(spacing: 10) {
                    fieldPicker(selection: $level1Field)
                        .onChange(of: level1Field) { _, newField in
                            let allowed = BucketKind.allowed(for: newField)
                            if !allowed.contains(level1Kind) { level1Kind = allowed.first ?? .eachValue }
                        }
                    Picker("Buckets", selection: $level1Kind) {
                        ForEach(BucketKind.allowed(for: level1Field), id: \.self) { kind in
                            Text(kind.title).tag(kind)
                        }
                    }.labelsHidden().frame(width: 190)
                    SegmentedControl(options: [(true, "Asc"), (false, "Desc")], selection: $level1Asc).frame(width: 110)
                }
                if level1Kind == .libraryTiers {
                    HStack(spacing: 8) {
                        Text("Tier labels").font(.system(size: 11.5)).foregroundStyle(p.secondary).frame(width: 82, alignment: .leading)
                        ThemedField(text: $tierLabelsText, prompt: "Warm-up, Groove, Peak")
                    }
                } else if level1Kind == .fixedRanges {
                    HStack(spacing: 8) {
                        Text("Cut edges").font(.system(size: 11.5)).foregroundStyle(p.secondary).frame(width: 82, alignment: .leading)
                        ThemedField(text: $rangeEdgesText, prompt: "5, 7, 8.5")
                    }
                    HStack(spacing: 8) {
                        Text("Labels").font(.system(size: 11.5)).foregroundStyle(p.secondary).frame(width: 82, alignment: .leading)
                        ThemedField(text: $rangeLabelsText, prompt: "< 5, 5–7, 7–8.5, 8.5+")
                    }
                }
            }
        }
    }

    private var level2Section: some View {
        Card(padding: 12) {
            VStack(alignment: .leading, spacing: 10) {
                ThemedToggle(isOn: $useLevel2) {
                    Text("Then by (nested sub-groups)").font(.system(size: 12, weight: .medium))
                }
                if useLevel2 {
                    HStack(spacing: 10) {
                        fieldPicker(selection: $level2Field)
                            .onChange(of: level2Field) { _, newField in
                                let allowed = BucketKind.allowed(for: newField)
                                if !allowed.contains(level2Kind) { level2Kind = allowed.first ?? .eachValue }
                            }
                        Picker("Buckets", selection: $level2Kind) {
                            ForEach(BucketKind.allowed(for: level2Field), id: \.self) { kind in
                                Text(kind.title).tag(kind)
                            }
                        }.labelsHidden().frame(width: 190)
                        SegmentedControl(options: [(true, "Asc"), (false, "Desc")], selection: $level2Asc).frame(width: 110)
                    }
                }
            }
        }
    }

    private var sortSection: some View {
        Card(padding: 12) {
            VStack(alignment: .leading, spacing: 10) {
                SectionLabel("Sort inside each group")
                HStack(spacing: 10) {
                    Text("Primary").font(.system(size: 11.5)).foregroundStyle(p.secondary).frame(width: 72, alignment: .leading)
                    sortFieldPicker(selection: $primarySort, allowNone: false)
                    SegmentedControl(options: SortDirection.allCases.map { ($0, $0.label) }, selection: $primaryDir).frame(width: 165)
                }
                HStack(spacing: 10) {
                    Text("Then by").font(.system(size: 11.5)).foregroundStyle(p.secondary).frame(width: 72, alignment: .leading)
                    sortFieldPicker(selection: $secondarySort, allowNone: true)
                    if !secondarySort.isEmpty {
                        SegmentedControl(options: SortDirection.allCases.map { ($0, $0.label) }, selection: $secondaryDir).frame(width: 165)
                    }
                }
                Text("Wave alternates ascending and descending across adjacent keys or groups to prevent Energy/BPM cliffs.")
                    .font(.system(size: 10.5)).foregroundStyle(p.muted)
            }
        }
    }

    private var optionsSection: some View {
        let filterPreview = (initial.filters?.isEmpty == false ? initial.filters : currentFilters) ?? [:]
        return VStack(alignment: .leading, spacing: 8) {
            if !filterPreview.isEmpty {
                ThemedToggle(isOn: $includeFilters) {
                    Text("Save filters with this grouping (\(filterPreview.count) active)").font(.system(size: 12))
                }
            }
            HStack(spacing: 20) {
                ThemedToggle(isOn: $showMissing) { Text("Show “— No value” group").font(.system(size: 12)) }
                ThemedToggle(isOn: $hideEmpty) { Text("Hide empty groups").font(.system(size: 12)) }
            }
        }
    }

    private var previewSection: some View {
        let sections = previewSections
        return Card(padding: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    SectionLabel("Live preview")
                    Spacer()
                    Text("\(sections.count) group\(sections.count == 1 ? "" : "s") · \(scope.count) tracks")
                        .font(.system(size: 11).monospacedDigit()).foregroundStyle(p.muted)
                }
                if sections.isEmpty {
                    Text("No groups match the current library.").font(.system(size: 11.5)).foregroundStyle(p.muted)
                } else {
                    FlowLayout(spacing: 6) {
                        ForEach(sections.prefix(16)) { sec in
                            Text("\(sec.header.title)  \(sec.header.trackCount)")
                                .font(.system(size: 11).monospacedDigit())
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(p.element, in: Capsule())
                        }
                        if sections.count > 16 {
                            Text("+\(sections.count - 16) more").font(.system(size: 11)).foregroundStyle(p.muted)
                                .padding(.horizontal, 6).padding(.vertical, 4)
                        }
                    }
                }
            }
        }
    }

    private var footerBar: some View {
        HStack {
            Spacer()
            Button("Cancel", action: onCancel).buttonStyle(.flat).keyboardShortcut(.cancelAction)
            Button("Save") { onSave(draft) }.buttonStyle(.flatProminent)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.defaultAction)
        }.padding(14)
    }

    private func fieldPicker(selection: Binding<String>) -> some View {
        Picker("Field", selection: selection) {
            ForEach(ColumnValues.grouped(fields), id: \.title) { group in
                SwiftUI.Section(group.title) {
                    ForEach(group.fields, id: \.key) { field in
                        Text(field.title).tag(field.key)
                    }
                }
            }
        }.labelsHidden().frame(maxWidth: .infinity)
    }

    private func sortFieldPicker(selection: Binding<String>, allowNone: Bool) -> some View {
        Picker("Sort", selection: selection) {
            if allowNone { Text("None").tag("") }
            SwiftUI.Section("Harmonic cycles") {
                Text("Key (Zipper rank 1–24)").tag("camelotZipper")
                Text("Key (U-Turn rank 1–24)").tag("camelotUTurn")
            }
            ForEach(ColumnValues.grouped(fields), id: \.title) { group in
                SwiftUI.Section(group.title) {
                    ForEach(group.fields, id: \.key) { field in
                        Text(field.title).tag(field.key)
                    }
                }
            }
        }.labelsHidden().frame(maxWidth: .infinity)
    }

    private static func formatEdge(_ v: Double) -> String {
        v == v.rounded() ? String(Int(v)) : String(format: "%.2g", v)
    }
}

private enum BucketKind: Hashable {
    case eachValue, fixedRanges, libraryTiers, camelotExactZipper, camelotExactUTurn
    case camelotQuadrants, camelotZones, tempoLanes, dateMonth, dateYear, dateDecade, firstLetter, libraryHealth

    var title: String {
        switch self {
        case .eachValue: return "Each value"
        case .fixedRanges: return "Fixed ranges"
        case .libraryTiers: return "Library-relative tiers"
        case .camelotExactZipper: return "Exact key (Zipper)"
        case .camelotExactUTurn: return "Exact key (U-Turn)"
        case .camelotQuadrants: return "4 Quadrants (U-Turn)"
        case .camelotZones: return "6 Zones (Zipper)"
        case .tempoLanes: return "6% Tempo lanes"
        case .dateMonth: return "By month"
        case .dateYear: return "By year"
        case .dateDecade: return "By decade"
        case .firstLetter: return "First letter"
        case .libraryHealth: return "Library health"
        }
    }

    static func allowed(for field: String) -> [BucketKind] {
        switch field {
        case "key": return [.camelotZones, .camelotQuadrants, .camelotExactZipper, .camelotExactUTurn, .eachValue]
        case "bpm": return [.tempoLanes, .libraryTiers, .fixedRanges]
        case "created", "modified": return [.dateMonth, .dateYear, .dateDecade]
        case "year": return [.dateDecade, .dateYear, .eachValue]
        case "status", "analysis": return [.libraryHealth, .eachValue]
        case let f where ColumnValues.isNumeric(f): return [.libraryTiers, .fixedRanges]
        default: return [.eachValue, .firstLetter]
        }
    }

    static func from(_ b: Bucketing) -> BucketKind {
        switch b {
        case .eachValue: return .eachValue
        case .fixedRanges: return .fixedRanges
        case .libraryTiers: return .libraryTiers
        case .camelotExact(.zipper): return .camelotExactZipper
        case .camelotExact(.uTurn): return .camelotExactUTurn
        case .camelotQuadrants: return .camelotQuadrants
        case .camelotZones: return .camelotZones
        case .tempoLanes: return .tempoLanes
        case .datePeriod(.month): return .dateMonth
        case .datePeriod(.year): return .dateYear
        case .datePeriod(.decade): return .dateDecade
        case .firstLetter: return .firstLetter
        case .libraryHealth: return .libraryHealth
        }
    }

    func toBucketing(tiers: String = "Low, Mid, High", edges: String = "0.35, 0.65", labels: String = "Low, Mid, High") -> Bucketing {
        switch self {
        case .eachValue: return .eachValue
        case .libraryTiers:
            let parsed = tiers.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            return .libraryTiers(labels: parsed.count >= 2 ? parsed : ["Low", "Mid", "High"])
        case .fixedRanges:
            let parsedEdges = edges.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }.sorted()
            var parsedLabels = labels.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            while parsedLabels.count < parsedEdges.count + 1 { parsedLabels.append("Band \(parsedLabels.count + 1)") }
            return .fixedRanges(edges: parsedEdges, labels: Array(parsedLabels.prefix(parsedEdges.count + 1)))
        case .camelotExactZipper: return .camelotExact(order: .zipper)
        case .camelotExactUTurn: return .camelotExact(order: .uTurn)
        case .camelotQuadrants: return .camelotQuadrants
        case .camelotZones: return .camelotZones
        case .tempoLanes: return .tempoLanes
        case .dateMonth: return .datePeriod(.month)
        case .dateYear: return .datePeriod(.year)
        case .dateDecade: return .datePeriod(.decade)
        case .firstLetter: return .firstLetter
        case .libraryHealth: return .libraryHealth
        }
    }
}
