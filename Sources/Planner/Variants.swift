import Foundation

/// Groups near-identical generations by acoustic fingerprint. A score only GROUPS candidates for
/// review and cooldown; it never merges or removes audio.
enum Variants {
    static func bits(_ hex: String) -> [UInt8] { AudioFingerprint.bits(hex) }

    /// 1 - normalised Hamming distance over the best alignment within +/- `maxShift` frames.
    static func similarity(_ a: String, _ b: String, maxShift: Int = 8) -> Double {
        AudioFingerprint.similarity(a, b, maxShift: maxShift)
    }

    /// Union-find over pairs whose similarity reaches `threshold`. Returns familyID per track id.
    static func families(_ items: [(id: UUID, fingerprint: String?)], names: [UUID: String] = [:], threshold: Double = 0.75) -> [UUID: String] {
        var parent = Array(0..<items.count)
        func find(_ i: Int) -> Int { var r = i; while parent[r] != r { r = parent[r] }; var c = i; while parent[c] != r { let n = parent[c]; parent[c] = r; c = n }; return r }
        let fp = items.map { $0.fingerprint }
        for i in 0..<items.count {
            guard let a = fp[i] else { continue }
            for j in (i + 1)..<max(items.count, i + 1) {
                guard let b = fp[j] else { continue }
                if similarity(a, b) >= threshold { parent[find(j)] = find(i) }
            }
        }
        // "Song 12.1_raw" and "Song 12.1" are one take saved twice, whatever their fingerprints say.
        var byStem: [String: Int] = [:]
        for i in items.indices {
            guard let name = names[items[i].id] else { continue }
            let stem = takeStem(name)
            if let first = byStem[stem] { parent[find(i)] = find(first) } else { byStem[stem] = i }
        }
        var size: [Int: Int] = [:]; for i in items.indices { size[find(i), default: 0] += 1 }
        var out: [UUID: String] = [:]
        for i in items.indices where (size[find(i)] ?? 0) > 1 { out[items[i].id] = "fam-\(items[find(i)].id.uuidString.prefix(8))" }
        return out
    }

    /// "Snowbear 3.0.1_raw" and "Snowbear 3.0.1" are the same take.
    static func takeStem(_ name: String) -> String { AudioFingerprint.takeStem(name) }

    /// A take saved twice carries its tags on one file only. The sibling with no genre evidence of its own takes the other's, so
    /// a request for that genre finds both and the family rule then plays one of them.
    static func shareGenreEvidence(_ tracks: [PlanningTrack]) -> [PlanningTrack] {
        var evidence: [String: (strong: String, weak: String)] = [:]
        for t in tracks where !t.genreStrong.isEmpty { evidence[takeStem(t.name)] = (t.genreStrong, t.genreWeak) }
        return tracks.map { t in
            guard t.genreStrong.isEmpty, let e = evidence[takeStem(t.name)] else { return t }
            var c = t; (c.genreStrong, c.genreWeak) = e
            return c
        }
    }
}

