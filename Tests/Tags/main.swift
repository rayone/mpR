import Foundation
setvbuf(stdout, nil, _IOLBF, 0)
var failures = 0
func check(_ c: Bool, _ m: String, line: Int = #line) { if !c { print("  FAIL (line \(line)): \(m)"); failures += 1 } else { print("  ok: \(m)") } }
setenv("MPR_RUNTIME", ProcessInfo.processInfo.environment["MPR_RUNTIME"] ?? (ProcessInfo.processInfo.environment["MPR_ROOT"] ?? FileManager.default.currentDirectoryPath) + "/worker/runtime", 1)
let fm = FileManager.default
let dir = fm.temporaryDirectory.appendingPathComponent("mpr-tags-\(UUID().uuidString)")
try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: dir); chmod(dir.appendingPathComponent("ro.mp3").path, 0o644) }
let frame = Data([0xFF, 0xFB, 0x90, 0x64]) + Data(count: 413)
func make(_ n: String) -> URL { let u = dir.appendingPathComponent(n); try! Data((0..<200).flatMap { _ in frame }).write(to: u); return u }
func rev(_ u: URL) -> String { try! Indexer.audioRevision(of: u, size: Int64(try! Data(contentsOf: u).count)) }

let store = try! Store(directory: dir.appendingPathComponent("db"))
let svc = TagService(store: store)
let a = make("a.mp3"), ro = make("ro.mp3")
let ra = rev(a), rro = rev(ro)
var m = Measures(); m.bpm = 123; m.bpmConfidence = 1; m.key = "D"; m.scale = "minor"; m.keyCorrelation = 0.8; m.keyMarginFar = 0.2; m.keyConfident = true; m.energy = 0.54; m.version = 4; m.vibe = ["dark": 0.8]
let f = TagService.fields(for: m, tags: [AssetTag(facet: "mood", tag: "dark", score: 0.8, rank: 1, source: "auto")])
check(f["bpm"] == "123" && f["key"] == "Dm" && f["mood"] == "dark", "portable fields from confident measures: \(f)")
var weak = m; weak.bpmConfidence = 0.2; weak.keyConfident = false
check(TagService.fields(for: weak)["bpm"] == "123" && TagService.fields(for: weak)["key"] == nil, "an unconfident key is not written; tempo still is")

let aid = UUID(), rid = UUID()
try! svc.enqueue(asset: aid, revision: ra, locations: [a.path], fields: f)
try! svc.enqueue(asset: aid, revision: ra, locations: [a.path], fields: f)
check(try! svc.rows([.pending]).count == 1, "duplicate enqueue is idempotent")
let r1 = svc.drain()
check(r1.done == 1 && rev(a) == ra, "write succeeds and the audio payload is unchanged")
let back = try! NativeID3Tagger.readTags(path: a.path)
check(back["TBPM"] == "123" && back["TKEY"] == "Dm" && back["TMOO"] == "dark" && back["TXXX:MPR_ANALYSIS_VERSION"] == "4", "analysis frames persist: \(back.keys.sorted())")
check((try! svc.rows([.done])).count == 1, "row marked done only after verification")

// Rescan queues nothing new: the same fields on the same revision are not re-enqueued.
try! svc.enqueue(asset: aid, revision: ra, locations: [a.path], fields: f)
check(try! svc.rows([.pending]).isEmpty, "rescan queues no repeat write")

// Read-only source: blocked with a reason, analysis untouched, retried when writable.
chmod(ro.path, 0o444)
try! svc.enqueue(asset: rid, revision: rro, locations: [ro.path], fields: f)
let r2 = svc.drain()
let blocked = try! svc.rows([.blocked])
check(r2.blocked == 1 && blocked.first?.reason?.contains("read-only") == true, "read-only source blocks with a reason: \(blocked.first?.reason ?? "nil")")
chmod(ro.path, 0o644)
let r3 = svc.retryBlocked()
check(r3.done == 1 && (try! svc.rows([.blocked])).isEmpty, "retry succeeds once the file is writable")

