import Foundation

var failures = 0
func check(_ cond: Bool, _ msg: String) {
    if !cond { print("FAIL:", msg); failures += 1 }
}

// 1. CamelotKey Hamiltonian cycles: zero harmonic clashes across all 24 steps + wrap-around.
for order in CamelotKey.CycleOrder.allCases {
    let seq = CamelotKey.orderedCodes(order)
    check(seq.count == 24, "\(order) has 24 keys")
    for i in 0..<24 {
        let a = seq[i], b = seq[(i + 1) % 24]
        let d = CamelotKey.distance(a, b)
        check(d == 1, "\(order) step \(a) -> \(b) has distance \(String(describing: d)), expected 1")
    }
}
// Verify Transitions.camelotDistance matches CamelotKey.distance on all 24x24 pairs.
for a in CamelotKey.allCodes {
    for b in CamelotKey.allCodes {
        check(Transitions.camelotDistance(a, b) == CamelotKey.distance(a, b), "distance parity \(a)/\(b)")
    }
}
check(CamelotKey.neighbours(of: "7A") == ["7A", "6A", "8A", "7B"], "7A neighbours")
check(CamelotKey.neighbours(of: "12B") == ["12B", "11B", "1B", "12A"], "12B wrap neighbours")

// Fixture helper
func makeAsset(name: String, bpm: Double? = nil, energy: Double? = nil, camelot: String? = nil,
               keyConfident: Bool = true, userKey: UserKey? = nil, artist: String = "",
               album: String = "", track: String = "", available: Bool = true,
               analysed: Bool = true) -> Asset {
    let rev = "rev-\(name)"
    var tags: [String: String] = [:]
    if !artist.isEmpty { tags["artist"] = artist }
    if !album.isEmpty { tags["album"] = album }
    if !track.isEmpty { tags["track number"] = track }
    let tech = Tech(codec: "MP3", formatID: ".mp3", bitrateKbps: 320, frames: 48000 * 180,
                    tags: tags, userKey: userKey)
    var measures: Measures? = nil
    if analysed {
        var m = Measures()
        m.revision = rev
        m.version = Measures.minimumVersion
        m.bpm = bpm
        m.bpmConfidence = 0.9
        m.beatStability = 0.95
        m.beatCount = 300
        if let camelot {
            m.key = "A"
            m.scale = camelot.hasSuffix("A") ? "minor" : "major"
            m.camelot = camelot
        }
        m.keyCorrelation = keyConfident ? 0.85 : 0.2
        m.tonalProb = keyConfident ? 0.9 : 0.2
        m.keyConfident = keyConfident
        m.energy = energy
        measures = m
    }
    let loc = Location(path: "/tmp/\(name).mp3", bookmark: nil, size: 1000, modified: Date(),
                       created: Date(), available: available)
    return Asset(id: UUID(), audioRevision: rev, name: "\(name).mp3", duration: 180,
                 sampleRate: 48000, channels: 2, locations: [loc], tech: tech, measures: measures)
}

// 2. Tempo lane boundary: 75 * 1.06^8 ≈ 119.5386 -> 119.50 in lane 7, 119.60 in lane 8.
let tempoA = makeAsset(name: "t1", bpm: 119.50, energy: 0.5, camelot: "7A")
let tempoB = makeAsset(name: "t2", bpm: 119.60, energy: 0.5, camelot: "7A")
let tempoGrouping = BuiltinGroupings.all.first { $0.name == "Tempo Lanes → Harmonic" }!
let tempoSecs = GroupBucketer.sections(assets: [tempoA, tempoB], grouping: tempoGrouping)
check(tempoSecs.count == 2, "119.50 and 119.60 split across lane boundary (got \(tempoSecs.count))")
check(tempoSecs[0].header.id == "0::bpm7" && tempoSecs[1].header.id == "0::bpm8",
      "expected bpm7 and bpm8, got \(tempoSecs.map(\.header.id))")

// 3. Uncertain key isolated, userKey overrides measured key, missing goes to "— No value".
let kConfident = makeAsset(name: "k1", bpm: 124, energy: 0.5, camelot: "1A", keyConfident: true)
let kUncertain = makeAsset(name: "k2", bpm: 124, energy: 0.5, camelot: "1A", keyConfident: false)
let kUserOverride = makeAsset(name: "k3", bpm: 124, energy: 0.5, camelot: "1A", keyConfident: false,
                              userKey: UserKey(tonic: "A", minor: true)) // 8A
let kMissing = makeAsset(name: "k4", bpm: 124, energy: 0.5, camelot: nil, keyConfident: false)
let exactGrouping = BuiltinGroupings.all.first { $0.name == "Exact Camelot Key" }!
let keySecs = GroupBucketer.sections(assets: [kConfident, kUncertain, kUserOverride, kMissing], grouping: exactGrouping)
check(keySecs.map(\.header.title) == ["1A", "8A", GroupBucketer.uncertainKeyTitle, GroupBucketer.missingTitle],
      "exact key sections order: \(keySecs.map(\.header.title))")

// Neighbours helper returns only eligible tracks in 7A/6A/8A/7B.
let k7A = makeAsset(name: "n7a", bpm: 124, energy: 0.5, camelot: "7A")
let k8A = makeAsset(name: "n8a", bpm: 124, energy: 0.5, camelot: "8A")
let k3B = makeAsset(name: "n3b", bpm: 124, energy: 0.5, camelot: "3B")
let k7BUnavail = makeAsset(name: "n7b", bpm: 124, energy: 0.5, camelot: "7B", available: false)
let nbrSecs = GroupBucketer.sections(assets: [k7A, k8A, k3B, k7BUnavail], grouping: exactGrouping)
let nbrAssets = GroupBucketer.neighbourAssets(for: "7A", in: nbrSecs)
check(Set(nbrAssets.map(\.name)) == ["n7a.mp3", "n8a.mp3"], "neighbour assets filtered to compatible & ready")

