import Foundation

/// Finds recordings the user probably does not want in a library. Pure and read-only: it only proposes ids.
/// Removing from the library never touches files on disk.
enum Cleanup {
    enum Category: String, CaseIterable, Identifiable {
        case duplicates = "Duplicate recordings", short = "Shorter than 30 seconds"
        case codeFolders = "Inside code, test or asset folders", unavailable = "Files that are no longer available"
        case missingTitle = "No title written in the file", missingArtist = "No artist written in the file"
        var id: String { rawValue }
        var detail: String {
            switch self {
            case .duplicates: "The same song as several files (for example WAV and MP3). One copy is kept."
            case .short: "Clicks, alerts, test tones and sound effects."
            case .codeFolders: "Paths containing venv, site-packages, tests, node_modules, sounds or assets."
            case .unavailable: "Missing from disk at the last check."
            case .missingTitle: "No title in checked tags. File names and blank tags do not count. Read embedded metadata first for unchecked files. Off until selected; removal does not delete the file."
            case .missingArtist: "No artist in checked tags. Blank tags do not count. Read embedded metadata first for unchecked files. Off until selected; removal does not delete the file."
            }
        }
    }
    /// Metadata gaps are not preselected: an untagged song is still a song.
    static let suggested: Set<Category> = [.duplicates, .short, .codeFolders]
    enum Keep: String, CaseIterable, Identifiable { case quality = "Highest quality", smallest = "Smallest file"; var id: String { rawValue } }

    struct DuplicateGroup: Identifiable { var id = UUID(); var keep: Asset; var remove: [Asset] }
    struct Result { var groups: [DuplicateGroup]; var byCategory: [Category: [Asset.ID]] }

    static let codeMarkers = ["/venv/", "/.venv/", "/site-packages/", "/tests/", "/test/", "/node_modules/", "/sounds/", "/assets/", "/__pycache__/", "/media_assets/"]
    static let shortSeconds = 30.0
    /// Human-authored text the app cannot invent. Keys are the ones already stored on an asset:
    /// AudioFile's info dictionary (`title`, `artist`) and ID3 frames merged by the tag reader
    /// (`TIT2` / `TT2`, `TPE1` / `TP1`, album artist `TPE2`), plus the MP4 atoms those map from.
    /// Match is case-insensitive; surrounding whitespace is not text.
    static let humanTagKeys: [String: [String]] = [
        "title": ["title", "TIT2", "TT2", "©nam"],
        "artist": ["artist", "TPE1", "TP1", "TPE2", "©ART"],
    ]

    static func tagText(_ tags: [String: String], keys: [String]) -> String {
        for (key, value) in tags {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, keys.contains(where: { key.caseInsensitiveCompare($0) == .orderedSame }) else { continue }
            return trimmed
        }
        return ""
    }

    /// An unchecked file may still have embedded tags; never propose it for metadata-based removal.
    static func lacks(_ field: String, _ asset: Asset) -> Bool {
        guard let tech = asset.tech, (tech.tagReaderVersion ?? 0) >= 1 else { return false }
        return tagText(tech.tags, keys: humanTagKeys[field] ?? [field]).isEmpty
    }


    /// "Snowbear 3.0.1_raw" and "Snowbear 3.0.1" are the same take.
    static func stem(_ name: String) -> String { AudioFingerprint.takeStem(name) }

    static func isLossless(_ a: Asset) -> Bool { ["PCM", "ALAC", "FLAC"].contains(a.codec) }

    /// Higher is better.
    static func score(_ a: Asset, _ keep: Keep) -> Double {
        let avail = a.isAvailable ? 1e9 : 0
        switch keep {
        case .quality: return avail + (isLossless(a) ? 1e6 : 0) + a.bitrate * 100 + a.sampleRate / 1000 + Double(a.bitDepth)
        case .smallest: return avail - Double(a.sizeBytes) / 1e3 + (a.isAnalysed ? 1 : 0)
        }
    }

    static func duplicateGroups(_ assets: [Asset], keep: Keep) -> [DuplicateGroup] {
        // 1. same stem and duration within a second. 2. fingerprint similarity for the rest (analysed v2 only).
        var parent = Array(assets.indices)
        func find(_ i: Int) -> Int { var r = i; while parent[r] != r { r = parent[r] }; var c = i; while parent[c] != r { let n = parent[c]; parent[c] = r; c = n }; return r }
        var byStem: [String: [Int]] = [:]
        for (i, a) in assets.enumerated() { byStem[stem(a.name), default: []].append(i) }
        for (_, idx) in byStem where idx.count > 1 {
            for x in idx { for y in idx where y > x && abs(assets[x].duration - assets[y].duration) <= 1.0 { parent[find(y)] = find(x) } }
        }
        let withFP = assets.indices.filter { assets[$0].current?.fingerprint != nil }
        for (n, x) in withFP.enumerated() {
            for y in withFP[(n + 1)...] where abs(assets[x].duration - assets[y].duration) <= 1.5 && find(x) != find(y) {
                if AudioFingerprint.similarity(assets[x].current!.fingerprint!, assets[y].current!.fingerprint!) >= 0.85 { parent[find(y)] = find(x) }
            }
        }
        var groups: [Int: [Asset]] = [:]
        for i in assets.indices { groups[find(i), default: []].append(assets[i]) }
        return groups.values.filter { $0.count > 1 }.map { g in
            let sorted = g.sorted { score($0, keep) > score($1, keep) }
            return DuplicateGroup(keep: sorted[0], remove: Array(sorted.dropFirst()))
        }.sorted { $0.keep.name.localizedStandardCompare($1.keep.name) == .orderedAscending }
    }

    static func analyze(_ assets: [Asset], keep: Keep = .quality) -> Result {
        let groups = duplicateGroups(assets, keep: keep)
        var cat: [Category: [Asset.ID]] = [:]
        cat[.duplicates] = groups.flatMap { $0.remove.map(\.id) }
        cat[.short] = assets.filter { $0.duration < shortSeconds }.map(\.id)
        cat[.codeFolders] = assets.filter { a in a.locations.contains { l in codeMarkers.contains { l.path.contains($0) } } }.map(\.id)
        cat[.unavailable] = assets.filter { !$0.isAvailable }.map(\.id)
        cat[.missingTitle] = assets.filter { lacks("title", $0) }.map(\.id)
        cat[.missingArtist] = assets.filter { lacks("artist", $0) }.map(\.id)
        return Result(groups: groups, byCategory: cat)
    }
}