// Audio changed since analysis: the write is refused as stale and the file is not touched.
let c = make("c.mp3"); let rc = rev(c)
try! svc.enqueue(asset: UUID(), revision: rc, locations: [c.path], fields: f)
var d = try! Data(contentsOf: c); d[1000] ^= 0xFF; try! d.write(to: c)
let before = try! Data(contentsOf: c)
let r4 = svc.drain()
check(r4.stale == 1 && (try! Data(contentsOf: c)) == before, "stale revision is refused and the file is untouched")

// Missing source: pending work survives as blocked, nothing lost.
let gone = make("gone.mp3"); let rg = rev(gone)
try! svc.enqueue(asset: UUID(), revision: rg, locations: [gone.path], fields: f)
try! fm.removeItem(at: gone)
check(svc.drain().blocked == 1 && (try! svc.rows([.blocked])).first?.reason?.contains("offline") == true, "offline source blocks, row kept for retry")

// Overrides: survive reanalysis; time-based ones are flagged when the audio changes.
let asset = UUID()
try! store.upsert(Asset(id: asset, audioRevision: "r1", name: "o", duration: 1, sampleRate: 48000, channels: 2, locations: []))
try! store.setOverride(asset: asset, field: "cues", value: String(decoding: try! JSONEncoder().encode(CueSet(introStart: 1000, introEnd: 2000, locked: true)), as: UTF8.self), revision: "r1")
try! store.setOverride(asset: asset, field: "banned", value: "1", revision: nil)
try! store.setOverride(asset: asset, field: "vibe.dark", value: "0.9", revision: nil)
var o = TrackBuilder.overrides(from: (try? store.overrides(for: asset)) ?? [], revision: "r1")
check(o.cues?.introEnd == 2000 && o.banned && o.vibe["dark"] == 0.9, "overrides resolve for the matching revision")
try! store.flagStaleOverrides(asset: asset, newRevision: "r2")
o = TrackBuilder.overrides(from: (try? store.overrides(for: asset)) ?? [], revision: "r2")
check(o.cues == nil && o.banned && o.vibe["dark"] == 0.9, "audio change drops stale time-based cues but keeps bans and vibe")
check((try! store.overrides(for: asset)).first { $0.field == "cues" }?.stale == true, "stale cue is kept and flagged for review, not deleted")

// MARK: The listener's rating (POPM). Every result is read back with a separate mutagen process, not the code that wrote it.
let runtimeRoot = ProcessInfo.processInfo.environment["MPR_RUNTIME"] ?? FileManager.default.currentDirectoryPath + "/worker/runtime"
if fm.isExecutableFile(atPath: runtimeRoot + "/python/bin/python3") {
    func python(_ script: String, _ args: [String]) -> [String: Any] {
        let scriptURL = dir.appendingPathComponent("rt-\(UUID().uuidString).py")
        try! script.write(to: scriptURL, atomically: true, encoding: .utf8)
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: runtimeRoot + "/python/bin/python3")
        p.arguments = [scriptURL.path] + args
        p.environment = ["PYTHONPATH": runtimeRoot + "/site-packages", "PYTHONNOUSERSITE": "1"]
        p.standardOutput = out
        try! p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? ["error": String(decoding: data, as: UTF8.self)]
    }
    // kind: v23, v24 (full tag set), v22, v1 (a v1-only tag), none. The full sets hold another program's POPM with a play counter,
    // cover art and a SongBench score: everything a rating edit must leave alone.
    let builder = #"""
import sys, json, struct
from mutagen.id3 import ID3, TIT2, TPE1, APIC, POPM, TXXX
kind, path = sys.argv[1], sys.argv[2]
if kind in ("v23", "v24"):
    t = ID3()
    t.add(TIT2(encoding=3, text=["Kept Title"])); t.add(TPE1(encoding=3, text=["Kept Artist"]))
    t.add(APIC(encoding=3, mime="image/png", type=3, desc="cover", data=bytes(range(256)) * 20))
    t.add(TXXX(encoding=3, desc="SB_SCORE_OVERALL", text=["7.5"]))
    t.add(POPM(email="other@app.example", rating=200, count=42))
    t.save(path, v2_version=3 if kind == "v23" else 4)
elif kind == "v22":
    body = b"TT2" + struct.pack(">I", 1 + len(b"Old Title"))[1:] + b"\x00" + b"Old Title"
    n = len(body); syn = bytes([(n >> 21) & 0x7f, (n >> 14) & 0x7f, (n >> 7) & 0x7f, n & 0x7f])
    data = open(path, "rb").read(); open(path, "wb").write(b"ID3\x02\x00\x00" + syn + body + data)
