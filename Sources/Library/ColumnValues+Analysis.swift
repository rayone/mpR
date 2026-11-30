import Foundation

/// The Library columns that show one of `analyzeR`'s measurements, and the one grouping of every column by where its value comes
/// from. The Columns panel and the Filters panel both list fields through `sourceGroups`, so a column is found in the same place
/// in both. A new measurement is one entry in `analysisNumbers` or `analysisWords`, one row in `LibraryTable.columns` and one key
/// in a group below.
extension ColumnValues {
    /// A numeric analysis column: how to read it, how it is shown and the unit a listener types into a filter.
    struct AnalysisNumber: Sendable {
        let read: @Sendable (Measures) -> Double?
        /// Multiplies the stored value for display and filtering: 100 turns a 0...1 probability into the percent the cell shows.
        let scale: Double
        let format: String
        /// Half a unit of the last digit shown, so `=0.5` finds a cell that reads 0.5.
        let tolerance: Double
    }

    private static func percent(_ read: @escaping @Sendable (Measures) -> Double?) -> AnalysisNumber {
        AnalysisNumber(read: read, scale: 100, format: "%.0f%%", tolerance: 0.5)
    }

    private static func number(_ format: String, _ tolerance: Double, _ read: @escaping @Sendable (Measures) -> Double?) -> AnalysisNumber {
        AnalysisNumber(read: read, scale: 1, format: format, tolerance: tolerance)
    }

    static let analysisNumbers: [String: AnalysisNumber] = [
        "bpmConfidence": percent { $0.bpmConfidence },
        "gridStability": percent { $0.beatStability },
        "meter": number("%.0f", 0.5) { $0.meter.map(Double.init) },
        "keyCorrelation": number("%.2f", 0.005) { $0.keyCorrelation },
        "tonal": percent { $0.tonalProb },
        "tuning": number("%.1f", 0.05) { $0.tuningCents },
        "lufsBody": number("%.1f", 0.05) { $0.lufsBodyP90 },
        "samplePeak": number("%.2f", 0.005) { $0.samplePeakDb },
        "clipped": number("%.0f", 0.5) { $0.clippedSamples.map(Double.init) },
        "leadSilence": number("%.2f", 0.005) { $0.leadingSilence },
        "trailSilence": number("%.2f", 0.005) { $0.trailingSilence },
        "danceML": percent { $0.danceabilityML },
        "acoustic": percent { $0.acousticProb },
        "electronic": percent { $0.electronicProb },
        "bright": percent { $0.timbreBrightProb },
        "moodAggressive": percent { $0.moodAggressive ?? $0.vibe?["aggressive"] },
        "moodHappy": percent { $0.moodHappy ?? $0.vibe?["uplifting"] },
        "moodParty": percent { $0.moodParty ?? $0.vibe?["energetic"] },
        "moodRelaxed": percent { $0.moodRelaxed ?? $0.vibe?["calm"] },
        "moodSad": percent { $0.moodSad ?? $0.vibe?["dark"] },
        "approachability": percent { $0.approachability },
        "engagement": percent { $0.engagement },
        "vocalPct": percent { $0.vocalPct },
        "firstVocal": number("%.1f", 0.05) { $0.firstVocalSec },
        "lastVocal": number("%.1f", 0.05) { $0.lastVocalSec }
    ]

    /// Analysis columns that show a word. Capitalised for display like the other word columns.
    static let analysisWords: [String: @Sendable (Measures) -> String?] = [
        "intro": { $0.introKind },
        "ending": { $0.endingKind },
        "primaryGenre": { $0.primaryGenre }
    ]

    /// The cell text for an analysis column, or nil when `key` is not one. A recording without that measurement shows "—".
    static func analysisText(_ a: Asset, _ key: String) -> String? {
        if let spec = analysisNumbers[key] {
            return a.current.flatMap(spec.read).map { String(format: spec.format, $0 * spec.scale) } ?? "—"
        }
        if let word = analysisWords[key] { return orDash(a.current.flatMap(word)?.capitalized) }
        return nil
    }

    static func analysisNumber(_ a: Asset, _ key: String) -> Double? {
        guard let spec = analysisNumbers[key] else { return nil }
        return a.current.flatMap(spec.read).map { $0 * spec.scale }
    }

    /// Every field's place in `LibraryTable`, `ColumnsPanel`, and `ColumnFilterPanel`, grouped logically so the panels and the
    /// table's left-to-right column order stay identical. Fields no group names go under "More fields".
    static let sourceGroups: [(title: String, keys: [String])] = [
        ("Track & Tags", ["name", "title", "artist", "album", "duration", "genre", "track", "year", "comment", "tags"]),
        ("Library (mpR)", ["rating", "plays"]),
        ("analyzeR · Rhythm & Key", ["bpm", "bpmConfidence", "gridStability", "beats", "meter", "key", "keyCorrelation", "tonal", "tuning"]),
        ("analyzeR · Energy, Dance & Mood", ["energy", "energyBand", "dance", "danceML", "danceBand", "mood", "style", "primaryGenre",
                                             "moodAggressive", "moodHappy", "moodParty", "moodRelaxed", "moodSad", "approachability",
                                             "engagement", "texture", "timbre", "acoustic", "electronic", "bright", "onsets", "centroid"]),
        ("analyzeR · Vocals & Structure", ["vocals", "vocalGender", "vocalPct", "firstVocal", "lastVocal", "intro", "ending",
                                           "leadSilence", "trailSilence"]),
        ("analyzeR · Loudness", ["lufs", "lufsBody", "peak", "samplePeak", "range", "clipped"]),
        ("SongBench", ["songbench", "sb_melody", "sb_arrangement", "sb_musicality", "sb_vocal", "sb_instrumental", "sb_mixing", "sb_structure"]),
        ("File & Technical", ["format", "rate", "channels", "bits", "bitrate", "size", "created", "modified", "path", "status", "analysis"])
    ]

    /// The logical group title for a column key, used to draw group dividers between column headers in `LibraryTable`.
    static func groupTitle(for key: String) -> String? {
        sourceGroups.first { $0.keys.contains(key) }?.title
    }

    /// `fields` split into `sourceGroups`, in group order and the groups' own key order. Empty groups are left out.
    static func grouped(_ fields: [(key: String, title: String)]) -> [(title: String, fields: [(key: String, title: String)])] {
        var remaining = fields
        var result: [(title: String, fields: [(key: String, title: String)])] = []
        for group in sourceGroups {
            let members = group.keys.compactMap { key in remaining.first { $0.key == key } }
            remaining.removeAll { field in group.keys.contains(field.key) }
            if !members.isEmpty { result.append((group.title, members)) }
        }
        if !remaining.isEmpty { result.append(("More fields", remaining)) }
        return result
    }
}
