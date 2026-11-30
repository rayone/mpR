import Foundation

/// A numeric or band constraint on a track measurement (`Score`, `Danceability`, `Approachability`,
/// `Engagement`, `BPM`, `Acoustic`, `Electronic`, `Brightness`), shared by `SetSpec`, `SessionBrief`,
/// `PromptComposer`, and `Planner` so prompt parsing, UI chips, and eligibility stay in lockstep.
struct MetricFilter: Codable, Hashable, Sendable, Identifiable {
    enum Field: String, Codable, Hashable, Sendable, CaseIterable {
        case score
        case danceability
        case approachability
        case engagement
        case bpm
        case acoustic
        case electronic
        case bright

        var displayName: String {
            switch self {
            case .score: "Score"
            case .danceability: "Danceability"
            case .approachability: "Approachability"
            case .engagement: "Engagement"
            case .bpm: "BPM"
            case .acoustic: "Acoustic"
            case .electronic: "Electronic"
            case .bright: "Brightness"
            }
        }

        var isPercent: Bool {
            switch self {
            case .score, .bpm: false
            case .danceability, .approachability, .engagement, .acoustic, .electronic, .bright: true
            }
        }
    }

    enum Op: String, Codable, Hashable, Sendable {
        case gt
        case gte
        case lt
        case lte
        case band
    }

    var field: Field
    var op: Op
    /// Threshold in the field's display unit (`0...10` for `score`, `0...100` for percent fields, BPM for `bpm`).
    var value: Double?
    /// Canonical band (`"low"`, `"mid"`, `"high"`) when `op == .band`.
    var band: String?

    var id: String {
        if op == .band { return "\(field.rawValue):band:\(band ?? "")" }
        return "\(field.rawValue):\(op.rawValue):\(formattedValue)"
    }

    var label: String {
        if op == .band {
            let b = (band == "mid") ? "Medium" : (band ?? "").capitalized
            return "\(field.displayName) \(b)"
        }
        let sym: String = switch op {
        case .gt: ">"
        case .gte: "≥"
        case .lt: "<"
        case .lte: "≤"
        case .band: ""
        }
        return "\(field.displayName) \(sym) \(formattedValue)\(field.isPercent ? "%" : "")"
    }

    var phrase: String {
        if op == .band {
            let b = (band == "mid") ? "medium" : (band ?? "")
            return "\(field.displayName) \(b)"
        }
        let word: String = switch op {
        case .gt: "above"
        case .gte: "at least"
        case .lt: "below"
        case .lte: "at most"
        case .band: ""
        }
        return "\(field.displayName) \(word) \(formattedValue)\(field.isPercent ? "%" : "")"
    }

    private var formattedValue: String {
        guard let value else { return "" }
        if abs(value.rounded() - value) < 1e-6 { return String(Int(value.rounded())) }
        return String(format: "%.1f", value)
    }

    func matches(_ track: PlanningTrack) -> Bool {
        matches(measures: track.measures, combinedScore: track.qualityScore)
    }

    func matches(measures: Measures?, combinedScore: Double?) -> Bool {
        if op == .band { return matchesBand(measures: measures) }
        guard let target = value, let actual = numericValue(measures: measures, combinedScore: combinedScore) else {
            return false
        }
        let eps = 1e-6
        switch op {
        case .gt: return actual > target + eps
        case .gte: return actual >= target - eps
        case .lt: return actual < target - eps
        case .lte: return actual <= target + eps
        case .band: return false
        }
    }

    private func numericValue(measures: Measures?, combinedScore: Double?) -> Double? {
        switch field {
        case .score: return combinedScore
        case .danceability: return (measures?.danceabilityML ?? measures?.danceabilityDFA).map { $0 * 100 }
        case .approachability: return measures?.approachability.map { $0 * 100 }
        case .engagement: return measures?.engagement.map { $0 * 100 }
        case .bpm: return measures?.bpm
        case .acoustic: return measures?.acousticProb.map { $0 * 100 }
        case .electronic: return measures?.electronicProb.map { $0 * 100 }
        case .bright: return measures?.timbreBrightProb.map { $0 * 100 }
        }
    }

    private func matchesBand(measures: Measures?) -> Bool {
        guard let want = band?.lowercased(), !want.isEmpty else { return false }
        if field == .danceability, let stored = measures?.danceBand?.lowercased(), !stored.isEmpty {
            return stored == want
        }
        let prob: Double? = switch field {
        case .danceability: measures?.danceabilityML ?? measures?.danceabilityDFA
        case .approachability: measures?.approachability
        case .engagement: measures?.engagement
        case .acoustic: measures?.acousticProb
        case .electronic: measures?.electronicProb
        case .bright: measures?.timbreBrightProb
        case .score, .bpm: nil
        }
        guard let prob else { return false }
        let (lo, hi): (Double, Double) = (field == .danceability) ? (0.40, 0.65) : (0.45, 0.75)
        let actual = prob < lo ? "low" : (prob >= hi ? "high" : "mid")
        return actual == want
    }
}
