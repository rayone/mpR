import Foundation

/// Analysis version this build publishes. Version 3 (the worker's `analyse` op) lacks the EffNet scalars,
/// the `asset_tag` rows and the split stores, so it displays but is not planning-ready.
let analysisVersion = 4

/// One track from the `mpr-analysis` plugin (`analyse.batch/1`). Decoding is strict about the schema
/// and loose about individual measurements: a head the plugin could not run arrives as JSON null and
/// stays nil here. Blobs are base64 of little-endian bytes.
struct BatchTrack: Decodable, Sendable {
    struct Tag: Decodable, Sendable {
        var facet: String
        var tag: String
        var score: Double
        var rank: Int
    }
    struct Series: Decodable, Sendable {
        var hopSeconds: Double
        var energy: [Double]
        var rmsDb: [Double]
        var onsetRateHz: [Double]
        var centroidHz: [Double]
        enum CodingKeys: String, CodingKey { case hopSeconds = "hop_seconds", energy, rmsDb = "rms_db", onsetRateHz = "onset_rate_hz", centroidHz = "centroid_hz" }
    }
    struct Cues: Codable, Sendable {
        var sections: [Section]
        var entryCues: [CueCandidate]
        var exitCues: [CueCandidate]
    }

    struct TagWrite: Decodable, Sendable {
        var written: Bool
        var reason: String?
    }

    var audioRev: String
    var analysisVersion: Int
    var scalars: [String: JSONValue]
    var tags: [Tag]
    var series: Series
    var blobs: [String: String]
    var cues: Cues
    var fullScores: JSONValue
    var beatFramesSource: [Int]
    var tagWrite: TagWrite?

    enum CodingKeys: String, CodingKey {
        case audioRev = "audio_rev", analysisVersion = "analysis_version", scalars, tags, series, blobs, cues
        case fullScores = "full_scores", beatFramesSource = "beat_frames_source", tagWrite = "tag_write"
    }

    /// The little-endian bytes of one blob, or nil when the plugin did not measure it.
    func blob(_ name: String) -> Data? {
        guard let text = blobs[name], !text.isEmpty else { return nil }
        return Data(base64Encoded: text)
    }
}

/// A JSON value kept so scalar fields and `full_scores` survive without a parallel struct for every head.
enum JSONValue: Decodable, Sendable {
    case string(String), number(Double), bool(Bool), object([String: JSONValue]), array([JSONValue]), null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null; return }
        if let b = try? c.decode(Bool.self) { self = .bool(b); return }
        if let n = try? c.decode(Double.self) { self = .number(n); return }
        if let s = try? c.decode(String.self) { self = .string(s); return }
        if let a = try? c.decode([JSONValue].self) { self = .array(a); return }
        self = .object(try c.decode([String: JSONValue].self))
    }

    var string: String? { if case .string(let s) = self { return s }; return nil }
    var number: Double? { if case .number(let n) = self, n.isFinite { return n }; return nil }
    var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    var object: [String: JSONValue]? { if case .object(let o) = self { return o }; return nil }

    var jsonData: Data { (try? JSONSerialization.data(withJSONObject: foundation)) ?? Data("{}".utf8) }
    var foundation: Any {
        switch self {
        case .string(let s): return s
        case .number(let n): return n
        case .bool(let b): return b
        case .object(let o): return o.mapValues(\.foundation)
        case .array(let a): return a.map(\.foundation)
        case .null: return NSNull()
        }
    }
}

/// What one successful track becomes in the two stores: the scalar `Measures` the library shows, the
/// `asset_tag` rows, and the regenerable blobs in `analysis.sqlite`.
struct PublishedAnalysis: Sendable {
    var measures: Measures
    var tags: [AssetTag]
    var record: AnalysisRecord
    /// The `AnalysisDetail` JSON. Set by the plugin path; a caller that only has the struct leaves it nil and the store encodes `record.detail`.
    var detailBytes: Data?
}

/// The regenerable half of one analysis, keyed by `(audio_rev, analysis_version)` in `analysis.sqlite`.
struct AnalysisRecord: Sendable {
    var revision: String
    var version: Int
    var effnetMean: Data?
    var effnetWindows: Data?
    var dclapMean: Data?
    var dclapWindows: Data?
    var beats: Data?
    var downbeats: Data?
    var cuesJSON: String
    var fingerprint: Data?
    var vocalCurve: Data?
    var energyCurve: Data?
    var subbassCurve: Data?
    var fullScoresJSON: String
    /// What the planner and the deck read: beats, series and cues, in the shape `AnalysisDetail` has always had.
    var detail: AnalysisDetail
}

