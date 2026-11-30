import Foundation

/// Genre evidence for planning. A recording's own tags are the only source: the genre tag, and the leading
/// descriptors of a generator's comment ("English, 90 BPM, Electropop, Dark Pop with Trap influences, ...").
/// A genre named outright is strong evidence; one that is only mentioned ("with Trap influences", or a late
/// production note such as "trap hi-hats") is weak, so a pop song with trap hi-hats is not a trap song.
enum Genre {
    /// The mood descriptors the analysis measures, all 0...1 per recording. `SetSpec.moods` offers exactly these.
    static let descriptors = MoodDescriptor.all
    /// A track at or above this score counts as a match.
    static let matchThreshold = 0.5
    /// Cost added to a non-matching track when matching tracks cannot fill the set on their own.
    static let penalty = 1.2
    /// Leading comment fields that name the style: language, tempo, then the genres. Later fields describe the arrangement.
    static let leadFields = 4

    static func normalise(_ s: String) -> String { s.lowercased().replacingOccurrences(of: "-", with: " ") }

    /// Whole-word match, so "house" does not match "warehouse" and "pop" does not match "popular".
    static func containsWord(_ text: String, _ word: String) -> Bool {
        text.range(of: "\\b" + NSRegularExpression.escapedPattern(for: normalise(word)) + "\\b", options: .regularExpression) != nil
    }

    /// Languages named in the first comment field ("English, 90 BPM, Electropop, ...") are not genres.
    static let languages: Set<String> = ["english", "spanish", "french", "german", "italian", "portuguese", "japanese", "korean", "chinese", "latin", "hindi", "arabic", "russian", "swedish"]

    /// Tag keys that hold an explicit genre: AudioFile's friendly name and the ID3 and MP4 frame ids. Lower case.
    static let genreKeys: Set<String> = ["genre", "tcon", "tco", "©gen"]

    /// The ID3v1 genre list (0...191: the original 80, the Winamp extensions and later additions). ID3v2 TCON frames may hold an
    /// index into it, bare ("18") or in parentheses ("(18)", "(18)Techno").
    static let id3Names: [String] = [
        "Blues", "Classic Rock", "Country", "Dance", "Disco", "Funk", "Grunge", "Hip-Hop", "Jazz", "Metal", "New Age", "Oldies",
        "Other", "Pop", "R&B", "Rap", "Reggae", "Rock", "Techno", "Industrial", "Alternative", "Ska", "Death Metal", "Pranks",
        "Soundtrack", "Euro-Techno", "Ambient", "Trip-Hop", "Vocal", "Jazz+Funk", "Fusion", "Trance", "Classical",
        "Instrumental", "Acid", "House", "Game", "Sound Clip", "Gospel", "Noise", "Alt. Rock", "Bass", "Soul", "Punk", "Space",
        "Meditative", "Instrumental Pop", "Instrumental Rock", "Ethnic", "Gothic", "Darkwave", "Techno-Industrial", "Electronic",
        "Pop-Folk", "Eurodance", "Dream", "Southern Rock", "Comedy", "Cult", "Gangsta Rap", "Top 40", "Christian Rap",
        "Pop/Funk", "Jungle", "Native American", "Cabaret", "New Wave", "Psychedelic", "Rave", "Showtunes", "Trailer", "Lo-Fi",
        "Tribal", "Acid Punk", "Acid Jazz", "Polka", "Retro", "Musical", "Rock & Roll", "Hard Rock", "Folk", "Folk-Rock",
        "National Folk", "Swing", "Fast-Fusion", "Bebop", "Latin", "Revival", "Celtic", "Bluegrass", "Avantgarde", "Gothic Rock",
        "Progressive Rock", "Psychedelic Rock", "Symphonic Rock", "Slow Rock", "Big Band", "Chorus", "Easy Listening",
        "Acoustic", "Humour", "Speech", "Chanson", "Opera", "Chamber Music", "Sonata", "Symphony", "Booty Bass", "Primus",
        "Porn Groove", "Satire", "Slow Jam", "Club", "Tango", "Samba", "Folklore", "Ballad", "Power Ballad", "Rhythmic Soul",
        "Freestyle", "Duet", "Punk Rock", "Drum Solo", "A Cappella", "Euro-House", "Dance Hall", "Goa", "Drum & Bass",
        "Club-House", "Hardcore", "Terror", "Indie", "BritPop", "Afro-Punk", "Polsk Punk", "Beat", "Christian Gangsta Rap",
        "Heavy Metal", "Black Metal", "Crossover", "Contemporary Christian", "Christian Rock", "Merengue", "Salsa",
        "Thrash Metal", "Anime", "JPop", "Synthpop", "Abstract", "Art Rock", "Baroque", "Bhangra", "Big Beat", "Breakbeat",
        "Chillout", "Downtempo", "Dub", "EBM", "Eclectic", "Electro", "Electroclash", "Emo", "Experimental", "Garage", "Global",
        "IDM", "Illbient", "Industro-Goth", "Jam Band", "Krautrock", "Leftfield", "Lounge", "Math Rock", "New Romantic",
        "Nu-Breakz", "Post-Punk", "Post-Rock", "Psytrance", "Shoegaze", "Space Rock", "Trop Rock", "World Music", "Neoclassical",
        "Audiobook", "Audio Theatre", "Neue Deutsche Welle", "Podcast", "Indie Rock", "G-Funk", "Dubstep", "Garage Rock",
        "Psybient"
    ]

