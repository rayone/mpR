import Foundation

/// Scalar results of one analysis run, stored on the Asset. Valid only while
/// `revision` equals the asset's `audioRevision`; a changed payload makes it stale.
///
/// The fields are the columns of `analysis_summary` in `library.sqlite` (analysis version 4, the
/// `mpr-analysis` plugin). A version 3 row, decoded from the old `asset.measures` blob, fills only the
/// fields that version measured; the rest stay nil and the row counts as not planning-ready.
struct Measures: Codable, Hashable, Sendable {
    /// Analysis older than this lacks the plugin's grid, cues, fingerprint and mood heads.
    static let minimumVersion = 4
    var revision = ""
    var version = 0
    var analyzedAt = Date()
    var bpm: Double?
    /// 0...1 from the plugin. `bpmConfident` is true at 0.5 and above, which is what the planner's grid trust reads.
    var bpmConfidence: Double?
    var beatCount = 0
    /// Grid stability, 0...1. Kept under the name the planner and the inspector already read.
    var beatStability: Double?
    var key: String?
    var scale: String?
    var camelot: String?
    var keyCorrelation: Double?
    /// Lead over the best key more than one Camelot step away. Version 3 stored it; version 4 reports `keyConfident` directly.
    var keyMarginFar: Double?
    /// The plugin's own decision (`tonal_prob` below 0.5 forces it false). Nil on a version 3 row, which falls back to the margin rule.
    var keyConfident: Bool?
    var tonalProb: Double?
    var tuningCents: Double?
    var lufs: Double?
    var lufsBodyP90: Double?
    var lraLU: Double?
    var truePeakDb: Double?
    var samplePeakDb: Double?
    var clippedSamples: Int?
    var leadingSilence: Double?
    var trailingSilence: Double?
    var introKind: String?
    var endingKind: String?
    /// Streich & Herrera DFA, 0...1. The Dance column and `TXXX:MPR_DANCEABILITY` use this one.
    var danceabilityDFA: Double?
    /// Mean `danceable` probability of the EffNet head, 0...1.
    var danceabilityML: Double?
    var energy: Double?
    var approachability: Double?
    var engagement: Double?
    var acousticProb: Double?
    var electronicProb: Double?
    var timbreBrightProb: Double?
    var moodAggressive: Double?
    var moodHappy: Double?
    var moodParty: Double?
    var moodRelaxed: Double?
    var moodSad: Double?
    /// `instrumental` | `sparse` | `vocal`.
    var vocalClass: String?
    /// `instrumental` | `female` | `male` | `duet`.
    var vocalGender: String?
    var vocalPct: Double?
    var firstVocalSec: Double?
    var lastVocalSec: Double?
    var primaryGenre: String?
    var primaryStyle: String?
    var primaryMood: String?
    /// `dark` | `neutral` | `bright`.
    var timbreBucket: String?
    /// `acoustic` | `hybrid` | `electronic`.
    var textureBucket: String?
    /// `low` | `mid` | `high`.
    var energyBand: String?
    var danceBand: String?
    var meter: Int?
    /// Mean of the per-second series, kept so the Onsets and Centroid columns still have a number.
    var onsetRateHz: Double?
    var spectralCentroidHz: Double?
    /// The planner's eleven descriptors, filled from the five mood heads and the mood tags. Absent means not measured.
    var vibe: [String: Double]?
    /// Hex of the chroma-CENS fingerprint bytes. `Variants` compares these; a missing one simply forms no family.
    var fingerprint: String?

    /// What older code and the tag writer called danceability: the DFA value.
    var danceability: Double? {
        get { danceabilityDFA }
        set { danceabilityDFA = newValue }
    }

    /// Confident when the plugin says so. A row from before the plugin (no `keyConfident`) keeps the version 3 rule:
    /// a far-key margin of at least 0.05 and a correlation of at least 0.4.
    var keyIsConfident: Bool { keyConfident ?? ((keyMarginFar ?? 0) >= 0.05 && (keyCorrelation ?? 0) >= 0.4) }

