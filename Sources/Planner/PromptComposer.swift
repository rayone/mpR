import Foundation

/// Pool-driven structured prompt builder for `DJ <LLM>` (`planR`).
/// Summarises the listener's active candidate pool (`Queue > [Selected Library]` or `[Selected Library]`) using tags,
/// style comments, measured moods, energy, tempo, keys and vocal classifications, and composes 100% grammatical DJ set
/// prompts from any combination of button clicks in any order.
enum PromptComposer {
    struct StyleStat: Equatable, Sendable, Identifiable {
        var name: String
        var trackCount: Int
        var queueCount: Int
        var minutes: Double
        var meanEnergy: Double
        var medianBPM: Double?
        var topMood: String?
        var id: String { name }
    }

    struct TimingOption: Equatable, Hashable, Sendable, Identifiable {
        enum Kind: Equatable, Hashable, Sendable { case duration(minutes: Int), deadline(phrase: String) }
        var label: String
        var phrase: String
        var kind: Kind
        var id: String { label }
    }

    enum StyleFlow: String, Equatable, Sendable, CaseIterable {
        case journey
        case blend
        var label: String { self == .journey ? "into →" : "& blend" }
    }

    enum EnergyArc: String, Equatable, Sendable, CaseIterable, Identifiable {
        case warmPeakCool
        case slowBuild
        case highEnergy
        case windDown
        var id: String { rawValue }
        var label: String {
            switch self {
            case .warmPeakCool: "warm-up → peak → cool"
            case .slowBuild: "build to peak"
            case .highEnergy: "high energy"
            case .windDown: "wind down"
            }
        }
        var clause: String {
            switch self {
            case .warmPeakCool: "Warm up, build to a peak, then wind down"
            case .slowBuild: "Start calm and build to high energy"
            case .highEnergy: "High energy throughout"
            case .windDown: "Start energetic and ease down to chill"
            }
        }
    }

    enum VocalOption: String, Equatable, Sendable, CaseIterable, Identifiable {
        case femaleOnly
        case maleOnly
        case instrumentalOnly
        case preferInstrumental
        case vocalOnly
        var id: String { rawValue }
        var label: String {
            switch self {
            case .femaleOnly: "female vocals only"
            case .maleOnly: "male vocals only"
            case .instrumentalOnly: "no vocals"
            case .preferInstrumental: "prefer instrumentals"
            case .vocalOnly: "vocals only"
            }
        }
        var phrase: String { label }
    }

    enum TransitionOption: String, Equatable, Sendable, CaseIterable, Identifiable {
        case smooth
        case club
        case wholeSongs
        var id: String { rawValue }
        var label: String {
            switch self {
            case .smooth: "smooth transitions"
            case .club: "club blends"
            case .wholeSongs: "whole songs"
            }
        }
        var phrase: String {
            switch self {
            case .smooth: "smooth transitions"
            case .club: "club beat-matched transitions"
            case .wholeSongs: "whole songs only"
            }
        }
    }

    struct Draft: Equatable, Sendable {
        var timing: TimingOption?
        var styles: [String] = []
        var styleFlow: StyleFlow = .journey
        var moods: [String] = []
        var arc: EnergyArc?
        var vocal: VocalOption?
        var transition: TransitionOption?
        var avoid: [String] = []
        var metrics: [MetricFilter] = []
        var allowRepeats = false

        var isEmpty: Bool {
            timing == nil && styles.isEmpty && moods.isEmpty && arc == nil
                && vocal == nil && transition == nil && avoid.isEmpty && metrics.isEmpty && !allowRepeats
        }

        mutating func toggleStyle(_ raw: String) {
            let name = Genre.normalise(raw)
            if let idx = styles.firstIndex(of: name) {
                styles.remove(at: idx)
            } else {
                avoid.removeAll { $0 == name }
                if styles.count >= 3 { styles.removeFirst() }
                styles.append(name)
            }
        }

        mutating func toggleMood(_ raw: String) {
            let mood = raw.lowercased()
            if let idx = moods.firstIndex(of: mood) {
                moods.remove(at: idx)
            } else {
                if moods.count >= 2 { moods.removeFirst() }
                moods.append(mood)
            }
        }

