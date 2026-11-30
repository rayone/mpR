import Foundation

/// The request behind Auto DJ, as structure instead of prose. A set is an ordered list of parts. Each part has an
/// optional style (a genre), an optional mood, an energy level and a share of the time. Length, transition style and
/// genres to avoid sit beside the parts. Everything the planner needs comes from these fields, so nothing depends
/// on a sentence being phrased the way a parser expects. `draft(from:)` fills the fields from a description as a
/// starting point the user can edit.
struct SetSpec: Codable, Hashable, Sendable {
    /// How energy moves across this part, in party words rather than DJ numbers. The planner still
    /// plans on the 0...1 `energy` curve; the shape sets where each part sits and how it ramps, so a
    /// listener edits "build / hold / ease", never a percentage. `resolveEnergies` fills `energy`.
    enum EnergyShape: String, Codable, Sendable, CaseIterable {
        case build, hold, ease, peak, chill
        var label: String { ["build": "Build", "hold": "Hold", "ease": "Ease", "peak": "Peak", "chill": "Chill"][rawValue] ?? rawValue }
    }
    struct Part: Codable, Hashable, Sendable, Identifiable {
        var id = UUID()
        /// Style tags: any one of them suits the part. Free text is allowed; a tag matches recordings whose own genre text
        /// names it, and also by measured mood when it is one of `Genre.profiles`.
        var styles: [String] = []
        /// Mood tags, from the measured descriptors in `SetSpec.moods`. All of them are asked for together.
        var moods: [String] = []
        var energy: Double = 0.5            // one of `SetSpec.levels`; filled from `shape` by resolveEnergies
        var weight: Double = 1              // share of the set, relative to the other parts
        /// The listener-facing energy word. nil for parts made before shapes existed (treated as hold).
        var shape: EnergyShape? = nil
    }

    /// Energy levels on the planner's calibrated 0...1 scale (0.8 means high for the library being planned).
    static let levels: [(name: String, value: Double)] = [("Quiet", 0.12), ("Calm", 0.30), ("Medium", 0.50), ("High", 0.70), ("Peak", 0.88)]
    static let moods = Genre.descriptors
    /// Styles the planner can match without genre tags (see `Genre.profiles`).
    static var styles: [String] { Genre.profiles.keys.sorted() }
    /// Genre names that can be avoided before the library has offered any of its own.
    static var avoidBase: [String] { BriefParser.genreWords }
    static let maxParts = 8

    /// The shapes offered under "Start from a shape": the arcs the specification names (flat, build, cooldown, valley, waves)
    /// and the two club arcs, as energy words with each part's share of the time (the `weight` of a part). `resolveEnergies`
    /// turns the words into levels. Parts differ in length on purpose: a night spends most of its time building to and holding
    /// the peak, and only a short stretch cooling down.
    static let templates: [(name: String, parts: [(shape: EnergyShape, weight: Double)])] = [
        // One level the whole way (background, focus, a floor that is already full). 0.50.
        ("Flat", [(.hold, 1)]),
        // The classic night: warm up, climb, hold the peak, come down. 0.30, 0.70, 0.88, 0.30.
        ("Warm-up, peak, cool-down", [(.ease, 1.2), (.build, 1.5), (.peak, 2), (.ease, 0.8)]),
        // Slow burn: low and patient for most of the set, then rise to the top at the end. 0.30, 0.50, 0.70, 0.88.
        ("Build", [(.ease, 1.2), (.hold, 1.3), (.build, 1.3), (.peak, 1)]),
        // A short lift, a long plateau at full energy, then out. 0.70, 0.88, 0.30.
        ("Peak time", [(.build, 0.8), (.peak, 3), (.ease, 0.7)]),
        // Start high and settle into quiet. 0.88, 0.50, 0.30, 0.12.
        ("Cooldown", [(.peak, 1), (.hold, 1.4), (.ease, 1.4), (.chill, 1)]),
        // The specification's opening example (8, 10, 7, 17 and 3 minutes of 45): start energetic, descend, sit low, rebuild,
        // finish on the peak. 0.88, 0.50, 0.30, 0.70, 0.88.
        ("Valley", [(.peak, 1.4), (.hold, 1.75), (.ease, 1.2), (.build, 3), (.peak, 0.5)]),
        // Swells and lulls: climb to the peak, a breather, and again. 0.70, 0.88, 0.30, 0.70, 0.88, 0.30.
        ("Waves", [(.build, 1), (.peak, 1.2), (.ease, 0.8), (.build, 1), (.peak, 1.2), (.ease, 0.8)]),
    ]
    static func template(_ name: String) -> [Part] {
        let parts = templates.first { $0.name == name }?.parts ?? [(.hold, 1)]
        return zip(parts, energies(for: parts.map { $0.shape })).map { Part(energy: $1, weight: $0.weight, shape: $0.shape) }
    }