    /// Metric fields every complete current-version analysis must populate.
    /// Adding a newly introduced always-computed metric here (or bumping `minimumVersion`) automatically marks
    /// older recordings incomplete so app launch and library rescan analyse them.
    var missingMetrics: [String] {
        var missing: [String] = []
        if version < Self.minimumVersion { missing.append("version") }
        if lufs == nil { missing.append("lufs") }
        if energy == nil { missing.append("energy") }
        if danceabilityDFA == nil { missing.append("danceabilityDFA") }
        if danceabilityML == nil { missing.append("danceabilityML") }
        if approachability == nil { missing.append("approachability") }
        if engagement == nil { missing.append("engagement") }
        if acousticProb == nil { missing.append("acousticProb") }
        if electronicProb == nil { missing.append("electronicProb") }
        if timbreBrightProb == nil { missing.append("timbreBrightProb") }
        if vocalPct == nil { missing.append("vocalPct") }
        if moodAggressive == nil { missing.append("moodAggressive") }
        if moodHappy == nil { missing.append("moodHappy") }
        if moodParty == nil { missing.append("moodParty") }
        if moodRelaxed == nil { missing.append("moodRelaxed") }
        if moodSad == nil { missing.append("moodSad") }
        return missing
    }
    var hasAllMetrics: Bool { missingMetrics.isEmpty }
    /// Confident when the plugin's `bpm_confidence` is at least a half. A version 3 row has no confidence value, so it is not.
    var bpmConfident: Bool? {
        get { bpmConfidence.map { $0 >= 0.5 } }
        set { bpmConfidence = newValue.map { $0 ? 1 : 0 } }
    }
    var keyName: String? { key.map { k in k + (scale == "minor" ? "m" : "") } }
    /// The stored ending as the planner's type; an absent or unrecognised value is `.unknown`.
    var ending: EndingKind { EndingKind(rawValue: endingKind ?? "") ?? .unknown }