        mutating func toggleAvoid(_ raw: String) {
            let name = Genre.normalise(raw)
            if let idx = avoid.firstIndex(of: name) {
                avoid.remove(at: idx)
            } else {
                styles.removeAll { $0 == name }
                if avoid.count >= 3 { avoid.removeFirst() }
                avoid.append(name)
            }
        }

        mutating func toggleMetric(_ filter: MetricFilter) {
            if let idx = metrics.firstIndex(of: filter) {
                metrics.remove(at: idx)
            } else {
                metrics.removeAll { $0.field == filter.field }
                metrics.append(filter)
            }
        }

        /// Composes one clean, grammatical natural-language DJ request from all active selections.
        func compose() -> String {
            guard !isEmpty else { return "" }
            var sentences: [String] = []
            if let lead = composeLeadSentence() { sentences.append(lead) }
            if let arc { sentences.append(arc.clause + ".") }
            let rules = [vocal?.phrase, transition?.phrase, allowRepeats ? "allow repeats" : nil].compactMap { $0 }
            if !rules.isEmpty {
                let first = rules[0].prefix(1).uppercased() + rules[0].dropFirst()
                sentences.append(([first] + rules.dropFirst()).joined(separator: ", ") + ".")
            }
            if !avoid.isEmpty {
                sentences.append("No " + joinList(avoid, conjunction: "or") + ".")
            }
            for filter in metrics {
                sentences.append(filter.phrase + ".")
            }
            return sentences.joined(separator: " ")
        }

        /// Parses free-text prompt edits back into a `Draft` so pill highlights stay 100% in sync with typed edits.
        static func parse(from text: String, summary: PoolSummary) -> Draft {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return Draft() }
            let lower = trimmed.lowercased()
            let lead = lower.components(separatedBy: CharacterSet(charactersIn: ".;!?")).first ?? lower
            var d = Draft()
            d.timing = matchTiming(in: lower, options: summary.timingOptions)
            d.avoid = BriefParser.excludedGenres(in: lower)
            let styleHits = summary.styles.compactMap { st -> (loc: Int, name: String)? in
                guard !d.avoid.contains(st.name),
                      let range = lead.range(of: "\\b" + NSRegularExpression.escapedPattern(for: Genre.normalise(st.name)) + "\\b", options: .regularExpression) else { return nil }
                return (lead.distance(from: lead.startIndex, to: range.lowerBound), st.name)
            }.sorted { $0.loc < $1.loc }
            d.styles = Array(styleHits.map(\.name).prefix(3))
            if d.styles.count >= 2 {
                let hasJourney = lead.range(of: #"\b(?:into|then|followed\s+by|transitions?\s+to)\b"#, options: .regularExpression) != nil
                d.styleFlow = hasJourney ? .journey : .blend
            }
            d.moods = Array(summary.moods.map(\.name).filter { Genre.containsWord(lead, $0) }.prefix(2))
            d.arc = matchArc(in: lower)
            d.vocal = matchVocal(in: lower)
            d.transition = matchTransition(in: lower)
            d.allowRepeats = (lower.contains("allow repeats") || lower.contains("repeats ok")) && !lower.contains("no repeat")
            d.metrics = MetricFilterParser.parse(in: trimmed)
            return d
        }

        private static func matchTiming(in lower: String, options: [TimingOption]) -> TimingOption? {
            if let mins = BriefParser.parseMinutes(lower) {
                let target = Int(mins.rounded())
                return options.first { if case .duration(let m) = $0.kind { return m == target }; return false }
            }
            if let clock = BriefParser.parseClock(lower) {
                return options.first {
                    if case .deadline(let phrase) = $0.kind, let optClock = BriefParser.parseClock(phrase) {
                        return optClock.0 == clock.0 && optClock.1 == clock.1
                    }
                    return false
                }
            }
            return nil
        }

        private static func matchArc(in lower: String) -> EnergyArc? {
            if lower.contains("warm up") && (lower.contains("wind down") || lower.contains("cool down")) { return .warmPeakCool }
            if lower.contains("build to high energy") || lower.contains("build to peak") || lower.contains("build to a peak") { return .slowBuild }
            if lower.contains("high energy throughout") || lower.contains("keep energy high") { return .highEnergy }
            if lower.contains("ease down") || lower.contains("wind down") || lower.contains("cool down") { return .windDown }
            return nil
        }