elif kind == "v1":
    with open(path, "ab") as f:
        f.write(b"TAG" + b"Old Title".ljust(30, b"\0") + b"Old Artist".ljust(30, b"\0") + bytes(30 + 4 + 30 + 1))
print(json.dumps({"ok": True}))
"""#
    let prober = #"""
import sys, json, hashlib
from mutagen.id3 import ID3, ID3NoHeaderError
try:
    t = ID3(sys.argv[1])
except ID3NoHeaderError:
    print(json.dumps({"none": True})); raise SystemExit
ours = "POPM:rating@mpr.local"
print(json.dumps({
    "version": ".".join(map(str, t.version[:2])),
    "ours": [t[ours].rating, t[ours].count] if ours in t else None,
    "other": {k[5:]: [v.rating, v.count] for k, v in t.items() if k.startswith("POPM:") and k != ours},
    "apic": [hashlib.sha256(v.data).hexdigest() for k, v in t.items() if k.startswith("APIC")],
    "sb": str(t["TXXX:SB_SCORE_OVERALL"].text[0]) if "TXXX:SB_SCORE_OVERALL" in t else None,
    "title": str(t["TIT2"].text[0]) if "TIT2" in t else None,
    "artist": str(t["TPE1"].text[0]) if "TPE1" in t else None}))
"""#
    func fixtureFile(_ name: String, kind: String) -> URL {
        let u = make(name)
        _ = python(builder, [kind, u.path])
        return u
    }
    func probe(_ u: URL) -> [String: Any] { python(prober, [u.path]) }
    func setRating(_ u: URL, _ score: Double?) -> State {
        try! svc.enqueueRating(asset: UUID(), revision: rev(u), locations: [u.path], score: score)
        return svc.drain().done == 1 ? .done : .blocked
    }
    enum State { case done, blocked }
    let table = [1, 26, 52, 77, 103, 128, 153, 179, 204, 230, 255]

    // All eleven scores, on a v2.3 and a v2.4 file, each read back independently with everything else untouched.
    for kind in ["v23", "v24"] {
        let u = fixtureFile("rate-\(kind).mp3", kind: kind)
        let audio = rev(u), first = probe(u)
        var allRight = true, othersKept = true, apicKept = true, versionKept = true, textKept = true, audioKept = true
        for score in 0...10 {
            guard setRating(u, Double(score)) == .done else { allRight = false; continue }
            let now = probe(u)
            allRight = allRight && (now["ours"] as? [Int])?.first == table[score]
            othersKept = othersKept && (now["other"] as? [String: [Int]]) == (first["other"] as? [String: [Int]])
            apicKept = apicKept && (now["apic"] as? [String]) == (first["apic"] as? [String])
            versionKept = versionKept && (now["version"] as? String) == (first["version"] as? String)
            textKept = textKept && now["sb"] as? String == "7.5" && now["title"] as? String == "Kept Title" && now["artist"] as? String == "Kept Artist"
            audioKept = audioKept && rev(u) == audio
        }
        check(allRight, "\(kind): every score 0 to 10 is stored as its POPM byte \(table)")
        check(othersKept, "\(kind): another program's POPM frame keeps its rating and play counter through every edit")
        check(apicKept && textKept, "\(kind): cover art, SongBench score, title and artist are unchanged")
        check(versionKept, "\(kind): the ID3 version stays \(first["version"] ?? "?")")
        check(audioKept, "\(kind): the audio payload is unchanged")
        // NativeID3Tagger's own reader agrees with the independent one for all eleven.
        var readBack = true
        for score in 0...10 {
            _ = setRating(u, Double(score))
            let r = (try? NativeID3Tagger.readRating(path: u.path)) ?? nil
            readBack = readBack && r == Double(score)
        }
        check(readBack, "\(kind): NativeID3Tagger reads back the same score it stored, for all eleven")
        // Unrated -> 0/10 -> 10/10 -> Unrated, ending with no frame of ours and the other program's frame intact.
        _ = setRating(u, nil)
        check(probe(u)["ours"] is NSNull || probe(u)["ours"] == nil, "\(kind): Unrated has no frame of ours")
        _ = setRating(u, 0)
        check((probe(u)["ours"] as? [Int])?.first == 1, "\(kind): 0/10 is stored as byte 1, not as unknown (0)")
        _ = setRating(u, 10)
        check((probe(u)["ours"] as? [Int])?.first == 255, "\(kind): 10/10 is stored as byte 255")
        _ = setRating(u, nil)
        let ended = probe(u)
        check((ended["ours"] == nil || ended["ours"] is NSNull) && (ended["other"] as? [String: [Int]]) == (first["other"] as? [String: [Int]]),
              "\(kind): clearing removes only our frame")
    }

    // Updating our own frame changes its rating byte only: a play counter already in it survives.
    let counted = fixtureFile("counted.mp3", kind: "v23")
    _ = python(#"""