    private enum CodingKeys: String, CodingKey {
        case revision, version, analyzedAt, bpm, bpmConfidence, beatCount, beatStability, key, scale, camelot
        case keyCorrelation, keyMarginFar, keyConfident, tonalProb, tuningCents, lufs, lufsBodyP90, lraLU
        case truePeakDb, samplePeakDb, clippedSamples, leadingSilence, trailingSilence, introKind, endingKind
        case danceabilityDFA, danceabilityML, danceability, energy, approachability, engagement
        case acousticProb, electronicProb, timbreBrightProb
        case moodAggressive, moodHappy, moodParty, moodRelaxed, moodSad
        case vocalClass, vocalGender, vocalPct
        case firstVocalSec, lastVocalSec, primaryGenre, primaryStyle, primaryMood, timbreBucket, textureBucket
        case energyBand, danceBand, meter, onsetRateHz, spectralCentroidHz, vibe, fingerprint
        /// Version 3 stored confidence as a Bool under this name. Read on decode; never written.
        case bpmConfident
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        revision = try c.decodeIfPresent(String.self, forKey: .revision) ?? ""
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 0
        analyzedAt = try c.decodeIfPresent(Date.self, forKey: .analyzedAt) ?? Date()
        bpm = try c.decodeIfPresent(Double.self, forKey: .bpm)
        bpmConfidence = try c.decodeIfPresent(Double.self, forKey: .bpmConfidence)
        if bpmConfidence == nil, let flag = (try? c.decodeIfPresent(Bool.self, forKey: .bpmConfident)) ?? nil { bpmConfidence = flag ? 1 : 0 }
        beatCount = try c.decodeIfPresent(Int.self, forKey: .beatCount) ?? 0
        beatStability = try c.decodeIfPresent(Double.self, forKey: .beatStability)
        key = try c.decodeIfPresent(String.self, forKey: .key)
        scale = try c.decodeIfPresent(String.self, forKey: .scale)
        camelot = try c.decodeIfPresent(String.self, forKey: .camelot)
        keyCorrelation = try c.decodeIfPresent(Double.self, forKey: .keyCorrelation)
        keyMarginFar = try c.decodeIfPresent(Double.self, forKey: .keyMarginFar)
        keyConfident = try c.decodeIfPresent(Bool.self, forKey: .keyConfident)
        tonalProb = try c.decodeIfPresent(Double.self, forKey: .tonalProb)
        tuningCents = try c.decodeIfPresent(Double.self, forKey: .tuningCents)
        lufs = try c.decodeIfPresent(Double.self, forKey: .lufs)
        lufsBodyP90 = try c.decodeIfPresent(Double.self, forKey: .lufsBodyP90)
        lraLU = try c.decodeIfPresent(Double.self, forKey: .lraLU)
        truePeakDb = try c.decodeIfPresent(Double.self, forKey: .truePeakDb)
        samplePeakDb = try c.decodeIfPresent(Double.self, forKey: .samplePeakDb)
        clippedSamples = try c.decodeIfPresent(Int.self, forKey: .clippedSamples)
        leadingSilence = try c.decodeIfPresent(Double.self, forKey: .leadingSilence)
        trailingSilence = try c.decodeIfPresent(Double.self, forKey: .trailingSilence)
        introKind = try c.decodeIfPresent(String.self, forKey: .introKind)
        endingKind = try c.decodeIfPresent(String.self, forKey: .endingKind)
        danceabilityDFA = try c.decodeIfPresent(Double.self, forKey: .danceabilityDFA) ?? c.decodeIfPresent(Double.self, forKey: .danceability)
        danceabilityML = try c.decodeIfPresent(Double.self, forKey: .danceabilityML)
        energy = try c.decodeIfPresent(Double.self, forKey: .energy)
        approachability = try c.decodeIfPresent(Double.self, forKey: .approachability)
        engagement = try c.decodeIfPresent(Double.self, forKey: .engagement)
        acousticProb = try c.decodeIfPresent(Double.self, forKey: .acousticProb)
        electronicProb = try c.decodeIfPresent(Double.self, forKey: .electronicProb)
        timbreBrightProb = try c.decodeIfPresent(Double.self, forKey: .timbreBrightProb)
        vocalClass = try c.decodeIfPresent(String.self, forKey: .vocalClass)
        vocalGender = try c.decodeIfPresent(String.self, forKey: .vocalGender)
        vocalPct = try c.decodeIfPresent(Double.self, forKey: .vocalPct)
        firstVocalSec = try c.decodeIfPresent(Double.self, forKey: .firstVocalSec)
        lastVocalSec = try c.decodeIfPresent(Double.self, forKey: .lastVocalSec)
        primaryGenre = try c.decodeIfPresent(String.self, forKey: .primaryGenre)
        primaryStyle = try c.decodeIfPresent(String.self, forKey: .primaryStyle)
        primaryMood = try c.decodeIfPresent(String.self, forKey: .primaryMood)
        timbreBucket = try c.decodeIfPresent(String.self, forKey: .timbreBucket)
        textureBucket = try c.decodeIfPresent(String.self, forKey: .textureBucket)
        energyBand = try c.decodeIfPresent(String.self, forKey: .energyBand)
        danceBand = try c.decodeIfPresent(String.self, forKey: .danceBand)
        meter = try c.decodeIfPresent(Int.self, forKey: .meter)
        onsetRateHz = try c.decodeIfPresent(Double.self, forKey: .onsetRateHz)
        spectralCentroidHz = try c.decodeIfPresent(Double.self, forKey: .spectralCentroidHz)
        vibe = try c.decodeIfPresent([String: Double].self, forKey: .vibe)
        moodAggressive = try c.decodeIfPresent(Double.self, forKey: .moodAggressive) ?? vibe?["aggressive"]
        moodHappy = try c.decodeIfPresent(Double.self, forKey: .moodHappy) ?? vibe?["uplifting"]
        moodParty = try c.decodeIfPresent(Double.self, forKey: .moodParty) ?? vibe?["energetic"]
        moodRelaxed = try c.decodeIfPresent(Double.self, forKey: .moodRelaxed) ?? vibe?["calm"]
        moodSad = try c.decodeIfPresent(Double.self, forKey: .moodSad) ?? vibe?["dark"]
        fingerprint = try c.decodeIfPresent(String.self, forKey: .fingerprint)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(revision, forKey: .revision)
        try c.encode(version, forKey: .version)
        try c.encode(analyzedAt, forKey: .analyzedAt)
        try c.encodeIfPresent(bpm, forKey: .bpm)
        try c.encodeIfPresent(bpmConfidence, forKey: .bpmConfidence)
        try c.encode(beatCount, forKey: .beatCount)
        try c.encodeIfPresent(beatStability, forKey: .beatStability)
        try c.encodeIfPresent(key, forKey: .key)
        try c.encodeIfPresent(scale, forKey: .scale)
        try c.encodeIfPresent(camelot, forKey: .camelot)
        try c.encodeIfPresent(keyCorrelation, forKey: .keyCorrelation)
        try c.encodeIfPresent(keyMarginFar, forKey: .keyMarginFar)
        try c.encodeIfPresent(keyConfident, forKey: .keyConfident)
        try c.encodeIfPresent(tonalProb, forKey: .tonalProb)
        try c.encodeIfPresent(tuningCents, forKey: .tuningCents)
        try c.encodeIfPresent(lufs, forKey: .lufs)
        try c.encodeIfPresent(lufsBodyP90, forKey: .lufsBodyP90)
        try c.encodeIfPresent(lraLU, forKey: .lraLU)
        try c.encodeIfPresent(truePeakDb, forKey: .truePeakDb)
        try c.encodeIfPresent(samplePeakDb, forKey: .samplePeakDb)
        try c.encodeIfPresent(clippedSamples, forKey: .clippedSamples)
        try c.encodeIfPresent(leadingSilence, forKey: .leadingSilence)
        try c.encodeIfPresent(trailingSilence, forKey: .trailingSilence)
        try c.encodeIfPresent(introKind, forKey: .introKind)
        try c.encodeIfPresent(endingKind, forKey: .endingKind)
        try c.encodeIfPresent(danceabilityDFA, forKey: .danceabilityDFA)
        try c.encodeIfPresent(danceabilityML, forKey: .danceabilityML)
        try c.encodeIfPresent(energy, forKey: .energy)
        try c.encodeIfPresent(approachability, forKey: .approachability)
        try c.encodeIfPresent(engagement, forKey: .engagement)
        try c.encodeIfPresent(acousticProb, forKey: .acousticProb)
        try c.encodeIfPresent(electronicProb, forKey: .electronicProb)
        try c.encodeIfPresent(timbreBrightProb, forKey: .timbreBrightProb)
        try c.encodeIfPresent(moodAggressive, forKey: .moodAggressive)
        try c.encodeIfPresent(moodHappy, forKey: .moodHappy)
        try c.encodeIfPresent(moodParty, forKey: .moodParty)
        try c.encodeIfPresent(moodRelaxed, forKey: .moodRelaxed)
        try c.encodeIfPresent(moodSad, forKey: .moodSad)
        try c.encodeIfPresent(vocalClass, forKey: .vocalClass)
        try c.encodeIfPresent(vocalGender, forKey: .vocalGender)
        try c.encodeIfPresent(vocalPct, forKey: .vocalPct)
        try c.encodeIfPresent(firstVocalSec, forKey: .firstVocalSec)
        try c.encodeIfPresent(lastVocalSec, forKey: .lastVocalSec)
        try c.encodeIfPresent(primaryGenre, forKey: .primaryGenre)
        try c.encodeIfPresent(primaryStyle, forKey: .primaryStyle)
        try c.encodeIfPresent(primaryMood, forKey: .primaryMood)
        try c.encodeIfPresent(timbreBucket, forKey: .timbreBucket)
        try c.encodeIfPresent(textureBucket, forKey: .textureBucket)
        try c.encodeIfPresent(energyBand, forKey: .energyBand)
        try c.encodeIfPresent(danceBand, forKey: .danceBand)
        try c.encodeIfPresent(meter, forKey: .meter)
        try c.encodeIfPresent(onsetRateHz, forKey: .onsetRateHz)
        try c.encodeIfPresent(spectralCentroidHz, forKey: .spectralCentroidHz)
        try c.encodeIfPresent(vibe, forKey: .vibe)
        try c.encodeIfPresent(fingerprint, forKey: .fingerprint)
    }
}