        private static func matchVocal(in lower: String) -> VocalOption? {
            if lower.contains("female vocal") || lower.contains("no male") { return .femaleOnly }
            if lower.contains("male vocal") || lower.contains("no female") { return .maleOnly }
            if lower.contains("prefer instrumental") { return .preferInstrumental }
            if lower.contains("no vocal") || lower.contains("instrumental only") { return .instrumentalOnly }
            if lower.contains("vocals only") || lower.contains("vocal only") { return .vocalOnly }
            return nil
        }

        private static func matchTransition(in lower: String) -> TransitionOption? {
            if lower.contains("whole song") || lower.contains("full song") { return .wholeSongs }
            if lower.contains("club") || lower.contains("beat-match") || lower.contains("beatmatch") { return .club }
            if lower.contains("smooth") || lower.contains("subtle") || lower.contains("gentle") { return .smooth }
            return nil
        }

        private func composeLeadSentence() -> String? {
            let body = composeMusicalSubject()
            guard let timing else {
                guard let subject = body else { return nil }
                return subject.prefix(1).uppercased() + subject.dropFirst() + "."
            }
            switch (timing.kind, body) {
            case let (.duration, subject?):
                return "\(timing.phrase) of \(subject)."
            case let (.deadline, subject?):
                let cap = subject.prefix(1).uppercased() + subject.dropFirst()
                return "\(cap) \(timing.phrase)."
            case (.duration, nil):
                return "\(timing.phrase) DJ set."
            case (.deadline, nil):
                return "Play \(timing.phrase)."
            }
        }

        private func composeMusicalSubject() -> String? {
            guard !styles.isEmpty || !moods.isEmpty else { return nil }
            if styles.isEmpty {
                return joinList(moods, conjunction: "and") + " music"
            }
            let moodPrefix = moods.isEmpty ? "" : moods.joined(separator: " ") + " "
            let firstStyled = moodPrefix + styles[0]
            if styles.count == 1 { return firstStyled }
            if styleFlow == .blend {
                return joinList([firstStyled] + Array(styles.dropFirst()), conjunction: "and")
            }
            if styles.count == 2 {
                return "\(firstStyled) into \(styles[1])"
            }
            return "\(firstStyled), into \(styles[1]), and ending with \(styles[2])"
        }

        private func joinList(_ items: [String], conjunction: String) -> String {
            switch items.count {
            case 0: ""
            case 1: items[0]
            case 2: "\(items[0]) \(conjunction) \(items[1])"
            default: items.dropLast().joined(separator: ", ") + " \(conjunction) " + items.last!
            }
        }
    }

    struct Idea: Equatable, Sendable, Identifiable {
        var label: String
        var draft: Draft
        var prompt: String { draft.compose() }
        var id: String { label }
    }

    struct VocalStat: Equatable, Sendable, Identifiable {
        var option: VocalOption
        var count: Int
        var id: VocalOption { option }
    }

    struct MetricChip: Equatable, Hashable, Sendable, Identifiable {
        var filter: MetricFilter
        var count: Int
        var id: String { filter.id }
    }

    struct PoolSummary: Equatable, Sendable {
        var totalTracks = 0
        var queueTracks = 0
        var totalMinutes = 0
        var styles: [StyleStat] = []
        var moods: [TagVocabulary.Entry] = []
        var timingOptions: [TimingOption] = []
        var vocalOptions: [VocalStat] = []
        var avoidCandidates: [String] = []
        var metricChips: [MetricChip] = []
        var ideas: [Idea] = []
    }

