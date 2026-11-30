import Foundation

/// One place a recording lives. File access is separate from identity: the same asset
/// can have several locations (copies, overlapping folders), and a moved file is found
/// again through its bookmark.
struct Location: Codable, Hashable, Sendable {
    var path: String
    var bookmark: Data?
    var size: Int64
    var modified: Date
    var created: Date?
    var available = true

    /// The file this location points at, found through its bookmark when it has one so a moved file is still reached.
    /// Resolves only this explicitly selected location. Never stat the stale path first or search other copies:
    /// either can prompt for an unrelated protected folder after the file moved.
    func resolvedURL() throws -> URL {
        guard let bookmark else { return URL(fileURLWithPath: path).standardizedFileURL }
        var stale = false
        return try URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                       relativeTo: nil, bookmarkDataIsStale: &stale).standardizedFileURL
    }
}
/// A key explicitly confirmed by the listener, independent of the automatic estimate.
struct UserKey: Codable, Hashable, Sendable {
    let tonic: String
    let minor: Bool
    static let tonics = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
    private static let majorOrder = ["B", "F#", "C#", "G#", "D#", "A#", "F", "C", "G", "D", "A", "E"]
    private static let minorOrder = ["G#", "D#", "A#", "F", "C", "G", "D", "A", "E", "B", "F#", "C#"]
    var name: String { tonic + (minor ? "m" : "") }
    var camelot: String? {
        let order = minor ? Self.minorOrder : Self.majorOrder
        return order.firstIndex(of: tonic).map { "\($0 + 1)\(minor ? "A" : "B")" }
    }
}


/// Container and codec facts read from the file header. Optional on `Asset` so an index
/// written before these fields existed still decodes; such assets are re-probed.
struct Tech: Codable, Hashable, Sendable {
    var codec: String
    var formatID: String
    var bitDepth: Int?
    var bitrateKbps: Double
    var frames: Int64
    var audioBytes: Int64?
    var primingFrames: Int32?
    var remainderFrames: Int32?
    var tags: [String: String]
    /// Version of the full embedded-tag reader; absent on older indexes.
    var tagReaderVersion: Int?
    /// Optional separately computed SongBench result, retained across tag-only rewrites.
    var songBenchComputed: [String: String]?
    var userKey: UserKey?
    /// Listener's personal score on the SongBench 1–10 scale, separate from model scores.
    /// Older indexes stored 1–5 stars with no scale version; those decode as `value * 2`.
    var userRating: Double?
    /// `2` means `userRating` is already on the 1–10 scale. Absent or `1` means stored 1–5 stars.
    var userRatingScale: Int?

    enum CodingKeys: String, CodingKey {
        case codec, formatID, bitDepth, bitrateKbps, frames, audioBytes, primingFrames, remainderFrames
        case tags, tagReaderVersion, songBenchComputed, userKey, userRating, userRatingScale
    }