// 4. Serpentine Wave sub-sort inside Harmonic Quadrants (U-Turn):
// Rank 1 (1A) sorts Energy ascending; Rank 2 (2A) sorts Energy descending.
let w1Low = makeAsset(name: "1a-low", bpm: 124, energy: 0.2, camelot: "1A")
let w1High = makeAsset(name: "1a-high", bpm: 124, energy: 0.9, camelot: "1A")
let w2Low = makeAsset(name: "2a-low", bpm: 124, energy: 0.2, camelot: "2A")
let w2High = makeAsset(name: "2a-high", bpm: 124, energy: 0.9, camelot: "2A")
let quadGrouping = BuiltinGroupings.all.first { $0.name == "Harmonic Quadrants (U-Turn)" }!
let quadSecs = GroupBucketer.sections(assets: [w1High, w1Low, w2Low, w2High], grouping: quadGrouping)
check(quadSecs.count == 1 && quadSecs[0].header.title == "Minor 1A–6A", "all in Minor 1A-6A")
check(quadSecs[0].tracks.map(\.name) == ["1a-low.mp3", "1a-high.mp3", "2a-high.mp3", "2a-low.mp3"],
      "wave serpentine order: \(quadSecs[0].tracks.map(\.name))")

// 5. Library-relative tiers adapt to the tracks in scope.
let lowScope = [0.10, 0.12, 0.14, 0.16, 0.18, 0.20].enumerated().map {
    makeAsset(name: "e\($0.offset)", bpm: 120, energy: $0.element, camelot: "8A")
}
let energyGrouping = BuiltinGroupings.all.first { $0.name == "Energy → Harmonic" }!
let energySecs = GroupBucketer.sections(assets: lowScope, grouping: energyGrouping)
check(energySecs.map(\.header.title) == ["Warm-up", "Groove", "Peak"],
      "library-relative tiers span all 3 buckets even when raw energies are all <= 0.20")

// 6. 2-level nesting (Artist / Album) & eligible count skips unavailable/unanalysed.
let a1 = makeAsset(name: "a1", artist: "Daft", album: "Discovery", track: "2")
let a2 = makeAsset(name: "a2", artist: "Daft", album: "Discovery", track: "1", analysed: false)
let a3 = makeAsset(name: "a3", artist: "Daft", album: "Homework", track: "1")
let artistAlbum = BuiltinGroupings.all.first { $0.name == "Artist / Album" }!
let nested = GroupBucketer.sections(assets: [a1, a2, a3], grouping: artistAlbum)
check(nested.count == 1 && nested[0].children.count == 2, "Artist / Album nested children")
check(nested[0].header.trackCount == 3 && nested[0].header.eligibleCount == 2, "parent header counts")
check(nested[0].children[0].tracks.map(\.name) == ["a2.mp3", "a1.mp3"], "sorted by track number inside album")

// 7. Store v6 schema migration, round-trip, and future-version refusal.
let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("mpr-grouping-test-\(UUID().uuidString)")
defer { try? FileManager.default.removeItem(at: tmpDir) }
let store = try Store(directory: tmpDir)
check(try store.db.userVersion == Store.schemaVersion && Store.schemaVersion == 6, "schema v6")
let custom = Grouping(id: UUID(), name: "Late Night", level1: GroupLevel(field: "energy", bucketing: .libraryTiers(labels: ["Low", "High"])),
                      sort: GroupSort(primaryField: "camelotZipper", primaryDirection: .ascending))
let encoded = try JSONEncoder().encode(custom)
try store.saveGrouping(id: custom.id, name: custom.name, version: custom.version, json: encoded)
let futureID = UUID()
try store.saveGrouping(id: futureID, name: "Future", version: 99, json: Data("{}".utf8))
let loaded = try store.loadGroupings()
check(loaded.count == 2, "store loaded both rows")
let valid = loaded.compactMap { row -> Grouping? in
    guard row.version <= Grouping.currentVersion,
          let g = try? JSONDecoder().decode(Grouping.self, from: row.json),
          g.version <= Grouping.currentVersion else { return nil }
    return g
}
check(valid == [custom], "valid grouping round-tripped and future version rejected safely")
try store.deleteGrouping(custom.id)
check(try store.loadGroupings().count == 1, "deleteGrouping removes row")

// 8. Performance check on 10,000 fixture assets.
let codes = CamelotKey.allCodes
let tenK: [Asset] = (0..<10_000).map { i in
    makeAsset(name: "trk\(i)", bpm: 80 + Double(i % 65), energy: Double(i % 100) / 100.0, camelot: codes[i % 24])
}
let t0 = CFAbsoluteTimeGetCurrent()
let perfSecs = GroupBucketer.sections(assets: tenK, grouping: quadGrouping)
let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
check(perfSecs.count == 4 && perfSecs.reduce(0) { $0 + $1.tracks.count } == 10_000, "10k assets grouped")
print(String(format: "Grouping 10,000 assets (Harmonic Quadrants + Wave): %.1f ms", elapsedMs))

if failures > 0 { exit(1) }
print("GroupingTests: ALL PASSED")