    /// Turns a TCON value into genre text. "(18)" and "18" become "Techno"; "(18)Techno" keeps its refinement; the remix and
    /// cover flags "(RX)" and "(CR)" are dropped; plain text passes through. Without this a numeric tag never matches "techno".
    static func decodeID3Genre(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let n = Int(text), id3Names.indices.contains(n) { return id3Names[n] }
        var names: [String] = [], rest = Substring(text)
        while rest.hasPrefix("("), let close = rest.firstIndex(of: ")") {
            let code = rest[rest.index(after: rest.startIndex)..<close]
            if code.hasPrefix("(") { break }                                     // "((" escapes a literal "("
            if let n = Int(code), id3Names.indices.contains(n) { names.append(id3Names[n]) }
            rest = rest[rest.index(after: close)...]
        }
        let tail = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { names.removeAll { $0.caseInsensitiveCompare(tail) == .orderedSame }; names.append(tail) }
        return names.joined(separator: ", ")
    }

    /// The explicit genre values of a tag set, in a fixed order (dictionary order is not stable), numeric codes decoded. A file
    /// often carries the same genre under several keys (the friendly name and the ID3 frame), and a value can itself list
    /// several, separated by commas. Each name is kept once, in first-seen order, and two spellings count as one when they
    /// differ only in case, spaces or hyphens ("Hip Hop", "Hip-Hop", "hiphop"). Other genres stay.
    static func explicitGenres(_ tags: [String: String]) -> [String] {
        let values = tags.filter { genreKeys.contains($0.key.lowercased()) }.sorted { $0.key < $1.key }.map { decodeID3Genre($0.value) }
        var seen = Set<String>(), out: [String] = []
        for value in values {
            for piece in value.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !piece.isEmpty {
                if seen.insert(piece.lowercased().filter { $0.isLetter || $0.isNumber }).inserted { out.append(piece) }
            }
        }
        return out
    }