    init(codec: String, formatID: String, bitDepth: Int? = nil, bitrateKbps: Double, frames: Int64,
         audioBytes: Int64? = nil, primingFrames: Int32? = nil, remainderFrames: Int32? = nil,
         tags: [String: String], tagReaderVersion: Int? = nil, songBenchComputed: [String: String]? = nil,
         userKey: UserKey? = nil, userRating: Double? = nil, userRatingScale: Int? = nil) {
        self.codec = codec
        self.formatID = formatID
        self.bitDepth = bitDepth
        self.bitrateKbps = bitrateKbps
        self.frames = frames
        self.audioBytes = audioBytes
        self.primingFrames = primingFrames
        self.remainderFrames = remainderFrames
        self.tags = tags
        self.tagReaderVersion = tagReaderVersion
        self.songBenchComputed = songBenchComputed
        self.userKey = userKey
        self.userRating = userRating
        self.userRatingScale = userRatingScale
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        codec = try c.decode(String.self, forKey: .codec)
        formatID = try c.decode(String.self, forKey: .formatID)
        bitDepth = try c.decodeIfPresent(Int.self, forKey: .bitDepth)
        bitrateKbps = try c.decode(Double.self, forKey: .bitrateKbps)
        frames = try c.decode(Int64.self, forKey: .frames)
        audioBytes = try c.decodeIfPresent(Int64.self, forKey: .audioBytes)
        primingFrames = try c.decodeIfPresent(Int32.self, forKey: .primingFrames)
        remainderFrames = try c.decodeIfPresent(Int32.self, forKey: .remainderFrames)
        tags = try c.decode([String: String].self, forKey: .tags)
        tagReaderVersion = try c.decodeIfPresent(Int.self, forKey: .tagReaderVersion)
        songBenchComputed = try c.decodeIfPresent([String: String].self, forKey: .songBenchComputed)
        userKey = try c.decodeIfPresent(UserKey.self, forKey: .userKey)
        let storedScale = try c.decodeIfPresent(Int.self, forKey: .userRatingScale)
        if let stored = try c.decodeIfPresent(Double.self, forKey: .userRating) {
            let legacy = storedScale == nil || storedScale == 1
            userRating = legacy ? stored * 2 : stored
            userRatingScale = Self.ratingScale
        } else {
            userRating = nil
            userRatingScale = storedScale
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(codec, forKey: .codec)
        try c.encode(formatID, forKey: .formatID)
        try c.encodeIfPresent(bitDepth, forKey: .bitDepth)
        try c.encode(bitrateKbps, forKey: .bitrateKbps)
        try c.encode(frames, forKey: .frames)
        try c.encodeIfPresent(audioBytes, forKey: .audioBytes)
        try c.encodeIfPresent(primingFrames, forKey: .primingFrames)
        try c.encodeIfPresent(remainderFrames, forKey: .remainderFrames)
        try c.encode(tags, forKey: .tags)
        try c.encodeIfPresent(tagReaderVersion, forKey: .tagReaderVersion)
        try c.encodeIfPresent(songBenchComputed, forKey: .songBenchComputed)
        try c.encodeIfPresent(userKey, forKey: .userKey)
        try c.encodeIfPresent(userRating, forKey: .userRating)
        if userRating != nil { try c.encode(userRatingScale ?? Self.ratingScale, forKey: .userRatingScale) }
        else { try c.encodeIfPresent(userRatingScale, forKey: .userRatingScale) }
    }

    /// Current personal-rating scale: SongBench 1–10, not the retired 1–5 stars.
    static let ratingScale = 2

    /// The listener's rating is a number from 0.0 to 10.0 in steps of 0.1, or none. 0 is a real score and shows as "0.0"; none shows
    /// as "—". Every place that shows a rating uses this, so zero is never confused with "no rating".
    static func ratingLabel(_ score: Double?) -> String { score.map { String(format: "%.1f", $0) } ?? "—" }

    /// `value` as whole tenths (5.4 is 54), or nil unless it is a finite number from 0 to 10 in steps of 0.1. Ratings are compared
    /// and written as tenths so no floating-point rounding decides anything.
    static func ratingTenths(_ value: Double?) -> Int? {
        guard let value, value.isFinite else { return nil }
        let tenths = (value * 10).rounded()
        guard (0...100).contains(tenths), abs(value * 10 - tenths) < 1e-6 else { return nil }
        return Int(tenths)
    }

    /// The rating as shown and written to the file, rounded to the nearest 0.1. Ratings saved before the 0.1 scale (6.55, say)
    /// show rounded; they are not rewritten until the listener rates the recording again.
    var ratingScore: Double? {
        guard let userRating, userRating.isFinite, (0...10).contains(userRating) else { return nil }
        return (userRating * 10).rounded() / 10
    }
}

/// A playable recording. `id` is local and stable; `audioRevision` is the SHA-256 of the
/// audio payload (container tags stripped where known), so a tag-only write keeps it.
struct Asset: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var audioRevision: String
    var name: String
    var duration: Double
    var sampleRate: Double
    var channels: Int
    var locations: [Location]
    var tech: Tech?
    var measures: Measures?
    /// How many times this exact audio has been played (see `PlayCounter`). Kept in `play_event`, not in the asset row, so it is not
    /// part of the asset's own encoding.
    var plays = 0

    private enum CodingKeys: String, CodingKey {
        case id, audioRevision, name, duration, sampleRate, channels, locations, tech, measures
    }

