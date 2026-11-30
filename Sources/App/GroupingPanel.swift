import SwiftUI

/// Toolbar popover listing None, built-in groupings, custom groupings, and creation actions.
struct GroupingPanel: View {
    let builtins: [Grouping]
    let custom: [Grouping]
    let adHoc: Grouping?
    let activeID: UUID?
    let hasActiveFilters: Bool
    let onSelect: (Grouping?) -> Void
    let onNew: (_ fromCurrentView: Bool) -> Void
    let onEdit: (Grouping) -> Void
    let onDuplicate: (Grouping) -> Void
    let onDelete: (Grouping) -> Void
    @Environment(\.palette) private var p

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                PanelTitle("Group by")
                Spacer()
                if activeID != nil {
                    Button("Clear") { onSelect(nil) }
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(p.accent)
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    GroupingRow(title: "None", subtitle: nil, active: activeID == nil,
                                onTap: { onSelect(nil) })
                    if let adHoc {
                        SectionLabel("Unsaved")
                        GroupingRow(title: adHoc.name, subtitle: adHoc.level1.bucketing.displayName,
                                    active: activeID == adHoc.id,
                                    onTap: { onSelect(adHoc) },
                                    onEdit: { onEdit(adHoc) })
                    }
                    SectionLabel("Built-in")
                    ForEach(builtins) { g in
                        GroupingRow(title: g.name, subtitle: g.level1.bucketing.displayName,
                                    active: activeID == g.id,
                                    onTap: { onSelect(g) },
                                    onDuplicate: { onDuplicate(g) })
                    }
                    if !custom.isEmpty {
                        SectionLabel("My groupings")
                        ForEach(custom) { g in
                            GroupingRow(title: g.name, subtitle: g.level1.bucketing.displayName,
                                        active: activeID == g.id,
                                        onTap: { onSelect(g) },
                                        onEdit: { onEdit(g) },
                                        onDuplicate: { onDuplicate(g) },
                                        onDelete: { onDelete(g) })
                        }
                    }
                }
            }
            .frame(maxHeight: 420).fixedSize(horizontal: false, vertical: true)
            Hairline()
            VStack(alignment: .leading, spacing: 4) {
                Button { onNew(false) } label: {
                    Label("New grouping…", systemImage: "plus").frame(maxWidth: .infinity, alignment: .leading)
                }.buttonStyle(.flat)
                if hasActiveFilters {
                    Button { onNew(true) } label: {
                        Label("New grouping from current view…", systemImage: "line.3.horizontal.decrease.circle")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.buttonStyle(.flatQuiet)
                }
            }
        }
        .padding(14).frame(width: 310)
    }
}

private struct GroupingRow: View {
    let title: String
    let subtitle: String?
    let active: Bool
    let onTap: () -> Void
    var onEdit: (() -> Void)? = nil
    var onDuplicate: (() -> Void)? = nil
    var onDelete: (() -> Void)? = nil
    @State private var hover = false
    @Environment(\.palette) private var p

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onTap) {
                HStack(spacing: 8) {
                    Image(systemName: active ? "checkmark" : "")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(p.accent)
                        .frame(width: 14)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title).font(.system(size: 12, weight: active ? .semibold : .regular))
                            .foregroundStyle(active ? p.accent : p.foreground).lineLimit(1)
                        if let subtitle {
                            Text(subtitle).font(.system(size: 10.5)).foregroundStyle(p.muted).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }.buttonStyle(.plain)

            if hover || active {
                if let onEdit {
                    IconButton(system: "pencil", size: 11, help: "Edit grouping", action: onEdit)
                }
                if let onDuplicate {
                    IconButton(system: "doc.on.doc", size: 11, help: "Duplicate grouping", action: onDuplicate)
                }
                if let onDelete {
                    IconButton(system: "trash", size: 11, help: "Delete grouping", action: onDelete)
                }
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background(active ? p.selection.opacity(0.6) : (hover ? p.element : .clear), in: RoundedRectangle(cornerRadius: 6))
        .onHover { hover = $0 }
    }
}
