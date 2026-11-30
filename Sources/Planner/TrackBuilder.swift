import Foundation

/// Builds the planner's input from an Asset, its analysis detail and the user's overrides.
/// Anything not measured stays nil/empty. Overrides win over measurements.
enum TrackBuilder {
    struct Overrides: Sendable {
        var cues: CueSet?
        var energyScale: Double?          // user correction multiplier for the energy series
        var banned = false
        var familyID: String?
        var bpm: Double?                  // user-confirmed tempo makes the grid trusted
        var vibe: [String: Double] = [:]
    }

    static func overrides(from rows: [UserOverride], revision: String) -> Overrides {
        var o = Overrides()
        for x in rows where !(x.stale && x.revision != revision) {
            switch x.field {
            case "cues": o.cues = try? JSONDecoder().decode(CueSet.self, from: Data(x.value.utf8))
            case "energyScale": o.energyScale = Double(x.value)
            case "banned": o.banned = x.value == "1"
            case "bpm": o.bpm = Double(x.value)
            case "family": o.familyID = x.value
            default: if x.field.hasPrefix("vibe.") { o.vibe[String(x.field.dropFirst(5))] = Double(x.value) }
            }
        }
        return o
    }

    static func build(asset a: Asset, detail: AnalysisDetail?, overrides o: Overrides = .init(), family: String? = nil, tags: [AssetTag] = []) -> PlanningTrack? {
        guard let path = a.playablePath, a.duration > 0 else { return nil }
        let sr = Int(a.sampleRate)
        var t = PlanningTrack(id: a.id, revision: a.audioRevision, name: a.name, path: path, sampleRate: sr,
                              frames: detail?.frames ?? Int64(a.duration * a.sampleRate))
        t.familyID = o.familyID ?? family
        t.banned = o.banned
        t.qualityScore = a.combinedScore
        (t.genreStrong, t.genreWeak) = Genre.evidence(tags: a.tech?.tags ?? [:])
        if let m = a.current, a.hasPlanningAnalysis {
            t.measures = m
            t.vibe = m.vibe ?? [:]
            // Supplement genre evidence from analyzeR's EffNet style, genre and MTT tags when file tags carry no explicit genre.
            if t.genreStrong.isEmpty {
                var inferred: [String] = [m.primaryGenre, m.primaryStyle].compactMap { $0 }.filter { !$0.isEmpty }
                let styleTags = tags.filter { $0.facet == "style" || $0.facet == "genre" || $0.facet == "mtt" }.sorted { $0.rank < $1.rank }
                for tag in styleTags.prefix(6) { inferred.append(tag.tag) }
                let merged = inferred.map { Genre.normalise($0) }.filter { !$0.isEmpty }
                if !merged.isEmpty {
                    var seen = Set<String>()
                    let unique = merged.filter { seen.insert($0).inserted }.joined(separator: " ")
                    t.genreWeak = t.genreWeak.isEmpty ? unique : "\(t.genreWeak) \(unique)"
                }
            }
        }
        // A tempo the listener confirmed replaces the measured one and is trusted.
        if let bpm = o.bpm {
            t.measures.bpm = bpm
            t.measures.bpmConfident = true
        }
        if let key = a.tech?.userKey, let camelot = key.camelot {
            t.measures.camelot = camelot
            t.keyConfirmed = true
        }
        for (k, v) in o.vibe { t.vibe[k] = v }
        if let d = detail {
            t.beatFrames = d.beatFrames.map(Int64.init)
            t.downbeatFrames = (d.downbeatFrames ?? []).map(Int64.init)
            t.energyHop = d.series.hopSeconds
            let k = o.energyScale ?? 1
            t.energySeries = d.series.energy.map { min(max($0 * k, 0), 1) }
            t.vocalSeries = d.vocalSeries ?? []
            t.sections = d.sections ?? []
            t.entryCues = d.entryCues ?? []
            t.exitCues = d.exitCues ?? []
        }
        if let c = o.cues, c.isValid { t.userCues = c }
        return t
    }
}