/// The planner's eleven mood descriptors, one source of truth. The analyser fills them from the five Essentia mood heads,
/// mood/genre tags, and acoustic/rhythmic scalars; `Genre` scores a part's mood against the same names.
enum MoodDescriptor {
    static let all = ["dark", "bright", "warm", "driving", "uplifting", "calm", "energetic", "ambient", "tense", "dreamy", "aggressive"]

    /// Derives all 11 descriptors from Essentia heads, acoustic scalars, and auto/user tags without overwriting stronger signals.
    static func enrich(_ existing: [String: Double] = [:], measures m: Measures,
                       tags: [(facet: String, tag: String, score: Double)] = []) -> [String: Double] {
        var vibe: [String: Double] = [:]
        for (k, v) in existing where all.contains(k) { vibe[k] = min(max(v, 0), 1) }

        func bump(_ key: String, _ value: Double?) {
            guard let v = value, v.isFinite else { return }
            vibe[key] = max(vibe[key] ?? 0, min(max(v, 0), 1))
        }

        // 5 Essentia classification heads
        bump("aggressive", m.moodAggressive)
        bump("uplifting", m.moodHappy)
        bump("energetic", m.moodParty)
        bump("calm", m.moodRelaxed)
        bump("dark", m.moodSad)

        // Direct auto/user tags (normalize Jamendo "dream" -> "dreamy" and genre/mtt "ambient")
        for t in tags {
            let norm = t.tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if t.facet == "mood" {
                let mapped = norm == "dream" ? "dreamy" : norm
                if all.contains(mapped) { bump(mapped, t.score) }
            } else if norm == "ambient" && ["genre", "style", "mtt"].contains(t.facet) {
                bump("ambient", t.score)
            }
        }
        if let genre = m.primaryGenre?.lowercased(), genre.contains("ambient") { bump("ambient", 0.7) }
        if let style = m.primaryStyle?.lowercased(), style.contains("ambient") { bump("ambient", 0.7) }

        // Derived descriptors from timbre, acoustics, dynamics, and rhythm
        bump("bright", m.timbreBrightProb)
        if m.timbreBrightProb != nil || m.acousticProb != nil {
            var sum = 0.0, w = 0.0
            if let b = m.timbreBrightProb { sum += (1 - b); w += 1 }
            if let ac = m.acousticProb { sum += ac; w += 1 }
            if w > 0 { bump("warm", sum / w) }
        }
        if m.danceabilityML != nil || m.danceabilityDFA != nil || m.onsetRateHz != nil || m.energy != nil {
            var sum = 0.0, w = 0.0
            if let d = m.danceabilityML ?? m.danceabilityDFA { sum += 0.4 * min(max(d, 0), 1); w += 0.4 }
            if let r = m.onsetRateHz { sum += 0.35 * min(max(r / 6.0, 0), 1); w += 0.35 }
            if let e = m.energy { sum += 0.25 * min(max(e, 0), 1); w += 0.25 }
            if w > 0 { bump("driving", sum / w) }
        }
        if m.moodAggressive != nil || m.moodRelaxed != nil || m.moodHappy != nil {
            let agg = m.moodAggressive ?? 0
            let tenseRelax = 1 - (m.moodRelaxed ?? 0.5)
            let tenseHappy = 1 - (m.moodHappy ?? 0.5)
            bump("tense", 0.5 * agg + 0.25 * tenseRelax + 0.25 * tenseHappy)
        }
        if vibe["dreamy"] == nil, let relaxed = m.moodRelaxed {
            bump("dreamy", 0.5 * relaxed * (1 - (m.moodAggressive ?? 0)))
        }
        if vibe["ambient"] == nil, let relaxed = m.moodRelaxed, let onset = m.onsetRateHz {
            bump("ambient", 0.7 * relaxed * max(0, 1 - onset / 4.0))
        }
        return vibe
    }
}

/// Dense per-revision data the planner and the deck read. Stored as JSON inside `analysis.sqlite`
/// (`cues_json` holds the sections and cues; this struct is the assembled view `Store.analysisDetail` returns).
struct AnalysisDetail: Codable, Sendable {
    struct Series: Codable, Sendable {
        var hopSeconds: Double
        var energy: [Double]
        var rmsDb: [Double]
        var onsetRateHz: [Double]
        var centroidHz: [Double]
    }
    var beatFrames: [Int]
    var sampleRate: Double
    var frames: Int64
    var series: Series
    var downbeatFrames: [Int]?
    var sections: [Section]?
    var entryCues: [CueCandidate]?
    var exitCues: [CueCandidate]?
    /// Per-second probability of voice, from the voice/instrumental head. Nil or empty means not measured.
    var vocalSeries: [Double]?
}
