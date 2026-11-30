import Foundation

/// The descriptive tags of a recording as a listener sees them: genre plus the standard ID3 fields. Read from the tags the
/// app already stores on an asset (AudioFile's friendly keys and the raw ID3 frame ids), so it shows what the planner sees.
/// Pure: no library or UI access.
struct TrackMeta: Equatable, Sendable {
    var title = "", artist = "", album = "", year = "", track = "", composer = ""
    /// Genre names in the order the tags give them. An explicit genre tag (TCON) wins; otherwise the style words from the
    /// leading fields of a generator's comment ("English, 90 BPM, Electropop, Dark Pop, ..."), the same text `Genre.evidence` reads.
    var genres: [String] = []
    /// The ID3 genre tag itself (TCON or the friendly "genre" key), numeric codes decoded ("(18)" is "Techno"), and nothing else.
    /// Empty when the file carries none. `genres` may still hold styles read from a generator's comment.
    var genreTag = ""

    var isEmpty: Bool { genres.isEmpty && genreTag.isEmpty && [title, artist, album, year, track, composer].allSatisfy(\.isEmpty) }
    /// The first two genres, for a chip.
    var genreLabel: String { genres.prefix(2).joined(separator: " · ") }
    /// "Artist · Album · Year", whatever of it exists.
    var byline: String { [artist, album, year].filter { !$0.isEmpty }.joined(separator: " · ") }

    static func read(_ tags: [String: String]) -> TrackMeta {
        func value(_ keys: [String]) -> String {
            for key in keys {
                for (k, v) in tags where k.caseInsensitiveCompare(key) == .orderedSame {
                    let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty { return t }
                }
            }
            return ""
        }
        var m = TrackMeta()
        m.title = value(["title", "TIT2", "TT2"])
        m.artist = value(["artist", "TPE1", "TP1", "TPE2"])
        m.album = value(["album", "TALB", "TAL"])
        m.year = String(value(["year", "TDRC", "TYER", "TYE", "date"]).prefix(4))
        m.track = value(["track number", "TRCK", "TRK"]).split(separator: "/").first.map(String.init) ?? ""
        m.composer = value(["composer", "TCOM", "TCM"])

        // Genre is decided by `Genre.names`, the same function the planner's evidence and the autocomplete list use.
        m.genres = Genre.names(tags: tags).map(\.capitalized)
        m.genreTag = Genre.explicitGenres(tags).joined(separator: ", ")
        return m
    }
}