    static func clean(_ s: String) -> String {
        s.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " .,;:!?\"'()[]"))
    }

    /// A generator's comment starts with the language and then lists style fields: "English, 92 BPM, Electropop, Dark Pop, ..."
    /// or "English, industrial techno / cinematic electronic, baritone male vocal, ...". Any other comment
    /// ("Global Metadata\nBasic Attributes: bpm is 92. key is E, ...") is free text and says nothing reliable about genre.
    static func isStyleComment(_ fields: [String]) -> Bool {
        fields.count >= 2 && languages.contains(clean(fields[0]))
    }

    /// Splits embedded tags into text that names the genre and text that only mentions it.
    static func evidence(tags: [String: String]) -> (strong: String, weak: String) {
        var strong: [String] = explicitGenres(tags), weak: [String] = []
        let fields = (tags["comments"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let styled = isStyleComment(fields)
        for (i, f) in fields.enumerated() {
            if styled, i < leadFields, !f.lowercased().contains("influence") { strong.append(f) } else { weak.append(f) }
        }
        return (normalise(strong.joined(separator: ", ")), normalise(weak.joined(separator: ", ")))
    }

    /// The genre names a recording's tags carry, cleaned and in tag order: the explicit genre tag, then the style words of
    /// the leading comment fields, minus languages, tempos, numbers and "influences" notes. This is the one place that decides
    /// what counts as a genre name, so the autocomplete list, the counts and the genre shown on a row cannot disagree
    /// with what `evidence` (and so `score`) matches.
    static func names(tags: [String: String]) -> [String] {
        var out: [String] = [], seen = Set<String>()
        func add(_ raw: String) {
            for part in raw.split(whereSeparator: { "/;".contains($0) }) {
                let name = clean(String(part))
                guard name.count >= 2, name.count <= 28, !name.contains(where: \.isNumber), !languages.contains(name),
                      !name.contains("influence"), !name.contains("bpm"), seen.insert(name).inserted else { continue }
                out.append(name)
            }
        }
        for value in explicitGenres(tags) { for piece in value.split(separator: ",") { add(String(piece)) } }
        let fields = (tags["comments"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if isStyleComment(fields) { for (i, f) in fields.enumerated() where i < leadFields { add(f) } }
        return out
    }

    /// Words that name a measured descriptor ("moody" is dark, "chill" is calm). `BriefParser` reads the same table.
    static let moodWords: [String: String] = [
        "dark": "dark", "moody": "dark", "gloomy": "dark", "bright": "bright", "warm": "warm", "mellow": "warm",
        "driving": "driving", "propulsive": "driving", "uplifting": "uplifting", "uplift": "uplifting", "euphoric": "uplifting", "happy": "uplifting",
        "calm": "calm", "relaxed": "calm", "chill": "calm", "peaceful": "calm", "energetic": "energetic", "intense": "energetic",
        "ambient": "ambient", "pads": "ambient", "atmospheric": "ambient", "drone": "ambient", "tense": "tense", "dreamy": "dreamy",
        "ethereal": "dreamy", "aggressive": "aggressive", "hard": "aggressive", "trance": "uplifting", "techno": "driving", "dance": "driving"]
    /// Mood words plus the few that only make sense beside a style ("dream" trance, "heavy" metal, "soft" jazz).
    static let styleMoodWords: [String: String] = moodWords.merging(["dream": "dreamy", "heavy": "aggressive", "soft": "calm"]) { a, _ in a }

    /// Splits what the listener typed ("dream trap trance") into the styles the planner knows ("trap", "trance") and the
    /// moods the other words name ("dream" is dreamy). The interpreter often returns one phrase for a whole request, and a
    /// phrase matches no profile and no tag as a whole. A phrase with nothing recognisable is kept as written.
    static func expand(_ genres: [String]) -> (styles: [String], moods: [String: Double]) {
        var styles: [String] = [], moods: [String: Double] = [:]
        let known = profiles.keys.sorted { $0.count > $1.count }          // longest first: "drum and bass" before "bass"
        for phrase in genres {
            var rest = normalise(phrase)
            var found: [String] = []
            for name in known where containsWord(rest, name) {
                found.append(name)
                rest = rest.replacingOccurrences(of: "\\b" + NSRegularExpression.escapedPattern(for: name) + "\\b", with: " ", options: .regularExpression)
            }
            let words = rest.split(whereSeparator: { !$0.isLetter }).map(String.init)
            let said = words.compactMap { styleMoodWords[$0] }
            if found.isEmpty && said.isEmpty { styles.append(normalise(phrase)); continue }
            for n in found where !styles.contains(n) { styles.append(n) }
            for m in said { moods[m, default: 0] += 1 }
        }
        return (styles, moods)
    }

    /// 1 when any requested genre is named outright, 0.4 when only mentioned, 0 otherwise. With `expanding`, a request is read
    /// through `expand` first: a recording tagged "Trap" matches "dream trap trance", and a word that names a mood ("dark" in
    /// styles ["dark", "ambient"]) is a mood, not a genre, so it never matches genre text such as "Dark trap" or "Dark synth R&B".
    /// Avoid does not expand: avoiding "dark pop" must not remove every recording tagged "Pop".
    static func score(_ t: PlanningTrack, _ genres: [String], expanding: Bool = false) -> Double {
        var best = 0.0
        for g in expanding ? expand(genres).styles : genres {
            if containsWord(t.genreStrong, g) { return 1 }
            if containsWord(t.genreWeak, g) { best = 0.4 }
        }
        return best
    }

}

extension Genre {
    /// One line per phase saying how much of the library suits it and on what evidence, so the plan can be explained.
    static func phaseNotes(tracks: [PlanningTrack], ok: [Int], phases: [Phase], fits: [Int: [Double]]) -> [String] {
        phases.enumerated().map { k, ph in
            let span = "Part \(k + 1), \(formatClock(ph.startSeconds)) to \(formatClock(ph.endSeconds))"
            if ph.genres.isEmpty && ph.vibe.isEmpty { return span + ": any style or mood, so only the energy target applies." }
            let fit = ok.map { fits[$0]?[k] ?? 0 }
            let tagged = ph.genres.isEmpty ? 0 : ok.filter { score(tracks[$0], ph.genres, expanding: true) >= 1 }.count
            let good = fit.filter { $0 >= 0.6 }.count
            let label = ph.genres.joined(separator: " / ") + (ph.vibe.isEmpty ? "" : (ph.genres.isEmpty ? "" : " ") + "(" + ph.vibe.keys.sorted().joined(separator: ", ") + ")")
            let evidence = tagged > 0 ? "\(tagged) tagged" : "none tagged, so " + rankedBy(sound: usesSound(tracks: tracks, ok: ok, phase: ph))
            return String(format: "%@: %@. %d of %d recordings suit it (%@).", span, label, good, ok.count, evidence)
        }
    }

    private static func formatClock(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }

    /// How a part without genre tags is ranked, in words a listener can check. The sound model is a research model, so the text
    /// says it estimates.
    static func rankedBy(sound: Bool) -> String {
        sound ? "ranked by how the audio sounds against the words (a research model) and by measured mood" : "ranked by measured mood"
    }

    /// True when at least one eligible recording has a sound score for this phase, so its ranking used how the audio sounds.
    /// Pass the tracks as `Planner.plan` sees them: a query that too few recordings were scored for is dropped before this.
    static func usesSound(tracks: [PlanningTrack], ok: [Int], phase: Phase) -> Bool {
        let queries = soundQueries(genres: phase.genres, vibe: phase.vibe)
        return ok.contains { index in queries.contains { tracks[index].soundScores[$0] != nil } }
    }

    /// A warning for each part that names a style the library cannot fill from its tags. Where no recording names the style, the
    /// part is ranked by estimates (measured mood, and the sound model when it was used), so the listener is told how much of the
    /// part the recordings that do name it can cover, instead of being shown a set that looks like a match.
    static func coverageWarnings(tracks: [PlanningTrack], ok: [Int], phases: [Phase]) -> [String] {
        phases.enumerated().compactMap { k, ph in
            let styles = expand(ph.genres).styles
            guard !styles.isEmpty else { return nil }
            let named = ok.filter { score(tracks[$0], ph.genres, expanding: true) >= 1 }
            let have = named.reduce(0.0) { $0 + Double(tracks[$1].frames) / Double(max(tracks[$1].sampleRate, 1)) }
            let need = ph.endSeconds - ph.startSeconds
            guard have < need else { return nil }
            let what = styles.joined(separator: " / ")
            let how = rankedBy(sound: usesSound(tracks: tracks, ok: ok, phase: ph))
            if named.isEmpty {
                return "Part \(k + 1) asks for \(what), but no recording names it in its genre tag or comment. Its tracks were \(how), which is an estimate and may not be \(what). Tag the files with a Genre to get a real match."
            }
            return "Part \(k + 1) asks for \(what). \(named.count) recording\(named.count == 1 ? "" : "s") name\(named.count == 1 ? "s" : "") it (\(formatClock(have)) of audio) for a \(formatClock(need)) part, so the rest was \(how), which is an estimate."
        }
    }

    /// A warning for each part whose best recording still fits poorly (below `matchThreshold`). Fits are ranks inside the library, so
    /// the planner always fills a part with the closest recordings; this says when "closest" is not close.
    static func weakFitWarnings(ok: [Int], phases: [Phase], fits: [Int: [Double]]) -> [String] {
        phases.enumerated().compactMap { k, ph in
            guard !(ph.genres.isEmpty && ph.vibe.isEmpty) else { return nil }
            let best = ok.map { fits[$0]?[k] ?? 0 }.max() ?? 0
            guard best < matchThreshold else { return nil }
            let words = (ph.genres + ph.vibe.keys.sorted()).joined(separator: " / ")
            return String(format: "Part %d: nothing in the library fits %@ (best fit %.2f); this part is filled with the closest recordings.", k + 1, words, best)
        }
    }

    /// Notes and warnings on how well each part's picks match its words by sound, from the RAW best-window cosines (not the ranks the
    /// planner uses), next to the same figure for the whole library. A set whose picks are no closer than a typical recording has no
    /// real sound match, and the warning says so instead of letting the ranking look like one.
    static func soundSummary(raw: [PlanningTrack], plan: MixPlan, phases: [Phase]) -> (notes: [String], warnings: [String]) {
        let rate = Double(max(plan.outputRateHz, 1))
        let byRevision = Dictionary(raw.map { ($0.revision, $0) }, uniquingKeysWith: { first, _ in first })
        var notes: [String] = [], warnings: [String] = []
        for (index, phase) in phases.enumerated() {
            let queries = soundQueries(genres: phase.genres, vibe: phase.vibe)
            func best(_ track: PlanningTrack) -> Double? { queries.compactMap { track.soundScores[$0] }.max() }
            let library = raw.compactMap(best).sorted()
            guard !queries.isEmpty, library.count >= SoundCalibration.minimumTracks else { continue }
            var seen = Set<String>(), picks: [Double] = []
            for entry in plan.entries {
                let middle = (Double(entry.outputFrames[0]) + Double(entry.outputFrames[1])) / 2 / rate
                guard middle >= phase.startSeconds, middle < phase.endSeconds,
                      let revision = plan.assets.first(where: { $0.id == entry.asset })?.revision,
                      seen.insert(revision).inserted, let value = byRevision[revision].flatMap(best) else { continue }
                picks.append(value)
            }
            guard !picks.isEmpty else { continue }
            let mean = picks.reduce(0, +) / Double(picks.count)
            let median = library[library.count / 2], upperQuarter = library[library.count * 3 / 4]
            let words = queries.joined(separator: "\" or \"")
            let figures = String(format: "the picks' best passages score %.2f on average (highest %.2f); the library's median is %.2f and its top quarter starts at %.2f",
                                 mean, picks.max() ?? mean, median, upperQuarter)
            if mean < upperQuarter {
                warnings.append("Part \(index + 1) sound match for \"\(words)\" is weak: \(figures). The picks are not in the library's top quarter for these words, so this part may have no real match by sound.")
            } else {
                notes.append("Part \(index + 1) sound match for \"\(words)\": \(figures).")
            }
        }
        return (notes, warnings)
    }
}

/// What each genre sounds like in the descriptors the analysis measures (all 0...1 per recording). It is the fallback
/// when recordings carry no genre tag, which is most of them. It is a heuristic table, not a trained genre model.
extension Genre {
    /// Styles too broad to reject electronic subgenres: a recording tagged "trance" or "synthwave" suits "electronic",
    /// whereas a recording tagged "rap", "hip-hop", "rock" or "meditative" still counts as a conflicting genre.
    static let genericStyles: Set<String> = ["electronic", "edm"]

    // agent-allow-static-list: closed taxonomic mapping of ID3/profile electronic subgenres under the umbrella term "electronic"/"edm"
    static let electronicFamily: Set<String> = [
        "electronic", "edm", "trance", "psytrance", "goa", "techno", "euro techno", "house", "euro house", "club house",
        "eurodance", "dance", "club", "rave", "synthwave", "synthpop", "synth pop", "electropop", "electro", "electroclash",
        "idm", "ambient", "dark ambient", "ethereal ambient", "psybient", "illbient", "downtempo", "chillout",
        "dubstep", "drum and bass", "drum & bass", "jungle", "breakbeat", "big beat", "garage", "dub", "ebm", "industrial"
    ]

    // agent-allow-static-list: ID3v1 table entries that are arrangement/vocal descriptors rather than conflicting genres
    private static let nonConflictingID3Descriptors: Set<String> = [
        "other", "vocal", "instrumental", "bass", "space", "dream", "beat", "retro", "duet", "chorus", "a cappella"
    ]

    /// Known specific genre names used to detect when a recording's tags explicitly name a different genre than the one requested.
    static let counterGenres: Set<String> = Set(profiles.keys)
        .union(id3Names.map(normalise))
        .union(["hip hop", "r&b", "reggaeton", "drill", "grime", "garage", "indie rock", "hard rock", "pop folk", "synth pop", "trip hop", "drum & bass", "meditation"])
        .subtracting(genericStyles)
        .subtracting(nonConflictingID3Descriptors)

    static let profiles: [String: [String: Double]] = [
        "trap": ["dark": 1, "aggressive": 0.8, "driving": 0.6, "tense": 0.5],
        "trance": ["uplifting": 1, "driving": 0.8, "energetic": 0.8, "bright": 0.5],
        "techno": ["driving": 1, "dark": 0.7, "tense": 0.5, "energetic": 0.5],
        "house": ["driving": 0.8, "warm": 0.6, "uplifting": 0.5],
        "ambient": ["ambient": 1, "calm": 1, "dreamy": 0.8],
        "downtempo": ["calm": 0.8, "warm": 0.6, "dreamy": 0.4],
        "synthwave": ["dreamy": 0.6, "warm": 0.5, "driving": 0.5, "bright": 0.4],
        "electropop": ["bright": 0.6, "uplifting": 0.5, "warm": 0.4],
        "pop": ["bright": 0.6, "uplifting": 0.5, "warm": 0.4],
        "dubstep": ["aggressive": 1, "dark": 0.7, "energetic": 0.7],
        "drum and bass": ["driving": 1, "energetic": 0.9, "aggressive": 0.5],
        "edm": ["energetic": 1, "uplifting": 0.7, "driving": 0.7],
        "electronic": ["driving": 0.6, "energetic": 0.5],
        "metal": ["aggressive": 0.9, "energetic": 0.8, "tense": 0.4],
        "punk": ["aggressive": 0.8, "energetic": 0.8],
        "rock": ["energetic": 0.7, "aggressive": 0.5, "driving": 0.5],
        "jazz": ["warm": 0.8, "calm": 0.5],
        "blues": ["warm": 0.8, "calm": 0.4],
        "soul": ["warm": 0.9, "uplifting": 0.4],
        "folk": ["warm": 0.8, "calm": 0.6],
        "classical": ["calm": 0.7, "dreamy": 0.6, "warm": 0.4],
        "lo fi": ["calm": 0.8, "warm": 0.8, "dreamy": 0.5],
    ]

    /// Descriptor weights for a phase: the styles' profiles (shared out between the styles that have one) plus words said
    /// about the phase. A free-text style with no profile ("dub techno") adds nothing and does not dilute the others.
    static func profile(_ genres: [String], explicit: [String: Double]) -> [String: Double] {
        var w: [String: Double] = [:]
        let known = genres.filter { profiles[normalise($0)] != nil }
        for g in known { for (k, v) in profiles[normalise(g)] ?? [:] { w[k, default: 0] += v / Double(known.count) } }
        for (k, v) in explicit { w[k, default: 0] += v }
        return w
    }

    /// 0...1: how well a recording suits a phase. A genre named in its tags is 1. Otherwise its measured descriptors
    /// (rank within this library, see `VibeCalibration`) are compared with the phase's profile, and never reach 1.
    static func fit(_ t: PlanningTrack, genres: [String], vibe: [String: Double], soundWeight: Double = Genre.soundWeight) -> Double {
        if genres.isEmpty && vibe.isEmpty { return 1 }      // no style or mood asked for: every track suits this part equally
        let tag = score(t, genres, expanding: true)
        if tag >= 1 { return 1 }
        // A recording whose own tags name a different genre is not a match for this one, whatever its mood scores say. When a
        // broad umbrella ("electronic", "edm") is requested, electronic subgenres (trance, synthwave, house, techno) are accepted
        // while non-electronic genres (rap, hip-hop, rock, meditative, metal) are still rejected.
        let baseWanted = Set(expand(genres).styles.map(normalise) + genres.map(normalise))
        let wanted = baseWanted.isDisjoint(with: genericStyles) ? baseWanted : baseWanted.union(electronicFamily)
        let other = counterGenres.contains { !wanted.contains($0) && containsWord(t.genreStrong, $0) }
        let counter = other && !genres.isEmpty
        // Several styles mean "any of these", so a recording is judged against each style on its own and keeps the best;
        // averaging their profiles would reward a recording that is a little of everything.
        let (styles, said) = expand(genres)
        let explicit = vibe.merging(said) { $0 + $1 }
        let withProfile = styles.filter { profiles[$0] != nil }
        let candidates: [[String: Double]] = withProfile.isEmpty ? [profile([], explicit: explicit)] : withProfile.map { profile([$0], explicit: explicit) }
        // What the recording sounds like against the words (DCLAP trial). The best window counts, so a track that turns into the
        // requested sound for a few minutes still qualifies. Nil means the recording has no vectors, not a poor match.
        let sound = soundQueries(genres: genres, vibe: vibe).compactMap { t.soundScores[$0] }.max()
        guard sound != nil || !t.vibe.isEmpty else { return tag }
        // Shape, not loudness of everything: a recording is compared with the profile after subtracting its own mean
        // descriptor rank, so one that ranks high on every descriptor (metal against an energetic profile) gains nothing
        // from being high everywhere. 0.5 means "no better than its own average".
        let mean = Genre.descriptors.reduce(0.0) { $0 + (t.vibe[$1] ?? 0) } / Double(Genre.descriptors.count)   // an unmeasured descriptor counts as 0
        var best = 0.0
        for w in candidates {
            let total = w.values.reduce(0, +)
            guard total > 0 else { continue }
            let centred = w.reduce(0.0) { $0 + $1.value * ((t.vibe[$1.key] ?? 0) - mean) } / total
            best = max(best, min(max(0.5 + centred, 0), 1))
        }
        let measured: Double
        switch (sound, t.vibe.isEmpty) {
        case let (heard?, true): measured = heard
        case let (heard?, false): measured = soundWeight * heard + (1 - soundWeight) * best
        case (nil, _): measured = best
        }
        let result = max(tag, 0.9 * measured)
        return counter ? min(result, matchThreshold - 0.05) : result
    }

    /// How much of a measured fit comes from the sound vectors when a recording has them; the rest is the mood score. A named
    /// constant so the audition can compare settings. Not tuned: 0.7 is a starting value, to be judged against listening.
    static let soundWeight = 0.7

    /// Splits a phase's requested genres into per-style groups while keeping qualified subgenre phrases ("melodic trap") intact.
    static func styleGroups(_ genres: [String]) -> [[String]] {
        let named = expand(genres).styles.filter { profiles[$0] != nil }
        guard named.count > 1 else { return [genres] }
        let preserved = genres.filter { !expand([$0]).styles.isEmpty }
        return preserved.count == named.count ? preserved.map { [$0] } : named.map { [$0] }
    }

    /// The texts a phase is scored against by sound, one per style when several are asked for ("any of these"), each with
    /// the part's moods in front: "dark techno". Compound style phrases with their own qualifier ("melodic trap") keep their
    /// qualifier instead of having another style's mood prepended. Nil texts are dropped: a phase naming nothing has no query.
    static func soundQueries(genres: [String], vibe: [String: Double]) -> [String] {
        let groups = styleGroups(genres)
        return groups.compactMap { group in
            let style = group.map(normalise)
            let present = Set(style.flatMap { $0.split(separator: " ").map(String.init) })
            let baseStyles = expand(group).styles
            let hasOwnQualifier = style.count == 1 && baseStyles.count == 1 && style[0] != baseStyles[0] && expand(group).moods.isEmpty
            let moods = hasOwnQualifier ? [] : Set(vibe.keys).union(expand(group).moods.keys).filter { !present.contains($0) }.sorted()
            let words = moods + style
            return words.isEmpty ? nil : words.joined(separator: " ")
        }
    }

    /// Every query the planner may ask for these phases, so the scores can be computed once before planning. The planner scores a
    /// phase as a whole and also each style group on its own when it fills the pool, so both forms are listed.
    static func allSoundQueries(phases: [Phase]) -> [String] {
        var queries = Set<String>()
        for phase in phases {
            queries.formUnion(soundQueries(genres: phase.genres, vibe: phase.vibe))
            for group in styleGroups(phase.genres) where !group.isEmpty {
                queries.formUnion(soundQueries(genres: group, vibe: phase.vibe))
            }
        }
        return queries.sorted()
    }
}

/// Replaces each measured descriptor by its rank (0...1) among the recordings being planned. The raw numbers are
/// uncalibrated (a "dark" of 0.65 may be the top of one library and the middle of another), so a phase asking for
/// "dark" means the darkest recordings available, whatever their absolute values. Small sets are left alone.
enum VibeCalibration {
    static let minimumTracks = 12

    static func apply(_ tracks: [PlanningTrack]) -> [PlanningTrack] {
        guard tracks.filter({ !$0.vibe.isEmpty }).count >= minimumTracks else { return tracks }
        var sorted: [String: [Double]] = [:]
        for t in tracks { for (k, v) in t.vibe { sorted[k, default: []].append(v) } }
        for k in Array(sorted.keys) { sorted[k]!.sort() }
        return tracks.map { t in
            guard !t.vibe.isEmpty else { return t }
            var c = t
            c.vibe = t.vibe.reduce(into: [:]) { out, kv in
                guard let all = sorted[kv.key], all.count >= minimumTracks else { out[kv.key] = kv.value; return }
                let below = all.firstIndex { $0 >= kv.value } ?? all.count
                let notAbove = all.firstIndex { $0 > kv.value } ?? all.count
                out[kv.key] = (Double(below) + Double(notAbove - below) / 2) / Double(all.count)
            }
            return c
        }
    }
}

/// Replaces each recording's raw sound score for a query by its rank (0...1) among the recordings being planned. A cosine of 0.40
/// means "close" for one query and "far" for another, so only the order is meaningful, as with `VibeCalibration`. A query that
/// fewer than `minimumTracks` recordings have a score for is dropped: a rank among two or three tracks says nothing.
enum SoundCalibration {
    static let minimumTracks = 8

    static func apply(_ tracks: [PlanningTrack]) -> [PlanningTrack] {
        var raw: [String: [Double]] = [:]
        for track in tracks { for (query, value) in track.soundScores { raw[query, default: []].append(value) } }
        let ranked = raw.filter { $0.value.count >= minimumTracks }.mapValues { $0.sorted() }
        return tracks.map { track in
            guard !track.soundScores.isEmpty else { return track }
            var calibrated = track
            calibrated.soundScores = track.soundScores.reduce(into: [:]) { out, entry in
                guard let all = ranked[entry.key] else { return }
                let below = all.firstIndex { $0 >= entry.value } ?? all.count
                let notAbove = all.firstIndex { $0 > entry.value } ?? all.count
                out[entry.key] = (Double(below) + Double(notAbove - below) / 2) / Double(all.count)
            }
            return calibrated
        }
    }
}
