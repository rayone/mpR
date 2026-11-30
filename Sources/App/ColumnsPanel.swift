import SwiftUI

/// Which Library columns show, arranged in logical group cards that match the Library table's column order,
/// plus the two ways back to the shipped layout.
struct ColumnsPanel: View {
    /// Every column that can be switched, in table order, as (key, title).
    let columns: [(key: String, title: String)]
    let isOn: (String) -> Bool
    let setOn: (String, Bool) -> Void
    /// Moves the columns back to the order they ship in. Which are visible is left alone.
    let onDefaultColumnOrder: () -> Void
    /// Drops the column sort and lists recordings by artist, album, track, title and file name.
    let onDefaultRowOrder: () -> Void

    private let gridColumns = [
        GridItem(.flexible(minimum: 220), spacing: 12, alignment: .top),
        GridItem(.flexible(minimum: 220), spacing: 12, alignment: .top)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 4) {
                PanelTitle("Columns")
                Spacer()
                IconButton(system: "arrow.left.arrow.right", size: 13,
                           help: "Reset columns: restore default grouped column order",
                           action: onDefaultColumnOrder)
                IconButton(system: "arrow.up.arrow.down", size: 13,
                           help: "Reset sorting: sort by artist, album, track, title and file name",
                           action: onDefaultRowOrder)
            }
            ScrollView {
                LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 12) {
                    ForEach(ColumnValues.grouped(columns), id: \.title) { group in
                        ColumnGroupCard(title: group.title, fields: group.fields, isOn: isOn, setOn: setOn)
                    }
                }
            }
            // See ColumnFilterPanel: the list is sized to its rows, up to a limit, because a floating panel offers it no height.
            .frame(maxHeight: 520).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ColumnGroupCard: View {
    let title: String
    let fields: [(key: String, title: String)]
    let isOn: (String) -> Bool
    let setOn: (String, Bool) -> Void
    @Environment(\.palette) private var p

    private var onCount: Int { fields.filter { isOn($0.key) }.count }
    private var allOn: Bool { onCount == fields.count }

    var body: some View {
        Card(padding: 10) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    SectionLabel(title)
                    Spacer()
                    Text("\(onCount)/\(fields.count)").font(.system(size: 10.5).monospacedDigit()).foregroundStyle(p.muted)
                    Button(allOn ? "None" : "All") {
                        let target = !allOn
                        for field in fields { setOn(field.key, target) }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(p.accent)
                }
                Hairline()
                ForEach(fields, id: \.key) { column in
                    ThemedToggle(isOn: Binding(get: { isOn(column.key) }, set: { setOn(column.key, $0) })) {
                        Text(column.title).font(.system(size: 12)).lineLimit(1)
                    }
                }
            }
        }
    }
}
