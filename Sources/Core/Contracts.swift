import Foundation

/// One row of `library.sqlite`'s `asset_tag`. `source` is `auto` for the plugin and `user` for a row a person added.
struct AssetTag: Hashable, Sendable {
    var facet: String
    var tag: String
    var score: Double
    var rank: Int
    var source: String
}

/// One user override stored in `library.sqlite:user_override` (cues, energyScale, banned, bpm, family, vibe.*).
struct UserOverride: Sendable {
    var field: String
    var value: String
    var revision: String?
    var scope: String?
    var stale: Bool
}

// Shared contracts between analysis, planner, playback and export. All frame positions are
// SOURCE frames at the asset's native sample rate unless the name says "output". Intervals
// are half-open [start, end). Change these only together with every producer and consumer.

// MARK: Analysis output

struct Section: Codable, Hashable, Sendable {
    var startFrame: Int64
    var endFrame: Int64
    var label: String?          // "intro", "verse", "chorus", "break", "outro"... optional
    var confidence: Double      // 0...1
}

struct CueCandidate: Codable, Hashable, Sendable {
    var frame: Int64
    var score: Double           // 0...1, higher is a better place to enter or leave
    var onDownbeat: Bool
    var sectionBoundary: Bool
}

enum EndingKind: String, Codable, Sendable {
    case resolved, fade, abrupt, truncated, unknown
}


/// User-editable cue window (spec section 5). Any may be nil. Locked cues beat detected ones.
struct CueSet: Codable, Hashable, Sendable {
    var introStart: Int64?
    var introEnd: Int64?
    var outroStart: Int64?
    var outroEnd: Int64?
    var locked = false
    /// Pairs must be ordered: introStart <= introEnd, outroStart <= outroEnd.
    var isValid: Bool {
        if let a = introStart, let b = introEnd, a > b { return false }
        if let a = outroStart, let b = outroEnd, a > b { return false }
        return true
    }
}

// MARK: Brief

struct Stage: Codable, Hashable, Sendable {
    enum Shape: String, Codable, Sendable { case hold, rise, fall, valley, peak, waves, linear }
    var startSeconds: Double
    var endSeconds: Double
    var energyStart: Double     // 0...1
    var energyEnd: Double
    var shape: Shape
    var vibe: [String: Double]  // descriptor -> weight, e.g. "dark": 1.0
}

enum EndingRule: Codable, Hashable, Sendable {
    case duration(seconds: Double)
    case deadline(instant: Date, timeZoneID: String)
    case earliest(seconds: Double, instant: Date, timeZoneID: String)
}

struct SessionBrief: Codable, Hashable, Sendable {
    enum VocalPolicy: String, Codable, Sendable, CaseIterable {
        case none, preferInstrumental, instrumentalOnly, preferVocal, vocalOnly, femaleOnly, maleOnly
        var label: String {
            switch self {
            case .none: "Any vocals"
            case .preferInstrumental: "Prefer instrumental"
            case .instrumentalOnly: "Instrumental only"
            case .preferVocal: "Prefer vocals"
            case .vocalOnly: "Vocals only"
            case .femaleOnly: "Female vocals only"
            case .maleOnly: "Male vocals only"
            }
        }
    }
    enum TransitionStyle: String, Codable, Sendable { case subtle, club, wholeSongs }
    var originalText: String
    var libraryIDs: [UUID] = []             // empty = all libraries
    var ending: EndingRule
    var stages: [Stage]
    var vibe: [String: Double] = [:]        // global weights
    var vocal: VocalPolicy = .none
    var transitionStyle: TransitionStyle = .subtle
    var wholeSongsOnly = false
    var exactStop = false
    var allowRepeats = false
    /// Genres to leave out. Applied only to recordings whose own genre text names one.
    var excludedGenres: [String]? = nil
    /// Ordered parts of the set with their own style and mood. Optional so plans saved before phases existed still decode.
    var phases: [Phase]? = nil
    /// Recordings the listener already chose (their ids). The planner prefers them, uses as many as the length allows,
    /// and adds library recordings only for what they do not cover.
    var queued: [UUID]? = nil
    /// The verbatim words the listener asked the set to end on ("goodnight"), kept so a closing track that
    /// resolves to them can be preferred and preserved through replanning. nil when none was requested.
    var endingPhrase: String? = nil
    /// Track-level numeric or band constraints (e.g. Score > 6.5, Danceability High, Approachability > 90%).
    var metricFilters: [MetricFilter]? = nil
}

/// One stretch of a set with its own style: genres by name, plus any mood words said about it.
struct Phase: Codable, Hashable, Sendable {
    var startSeconds: Double
    var endSeconds: Double
    var genres: [String]
    var vibe: [String: Double]
}

// MARK: Portable mix plan v1

