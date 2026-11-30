import Foundation

/// The words a listener can pick for the style and mood of a part and for genres to avoid. They come from the library
/// itself: genre names found in the recordings' own tags (the genre tag, and the leading descriptors of a generator's
/// comment), and the mood descriptors the analysis measures. Names the planner already knows (`Genre.profiles` and the
/// parser's genre list) are always offered, with a count of 0 until a recording carries them, so autocomplete works
/// on a library that has no tags at all. Pure: no library or UI access.
enum TagVocabulary {
    struct Entry: Hashable, Sendable, Identifiable {
        var name: String
        /// Recordings that carry it. For moods: recordings whose measured score for it is 0.6 or more.
        var count: Int
        var id: String { name }
    }

    /// Kept for callers of the vocabulary; the definitions live in `Genre`.
    static let languages = Genre.languages
    static func clean(_ s: String) -> String { Genre.clean(s) }

    /// Genre names the recordings' own tags carry, most common first. The count of a name is the number of recordings
    /// whose leading genre text contains it as a whole word, which is exactly what `Genre.score` (and so Avoid and a
    /// part's style) matches: "pop" counts "Dream Pop" and "Electronic Pop", and a name only mentioned in passing counts 0.
    static func genres(tagSets: [[String: String]]) -> [Entry] {
        var names = Set<String>()
        var strongTexts: [String] = []
        for tags in tagSets {
            for raw in Genre.names(tags: tags) { names.insert(Genre.normalise(raw)) }
            strongTexts.append(Genre.evidence(tags: tags).strong)
        }
        for word in BriefParser.genreWords { names.insert(Genre.normalise(word)) }
        for key in Genre.profiles.keys { names.insert(Genre.normalise(key)) }
        // Most recordings have no genre text, so drop the empty ones first, and run the whole-word test (a regex) only on
        // texts that contain the name at all. Canonicalising hyphens to spaces merges "hip-hop" and "hip hop" into one entry.
        let texts = strongTexts.filter { !$0.isEmpty }
        var counts: [String: Int] = [:]
        for name in names {
            counts[name] = texts.reduce(0) { $0 + ($1.contains(name) && Genre.containsWord($1, name) ? 1 : 0) }
        }
        return sorted(counts)
    }

    /// The measured mood descriptors, with how many recordings score 0.6 or more on each.
    static func moods(vibes: [[String: Double]]) -> [Entry] {
        var counts = Dictionary(uniqueKeysWithValues: SetSpec.moods.map { ($0, 0) })
        for v in vibes { for (k, x) in v where x >= 0.6 && counts[k] != nil { counts[k]! += 1 } }
        return sorted(counts)
    }

    /// What Return adds for the text typed so far, or nil when nothing valid. An exact name is added as typed (so "dub"
    /// stays "dub" even when "dub techno" is offered), then free text if the field allows it, then the top suggestion.
    static func commitChoice(typed: String, offered: [Entry], allowFree: Bool) -> String? {
        let t = clean(typed)
        guard !t.isEmpty else { return nil }
        if offered.contains(where: { $0.name == t }) { return t }
        if allowFree { return t }
        return offered.first?.name
    }

    /// What Tab adds: the typed text when it is exactly an offered name, else the top suggestion, so "du" becomes
    /// "dub techno" even in a field that allows free text. Free text is added only when nothing is offered.
    static func tabChoice(typed: String, offered: [Entry], allowFree: Bool) -> String? {
        let t = clean(typed)
        guard !t.isEmpty else { return nil }
        if offered.contains(where: { $0.name == t }) { return t }
        return offered.first?.name ?? (allowFree ? t : nil)
    }

    private static func sorted(_ counts: [String: Int]) -> [Entry] {
        counts.map { Entry(name: $0.key, count: $0.value) }.sorted { $0.count != $1.count ? $0.count > $1.count : $0.name < $1.name }
    }

    /// Entries to offer for what has been typed: names that start with it first, then names with a word that starts
    /// with it, each most common first. Names already chosen are left out. An empty query offers the most common.
    static func suggestions(from entries: [Entry], matching query: String, excluding chosen: [String] = [], limit: Int = 8) -> [Entry] {
        let q = clean(query), taken = Set(chosen.map(clean))
        let pool = entries.filter { !taken.contains($0.name) }
        guard !q.isEmpty else { return Array(pool.prefix(limit)) }
        let starts = pool.filter { $0.name.hasPrefix(q) }
        let words = pool.filter { !$0.name.hasPrefix(q) && $0.name.split(separator: " ").contains { $0.hasPrefix(q) } }
        return Array((starts + words).prefix(limit))
    }
}
