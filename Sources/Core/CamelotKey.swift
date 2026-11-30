import Foundation

/// Canonical Camelot wheel arithmetic shared by Library grouping and Planner transitions.
/// Two Hamiltonian-cycle orderings (U-Turn and Zipper) traverse all 24 keys with zero harmonic
/// clashes across every step, including the wrap from rank 24 back to rank 1.
public enum CamelotKey: Sendable {
    public enum CycleOrder: String, Codable, CaseIterable, Sendable {
        /// Mood-split 4-quadrant U-turn: 1A→6A, 7A→12A, 12B→7B, 6B→1B.
        case uTurn
        /// Blended 6-zone zipper: 1A→1B→2B→2A, 3A→3B→4B→4A, …, 11A→11B→12B→12A.
        case zipper
    }

    public struct Parsed: Equatable, Hashable, Sendable {
        public let number: Int      // 1...12
        public let letter: Character // "A" (minor) or "B" (major)
        public var code: String { "\(number)\(letter)" }
    }

    // agent-allow-static-list: closed 24-key Camelot wheel protocol
    public static let allCodes: [String] = (1...12).flatMap { ["\($0)A", "\($0)B"] }

    /// Parses a canonical or lowercase Camelot code such as "7A" or "12b".
    public static func parse(_ raw: String?) -> Parsed? {
        guard let raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespaces).uppercased()
        guard let letter = s.last, letter == "A" || letter == "B",
              let number = Int(s.dropLast()), (1...12).contains(number) else { return nil }
        return Parsed(number: number, letter: letter)
    }

    /// Shortest step count on the Camelot wheel (0 = identical, 1 = compatible ±1 or A↔B).
    public static func distance(_ a: String?, _ b: String?) -> Int? {
        guard let p1 = parse(a), let p2 = parse(b) else { return nil }
        let d = min(abs(p1.number - p2.number), 12 - abs(p1.number - p2.number))
        return d + (p1.letter == p2.letter ? 0 : 1)
    }

    /// The key itself plus its three distance-1 neighbours (±1 on the same ring and relative A↔B).
    public static func neighbours(of code: String) -> Set<String> {
        guard let p = parse(code) else { return [] }
        let prev = p.number == 1 ? 12 : p.number - 1
        let next = p.number == 12 ? 1 : p.number + 1
        let relative: Character = p.letter == "A" ? "B" : "A"
        return [p.code, "\(prev)\(p.letter)", "\(next)\(p.letter)", "\(p.number)\(relative)"]
    }

    /// 1...24 clash-free rank in the chosen Hamiltonian cycle.
    public static func rank(_ raw: String?, order: CycleOrder) -> Int? {
        guard let p = parse(raw) else { return nil }
        switch order {
        case .uTurn:
            // 1A..12A -> 1..12; 12B..1B -> 13..24. Every adjacent boundary (incl. 12A→12B and 1B→1A) has distance 1.
            return p.letter == "A" ? p.number : (25 - p.number)
        case .zipper:
            // Odd numbers go A→B, even numbers go B→A: 1A(1),1B(2),2B(3),2A(4), 3A(5),3B(6),4B(7),4A(8)...
            let odd = p.number % 2 == 1
            let first = (odd && p.letter == "A") || (!odd && p.letter == "B")
            return 2 * p.number - (first ? 1 : 0)
        }
    }

    /// Four mood-split quadrants (1...4) along the U-Turn cycle.
    public static func uTurnQuadrant(_ raw: String?) -> (index: Int, title: String)? {
        guard let p = parse(raw) else { return nil }
        if p.letter == "A" {
            return p.number <= 6 ? (0, "Minor 1A–6A") : (1, "Minor 7A–12A")
        }
        return p.number >= 7 ? (2, "Major 12B–7B") : (3, "Major 6B–1B")
    }

    /// Six blended 4-key zones (0...5) along the Zipper cycle.
    public static func zipperZone(_ raw: String?) -> (index: Int, title: String)? {
        guard let p = parse(raw) else { return nil }
        let idx = (p.number - 1) / 2
        let lo = idx * 2 + 1
        let hi = lo + 1
        return (idx, "Zone \(idx + 1) (\(lo)A–\(hi)A)")
    }

    /// All 24 Camelot codes in clash-free cycle order.
    public static func orderedCodes(_ order: CycleOrder) -> [String] {
        allCodes.sorted { (rank($0, order: order) ?? 99) < (rank($1, order: order) ?? 99) }
    }
}
