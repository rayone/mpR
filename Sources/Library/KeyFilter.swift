import Foundation

/// The Key box. It takes Camelot codes (`8B`), standard names (`Am`, `C maj`, `F#m`, `Bb`) and the words `minor` and `major`,
/// with commas for "or" (`8B, 9B, 8A`). A Camelot code or a name is an exact key, so `1A` does not list 11A and 12A. The words
/// match the mode. Anything else is a plain "contains" on the cell text.
struct KeyFilter: Equatable {
    private enum Token: Equatable { case camelot(String), minor, major, text(String) }
    private let tokens: [Token]

    /// nil for an empty box.
    init?(_ raw: String) {
        let parts = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        guard !parts.isEmpty else { return nil }
        tokens = parts.map(Self.token)
    }

    private static let semitones: [Character: Int] = ["c": 0, "d": 2, "e": 4, "f": 5, "g": 7, "a": 9, "b": 11]
    private static let minorWords: Set<String> = ["m", "min", "minor"]
    private static let majorWords: Set<String> = ["", "maj", "major"]

    private static func token(_ word: String) -> Token {
        if let code = ColumnValues.camelotCode(word) { return .camelot(code) }
        if word == "minor" || word == "min" { return .minor }
        if word == "major" || word == "maj" { return .major }
        if let code = camelotOfName(word) { return .camelot(code) }
        return .text(word)
    }

    /// "f#m", "bb", "c maj", "a♭ minor" as a Camelot code, or nil when the text is not a key name.
    private static func camelotOfName(_ name: String) -> String? {
        guard let letter = name.first, var semitone = semitones[letter] else { return nil }
        var rest = Substring(name.dropFirst())
        if let accidental = rest.first, "#\u{266F}b\u{266D}".contains(accidental) {
            semitone += "#\u{266F}".contains(accidental) ? 1 : -1
            rest = rest.dropFirst()
        }
        let mode = rest.trimmingCharacters(in: .whitespaces)
        guard minorWords.contains(mode) || majorWords.contains(mode) else { return nil }
        return UserKey(tonic: UserKey.tonics[(semitone + 12) % 12], minor: minorWords.contains(mode)).camelot
    }

    /// `camelot` is the recording's Camelot code ("" when it has no key), `shown` the Key cell's text.
    func matches(camelot: String, shown: String) -> Bool {
        tokens.contains { token in
            switch token {
            case .camelot(let code): return camelot == code
            case .minor: return camelot.hasSuffix("A")
            case .major: return camelot.hasSuffix("B")
            case .text(let needle): return shown.lowercased().contains(needle)
            }
        }
    }
}