enum AnalysisDecode {
    struct Failure: LocalizedError { var errorDescription: String? }

    /// The whole `analyse.batch` reply. A reply whose schema this build does not know is refused rather than misread.
    static func batch(_ object: [String: Any]) throws -> (tracks: [BatchTrack], failures: [(rev: String, message: String)]) {
        guard object["schema"] as? String == "analyse.batch/1" else {
            throw Failure(errorDescription: "The analysis plugin returned a result this version of mpR does not understand")
        }
        let data = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(Envelope.self, from: data)
        let failures = decoded.failures.map { ($0.audioRev, $0.message) }
        return (decoded.results, failures)
    }

    private struct Envelope: Decodable {
        var results: [BatchTrack]
        var failures: [Failed]
        struct Failed: Decodable { var audioRev: String; var message: String; enum CodingKeys: String, CodingKey { case audioRev = "audio_rev", message } }
    }

    /// Turns one plugin track into the rows both stores commit. `analyzedAt` is stamped by the host: the plugin
    /// does not know when the result was stored.
    static func publish(_ track: BatchTrack, analyzedAt: Date = Date()) throws -> PublishedAnalysis {
        guard track.analysisVersion == analysisVersion else {
            throw Failure(errorDescription: "Analysis version \(track.analysisVersion) is not \(analysisVersion)")
        }
        let s = track.scalars
        var m = Measures()
        m.revision = track.audioRev
        m.version = analysisVersion
        m.analyzedAt = analyzedAt
        m.bpm = s.number("bpm")
        m.bpmConfidence = s.number("bpm_confidence")
        m.beatCount = s.int("beat_count") ?? track.beatFramesSource.count
        m.beatStability = s.number("grid_stability")
        m.key = s.string("key")
        m.scale = s.string("scale")
        m.camelot = s.string("camelot")
        m.keyCorrelation = s.number("key_correlation")
        m.keyMarginFar = s.number("key_margin_far")
        m.keyConfident = s.bool("key_confident")
        m.tonalProb = s.number("tonal_prob")
        m.tuningCents = s.number("tuning_cents") ?? track.fullScores.object?["tuning_cents"]?.number
        m.lufs = s.number("lufs_integrated")
        m.lufsBodyP90 = s.number("lufs_body_p90")
        m.lraLU = s.number("lra_lu")
        m.truePeakDb = s.number("true_peak_db")
        m.samplePeakDb = s.number("sample_peak_db")
        m.clippedSamples = s.int("clipped_samples")
        m.leadingSilence = s.number("leading_silence_sec")
        m.trailingSilence = s.number("trailing_silence_sec")
        m.introKind = s.string("intro_kind")
        m.endingKind = s.string("ending_kind")
        m.danceabilityDFA = s.number("danceability_dfa")
        m.danceabilityML = s.number("danceability_ml")
        m.danceability = m.danceabilityDFA
        m.energy = s.number("energy_mean")
        m.approachability = s.number("approachability")
        m.engagement = s.number("engagement")
        m.acousticProb = s.number("acoustic_prob")
        m.electronicProb = s.number("electronic_prob")
        m.timbreBrightProb = s.number("timbre_bright_prob")
        m.moodAggressive = s.number("mood_aggressive")
        m.moodHappy = s.number("mood_happy")
        m.moodParty = s.number("mood_party")
        m.moodRelaxed = s.number("mood_relaxed")
        m.moodSad = s.number("mood_sad")
        m.vocalClass = s.string("vocal_class")
        m.vocalGender = s.string("vocal_gender")
        m.vocalPct = s.number("vocal_pct")
        m.firstVocalSec = s.number("first_vocal_sec")
        m.lastVocalSec = s.number("last_vocal_sec")
        m.primaryGenre = s.string("primary_genre")
        m.primaryStyle = s.string("primary_style")
        m.primaryMood = s.string("primary_mood")
        m.timbreBucket = s.string("timbre_bucket")
        m.textureBucket = s.string("texture_bucket")
        m.energyBand = s.string("energy_band")
        m.danceBand = s.string("dance_band")
        m.meter = s.int("meter")
        m.onsetRateHz = track.series.onsetRateHz.isEmpty ? nil : track.series.onsetRateHz.reduce(0, +) / Double(track.series.onsetRateHz.count)
        m.spectralCentroidHz = track.series.centroidHz.isEmpty ? nil : track.series.centroidHz.reduce(0, +) / Double(track.series.centroidHz.count)
        // planR's eleven descriptors, populated via canonical MoodDescriptor.enrich helper.
        m.vibe = MoodDescriptor.enrich(measures: m, tags: track.tags.map { ($0.facet, $0.tag, $0.score) })
        if let bytes = track.blob("cens_fingerprint") { m.fingerprint = bytes.map { String(format: "%02x", $0) }.joined() }

        let detail = AnalysisDetail(
            beatFrames: track.beatFramesSource, sampleRate: s.number("sample_rate") ?? 0, frames: Int64(s.number("frames") ?? 0),
            series: .init(hopSeconds: track.series.hopSeconds, energy: track.series.energy, rmsDb: track.series.rmsDb,
                          onsetRateHz: track.series.onsetRateHz, centroidHz: track.series.centroidHz),
            downbeatFrames: Self.frames(track.blob("downbeats_f32"), rate: s.number("sample_rate") ?? 0),
            sections: track.cues.sections, entryCues: track.cues.entryCues, exitCues: track.cues.exitCues,
            vocalSeries: Self.perSecond(track.blob("vocal_curve_f16"), duration: s.number("duration_seconds")))
        let cues = (try? JSONEncoder().encode(track.cues)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        let record = AnalysisRecord(
            revision: track.audioRev, version: track.analysisVersion,
            effnetMean: track.blob("effnet_mean_f16"), effnetWindows: track.blob("effnet_windows_f16"),
            dclapMean: track.blob("dclap_mean_f16"), dclapWindows: track.blob("dclap_windows_f16"),
            beats: track.blob("beats_f32"), downbeats: track.blob("downbeats_f32"), cuesJSON: cues,
            fingerprint: track.blob("cens_fingerprint"), vocalCurve: track.blob("vocal_curve_f16"),
            energyCurve: track.blob("energy_curve_f16"), subbassCurve: track.blob("subbass_curve_f16"),
            fullScoresJSON: String(decoding: track.fullScores.jsonData, as: UTF8.self), detail: detail)
        let tags = track.tags.map { AssetTag(facet: $0.facet, tag: $0.tag, score: $0.score, rank: $0.rank, source: "auto") }
        return PublishedAnalysis(measures: m, tags: tags, record: record)
    }

    /// Float32 seconds, little-endian, as source frames at `rate`.
    private static func frames(_ data: Data?, rate: Double) -> [Int] {
        guard let data, rate > 0 else { return [] }
        let count = data.count / MemoryLayout<Float32>.size
        var values = [Float32](repeating: 0, count: count)
        _ = values.withUnsafeMutableBytes { data.copyBytes(to: $0, count: count * MemoryLayout<Float32>.size) }
        return values.map { Int((Double($0) * rate).rounded()) }
    }

    /// One value per second, from a curve sampled evenly over the file. The plugin's vocal curve follows EffNet patches
    /// (about 1.024 s each) and the planner indexes it by second, so the last sample of a three-minute track would
    /// otherwise sit about four seconds from the audio it describes.
    private static func perSecond(_ data: Data?, duration: Double?) -> [Double]? {
        guard let values = floats16(data), let duration, duration > 0, values.count > 1 else { return floats16(data) }
        let seconds = max(Int(duration.rounded(.up)), 1)
        let patch = duration / Double(values.count)
        return (0..<seconds).map { second in values[min(Int((Double(second) + 0.5) / patch), values.count - 1)] }
    }

    /// Float16 little-endian as Double.
    private static func floats16(_ data: Data?) -> [Double]? {
        guard let data, !data.isEmpty else { return nil }
        let count = data.count / MemoryLayout<Float16>.size
        var halves = [Float16](repeating: 0, count: count)
        _ = halves.withUnsafeMutableBytes { data.copyBytes(to: $0, count: count * MemoryLayout<Float16>.size) }
        return halves.map { Double(Float($0)) }
    }
}

extension Dictionary where Key == String, Value == JSONValue {
    func number(_ key: String) -> Double? { self[key]?.number }
    func string(_ key: String) -> String? { self[key]?.string }
    func bool(_ key: String) -> Bool? { self[key]?.bool }
    func int(_ key: String) -> Int? { self[key]?.number.map { Int($0) } }
}