    var isAvailable: Bool { locations.contains { $0.available } }
    var playablePath: String? { locations.first { $0.available }?.path }
    /// Prefer portable embedded scores; a separately computed score stays in the index.
    func songBenchValue(_ key: String) -> String? {
        let name = "TXXX:SB_" + key.uppercased()
        return tech?.tags.first(where: { $0.key.caseInsensitiveCompare(name) == .orderedSame })?.value
            ?? tech?.songBenchComputed?[name]
    }
    /// One SongBench score on its native 1–10 scale, or nil when it is missing or not a finite number in range.
    /// `key` is the part after `SB_`, for example "MELODY" or "SCORE_OVERALL".
    func songBenchNumber(_ key: String) -> Double? {
        guard let value = songBenchValue(key),
              let score = Double(value), score.isFinite, (0...10).contains(score) else { return nil }
        return score
    }
    var songBenchScore: Double? { songBenchNumber("SCORE_OVERALL") }
    /// The SongBench overall score and the listener's own rating are both on a 0–10 scale. This is their mean when both exist,
    /// or whichever one exists. Nil when the recording has neither. A rating of 0 counts: it is a score, not "unrated".
    var combinedScore: Double? {
        let parts = [songBenchScore, tech?.ratingScore].compactMap { $0 }
        return parts.isEmpty ? nil : parts.reduce(0, +) / Double(parts.count)
    }
    /// Says where `combinedScore` comes from, for a tooltip.
    var scoreSummary: String {
        let sb = songBenchScore.map { String(format: "SongBench %.1f", $0) }
        let own = tech?.ratingScore.map { String(format: "your rating %.1f/10", $0) }
        return ["Score is the mean of", [sb, own].compactMap { $0 }.joined(separator: " and ")].joined(separator: " ")
    }

    // Sort keys for table columns. Missing values sort as 0 / "".
    var codec: String { tech?.codec ?? "" }
    var bitDepth: Int { tech?.bitDepth ?? 0 }
    var bitrate: Double { tech?.bitrateKbps ?? 0 }
    var sizeBytes: Int64 { locations.first?.size ?? 0 }
    var modified: Date { locations.map(\.modified).max() ?? .distantPast }
    /// When the file was first made. With several copies the earliest creation date is the original's; nil when no copy has one.
    var created: Date? { locations.compactMap(\.created).min() }
    var locationCount: Int { locations.count }
    var status: String { isAvailable ? "Ready" : "Unavailable" }

    /// Analysis counts only while it was computed from this exact audio payload.
    var current: Measures? { measures.flatMap { $0.revision == audioRevision ? $0 : nil } }
    /// Has measurements for this exact audio (any version). Drives the table columns and sorting.
    var isAnalysed: Bool { current != nil }
    /// Has the version-2 data the planner needs (downbeats, cues, fingerprint). Drives the analysis queue and planning.
    var hasPlanningAnalysis: Bool { current.map { $0.version >= Measures.minimumVersion } ?? false }
    /// True when the recording has no analysis, an outdated version, or is missing any required metric.
    var needsAnalysis: Bool { !hasPlanningAnalysis || !(current?.hasAllMetrics ?? false) }
    var needsReanalysis: Bool { isAnalysed && !hasPlanningAnalysis }
    var bpm: Double { current?.bpm ?? 0 }
    var lufs: Double { current?.lufs ?? -200 }
    var energy: Double { current?.energy ?? -1 }
    var camelot: String { tech?.userKey?.camelot ?? current?.camelot ?? "" }
    /// An uncertain audio estimate stays visible as a question, not a confirmed key.
    var keyLabel: String {
        if let key = tech?.userKey { return key.name }
        guard let m = current, let name = m.keyName else { return "" }
        return name + (m.keyIsConfident ? "" : "?")
    }
    var keyCell: String {
        let k = keyLabel
        if k.isEmpty { return "Unknown" }
        return camelot.isEmpty ? k : k + " · " + camelot
    }
    var truePeak: Double { current?.truePeakDb ?? -200 }
    var lra: Double { current?.lraLU ?? -1 }
}

enum AudioFiles {
    static let extensions: Set<String> = ["mp3", "wav", "aif", "aiff", "m4a", "aac", "flac", "caf"]
    static func isAudio(_ url: URL) -> Bool { extensions.contains(url.pathExtension.lowercased()) }
}

func formatTime(_ s: Double) -> String {
    let t = Int(max(0, s)); return String(format: "%d:%02d", t / 60, t % 60)
}

func formatBytes(_ n: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
}

func formatRate(_ hz: Double) -> String {
    let k = hz / 1000
    return k == k.rounded() ? "\(Int(k)) kHz" : String(format: "%.1f kHz", k)
}
