import SwiftUI

/// A list of tags typed into one field. Chosen tags are chips; the suggestions for what has been typed sit in a row
/// under the field (most common first, with how many recordings carry each), so nothing floats over the sheet.
/// Type, then Tab takes the first suggestion (marked ⇥), or the typed text when nothing is offered and the field allows
/// free text. Return adds exactly what was typed. Backspace in an empty field removes the last tag.
struct TagField: View {
    let icon: String
    let prompt: String
    @Binding var tags: [String]
    let vocabulary: [TagVocabulary.Entry]
    /// Free text may be added when it matches nothing offered (styles and avoid); moods are limited to the measured set.
    var allowFree = true
    @State private var text = ""
    @FocusState private var focused: Bool
    @Environment(\.palette) private var p

    private var offered: [TagVocabulary.Entry] { TagVocabulary.suggestions(from: vocabulary, matching: text, excluding: tags) }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 6) {
                Image(systemName: icon).font(.system(size: 11)).foregroundStyle(p.muted).frame(width: 14)
                FlowLayout(spacing: 5) {
                    ForEach(tags, id: \.self) { t in Chip(label: t) { tags.removeAll { $0 == t } } }
                    TextField(tags.isEmpty ? prompt : "", text: $text).textFieldStyle(.plain).font(.system(size: 12.5))
                        .focused($focused).onSubmit(commit).frame(width: tags.isEmpty ? 240 : 90, height: 22)
                        .onKeyPress(.tab) {
                            guard !text.isEmpty else { return .ignored }   // an empty field lets Tab move on
                            if let name = TagVocabulary.tabChoice(typed: text, offered: offered, allowFree: allowFree) { add(name) } else { text = "" }
                            return .handled
                        }
                        .onKeyPress(.delete) {
                            guard text.isEmpty, !tags.isEmpty else { return .ignored }
                            tags.removeLast(); return .handled
                        }
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 4).frame(minHeight: 30)
            .background(p.element, in: RoundedRectangle(cornerRadius: 7))
            .onTapGesture { focused = true }
            if focused || !text.isEmpty, !offered.isEmpty {
                FlowLayout(spacing: 5) {
                    ForEach(Array(offered.enumerated()), id: \.element.id) { i, e in
                        let label = e.count > 0 ? "\(e.name) · \(e.count)" : e.name
                        ToggleChip(label: i == 0 && !text.isEmpty ? "⇥ " + label : label, on: i == 0 && !text.isEmpty) { add(e.name) }
                    }
                }.padding(.leading, 20)
            }
        }
    }

    private func add(_ raw: String) {
        let name = TagVocabulary.clean(raw)
        guard !name.isEmpty, !tags.contains(name) else { text = ""; return }
        tags.append(name); text = ""
    }

    private func commit() {
        if let name = TagVocabulary.commitChoice(typed: text, offered: offered, allowFree: allowFree) { add(name) } else { text = "" }
    }
}