struct MixPlan: Codable, Hashable, Sendable {
    struct Asset: Codable, Hashable, Sendable {
        var id: String
        var path: String                    // relative to the plan directory when exported
        var revision: String                // audio-payload SHA-256 (hex)
        var sourceRateHz: Int
        var digestAlgorithm: String? = "sha256"
        var payloadVersion: Int? = 1        // audio-payload extraction version (tag stripping rules)
    }
    struct Entry: Codable, Hashable, Sendable {
        var id: String
        var asset: String
        var sourceFrames: [Int64]           // [start, end)
        var outputFrames: [Int64]           // [start, end)
        var rate: [[Double]]                // [[offsetOutputFrames, sourceSecondsPerOutputSecond]]
        var gain: [[Double]]? = nil         // [[offset, linear gain]], linear interpolation, hold last
        var eq: EQ? = nil
        var cues: CueSet? = nil
    }
    struct EQ: Codable, Hashable, Sendable {
        var bypass = true
        var lowDb: [[Double]]? = nil        // automation points [[offset, dB]]
        var midDb: [[Double]]? = nil
        var highDb: [[Double]]? = nil
    }
    struct Transition: Codable, Hashable, Sendable {
        var from: String
        var to: String
        var outputFrames: [Int64]           // overlap [start, end)
        var curve: String                   // "equalPowerV1" or "explicit"
        var technique: String? = nil        // cleanHandoff, segue, phraseBlend, bassExchange, cut
        var fromGain: [[Double]]? = nil     // used when curve == "explicit"
        var toGain: [[Double]]? = nil
        var fromEQ: EQ? = nil
        var toEQ: EQ? = nil
    }
    struct MasterEffect: Codable, Hashable, Sendable {
        var format: String                  // "au" | "vst3"
        var componentID: String
        var version: String
        var state: String                   // base64 of the plug-in state blob
        var bypass = false
    }
    var version = 1
    var outputRateHz: Int
    var endFrame: Int64
    var assets: [Asset]
    var entries: [Entry]
    var transitions: [Transition]
    var masterEffects: [MasterEffect] = []
    // Optional provenance so a saved set can be replayed and audited.
    var brief: SessionBrief? = nil
    var plannerVersion: String? = nil
}

// MARK: Planner input

/// Everything the planner knows about one recording. Built from Asset + AnalysisDetail.
/// Missing analysis is nil, never a guess. The planner must work with every optional nil
/// except `frames`, `sampleRate` and `revision`.
struct PlanningTrack: Identifiable, Hashable, Sendable {
    var id: UUID
    var revision: String
    var name: String
    var path: String
    var sampleRate: Int
    var frames: Int64
    var familyID: String?                   // variant family (near-duplicate generations)
    /// The analysis as stored on the asset, with listener corrections already applied by `TrackBuilder` (a confirmed tempo).
    /// Default `Measures()` means unanalysed: every field nil.
    var measures = Measures()
    /// The listener confirmed this key (`Tech.userKey`), so it is trusted whatever the detector's margin was.
    var keyConfirmed = false
    var beatFrames: [Int64] = []
    var downbeatFrames: [Int64] = []
    var energySeries: [Double] = []         // per second, 0...1, uncalibrated until calibration exists
    var energyHop: Double = 1
    var vocalSeries: [Double] = []          // per second probability of lead vocal; empty = unknown
    var sections: [Section] = []
    var entryCues: [CueCandidate] = []
    var exitCues: [CueCandidate] = []
    var userCues = CueSet()
    var vibe: [String: Double] = [:]        // descriptor -> 0...1 from text-audio similarity
    /// Sound-similarity score per query text (see `Genre.soundQueries`): the best window's cosine with the words, raw when
    /// `SoundScorer` sets it and a rank 0...1 within the planned tracks after `SoundCalibration`. Empty when the recording has
    /// no vectors from the current model, which is different from a low score.
    var soundScores: [String: Double] = [:]
    var qualityScore: Double?               // optional SongBench-style score
    var banned = false
    var genreStrong = ""                    // genre named outright by the tags (see Genre)
    var genreWeak = ""                      // genre only mentioned in passing
    var durationSeconds: Double { Double(frames) / Double(max(sampleRate, 1)) }
    /// A key the planner may match on: confirmed by the listener, or detected with a clear lead over far keys.
    var hasTrustedKey: Bool { keyConfirmed || measures.keyIsConfident }
    /// A grid that may authorise a beatmatch: a confident tempo and downbeats to align bars on.
    var hasTrustedGrid: Bool { (measures.bpmConfident ?? false) && !downbeatFrames.isEmpty }
    var firstAudibleFrame: Int64 { Int64((measures.leadingSilence ?? 0) * Double(sampleRate)) }
    var lastAudibleFrame: Int64 { max(frames - Int64((measures.trailingSilence ?? 0) * Double(sampleRate)), firstAudibleFrame + 1) }
}

// MARK: Plan result

struct PlanDiagnostics: Codable, Hashable, Sendable {
    var achievedSeconds: Double
    var requestedSeconds: Double
    var meanEnergyError: Double
    var unmet: [String]                     // human-readable unmet soft preferences or constraints
    var infeasible: String?                 // set when no valid plan exists
    var alternatives: [String]              // suggested relaxations the listener may choose
    var notes: [String] = []                // plain-language account of how the set was built (not problems)
}

/// A request to show one recording in the Library: select it, clear whatever hides it and scroll to it. `serial` makes
/// asking for the same recording twice two requests, so the Library scrolls back to it the second time.
struct RevealRequest: Equatable, Sendable {
    let assetID: UUID
    let serial: Int
}
