import SwiftUI

/// The Filters panel. It lists a row for every field that holds a filter (plus any the listener just added), grouped by what the
/// field measures, and an "Add filter" picker for the rest. Every row is one typed box, so the panel reads the same from top to
/// bottom. A number field takes `<5`, `>=7.5`, `=120`, `5-7`, `-14 to -9`; Length also reads `2:30-4:00`; a text field takes
/// words with commas for "or" and `!word` to leave one out; Key takes `8B, 9B, Am`; a date field takes `7d`, `today`, `2026-03`.
/// A box the app cannot read keeps its text, filters nothing and says why under the box.
struct ColumnFilterPanel: View {
    /// What was typed, by field key. A box left empty has no entry.
    @Binding var filters: [String: String]
    /// Every field that can be filtered, in table order, as (key, title).
    let fields: [(key: String, title: String)]
    /// The field the header menu or a chip asked for. It is shown even while empty, and takes the keyboard.
    var focus: String?
    /// Why a typed box is unreadable, by field key (`LibraryQuery.problems`).
    var problems: [String: String] = [:]
    /// Live result of the filters: how many recordings pass, out of how many.
    var matchCount = 0
    var total = 0
    var width: CGFloat = 380
    /// Clears every filter. The owner keeps what was cleared so it can offer Undo.
    var onClearAll: () -> Void = {}
    @State private var added: [String]
    @State private var picking = false
    @FocusState private var focused: String?
    @Environment(\.palette) private var palette

    init(filters: Binding<[String: String]>, fields: [(key: String, title: String)], focus: String? = nil,
         problems: [String: String] = [:], matchCount: Int = 0, total: Int = 0, width: CGFloat = 380,
         initiallyShown: [String] = [], onClearAll: @escaping () -> Void = {}) {
        _filters = filters
        self.fields = fields
        self.focus = focus
        self.problems = problems
        self.matchCount = matchCount
        self.total = total
        self.width = width
        self.onClearAll = onClearAll
        _added = State(initialValue: initiallyShown)
    }

    /// The fields in the order the panel lists them: the focused one first, the rest as in the table.
    static func ordered(_ columns: [(key: String, title: String)], focus: String?) -> [(key: String, title: String)] {
        guard let focus, let index = columns.firstIndex(where: { $0.key == focus }) else { return columns }
        var result = columns
        result.insert(result.remove(at: index), at: 0)
        return result
    }

    /// The fields grouped by source, as `ColumnValues.sourceGroups` lists them. A field no group names goes under "More fields".
    static func grouped(_ fields: [(key: String, title: String)]) -> [(title: String, fields: [(key: String, title: String)])] {
        ColumnValues.grouped(fields)
    }

    private func isShown(_ key: String) -> Bool {
        !(filters[key] ?? "").isEmpty || added.contains(key) || key == focus
    }

    var body: some View {
        let groups = Self.grouped(fields)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                PanelTitle("Filters")
                Spacer()
                if total > 0 { Text("\(matchCount.formatted()) of \(total.formatted())").font(.system(size: 11).monospacedDigit()).foregroundStyle(palette.muted) }
                IconButton(system: "arrow.counterclockwise", size: 12, help: "Clear every filter (⇧⌘⌫)") { onClearAll() }
                    .disabled(filters.values.allSatisfy(\.isEmpty))
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    let any = fields.contains { isShown($0.key) }
                    if !any {
                        Text("No filters yet. Add one to narrow the list; the search box still searches names, artists and tags.")
                            .font(.system(size: 11.5)).foregroundStyle(palette.muted).fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(groups, id: \.title) { group in
                        let shown = group.fields.filter { isShown($0.key) }
                        if !shown.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                SectionLabel(group.title)
                                ForEach(shown, id: \.key) { field in
                                    FilterRow(title: field.title, key: field.key,
                                              value: Binding(get: { filters[field.key] ?? "" }, set: { filters[field.key] = $0.isEmpty ? nil : $0 }),
                                              problem: problems[field.key], focus: $focused)
                                }
                            }
                        }
                    }
                    addFilter(groups)
                }
            }
            // A ScrollView takes the height it is offered, which from a floating panel is almost none; fixing the size to the content
            // makes the list as tall as its rows, up to this limit, and it scrolls beyond that.
            .frame(maxHeight: 420).fixedSize(horizontal: false, vertical: true)
        }
        .padding(16).frame(width: width)
        .onAppear { focused = focus ?? fields.first { isShown($0.key) }?.key }
    }

    @ViewBuilder private func addFilter(_ groups: [(title: String, fields: [(key: String, title: String)])]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { picking.toggle() } label: {
                Label(picking ? "Hide the list" : "Add filter", systemImage: picking ? "chevron.up" : "plus").frame(maxWidth: .infinity, alignment: .leading)
            }.buttonStyle(.flat)
            if picking {
                ForEach(groups, id: \.title) { group in
                    let open = group.fields.filter { !isShown($0.key) }
                    if !open.isEmpty {
                        SectionLabel(group.title)
                        FlowLayout {
                            ForEach(open, id: \.key) { field in
                                FieldChip(label: field.title) { added.append(field.key); picking = false; focused = field.key }
                            }
                        }
                    }
                }
            }
        }
    }
}

/// One filter box: label, the box with a clear button inside it, an amber outline and one line of help when the text cannot be read,
/// and quick fills under a date field. The text commits 120 ms after the last key, or at once when emptied, so a long list is not
/// re-filtered on every keystroke.
private struct FilterRow: View {
    let title: String
    let key: String
    @Binding var value: String
    let problem: String?
    @FocusState.Binding var focus: String?
    @State private var draft = ""
    @Environment(\.palette) private var palette

    private var isDate: Bool { key == "created" || key == "modified" }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(title).font(.system(size: 11.5)).foregroundStyle(palette.secondary).frame(width: 92, alignment: .leading)
                ThemedField(text: $draft, prompt: ColumnValues.prompt(key))
                    .focused($focus, equals: key)
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(problem == nil ? .clear : palette.warning, lineWidth: 1.2))
                    .overlay(alignment: .trailing) {
                        if !draft.isEmpty {
                            Button { draft = ""; value = "" } label: {
                                Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(palette.muted)
                            }.buttonStyle(.plain).padding(.trailing, 8).help("Clear this filter").accessibilityLabel("Clear \(title) filter")
                        }
                    }
                    .accessibilityLabel("\(title) filter")
            }
            if let problem {
                Text(problem).font(.system(size: 11)).foregroundStyle(palette.warning).padding(.leading, 100)
            }
            if isDate {
                HStack(spacing: 5) {
                    ForEach(ColumnValues.datePresets, id: \.text) { preset in
                        FieldChip(label: preset.label, on: draft == preset.text) { draft = preset.text; value = preset.text }
                    }
                }.padding(.leading, 100)
            }
        }
        .onAppear { draft = value }
        .onChange(of: value) { _, new in if new != draft { draft = new } }
        .task(id: draft) {
            guard draft != value else { return }
            if !draft.isEmpty {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
            }
            value = draft
        }
    }
}

/// A small pill button: a field to add, or a quick fill. Highlighted in the accent when `on`.
private struct FieldChip: View {
    let label: String
    var on = false
    let action: () -> Void
    @Environment(\.palette) private var palette
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(label).font(.system(size: 11.5, weight: .medium)).padding(.horizontal, 10).frame(height: 24)
                .background(on ? palette.selection : (hover ? palette.hairline.opacity(0.6) : palette.element), in: Capsule())
                .foregroundStyle(on ? palette.accent : palette.foreground)
        }.buttonStyle(.plain).onHover { hover = $0 }
    }
}
