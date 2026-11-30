import Foundation

/// What each Library column shows, sorts by and filters by. The table, the column filters and the tests all read it from here, so a
/// number typed into a filter is compared with the same value the cell displays.
enum ColumnValues {
    /// Columns whose cell is a number. They sort numerically and take `>5`, `<=7.5` or `5-7` as a filter.
    private static let numericKeys: Set<String> = [
        "duration", "bpm", "lufs", "energy", "dance", "songbench", "rating", "year", "track", "size", "rate", "channels", "bits",
        "bitrate", "peak", "range", "beats", "onsets", "centroid", "plays"
    ]
    static func isNumeric(_ key: String) -> Bool { numericKeys.contains(key) || analysisNumbers[key] != nil || key.hasPrefix("sb_") }

    /// The cells a double-click edits: the standard ID3 text fields and the listener's own rating. Measurements (tempo, key, mood,
    /// energy, loudness, the SongBench scores) are never editable here: by hand they would disagree with the audio they describe.
    static let editable: Set<String> = ["title", "artist", "album", "genre", "year", "track", "comment", "rating"]

    // MARK: Tag text

    static let titleKeys = ["title", "TIT2", "TT2"]
    static let artistKeys = ["artist", "TPE1", "TP1", "TPE2"]
    static let albumKeys = ["album", "TALB", "TAL"]
    static let yearKeys = ["year", "TDRC", "TYER", "TYE", "date"]
    static let trackKeys = ["track number", "TRCK", "TRK"]
    static let commentKeys = ["comments", "COMM:", "COMM"]