    /// Analyses the active candidate pool (`primaryQueue` + `libraryAssets`) to surface real styles, moods, vocal counts,
    /// realistic durations and 1-click set ideas backed by tracks actually in the pool.
    static func summarise(primaryQueue: [Asset], libraryAssets: [Asset], now: Date = Date(), calendar: Calendar = .current) -> PoolSummary {
        var seen = Set<String>()
        var queueSet = Set<String>()
        var pool: [Asset] = []
        for a in primaryQueue where a.isAvailable && seen.insert(a.audioRevision).inserted {
            queueSet.insert(a.audioRevision)
            pool.append(a)
        }
        for a in libraryAssets where a.isAvailable && seen.insert(a.audioRevision).inserted {
            pool.append(a)
        }
        let totalSecs = pool.reduce(0.0) { $0 + $1.duration }
        let totalMins = Int((totalSecs / 60).rounded())
        let styles = computeStyles(pool: pool, queueRevisions: queueSet)
        let moods = TagVocabulary.moods(vibes: pool.compactMap { $0.current?.vibe }).filter { $0.count > 0 }
        let timings = computeTimings(totalMinutes: totalMins, now: now, calendar: calendar)
        let vocals = computeVocals(pool: pool)
        let avoids = computeAvoids(styles: styles)
        let metricChips = computeMetricChips(pool: pool)
        var summary = PoolSummary(
            totalTracks: pool.count,
            queueTracks: queueSet.count,
            totalMinutes: totalMins,
            styles: Array(styles.prefix(8)),
            moods: Array(moods.prefix(6)),
            timingOptions: timings,
            vocalOptions: vocals,
            avoidCandidates: avoids,
            metricChips: metricChips
        )
        summary.ideas = buildIdeas(from: summary)
        return summary
    }

    private static let nonStyleDescriptors: Set<String> = [
        "female vocals", "female vocal", "male vocals", "male vocal", "vocals", "vocal", "instrumental", "bass", "other"
    ]