    var parts: [Part] = SetSpec.template("Warm-up, peak, cool-down")
    /// Style and mood for the whole set. A part that names its own style (or mood) overrides these for its stretch;
    /// a part that names none uses them, so a one-genre set needs the tag typed once, not once per part.
    var styles: [String] = []
    var moods: [String] = []

    func effectiveStyles(_ part: Part) -> [String] { part.styles.isEmpty ? styles : part.styles }
    func effectiveMoods(_ part: Part) -> [String] { part.moods.isEmpty ? moods : part.moods }
    /// Minutes. Nil means "as long as the queue" when the queue has tracks.
    var lengthMinutes: Double?
    var transitions: SessionBrief.TransitionStyle = .subtle
    /// Genres to leave out. Applied only to recordings whose own genre text names one (see `Genre.score`).
    var avoid: [String] = []
    var vocal: SessionBrief.VocalPolicy = .none
    var allowRepeats = false
    /// Track-level numeric or band metric filters (e.g. Score > 6.5, Danceability High, Approachability > 90%).
    var metricFilters: [MetricFilter] = []

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        parts = try c.decodeIfPresent([Part].self, forKey: .parts) ?? SetSpec.template("Warm-up, peak, cool-down")
        styles = try c.decodeIfPresent([String].self, forKey: .styles) ?? []
        moods = try c.decodeIfPresent([String].self, forKey: .moods) ?? []
        lengthMinutes = try c.decodeIfPresent(Double.self, forKey: .lengthMinutes)
        transitions = try c.decodeIfPresent(SessionBrief.TransitionStyle.self, forKey: .transitions) ?? .subtle
        avoid = try c.decodeIfPresent([String].self, forKey: .avoid) ?? []
        vocal = try c.decodeIfPresent(SessionBrief.VocalPolicy.self, forKey: .vocal) ?? .none
        allowRepeats = try c.decodeIfPresent(Bool.self, forKey: .allowRepeats) ?? false
        metricFilters = try c.decodeIfPresent([MetricFilter].self, forKey: .metricFilters) ?? []
    }

    // MARK: Meaning

    static func snap(_ energy: Double) -> Double {
        levels.min { abs($0.value - energy) < abs($1.value - energy) }?.value ?? 0.5
    }
    static func levelName(_ energy: Double) -> String { levels.first { $0.value == snap(energy) }?.name ?? "Medium" }

    /// Each part's share of the set, summing to 1.
    func shares() -> [Double] {
        let w = parts.map { max($0.weight, 0.05) }
        let sum = max(w.reduce(0, +), 1e-9)
        return w.map { $0 / sum }
    }

    /// The target energy curve: a plateau at each part's level, joined by linear ramps centred on the boundaries.
    func stages(totalSeconds t: Double) -> [Stage] {
        guard let first = parts.first else { return TargetCurve.defaultStages(total: t) }
        if parts.count == 1 { return [Stage(startSeconds: 0, endSeconds: t, energyStart: first.energy, energyEnd: first.energy, shape: .hold, vibe: [:])] }
        let sh = shares()
        var bounds = [0.0]; for s in sh { bounds.append((bounds.last ?? 0) + s * t) }
        let ramp = min(0.10 * t, 0.5 * (sh.min() ?? 1) * t)
        var out: [Stage] = []
        for (i, part) in parts.enumerated() {
            let a = i == 0 ? 0 : bounds[i] + ramp / 2
            let b = i == parts.count - 1 ? t : bounds[i + 1] - ramp / 2
            out.append(Stage(startSeconds: a, endSeconds: b, energyStart: part.energy, energyEnd: part.energy, shape: .hold, vibe: [:]))
            if i < parts.count - 1 {
                out.append(Stage(startSeconds: b, endSeconds: b + ramp, energyStart: part.energy, energyEnd: parts[i + 1].energy, shape: .linear, vibe: [:]))
            }
        }
        return out
    }

    /// Ordered style and mood spans, one per part. Nil when no part asks for a style or a mood.
    func phases(totalSeconds t: Double) -> [Phase]? {
        guard parts.contains(where: { !effectiveStyles($0).isEmpty || !effectiveMoods($0).isEmpty }) else { return nil }
        var at = 0.0
        return zip(parts, shares()).map { part, share in
            defer { at += share * t }
            return Phase(startSeconds: at, endSeconds: at + share * t,
                         genres: effectiveStyles(part), vibe: Dictionary(effectiveMoods(part).map { ($0, 1.0) }, uniquingKeysWith: { a, _ in a }))
        }
    }

    /// Builds the planner's input. The caller passes the resolved ending (duration, clock deadline, or the earlier
    /// of both) so a deadline set is planned as a deadline, not silently as a fixed length; nil falls back to the
    /// stated length. `endingPhrase` is the verbatim words the set must end on, kept for replanning.
    func brief(lengthSeconds: Double, ending: EndingRule? = nil, endingPhrase: String? = nil) -> SessionBrief {
        var b = SessionBrief(originalText: summary, ending: ending ?? .duration(seconds: lengthSeconds), stages: stages(totalSeconds: lengthSeconds))
        b.transitionStyle = transitions
        b.wholeSongsOnly = transitions == .wholeSongs
        b.excludedGenres = avoid.isEmpty ? nil : avoid
        b.vocal = vocal
        b.allowRepeats = allowRepeats
        b.phases = phases(totalSeconds: lengthSeconds)
        b.endingPhrase = endingPhrase
        b.metricFilters = metricFilters.isEmpty ? nil : metricFilters
        return b
    }

    var summary: String {
        parts.map { p in [effectiveStyles(p).joined(separator: "/"), effectiveMoods(p).joined(separator: "/"), Self.levelName(p.energy).lowercased()].filter { !$0.isEmpty }.joined(separator: " ") }.joined(separator: " → ")
    }

    // MARK: From the interpreter's extraction

    /// What resolving a listener's request produced, beside the spec: the clock warnings, the
    /// resolved ending, the verbatim ending phrase to protect, and any field that could not be honoured.
    struct Resolved: Sendable {
        var spec: SetSpec
        var ending: EndingRule?
        var endingPhrase: String?
        var notes: [String] = []
        var model: String = ""
    }

    /// Maps an energy word to where that part sits on the 0...1 curve. The planner plans on these
    /// numbers; the listener only ever sees the word. "build" and "ease" are directions resolved
    /// against their neighbours in `resolveEnergies`; the value here is their starting guess.
    private static func baseLevel(_ shape: EnergyShape) -> Double {
        switch shape { case .chill: return 0.12; case .ease: return 0.35; case .hold: return 0.55; case .build: return 0.70; case .peak: return 0.88 }
    }

    /// The planner's level for each energy word in a run of parts. Every word but "build" has its own level. A "build" is
    /// resolved last, right to left: into a next part at Medium or above it takes the level one step below that part (Build
    /// then Hold is Calm then Medium, Build then Peak is High then Peak), and otherwise it is a High lift (Build then Ease
    /// is High then Calm). Build then Build steps down twice. A part with no word (nil) counts as hold when its neighbour
    /// looks at it.
    static func energies(for shapes: [EnergyShape?]) -> [Double] {
        var out = shapes.map { snap(baseLevel($0 ?? .hold)) }
        for i in shapes.indices.reversed() where shapes[i] == .build {
            let base = snap(baseLevel(.build))
            guard i + 1 < out.count, out[i + 1] >= 0.50 else { out[i] = base; continue }
            let below = levels.map(\.value).filter { $0 < out[i + 1] - 1e-9 }.max() ?? base
            out[i] = min(base, below)
        }
        return out
    }

    /// Fills each part's `energy` from its `shape`. A part with no shape (made before shapes existed, or given an explicit
    /// level) keeps its own energy: reading it as "hold" would flatten the whole curve.
    mutating func resolveEnergies() {
        let levels = Self.energies(for: parts.map(\.shape))
        for i in parts.indices where parts[i].shape != nil { parts[i].energy = levels[i] }
    }

    /// Turns the interpreter's extraction into an editable spec. The model supplies the sounds, their
    /// order, mood words and ending phrases; deterministic Swift resolves duration and clock times
    /// (injected clock/zone), chooses energy shapes, and reports what it could not honour. Nothing is
    /// invented: a field the request does not state keeps its value from `keeping`.
    static func resolve(_ x: InterpreterWorker.Extraction, keeping current: SetSpec = SetSpec(), text: String? = nil,
                        now: Date = Date(), timeZone: TimeZone = .current) -> Resolved {
        var spec = current
        var notes: [String] = []

        // Ending: resolve the model's phrases through the clock policy, with deterministic `BriefParser`
        // backstops on `text` so small-model omissions (e.g. "1 hour" dropped to `duration_phrase: null`)
        // never fall back to a stale length from an earlier set.
        let fallbackStageTiming = (x.durationPhrase == nil && x.stages.count == 1) ? x.stages.first?.timingPhrase : nil
        let mins = (x.durationPhrase ?? fallbackStageTiming).flatMap { BriefParser.parseMinutes($0) }
            ?? text.flatMap { BriefParser.parseMinutes($0) }
        var deadline: (Date, String)?
        let parsedClock = x.deadlinePhrase.flatMap { BriefParser.parseClock($0) ?? BriefParser.parseClock("until " + $0) }
            ?? text.flatMap { BriefParser.parseClock($0) }
        if let c = parsedClock,
           let (d, w) = ClockPolicy.nextOccurrence(hour: c.0, minute: c.1, after: now, timeZone: timeZone) {
            deadline = (d, timeZone.identifier); if let w { notes.append(w) }
        }
        let textAsksEarliest: Bool = {
            guard let t = text?.lowercased() else { return false }
            return t.contains("whichever") || t.contains("earliest") || t.contains("sooner")
        }()
        var ending: EndingRule?
        switch (mins, deadline, x.endingChoice) {
        case let (m?, dl?, choice):
            if choice == "earliest" || textAsksEarliest { ending = .earliest(seconds: m * 60, instant: dl.0, timeZoneID: dl.1) }
            else if choice == "deadline" { ending = .deadline(instant: dl.0, timeZoneID: dl.1) }
            else { ending = .duration(seconds: m * 60)
                   notes.append("You gave both a length (\(Int(m)) min) and an end time. Using the length; change the ending rule to stop at the clock time instead.") }
        case let (m?, nil, _): ending = .duration(seconds: m * 60)
        case let (nil, dl?, _): ending = .deadline(instant: dl.0, timeZoneID: dl.1)
        case (nil, nil, _): ending = nil
        }
        if let ending { let secs = ClockPolicy.resolve(ending, now: now).seconds; if secs > 0 { spec.lengthMinutes = (secs / 60).rounded() } }

        // Styles to leave out, transition and repeat preferences.
        var avoid = x.excludedStyles.map { Genre.normalise($0) }.filter { !$0.isEmpty }
        if let text {
            for parsed in BriefParser.excludedGenres(in: text.lowercased()) where !avoid.contains(parsed) {
                avoid.append(parsed)
            }
        }
        if !avoid.isEmpty { spec.avoid = avoid }
        let transitionSource = x.transitionPreference?.lowercased() ?? text?.lowercased()
        if let t = transitionSource {
            if t.contains("whole song") || t.contains("full song") || (x.transitionPreference != nil && (t.contains("whole") || t.contains("full"))) {
                spec.transitions = .wholeSongs
            } else if t.contains("club") || t.contains("beatmatch") || t.contains("beat-match") || t.contains("beat match") || (x.transitionPreference != nil && t.contains("hard")) {
                spec.transitions = .club
            } else if t.contains("smooth transition") || t.contains("subtle transition") || (x.transitionPreference != nil && (t.contains("subtle") || t.contains("gentle") || t.contains("smooth"))) {
                spec.transitions = .subtle
            }
        }
        if let ar = x.allowRepeats { spec.allowRepeats = ar }
        var metrics = MetricFilterParser.parse(raw: x.metricFilters ?? [])
        if let text {
            var seen = Set(metrics.map(\.id))
            for parsed in MetricFilterParser.parse(in: text) where seen.insert(parsed.id).inserted {
                metrics.append(parsed)
            }
            spec.metricFilters = metrics
        } else if !metrics.isEmpty {
            spec.metricFilters = metrics
        }

        // Parts: one per stage, in the model's order. Styles are free text the listener edits; moods are
        // kept only when they are measured descriptors, so an unmeasured word never poses as a match.
        var parts: [Part] = []
        let keptStages = normalizedStages(x.stages, text: text)
        var stageSpecs: [(styles: [String], moods: [String], energy: Double?)] = []
        for (i, stage) in keptStages.enumerated() {
            let parsed = cleanStageSpec(stage, index: i, hasText: text != nil, notes: &notes)
            stageSpecs.append(parsed)
        }
        let defaultShapes = inferredShapes(for: stageSpecs.map { ($0.styles, $0.moods) }, text: text)
        for (i, item) in stageSpecs.enumerated() {
            if let energy = item.energy {
                parts.append(Part(styles: item.styles, moods: item.moods, energy: Self.snap(energy), shape: nil))
            } else {
                parts.append(Part(styles: item.styles, moods: item.moods, shape: defaultShapes[i]))
            }
        }
        if let text {
            notes += restoreMoods(from: text, into: &parts)
            notes += unreadStyles(in: text, parts: parts, avoid: avoid)
        }
        if x.stages.count > maxParts { notes.append("Only the first \(maxParts) parts were kept.") }
        if !parts.isEmpty { spec.parts = parts; spec.resolveEnergies() }
        else { notes.append("No parts could be read from that. Add a cue below, or try describing the set again.") }

        if let v = x.vocalPreference?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty {
            if let policy = Self.parseVocalPolicy(v) {
                spec.vocal = policy
            } else {
                notes.append("You asked for \"\(v)\". This vocal preference was not recognized, so it is kept as a note.")
            }
        }
        let validatedEndingPhrase: String? = {
            guard let raw = x.endingPhrase?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
            guard let text else { return raw }
            let lowerText = text.lowercased(), lowerPhrase = raw.lowercased()
            let lastStyles = Set((parts.last?.styles ?? []).map { $0.lowercased() })
            if lastStyles.contains(Genre.normalise(lowerPhrase)) { return nil }
            let hasSpokenCue = lowerText.contains("word") || lowerText.contains("phrase") || lowerText.contains("saying")
                || lowerText.contains("lyric") || lowerText.contains("'\(lowerPhrase)'") || lowerText.contains("\"\(lowerPhrase)\"")
            return hasSpokenCue ? raw : nil
        }()
        return Resolved(spec: spec, ending: ending, endingPhrase: validatedEndingPhrase, notes: notes, model: x.model ?? "")
    }

    private static let sequenceDividerRegex = try! NSRegularExpression(
        pattern: #"\b(?:into|then|followed\s+by|transitions?\s+to|transitioning\s+(?:to|into)|ending\s+with|winding\s+down\s+into|settling\s+into)\b"#
    )

    /// Drops empty trailing stages emitted by small LLMs and aligns stage styles to explicit sequence clauses ("A into B into C")
    /// whenever the model merged or leaked later stages' styles into stage 1.
    private static func normalizedStages(_ raw: [InterpreterWorker.Extraction.Stage], text: String?) -> [InterpreterWorker.Extraction.Stage] {
        let nonEmpty = raw.filter { !($0.styles.isEmpty && $0.moods.isEmpty && $0.energy == nil) }
        let base = Array((nonEmpty.isEmpty ? raw : nonEmpty).prefix(maxParts))
        guard !base.isEmpty, let text else { return base }
        let leadSentence = text.lowercased().components(separatedBy: CharacterSet(charactersIn: ".;!?")).first ?? text.lowercased()
        let ns = leadSentence as NSString
        let matches = sequenceDividerRegex.matches(in: leadSentence, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return base }
        var clauses: [String] = []
        var cursor = 0
        for m in matches {
            clauses.append(ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor)))
            cursor = m.range.location + m.range.length
        }
        clauses.append(ns.substring(from: cursor))
        // Repair when the model collapsed all stages into 1 OR leaked a later clause's style into stage 1.
        let stage0Leaked = base[0].styles.contains { style in
            let probes = Genre.expand([style]).styles
            let words = probes.isEmpty ? [Genre.normalise(style)] : probes
            return !words.contains { Genre.containsWord(clauses[0], $0) }
                && clauses.dropFirst().contains { c in words.contains { Genre.containsWord(c, $0) } }
        }
        guard base.count == 1 || stage0Leaked else { return base }
        var allStyles: [String] = [], seenStyles = Set<String>()
        for s in base.flatMap(\.styles) where seenStyles.insert(Genre.normalise(s)).inserted { allStyles.append(s) }
        var allMoods: [String] = [], seenMoods = Set<String>()
        for m in base.flatMap(\.moods) where seenMoods.insert(m.lowercased()).inserted { allMoods.append(m) }
        var buckets: [[String]] = Array(repeating: [], count: clauses.count)
        for idx in clauses.indices {
            for style in allStyles {
                let expanded = Genre.expand([style]).styles
                let probes = expanded.isEmpty ? [Genre.normalise(style)] : expanded
                if probes.contains(where: { Genre.containsWord(clauses[idx], $0) }) {
                    buckets[idx].append(style)
                }
            }
        }
        let filledIndices = buckets.indices.filter { !buckets[$0].isEmpty }
        guard filledIndices.count >= 2 else { return base }
        return Array(filledIndices.prefix(maxParts)).map { idx in
            var st = InterpreterWorker.Extraction.Stage()
            st.styles = buckets[idx]
            st.moods = allMoods.filter { m in Genre.containsWord(clauses[idx], m) }
            st.energy = nil
            return st
        }
    }

    private static func cleanStageSpec(
        _ stage: InterpreterWorker.Extraction.Stage,
        index: Int,
        hasText: Bool,
        notes: inout [String]
    ) -> (styles: [String], moods: [String], energy: Double?) {
        var moods: [String] = []
        var dropped: [String] = []
        for raw in stage.moods {
            let lower = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            if let mapped = SetSpec.moods.contains(lower) ? lower : Genre.moodWords[lower] {
                if !moods.contains(mapped) { moods.append(mapped) }
            } else if !lower.isEmpty {
                dropped.append(raw)
            }
        }
        let styles = stage.styles.compactMap { raw -> String? in
            let norm = Genre.normalise(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !norm.isEmpty else { return nil }
            if let mapped = Genre.styleMoodWords[norm], Genre.profiles[norm] == nil, !BriefParser.genreWords.contains(norm), moods.contains(mapped) {
                return nil
            }
            return norm
        }
        if !dropped.isEmpty {
            notes.append("\"\(dropped.joined(separator: ", "))\" in part \(index + 1) is not a measured mood, so it is kept as a note, not matched.")
        }
        // When resolving natural-language text, small LLMs frequently copy durations ("1 hour" -> 1, "90 min" -> 0.9, "30 min" -> 30)
        // into `energy`; rely on the prompt's energy-arc phrases and `inferredShapes` instead.
        let validEnergy = hasText ? nil : stage.energy.flatMap { ($0 >= 0 && $0 <= 1) ? $0 : nil }
        return (styles: styles, moods: moods, energy: validEnergy)
    }

    private static func parseVocalPolicy(_ raw: String) -> SessionBrief.VocalPolicy? {
        let v = raw.lowercased()
        if v.contains("no female") || v.contains("without female") {
            return .maleOnly
        }
        if v.contains("no male") || v.contains("without male") {
            return .femaleOnly
        }
        if Genre.containsWord(v, "female") || Genre.containsWord(v, "woman") || Genre.containsWord(v, "women") || Genre.containsWord(v, "girl") {
            return .femaleOnly
        }
        if Genre.containsWord(v, "male") || Genre.containsWord(v, "man") || Genre.containsWord(v, "men") || Genre.containsWord(v, "guy") {
            return .maleOnly
        }
        if v.contains("prefer instrumental") || v.contains("sparse") || v.contains("few vocal") || v.contains("light vocal") || v.contains("minimal vocal") {
            return .preferInstrumental
        }
        if v.contains("no vocal") || v.contains("without vocal") || v.contains("instrumental") || v.contains("non-vocal") || v.contains("non vocal") {
            return .instrumentalOnly
        }
        if v.contains("vocal only") || v.contains("vocals only") || v.contains("only vocal") || v.contains("must have vocal") || v.contains("all vocal") {
            return .vocalOnly
        }
        if v.contains("vocal") || v.contains("singing") || v.contains("lyric") {
            return .preferVocal
        }
        return nil
    }

    /// The model sometimes drops a mood word that stands beside a genre ("dark techno" came back as styles ["techno"] with no
    /// moods). A mood word is restored only when it sits in the run of modifiers directly before a style the model did return
    /// ("dark driving techno", "euphoric trance"), and goes to the part holding that style. Words elsewhere ("start energetic,
    /// calm down") describe energy over time, not a sound, and a modifier after a negation ("nothing too dark") is not asked
    /// for. Words that are also styles ("techno", "ambient") are left to the style match.
    private static func restoreMoods(from text: String, into parts: inout [Part]) -> [String] {
        let words = text.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "'" }).map(String.init)
        let negations: Set<String> = ["no", "not", "nothing", "without", "less", "never", "avoid", "dont", "don't", "non"]
        var notes: [String] = []
        for k in parts.indices {
            for style in parts[k].styles {
                guard let first = style.split(separator: " ").first.map(String.init), let at = words.firstIndex(of: first) else { continue }
                // The modifiers directly before the style, nearest first ("dark driving techno": driving, dark).
                var run: [String] = []
                var j = at - 1
                while j >= 0, Genre.moodWords[words[j]] != nil || words[j] == "and" { if words[j] != "and" { run.append(words[j]) }; j -= 1 }
                let lead = j >= 0 ? words[max(0, j - 2)...j] : []
                if lead.contains(where: negations.contains) { continue }
                for w in run.reversed() {
                    guard let mood = Genre.moodWords[w], Genre.profiles[w] == nil, w != "dance",
                          !parts[k].moods.contains(mood), !parts[k].styles.contains(where: { Genre.containsWord($0, w) }) else { continue }
                    parts[k].moods.append(mood)
                    notes.append("\"\(w)\" was in your request but not in the interpreter's reply, so it was added to part \(k + 1) as the mood \(mood).")
                }
            }
        }
        return notes
    }

    /// A genre the listener named that no part asks for: the interpreter merged or dropped it. Swift does not guess where it
    /// belongs; the listener is told, so a part can be added.
    private static func unreadStyles(in text: String, parts: [Part], avoid: [String]) -> [String] {
        let said = Set(parts.flatMap { Genre.expand($0.styles).styles })
        let avoided = Set(avoid + avoid.flatMap { Genre.expand([$0]).styles })
        return Genre.expand([text]).styles.filter { Genre.profiles[$0] != nil && !said.contains($0) && !avoided.contains($0) }
            .map { "\"\($0)\" was in your request but the interpreter did not return it, so no part asks for it. Add it to a cue." }
    }

    /// A sensible energy arc when the listener only gave sounds and order: honors explicit arc phrases in `text`
    /// ("start calm and build to high energy", "warm up, build to a peak, then wind down", "ease down to chill")
    /// and otherwise infers build-in / hold / ease-out while respecting calm openers.
    private static func inferredShapes(for stages: [(styles: [String], moods: [String])], text: String? = nil) -> [EnergyShape] {
        let n = stages.count
        guard n > 0 else { return [] }
        if let lower = text?.lowercased() {
            if lower.contains("warm up") && (lower.contains("wind down") || lower.contains("cool down")) {
                if n == 2 { return [.ease, .build] }
                return (0..<n).map { i in i == 0 ? .ease : (i == n - 1 ? .ease : .peak) }
            }
            if lower.contains("build to high energy") || lower.contains("build to peak") || lower.contains("build to a peak") {
                if n == 1 { return [.build] }
                return (0..<n).map { i in i == 0 ? .ease : (i == n - 1 ? .peak : .build) }
            }
            if lower.contains("ease down") || lower.contains("wind down") || lower.contains("cool down") {
                if n == 1 { return [.ease] }
                return (0..<n).map { i in i == 0 ? .peak : (i == n - 1 ? .chill : .ease) }
            }
            if lower.contains("high energy throughout") || lower.contains("keep energy high") {
                return Array(repeating: .peak, count: n)
            }
        }
        func isCalm(_ s: (styles: [String], moods: [String])) -> Bool {
            let active = Set(s.moods + Genre.expand(s.styles).moods.keys + s.styles)
            let calmish = !active.isDisjoint(with: ["calm", "ambient", "downtempo", "lo fi", "meditative"])
            let intense = !active.isDisjoint(with: ["energetic", "aggressive", "driving", "uplifting", "trance", "drum and bass", "dubstep"])
            return calmish && !intense
        }
        func isPeak(_ s: (styles: [String], moods: [String])) -> Bool {
            let active = Set(s.moods + Genre.expand(s.styles).moods.keys + s.styles)
            return !active.isDisjoint(with: ["energetic", "aggressive", "trance", "drum and bass", "dubstep", "edm"])
        }
        if n == 1 {
            if stages[0].moods.contains("calm") && !isPeak(stages[0]) { return [.ease] }
            if stages[0].moods.contains("energetic") { return [.peak] }
            return [.hold]
        }
        if n == 2 {
            if isCalm(stages[0]) && !isCalm(stages[1]) {
                return isPeak(stages[1]) ? [.ease, .build] : [.build, .hold]
            }
            return [.build, .ease]
        }
        if isCalm(stages[0]) && isPeak(stages[n - 1]) && !isCalm(stages[n - 1]) {
            return (0..<n).map { i in i == 0 ? .ease : (i == n - 1 ? .peak : .build) }
        }
        return (0..<n).map { i in i == 0 ? .build : (i == n - 1 ? .ease : .hold) }
    }
}