    /// The first non-empty value among `keys` (case-insensitive), trimmed. A cheap dictionary scan: the table asks for this for
    /// every row on every update, so it must not do the genre work `TrackMeta.read` does.
    static func tag(_ a: Asset, _ keys: [String]) -> String {
        guard let tags = a.tech?.tags else { return "" }
        for key in keys {
            for (k, v) in tags where k.caseInsensitiveCompare(key) == .orderedSame {
                let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return ""
    }

    /// The tag keys an edit replaces in the library's copy of the tags, per field: the friendly name and the raw frame. The album
    /// artist (TPE2) is deliberately not one of them: editing Artist writes the artist frame only.
    static let storedKeys: [String: [String]] = [
        "title": ["title", "TIT2"], "artist": ["artist", "TPE1"], "album": ["album", "TALB"], "genre": ["genre", "TCON"],
        "year": ["year", "TDRC", "TYER", "date"], "track": ["track number", "TRCK"], "comment": ["comments", "COMM:"]
    ]

    /// What the in-cell editor starts from. It reads the same keys an edit writes, so an unchanged value is never rewritten.
    static func editText(_ a: Asset, _ key: String) -> String {
        switch key {
        case "genre": return TrackMeta.read(a.tech?.tags ?? [:]).genreTag
        case "rating": return a.tech?.ratingScore.map { String(format: "%.1f", $0) } ?? ""
        case "year": return String(tag(a, storedKeys["year"] ?? []).prefix(4))
        default: return storedKeys[key].map { tag(a, $0) } ?? ""
        }
    }

    /// The text to store for an edit, or the reason it is not allowed. Empty text means "remove". The same rules the worker applies
    /// before it opens the file, so a bad value is refused in the table, with a message, and never queued.
    enum Checked: Equatable { case value(String), failure(String) }
    static func check(_ key: String, _ raw: String) -> Checked {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return .value("") }
        if key != "comment", text.contains(where: \.isNewline) { return .failure("\(label(key)) must be one line.") }
        switch key {
        case "year": return text.range(of: #"^\d{4}$"#, options: .regularExpression) != nil ? .value(text) : .failure("Year must be four digits, like 1999.")
        case "track": return text.range(of: #"^\d{1,4}(/\d{1,4})?$"#, options: .regularExpression) != nil ? .value(text)
            : .failure("Track must be a number, or number/total, like 3 or 3/12.")
        case "rating":
            guard let value = Double(text), Tech.ratingTenths(value) != nil else { return .failure("Score must be from 0 to 10 in steps of 0.1, like 5.4.") }
            return .value(String(format: "%.1f", value))
        default: return .value(text)
        }
    }

    static func label(_ key: String) -> String {
        switch key { case "rating": return "Score"; default: return key.prefix(1).uppercased() + key.dropFirst() }
    }

    // MARK: Filter-only fields

    /// Filters that have no column of their own. Status and Analysis used to be dropdowns; as typed boxes they match the rest.
    static let filterOnly: [(key: String, title: String)] = [("status", "Status"), ("analysis", "Analysis")]

    /// Quick fills under the date boxes: what the button says, and what it types.
    static let datePresets: [(label: String, text: String)] = [("Today", "today"), ("7 days", "7d"), ("30 days", "30d"), ("This year", "this year")]

    /// What an empty filter box suggests typing, by field.
    static func prompt(_ key: String) -> String {
        switch key {
        case "key": return "e.g. 8B, 9B, Am or minor"
        case "status": return "ready or unavailable"
        case "analysis": return "analysed or pending"
        case "format": return "e.g. MP3"
        case "duration": return "e.g. 2:30-4:00 or >180"
        case "bpm": return "e.g. 120-130"
        case "lufs": return "e.g. -14 to -8"
        case "rate": return "e.g. 48000"
        case "plays": return "e.g. 0 or >=3"
        case "created", "modified": return "e.g. 7d, 2026-03 or today"
        case "genre", "mood", "album", "comment": return "contains; commas mean or"
        case "name", "title", "artist": return "contains; !word leaves it out"
        default: return isNumeric(key) ? "e.g. <5" : "contains"
        }
    }

    /// A typed Camelot code ("8B", "12a") as its canonical form, or nil for anything else. Keys filter on the code exactly, so "1A"
    /// does not list 11A and 12A as a plain "contains" would.
    static func camelotCode(_ raw: String) -> String? {
        let code = raw.trimmingCharacters(in: .whitespaces).uppercased()
        return code.range(of: #"^(1[0-2]|[1-9])[AB]$"#, options: .regularExpression) == nil ? nil : code
    }

    /// Why this cell cannot be edited for this recording, or nil when it can. Measurements are not tags. Only an MP3's tags are
    /// written (another format would change its audio fingerprint when its tags are rewritten), so on a WAV, AIFF or similar the
    /// text fields are refused with the reason shown to the listener. The score is allowed everywhere: it lives in the library, and
    /// in an MP3's file when there is one.
    static func editBlocker(_ asset: Asset, _ key: String) -> String? {
        guard editable.contains(key) else { return "\(label(key)) is measured, not tagged, so it cannot be edited." }
        guard key != "rating" else { return nil }
        if asset.locations.contains(where: { URL(fileURLWithPath: $0.path).pathExtension.lowercased() == "mp3" }) { return nil }
        let name = asset.locations.first.map { URL(fileURLWithPath: $0.path).lastPathComponent } ?? asset.name
        return "\(label(key)) cannot be edited: \(name) is not an MP3, and mpR writes tags only into MP3 files. Its score can still be set."
    }

    /// The library's tag dictionary after an edit: the field's keys are replaced (or removed for an empty value), and a value for a
    /// field the file had no tag for is stored under its friendly name and its frame, as the tag reader would have stored it.
    static func tags(afterSetting key: String, to value: String, in tags: [String: String]) -> [String: String] {
        guard let keys = storedKeys[key] else { return tags }
        var result = tags
        for existing in result.keys where keys.contains(where: { $0.caseInsensitiveCompare(existing) == .orderedSame }) { result[existing] = nil }
        if !value.isEmpty { for stored in keys.prefix(2) { result[stored] = value } }
        return result
    }

    // MARK: Displayed text

    static func orDash(_ s: String?) -> String { s.flatMap { $0.isEmpty ? nil : $0 } ?? "—" }

    static func text(_ a: Asset, _ key: String) -> String {
        switch key {
        case "name": return a.locations.first.map { URL(fileURLWithPath: $0.path).lastPathComponent } ?? a.name
        case "title": return tag(a, titleKeys)
        case "artist": return tag(a, artistKeys)
        case "album": return tag(a, albumKeys)
        case "year": return String(tag(a, yearKeys).prefix(4))
        case "track": return tag(a, trackKeys)
        case "comment": return tag(a, commentKeys).replacingOccurrences(of: "\r\n", with: " · ").replacingOccurrences(of: "\n", with: " · ")
        case "genre": return orDash(TrackMeta.read(a.tech?.tags ?? [:]).genreTag)
        case "mood": return orDash(a.current?.primaryMood ?? (a.current?.vibe ?? [:]).sorted { $0.value > $1.value }.first?.key)
        case "duration": return formatTime(a.duration)
        case "bpm": return a.current?.bpm.map { String(format: "%.0f", $0) } ?? "—"
        case "key": return a.keyCell
        case "status": return a.isAvailable ? "Ready" : "Unavailable"
        case "analysis": return a.hasPlanningAnalysis ? "Analysed" : "Pending"
        case "lufs": return a.current?.lufs.map { String(format: "%.1f", $0) } ?? "—"
        case "energy": return a.current?.energy.map { String(format: "%.2f", $0) } ?? "—"
        case "dance": return a.current?.danceability.map { String(format: "%.0f%%", $0 * 100) } ?? "—"
        case "vocals": return orDash(a.current?.vocalClass?.capitalized)
        case "vocalGender": return orDash(a.current?.vocalGender?.capitalized)
        case "style": return orDash(a.current?.primaryStyle)
        case "texture": return orDash(a.current?.textureBucket?.capitalized)
        case "timbre": return orDash(a.current?.timbreBucket?.capitalized)
        case "energyBand": return orDash(a.current?.energyBand?.capitalized)
        case "danceBand": return orDash(a.current?.danceBand?.capitalized)
        case "songbench": return a.songBenchScore.map { String(format: "%.2f", $0) } ?? "—"
        case "modified": return a.modified == .distantPast ? "—" : a.modified.formatted(date: .numeric, time: .shortened)
        case "created": return a.created.map { $0.formatted(date: .numeric, time: .shortened) } ?? "—"
        case "plays": return String(a.plays)
        case let column where column.hasPrefix("sb_"):
            return a.songBenchNumber(String(column.dropFirst(3))).map { String(format: "%.2f", $0) } ?? "—"
        case "rating": return Tech.ratingLabel(a.tech?.ratingScore)
        case "size": return formatBytes(a.sizeBytes)
        case "format": return "\(a.codec) · \(formatRate(a.sampleRate)) · \(a.channels) ch" + (a.bitDepth > 0 ? " · \(a.bitDepth) bit" : " · \(Int(a.bitrate.rounded())) kbps")
        case "rate": return String(Int(a.sampleRate))
        case "channels": return String(a.channels)
        case "bits": return a.bitDepth == 0 ? "Compressed" : String(a.bitDepth)
        case "bitrate": return String(format: "%.1f", a.bitrate)
        case "peak": return a.current?.truePeakDb.map { String(format: "%.2f", $0) } ?? "—"
        case "range": return a.current?.lraLU.map { String(format: "%.2f", $0) } ?? "—"
        case "beats": return a.current.map { String($0.beatCount) } ?? "—"
        case "onsets": return a.current?.onsetRateHz.map { String(format: "%.2f", $0) } ?? "—"
        case "centroid": return a.current?.spectralCentroidHz.map { String(format: "%.0f", $0) } ?? "—"
        case "path": return a.locations.map(\.path).joined(separator: " · ")
        case "tags": return "\(a.tech?.tags.count ?? 0) fields"
        default: return analysisText(a, key) ?? ""
        }
    }

    // MARK: Dates

    /// The date a Created or Modified cell shows, or nil when the recording has none. Date filters read this, not the cell's text.
    static func date(_ a: Asset, _ key: String) -> Date? {
        switch key {
        case "created": return a.created
        case "modified": return a.modified == .distantPast ? nil : a.modified
        default: return nil
        }
    }

    // MARK: Numbers

    /// The cell's value as a number, in the unit a listener types: seconds for Length, MB for Size, the score itself for ratings.
    /// nil when the recording has none (unanalysed, unrated, untagged). A missing value never satisfies a numeric filter.
    static func number(_ a: Asset, _ key: String) -> Double? {
        switch key {
        case "duration": return a.duration
        case "plays": return Double(a.plays)
        case "bpm": return a.current?.bpm
        case "lufs": return a.current?.lufs
        case "energy": return a.current?.energy
        case "dance": return a.current?.danceability.map { $0 * 100 }      // percent, as shown, so a filter ">50" means what the cell says
        case "songbench": return a.songBenchScore
        case "rating": return a.tech?.ratingScore
        case "year": return Int(String(tag(a, yearKeys).prefix(4))).map(Double.init)
        case "track": return Int(tag(a, trackKeys).split(separator: "/").first.map(String.init) ?? "").map(Double.init)
        case "size": return Double(a.sizeBytes) / 1_000_000
        case "rate": return a.sampleRate
        case "channels": return Double(a.channels)
        case "bits": return a.bitDepth == 0 ? nil : Double(a.bitDepth)
        case "bitrate": return a.bitrate
        case "peak": return a.current?.truePeakDb
        case "range": return a.current?.lraLU
        case "beats": return a.current.map { Double($0.beatCount) }
        case "onsets": return a.current?.onsetRateHz
        case "centroid": return a.current?.spectralCentroidHz
        case let column where column.hasPrefix("sb_"): return a.songBenchNumber(String(column.dropFirst(3)))
        default: return analysisNumber(a, key)
        }
    }

    /// How far a value may sit from a typed number and still count as equal: half a unit of the last digit the cell shows, so
    /// `=120` finds the track whose BPM column reads 120 even though the stored value is 119.8.
    static func tolerance(_ key: String) -> Double {
        if let spec = analysisNumbers[key] { return spec.tolerance }
        switch key {
        case "duration": return 0.5
        case "bpm", "centroid", "rate", "channels", "bits", "beats", "year", "track", "plays", "dance": return 0.5
        case "lufs", "bitrate", "rating", "size": return 0.05
        default: return 0.005      // energy, SongBench scores, true peak, LRA, onsets
        }
    }
}

/// The order the Library shows when no column is chosen: by artist, then album, then track, then title, then file name. Recordings
/// without an artist follow the ones that have one and are ordered the same way, which for untagged files means by file name.
enum LibraryOrder {
    private struct Key {
        let artist: String, album: String, track: Int?, title: String, name: String, id: String
    }

    private static func key(_ a: Asset) -> Key {
        Key(artist: ColumnValues.tag(a, ColumnValues.artistKeys), album: ColumnValues.tag(a, ColumnValues.albumKeys),
            track: ColumnValues.number(a, "track").map(Int.init), title: ColumnValues.tag(a, ColumnValues.titleKeys),
            name: ColumnValues.text(a, "name"), id: a.id.uuidString)
    }

    /// Present before missing, then ascending. nil means the two tie and the next field decides.
    private static func order(_ x: String, _ y: String) -> Bool? {
        switch (x.isEmpty, y.isEmpty) {
        case (false, true): return true
        case (true, false): return false
        case (true, true): return nil
        default:
            let result = x.localizedStandardCompare(y)
            return result == .orderedSame ? nil : result == .orderedAscending
        }
    }

    private static func less(_ x: Key, _ y: Key) -> Bool {
        if let r = order(x.artist, y.artist) { return r }
        if let r = order(x.album, y.album) { return r }
        switch (x.track, y.track) {
        case let (a?, b?) where a != b: return a < b
        case (.some, .none): return true
        case (.none, .some): return false
        default: break
        }
        if let r = order(x.title, y.title) { return r }
        if let r = order(x.name, y.name) { return r }
        return x.id < y.id
    }

    /// Each recording's keys are read once, then sorted: the table asks for this on every update.
    static func sorted(_ assets: [Asset]) -> [Asset] {
        assets.map { (asset: $0, key: key($0)) }.sorted { less($0.key, $1.key) }.map(\.asset)
    }
}