import sys, json
from mutagen.id3 import ID3, POPM
t = ID3(sys.argv[1]); t.add(POPM(email="rating@mpr.local", rating=128, count=9)); t.save(sys.argv[1], v2_version=3)
print(json.dumps({"ok": True}))
"""#, [counted.path])
    _ = setRating(counted, 3)
    check((probe(counted)["ours"] as? [Int]) == [table[3], 9], "an existing frame keeps its play counter (9) when the rating changes to 3 (\(probe(counted)["ours"] ?? "nil"))")

    // Every one of the 101 ratings 0.0, 0.1 ... 10.0: the worker reads back exactly what it stored, and chosen bytes are read by a
    // separate mutagen process. byte = 1 + score * 254 / 10, so 5.4 is byte 138.
    do {
        let u = fixtureFile("tenths.mp3", kind: "v23")
        var allTenths = true, firstBad = ""
        for tenths in 0...100 {
            let score = Double(tenths) / 10
            guard setRating(u, score) == .done,
                  let r = (try? NativeID3Tagger.readRating(path: u.path)) ?? nil,
                  r == score else { allTenths = false; if firstBad.isEmpty { firstBad = "\(score)" }; continue }
        }
        check(allTenths, "all 101 ratings from 0.0 to 10.0 are written and read back exactly (first failure: \(firstBad.isEmpty ? "none" : firstBad))")
        for (score, byte) in [(0.0, 1), (0.1, 4), (5.3, 136), (5.4, 138), (5.5, 141), (9.9, 252), (10.0, 255)] as [(Double, Int)] {
            _ = setRating(u, score)
            check((probe(u)["ours"] as? [Int])?.first == byte, "\(score)/10 is stored as byte \(byte) (independent read: \(probe(u)["ours"] ?? "nil"))")
        }
        let distinct = Set((0...100).map { 1 + ($0 * 254 + 50) / 100 })
        check(distinct.count == 101 && distinct.min() == 1 && distinct.max() == 255, "the 101 ratings use 101 different bytes, all between 1 and 255, never 0 (Unrated)")
    }

    // A rating row queued by 0.2.17 and still waiting used the old key, where "8" meant 8/10. It must be read as a whole score
    // (80 tenths, byte 204), not as 0.8, and must replace nothing else.
    do {
        let u = fixtureFile("legacy-row.mp3", kind: "v23")
        try! store.db.run("INSERT INTO tag_write(asset,path,expected_revision,fields,state,created) VALUES(?,?,?,?,'pending',?)",
                          [.text(UUID().uuidString), .text(u.path), .text(rev(u)), .text("{\"popmRating\":\"8\"}"), .double(Date().timeIntervalSinceReferenceDate)])
        let drained = svc.drain()
        check(drained.done == 1 && (probe(u)["ours"] as? [Int])?.first == 204, "a queued 0.2.17 row {popmRating: 8} writes 8/10 as byte 204, not 0.8 (\(probe(u)["ours"] ?? "nil"))")
        let n = fixtureFile("legacy-none.mp3", kind: "v23")
        _ = setRating(n, 6)
        try! store.db.run("INSERT INTO tag_write(asset,path,expected_revision,fields,state,created) VALUES(?,?,?,?,'pending',?)",
                          [.text(UUID().uuidString), .text(n.path), .text(rev(n)), .text("{\"popmRating\":\"none\"}"), .double(Date().timeIntervalSinceReferenceDate)])
        _ = svc.drain()
        check(probe(n)["ours"] == nil || probe(n)["ours"] is NSNull, "a queued 0.2.17 row {popmRating: none} still clears the rating")
        // A new rating replaces an old-key row still waiting for the same file.
        let r = fixtureFile("legacy-replaced.mp3", kind: "v23")
        try! store.db.run("INSERT INTO tag_write(asset,path,expected_revision,fields,state,created) VALUES(?,?,?,?,'blocked',?)",
                          [.text(UUID().uuidString), .text(r.path), .text(rev(r)), .text("{\"popmRating\":\"2\"}"), .double(Date().timeIntervalSinceReferenceDate)])
        try! svc.enqueueRating(asset: UUID(), revision: rev(r), locations: [r.path], score: 5.4)
        let waitingRows = try! svc.rows([.pending, .blocked]).filter { $0.path == r.path }
        check(waitingRows.count == 1 && waitingRows.first?.fields[TagService.ratingField] == "54", "a new rating replaces an old-key row still waiting (\(waitingRows.map(\.fields)))")
        _ = svc.drain()
        check((probe(r)["ours"] as? [Int])?.first == 138, "and the file ends with 5.4 as byte 138")
    }

    // The two exact ties of the byte formula: 2.5 and 7.5 sit exactly between two bytes (64.5 and 191.5). Whole-tenth integer
    // arithmetic rounds half up, so the bytes do not depend on how a float is represented or on banker's rounding.
    do {
        let u = fixtureFile("ties.mp3", kind: "v23")
        for (score, byte) in [(2.5, 65), (7.5, 192), (5.4, 138)] as [(Double, Int)] {
            _ = setRating(u, score)
            check((probe(u)["ours"] as? [Int])?.first == byte, "\(score)/10 is stored as byte \(byte) (half up) and reads back as \(score)")
            let back = (try? NativeID3Tagger.readRating(path: u.path)) ?? nil
            check(back == score, "\(score)/10 reads back exactly from byte \(byte)")
        }
    }

    // Clearing a file that has no rating performs no write at all.
    let untouched = fixtureFile("untouched.mp3", kind: "v23")
    let stamp = try! fm.attributesOfItem(atPath: untouched.path)[.modificationDate] as! Date
    let bytesBefore = try! Data(contentsOf: untouched)
    Thread.sleep(forTimeInterval: 1.1)
    _ = setRating(untouched, nil)
    check((try! Data(contentsOf: untouched)) == bytesBefore && (try! fm.attributesOfItem(atPath: untouched.path)[.modificationDate] as! Date) == stamp,
          "clearing an already unrated file leaves the file byte for byte and date for date unchanged")

    // Files with no v2.3/v2.4 tag are written as v2.3 on the first rating, keeping what they had.
    for (kind, label) in [("v22", "a v2.2 tag"), ("v1", "a v1-only tag"), ("none", "no tag")] {
        let u = fixtureFile("old-\(kind).mp3", kind: kind)
        let audio = rev(u), first = probe(u)
        _ = setRating(u, 6)
        let now = probe(u)
        check((now["version"] as? String) == "2.3" && (now["ours"] as? [Int])?.first == 153, "\(label): the first rating writes ID3v2.3 with the rating stored")
        check(rev(u) == audio, "\(label): the audio payload is unchanged")
        if kind != "none" {
            check(now["title"] as? String == "Old Title" && first["title"] as? String == "Old Title", "\(label): the existing title survives")
        }
    }

    // The standard-field writer follows the same version rule: v2.3 for a v2.2, a v1-only or an untagged file, keeping what they had.
    for (kind, label) in [("v22", "a v2.2 tag"), ("v1", "a v1-only tag"), ("none", "no tag")] {
        let u = fixtureFile("frames-\(kind).mp3", kind: kind)
        let audio = rev(u), first = probe(u)
        _ = try! NativeID3Tagger.writeFrames(path: u.path, edits: ["album": "New Album", "year": "1999"])
        let now = probe(u)
        let back = (try? NativeID3Tagger.readFrames(path: u.path)) ?? [:]
        check((now["version"] as? String) == "2.3" && back["album"] == "New Album" && back["year"] == "1999", "\(label): the first field edit writes ID3v2.3 with the values stored")
        check(rev(u) == audio, "\(label): the audio payload is unchanged by a field edit")
        if kind != "none" { check(now["title"] as? String == "Old Title" && first["title"] as? String == "Old Title", "\(label): the existing title survives a field edit") }
    }

    // Bad input is refused before any file is opened, and queued rows replace each other rather than being skipped as repeats.
    let refused = fixtureFile("refused.mp3", kind: "v23")
    let refusedBytes = try! Data(contentsOf: refused)
    var rejected = 0
    let badScores: [Double] = [-1, 11, 100, -0.1, 10.1, 5.55]
    for bad in badScores where (try? NativeID3Tagger.writeRating(path: refused.path, score: bad)) == nil { rejected += 1 }
    check(rejected == badScores.count && (try! Data(contentsOf: refused)) == refusedBytes,
          "-1, 11, 100, -0.1, 10.1 and 5.55 are all refused and the file is untouched (\(rejected) of \(badScores.count))")
    let queued = fixtureFile("queued.mp3", kind: "v23"), qrev = rev(queued)
    try! svc.enqueueRating(asset: UUID(), revision: qrev, locations: [queued.path], score: 3)
    try! svc.enqueueRating(asset: UUID(), revision: qrev, locations: [queued.path], score: 8)
    let waiting = try! svc.rows([.pending]).filter { $0.path == queued.path }
    check(waiting.count == 1 && waiting.first?.fields[TagService.ratingField] == "80", "a newer rating replaces the one still waiting for the same file (stored as 80 tenths)")
    _ = svc.drain()
    _ = setRating(queued, 5); _ = setRating(queued, 7); _ = setRating(queued, 5)
    check((probe(queued)["ours"] as? [Int])?.first == 128, "5, then 7, then 5 again writes 5 the second time (not skipped as a repeat)")
    let wavLike = make("not-id3.bin")
    do {
        let untaggedRating = try NativeID3Tagger.readRating(path: wavLike.path)
        check(untaggedRating == nil, "reading the rating of an untagged file answers Unrated and does not fail")
    } catch {
        check(false, "reading the rating of an untagged file threw: \(error)")
    }
} else {
    print("  note: no local runtime Python at \(runtimeRoot); skipping mutagen POPM cross-reader checks")
}

// Non-MP3 paths (like .wav) must never be queued for ID3 tag writes, and any legacy blocked non-MP3 rows are pruned.
    let wavPath = dir.appendingPathComponent("ignored.wav").path
    try! Data([0]).write(to: URL(fileURLWithPath: wavPath))
    try! svc.enqueue(asset: UUID(), revision: "wavrev", locations: [wavPath], fields: ["bpm": "120"])
    let wavRows = try! svc.rows([.pending, .blocked]).filter { $0.path == wavPath }
    check(wavRows.isEmpty, "enqueue skips non-MP3 files instead of queueing blocked tag writes")
    try! store.db.run("INSERT INTO tag_write(asset,path,expected_revision,fields,state,reason,created) VALUES(?,?,?,?,'blocked','Native tag writing supports MP3 files only',?)",
                      [.text(UUID().uuidString), .text(wavPath), .text("wavrev"), .text("{\"bpm\":\"120\"}"), .double(Date().timeIntervalSinceReferenceDate)])
    let lockedMP3 = make("kept-blocked.mp3")
    try! store.db.run("INSERT INTO tag_write(asset,path,expected_revision,fields,state,reason,created) VALUES(?,?,?,?,'blocked','Source is read-only or locked',?)",
                      [.text(UUID().uuidString), .text(lockedMP3.path), .text(rev(lockedMP3)), .text("{\"bpm\":\"120\"}"), .double(Date().timeIntervalSinceReferenceDate)])
    let pruned = svc.pruneUnsupported()
    let remainingBlocked = try! svc.rows([.blocked])
    check(pruned == 1 && !remainingBlocked.contains { $0.path == wavPath } && remainingBlocked.contains { $0.path == lockedMP3.path },
          "pruneUnsupported removes blocked WAV rows while preserving blocked MP3 rows (pruned \(pruned))")
    svc.clearWaiting()
    check((try! svc.rows([.pending, .blocked])).isEmpty, "clearWaiting dismisses remaining waiting/blocked rows")

print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