    private static func computeStyles(pool: [Asset], queueRevisions: Set<String>) -> [StyleStat] {
        struct Acc { var count = 0; var qCount = 0; var secs = 0.0; var energies: [Double] = []; var bpms: [Double] = []; var moods: [String: Int] = [:] }
        var map: [String: Acc] = [:]
        for asset in pool {
            let tags = asset.tech?.tags ?? [:]
            var assetStyles = Set(Genre.names(tags: tags).map(Genre.normalise).filter { !nonStyleDescriptors.contains($0) })
            if let pg = asset.current?.primaryGenre {
                let cleaned = Genre.normalise(Genre.clean(pg))
                if cleaned.count >= 2, !Genre.languages.contains(cleaned) { assetStyles.insert(cleaned) }
            }
            // Expand root profile names too ("dark ambient" also credits "ambient") without double-counting on the same recording.
            for s in Array(assetStyles) {
                for base in Genre.expand([s]).styles { assetStyles.insert(Genre.normalise(base)) }
            }
            let inQueue = queueRevisions.contains(asset.audioRevision)
            let energy = asset.current?.energy ?? 0.5
            let bpm = asset.current?.bpm
            let vibe = asset.current?.vibe ?? [:]
            for name in assetStyles where !name.isEmpty {
                var acc = map[name, default: Acc()]
                acc.count += 1
                if inQueue { acc.qCount += 1 }
                acc.secs += asset.duration
                acc.energies.append(energy)
                if let bpm, bpm > 0 { acc.bpms.append(bpm) }
                for (m, val) in vibe where val >= 0.6 { acc.moods[m, default: 0] += 1 }
                map[name] = acc
            }
        }
        return map.compactMap { name, acc -> StyleStat? in
            guard acc.count >= 2 || acc.qCount >= 1 else { return nil }
            let meanE = acc.energies.reduce(0, +) / Double(max(acc.energies.count, 1))
            let sortedBPM = acc.bpms.sorted()
            let medBPM = sortedBPM.isEmpty ? nil : sortedBPM[sortedBPM.count / 2]
            let topMood = acc.moods.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }?.key
            return StyleStat(name: name, trackCount: acc.count, queueCount: acc.qCount, minutes: acc.secs / 60,
                             meanEnergy: meanE, medianBPM: medBPM, topMood: topMood)
        }.sorted { a, b in
            if (a.queueCount > 0) != (b.queueCount > 0) { return a.queueCount > b.queueCount }
            if a.trackCount != b.trackCount { return a.trackCount > b.trackCount }
            return a.name < b.name
        }
    }

    private static func computeTimings(totalMinutes: Int, now: Date, calendar: Calendar) -> [TimingOption] {
        var out: [TimingOption] = [
            TimingOption(label: "45 min", phrase: "45 minutes", kind: .duration(minutes: 45)),
            TimingOption(label: "1 hour", phrase: "1 hour", kind: .duration(minutes: 60)),
            TimingOption(label: "90 min", phrase: "90 minutes", kind: .duration(minutes: 90)),
            TimingOption(label: "2 hours", phrase: "2 hours", kind: .duration(minutes: 120))
        ]
        if totalMinutes >= 150 {
            out.append(TimingOption(label: "3 hours", phrase: "3 hours", kind: .duration(minutes: 180)))
        }
        let hour = calendar.component(.hour, from: now)
        if hour >= 18 && hour <= 22 {
            out.append(TimingOption(label: "until 23:00", phrase: "until 23:00", kind: .deadline(phrase: "until 23:00")))
        }
        out.append(TimingOption(label: "until midnight", phrase: "until midnight", kind: .deadline(phrase: "until midnight")))
        if hour >= 21 || hour < 1 {
            out.append(TimingOption(label: "until 01:00", phrase: "until 01:00", kind: .deadline(phrase: "until 01:00")))
        }
        return out
    }

    private static func computeVocals(pool: [Asset]) -> [VocalStat] {
        let female = pool.filter { $0.current?.vocalGender == "female" && $0.current?.vocalClass != "instrumental" }.count
        let male = pool.filter { $0.current?.vocalGender == "male" && $0.current?.vocalClass != "instrumental" }.count
        let inst = pool.filter { $0.current?.vocalClass == "instrumental" || ($0.current?.vocalPct ?? 1) < 0.12 }.count
        let vocal = pool.filter { $0.current?.vocalClass == "vocal" }.count
        var out: [VocalStat] = []
        if female >= 2 { out.append(.init(option: .femaleOnly, count: female)) }
        if male >= 2 { out.append(.init(option: .maleOnly, count: male)) }
        if inst >= 2 { out.append(.init(option: .instrumentalOnly, count: inst)); out.append(.init(option: .preferInstrumental, count: inst)) }
        else if pool.isEmpty { out.append(.init(option: .preferInstrumental, count: 0)) }
        if vocal >= 3 { out.append(.init(option: .vocalOnly, count: vocal)) }
        return out
    }

    private static func computeAvoids(styles: [StyleStat]) -> [String] {
        let distinct = styles.map(\.name).filter { !Genre.genericStyles.contains($0) }
        let priority = ["rap", "hip hop", "meditative", "meditation", "metal", "country", "pop folk"]
        let presentPriority = priority.filter { p in distinct.contains(p) }
        let others = distinct.filter { !presentPriority.contains($0) }
        return Array((presentPriority + others).prefix(5))
    }

    /// Derives Quality & feel filter chips dynamically from the active pool's actual top-third distribution
    /// (rounded to clean steps: 0.5 for Score, 5% for percentages), stepping down if needed so every chip matches ≥ 2 tracks.
    private static func computeMetricChips(pool: [Asset]) -> [MetricChip] {
        func count(_ f: MetricFilter) -> Int {
            pool.filter { f.matches(measures: $0.current, combinedScore: $0.combinedScore) }.count
        }
        func topChip(_ values: [Double], step: Double, minVal: Double, maxVal: Double, field: MetricFilter.Field) -> MetricChip? {
            guard values.count >= 4 else { return nil }
            let sorted = values.sorted()
            let raw = sorted[Int(Double(sorted.count - 1) * 0.70)]
            var thr = min(max((raw / step).rounded(.down) * step, minVal), maxVal)
            while thr >= minVal {
                let f = MetricFilter(field: field, op: .gt, value: thr, band: nil)
                let c = count(f)
                if c >= 2 { return MetricChip(filter: f, count: c) }
                thr -= step
            }
            return nil
        }
        var out: [MetricChip] = []
        if let chip = topChip(pool.compactMap(\.combinedScore), step: 0.5, minVal: 5.0, maxVal: 9.5, field: .score) {
            out.append(chip)
        }
        let danceHigh = MetricFilter(field: .danceability, op: .band, value: nil, band: "high")
        let dc = count(danceHigh); if dc >= 2 { out.append(.init(filter: danceHigh, count: dc)) }
        if let chip = topChip(pool.compactMap { $0.current?.approachability.map { $0 * 100 } }, step: 5, minVal: 60, maxVal: 95, field: .approachability) {
            out.append(chip)
        }
        if let chip = topChip(pool.compactMap { $0.current?.engagement.map { $0 * 100 } }, step: 5, minVal: 55, maxVal: 90, field: .engagement) {
            out.append(chip)
        }
        return out
    }

    private static func buildIdeas(from summary: PoolSummary) -> [Idea] {
        let styles = summary.styles
        guard !styles.isEmpty else { return [] }
        let byEnergy = styles.sorted { $0.meanEnergy < $1.meanEnergy }
        let opener = byEnergy.first!
        let closer = byEnergy.last!
        let mid = styles.first { $0.name != opener.name && $0.name != closer.name } ?? closer
        let oneHour = summary.timingOptions.first { $0.label == "1 hour" } ?? summary.timingOptions.first
        let ninety = summary.timingOptions.first { $0.label == "90 min" } ?? oneHour
        let midnight = summary.timingOptions.first { $0.label == "until midnight" } ?? oneHour
        let clash = summary.avoidCandidates.first { $0 != opener.name && $0 != closer.name && $0 != mid.name }

        var ideas: [Idea] = []
        // 1. Progressive journey from lower-energy opener into higher-energy peak style in the pool.
        if opener.name != closer.name {
            let openMood = opener.topMood ?? summary.moods.first?.name
            var d1 = Draft(timing: oneHour, styles: [opener.name, closer.name], styleFlow: .journey,
                           moods: openMood.map { [$0] } ?? [], arc: .slowBuild, transition: .smooth,
                           avoid: clash.map { [$0] } ?? [])
            if summary.totalMinutes > 0 && summary.totalMinutes < 55 { d1.allowRepeats = true }
            ideas.append(Idea(label: "1 hr · \(openMood.map { "\($0) " } ?? "")\(opener.name) → \(closer.name)", draft: d1))
        }
        // 2. 90-minute 3-stage club/party arc across the pool's strongest styles.
        let stageList = Array(NSOrderedSet(array: [opener.name, mid.name, closer.name]).compactMap { $0 as? String })
        var d2 = Draft(timing: ninety, styles: stageList, styleFlow: .journey,
                       moods: closer.topMood.map { [$0] } ?? [], arc: .warmPeakCool, transition: .club,
                       avoid: clash.map { [$0] } ?? [])
        if summary.totalMinutes > 0 && summary.totalMinutes < 85 { d2.allowRepeats = true }
        ideas.append(Idea(label: "90 min · \(stageList.joined(separator: " → ")) arc", draft: d2))

        // 3. Vocal or instrumental showcase based on what the pool actually contains.
        if let vOpt = summary.vocalOptions.first(where: { $0.option == .femaleOnly || $0.option == .instrumentalOnly })?.option {
            let lead = styles[0]
            let second = styles.dropFirst().first { $0.name != lead.name }
            let pair = [lead.name] + (second.map { [$0.name] } ?? [])
            let avoidList: [String] = if let clash, !pair.contains(clash) { [clash] } else { [] }
            let d3 = Draft(timing: oneHour, styles: pair, styleFlow: .blend,
                           moods: lead.topMood.map { [$0] } ?? [], vocal: vOpt, transition: .smooth,
                           avoid: avoidList)
            ideas.append(Idea(label: "1 hr · \(pair.joined(separator: " & ")) · \(vOpt.label)", draft: d3))
        }

        // 4. Late-night wind-down until midnight ending on the pool's calmest style.
        let windStyles = closer.name != opener.name ? [mid.name, opener.name] : [opener.name]
        let instPref = summary.vocalOptions.contains { $0.option == .preferInstrumental } ? VocalOption.preferInstrumental : nil
        let d4 = Draft(timing: midnight, styles: windStyles, styleFlow: .journey,
                       moods: summary.moods.contains { $0.name == "dreamy" } ? ["dreamy"] : (opener.topMood.map { [$0] } ?? []),
                       arc: .windDown, vocal: instPref, transition: .smooth)
        ideas.append(Idea(label: "Until midnight · \(windStyles.joined(separator: " → ")) wind-down", draft: d4))
        return ideas
    }
}
