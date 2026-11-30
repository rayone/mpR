import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
var failures = 0
func check(_ ok: Bool, _ message: String, line: Int = #line) {
    if ok { print("  ok: \(message)") } else { print("  FAIL (line \(line)): \(message)"); failures += 1 }
}

let fm = FileManager.default
let root = ProcessInfo.processInfo.environment["MPR_ROOT"] ?? fm.currentDirectoryPath
let runtime = ProcessInfo.processInfo.environment["MPR_RUNTIME"] ?? root + "/worker/runtime"
setenv("MPR_RUNTIME", runtime, 1)
guard fm.isExecutableFile(atPath: runtime + "/python/bin/python3") else { print("SKIP: no bundled Python runtime at \(runtime)"); exit(0) }

let dir = fm.temporaryDirectory.appendingPathComponent("mpr-field-edit-\(UUID().uuidString)")
try fm.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: dir) }

/// Runs a short Python script with the bundled runtime and returns the JSON it prints: a fixture builder and an independent reader.
func python(_ script: String, _ args: [String]) -> [String: Any] {
    let scriptURL = dir.appendingPathComponent("s-\(UUID().uuidString).py")
    try! script.write(to: scriptURL, atomically: true, encoding: .utf8)
    let process = Process(), out = Pipe()
    process.executableURL = URL(fileURLWithPath: runtime + "/python/bin/python3")
    process.arguments = [scriptURL.path] + args
    process.environment = ["PYTHONPATH": runtime + "/site-packages", "PYTHONNOUSERSITE": "1"]
    process.standardOutput = out
    try! process.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? ["error": String(decoding: data, as: UTF8.self)]
}

// A real MP3 holding a title, another program's rating, a SongBench score, lyrics and cover art: everything an edit must leave alone.
let reader = """
import sys, json, hashlib
from mutagen.id3 import ID3
t = ID3(sys.argv[1])
def text(k): return str(t[k].text[0]) if k in t and t[k].text else None
comm = [f for k, f in t.items() if k.startswith("COMM:") and f.desc == ""]
print(json.dumps({
  "version": ".".join(map(str, t.version[:2])),
  "title": text("TIT2"), "artist": text("TPE1"), "album": text("TALB"), "genre": text("TCON"), "track": text("TRCK"),
  "year": text("TDRC") or text("TYER"), "comment": "\\n".join(map(str, comm[0].text)) if comm else None,
  "albumArtist": text("TPE2"),
  "other": [t["POPM:other@app.example"].rating, t["POPM:other@app.example"].count] if "POPM:other@app.example" in t else None,
  "sb": text("TXXX:SB_SCORE_OVERALL"), "bpm": text("TBPM"),
  "cover": [hashlib.sha256(f.data).hexdigest() for k, f in t.items() if k.startswith("APIC")],
  "lyrics": [str(f.text) for k, f in t.items() if k.startswith("USLT")],
  "rating": t["POPM:rating@mpr.local"].rating if "POPM:rating@mpr.local" in t else None}))
"""
func fileState(_ url: URL) -> [String: Any] { python(reader, [url.path]) }

let mp3 = dir.appendingPathComponent("song.mp3")
_ = python("""
import sys, json, numpy as np, soundfile as sf
from mutagen.id3 import ID3, TIT2, TPE2, TBPM, POPM, TXXX, APIC, USLT
t = np.arange(48000 * 3, dtype=np.float32) / 48000
sf.write(sys.argv[1], 0.05 * np.sin(2 * np.pi * 440 * t), 48000, format="MP3", subtype="MPEG_LAYER_III")
tags = ID3()
tags.add(TIT2(encoding=3, text=["Old Title"])); tags.add(TPE2(encoding=3, text=["Album Artist"])); tags.add(TBPM(encoding=3, text=["123"]))
tags.add(POPM(email="other@app.example", rating=200, count=42)); tags.add(TXXX(encoding=3, desc="SB_SCORE_OVERALL", text=["7.5"]))
tags.add(APIC(encoding=3, mime="image/png", type=3, desc="cover", data=bytes(range(256)) * 20)); tags.add(USLT(encoding=3, lang="eng", desc="", text="la la"))
tags.save(sys.argv[1], v2_version=3)
print(json.dumps({"ok": True}))
""", [mp3.path])
let untouchedKeys = ["albumArtist", "other", "sb", "bpm", "cover", "lyrics"]

@MainActor func eventually(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while !condition() { if Date() > end { return false }; try? await Task.sleep(for: .milliseconds(50)) }
    return true
}
func same(_ a: [String: Any], _ b: [String: Any], _ keys: [String]) -> Bool {
    keys.allSatisfy { String(describing: a[$0] ?? "nil") == String(describing: b[$0] ?? "nil") }
}

@MainActor func run() async {
    let storeDir = dir.appendingPathComponent("index")
    let asset = try! Indexer.probe(mp3)
    try! Store(directory: storeDir).upsert(asset)
    let library = LibraryStore(directory: storeDir)
    let id = asset.id, revision = asset.audioRevision
    func current() -> Asset { library.assets.first { $0.id == id }! }
    func edit(_ key: String, _ text: String) -> Bool { library.setField(key, to: text, assetID: id, revision: revision) }
    let start = fileState(mp3)
    check(start["title"] as? String == "Old Title" && start["other"] != nil, "the fixture holds a title, a cover, lyrics, a SongBench score and another program's rating")

    // Each standard field: the library shows it at once and the file holds it, read by a separate mutagen process.
    check(edit("title", "New Title"), "Title is accepted")
    check(ColumnValues.text(current(), "title") == "New Title", "the library shows the new title straight away")
    check(await eventually(20) { fileState(mp3)["title"] as? String == "New Title" }, "the file's title frame holds it")
    for (field, value, key) in [("artist", "Some Artist", "artist"), ("album", "Some Album", "album"), ("genre", "Synthwave", "genre"),
                                ("year", "1999", "year"), ("track", "3/12", "track"), ("comment", "line one\nline two", "comment")] {
        check(edit(field, value), "\(field) is accepted")
        check(await eventually(20) { fileState(mp3)[key] as? String == value }, "the file holds \(field) = \(value.replacingOccurrences(of: "\n", with: "\\n"))")
    }
    let edited = fileState(mp3)
    check(same(edited, start, untouchedKeys), "cover art, lyrics, the album artist, tempo, the SongBench score and the other program's rating (200, played 42 times) are untouched")
    check(edited["version"] as? String == "2.3", "the ID3 version stays 2.3")
    check(try! Indexer.audioRevision(of: mp3, size: try! WrittenFile.stamp(mp3).size) == revision, "the audio payload is unchanged by seven edits")
    check(ColumnValues.text(current(), "year") == "1999" && ColumnValues.text(current(), "track") == "3/12" && ColumnValues.text(current(), "genre") == "Synthwave",
          "the library shows year, track and genre as edited")

    // After a restart: the library and the file agree.
    let reopened = LibraryStore(directory: storeDir).assets.first!
    check(ColumnValues.text(reopened, "title") == "New Title" && ColumnValues.text(reopened, "artist") == "Some Artist" && ColumnValues.text(reopened, "album") == "Some Album",
          "reopening the library still shows the edits")
    let onDisk = try! WrittenFile.stamp(mp3)
    check(await eventually(10) { current().locations[0].size == onDisk.size && current().locations[0].modified == onDisk.modified },
          "the library records the file's new size and date, so the next job does not call it changed")

    // Refused edits: a reason is given, the library keeps its value, nothing is queued and the file is not touched.
    let before = try! Data(contentsOf: mp3)
    let queuedBefore = (try? library.store.db.query("SELECT COUNT(*) FROM tag_write") { $0.int(0) }.first) ?? -1
    check(!edit("year", "99") && library.fieldEditError == "Year must be four digits, like 1999.", "year 99 is refused with a reason (\(library.fieldEditError ?? "none"))")
    check(!edit("track", "three") && library.fieldEditError?.contains("Track") == true, "track 'three' is refused")
    check(!edit("title", "a\nb") && library.fieldEditError == "Title must be one line.", "a title with a line break is refused")
    check(!edit("rating", "10.5") && !edit("rating", "5.55") && library.fieldEditError?.contains("Score") == true, "a score of 10.5 or 5.55 is refused")
    for measured in ["bpm", "key", "mood", "energy", "lufs", "songbench", "sb_melody", "duration", "name"] {
        check(!edit(measured, "1") && library.fieldEditError?.contains("cannot be edited") == true, "\(measured) is refused: measured, not tagged")
    }
    check(!library.setField("title", to: "x", assetID: id, revision: "different audio"), "an edit for a different audio revision is refused")
    check(ColumnValues.text(current(), "title") == "New Title", "the library kept the title through every refusal")
    try? await Task.sleep(for: .seconds(1))
    check((try! Data(contentsOf: mp3)) == before, "the file is byte for byte unchanged after every refused edit")
    check(((try? library.store.db.query("SELECT COUNT(*) FROM tag_write") { $0.int(0) }.first) ?? -2) == queuedBefore, "no write was queued by a refused edit")

    // An unchanged edit writes nothing.
    let stamp = try! fm.attributesOfItem(atPath: mp3.path)[.modificationDate] as! Date
    try? await Task.sleep(for: .seconds(1.1))
    check(edit("title", "New Title") && edit("title", "  New Title  "), "re-entering the same title (even padded) is accepted")
    try? await Task.sleep(for: .seconds(1))
    check((try! fm.attributesOfItem(atPath: mp3.path)[.modificationDate] as! Date) == stamp && (try! Data(contentsOf: mp3)) == before,
          "and rewrites nothing: same bytes, same date")

    // Empty text removes the frame, and only that frame.
    check(edit("album", ""), "an empty Album is accepted")
    check(await eventually(20) { fileState(mp3)["album"] is NSNull || fileState(mp3)["album"] == nil } && ColumnValues.text(current(), "album") == "",
          "the album frame is removed from the file and the cell is empty")
    check(same(fileState(mp3), start, untouchedKeys) && fileState(mp3)["title"] as? String == "New Title", "the other fields and frames remain")

    // The score goes through the rating path: POPM, byte 138 for 5.4. The other program's POPM stays.
    check(edit("rating", "5.4"), "Score 5.4 is accepted")
    check(await eventually(20) { fileState(mp3)["rating"] as? Int == 138 }, "the file holds our rating frame at byte 138")
    check(current().tech?.ratingScore == 5.4 && (fileState(mp3)["other"] as? [Int]) == [200, 42], "the library shows 5.4 and the other program's rating is intact")

    // Two edits of one field, quickly: the newer wins, in the file as in the library.
    _ = edit("artist", "First"); _ = edit("artist", "Second")
    check(await eventually(20) { fileState(mp3)["artist"] as? String == "Second" } && ColumnValues.text(current(), "artist") == "Second", "two quick edits of one field end on the second")

    // A file that is not an MP3 is refused with a reason, its tags untouched; its score can still be set in the library.
    let wav = dir.appendingPathComponent("clip.wav")
    _ = python("""
import sys, json, numpy as np, soundfile as sf
t = np.arange(48000 * 2, dtype=np.float32) / 48000
sf.write(sys.argv[1], 0.05 * np.sin(2 * np.pi * 330 * t), 48000)
print(json.dumps({"ok": True}))
""", [wav.path])
    let wavAsset = try! Indexer.probe(wav)
    let wavDir = dir.appendingPathComponent("index-wav")
    try! Store(directory: wavDir).upsert(wavAsset)
    let wavLibrary = LibraryStore(directory: wavDir)
    let wavBytes = try! Data(contentsOf: wav)
    check(!wavLibrary.setField("title", to: "Nope", assetID: wavAsset.id, revision: wavAsset.audioRevision) && wavLibrary.fieldEditError?.contains("not an MP3") == true,
          "a WAV's title is refused with a reason (\(wavLibrary.fieldEditError ?? "none"))")
    check(wavLibrary.setField("rating", to: "6.5", assetID: wavAsset.id, revision: wavAsset.audioRevision) && wavLibrary.assets.first?.tech?.ratingScore == 6.5,
          "a WAV's score is accepted and kept in the library")
    try? await Task.sleep(for: .seconds(1))
    check((try! Data(contentsOf: wav)) == wavBytes && ColumnValues.text(wavLibrary.assets.first!, "title") == "", "the WAV file is byte for byte unchanged and no title was set")

    // A comment is kept as written, and the library's two comment keys agree, because the planner reads one of them as genre evidence.
    let note = "Global Metadata\nBasic Attributes: bpm is 92.\nSecond paragraph"
    check(edit("comment", note) && current().tech?.tags["comments"] == note && current().tech?.tags["COMM:"] == note, "a multi-line comment is stored under both library keys unchanged")
    check(await eventually(20) { fileState(mp3)["comment"] as? String == note }, "and the file holds all three lines")
    // A read-only file keeps the edit in the library and the write waits; a missing file does the same.
    let locked = dir.appendingPathComponent("locked.mp3")
    try! fm.copyItem(at: mp3, to: locked)
    let lockedAsset = try! Indexer.probe(locked)
    let lockedDir = dir.appendingPathComponent("index2")
    try! Store(directory: lockedDir).upsert(lockedAsset)
    let lockedLibrary = LibraryStore(directory: lockedDir)
    chmod(locked.path, 0o444)
    check(lockedLibrary.setField("title", to: "Locked Edit", assetID: lockedAsset.id, revision: lockedAsset.audioRevision), "a read-only file still takes the edit in the library")
    try? await Task.sleep(for: .seconds(2))
    check(ColumnValues.text(lockedLibrary.assets.first!, "title") == "Locked Edit" && lockedLibrary.pendingTagWrites >= 1, "the write waits instead of being lost (\(lockedLibrary.pendingTagWrites) waiting)")
    chmod(locked.path, 0o644)
    lockedLibrary.retryTagWrites()
    check(await eventually(20) { fileState(locked)["title"] as? String == "Locked Edit" }, "once writable, the retry stores it")

    let away = dir.appendingPathComponent("away.mp3"), hidden = dir.appendingPathComponent("away.mp3.hidden")
    try! fm.copyItem(at: mp3, to: away)
    let awayAsset = try! Indexer.probe(away)
    let awayDir = dir.appendingPathComponent("index3")
    try! Store(directory: awayDir).upsert(awayAsset)
    let awayLibrary = LibraryStore(directory: awayDir)
    try! fm.moveItem(at: away, to: hidden)
    check(awayLibrary.setField("genre", to: "Offline Genre", assetID: awayAsset.id, revision: awayAsset.audioRevision), "an offline file still takes the edit in the library")
    try? await Task.sleep(for: .seconds(2))
    let reasons = (try? awayLibrary.store.db.query("SELECT reason FROM tag_write WHERE state='blocked'") { $0.text(0) }) ?? []
    check(reasons.contains { $0.contains("offline") }, "the write is kept as blocked with the reason offline (\(reasons))")
    try! fm.moveItem(at: hidden, to: away)
    awayLibrary.retryTagWrites()
    check(await eventually(20) { fileState(away)["genre"] as? String == "Offline Genre" }, "when the file is back the retry stores it")

    // One value for several recordings: three MP3s and a WAV, in one call.
    var many: [Asset] = []
    for n in 1...3 {
        let copy = dir.appendingPathComponent("bulk\(n).mp3")
        try! fm.copyItem(at: mp3, to: copy)
        _ = python("""
import sys, json, numpy as np, soundfile as sf
sf.write(sys.argv[1], 0.05 * np.sin(2 * np.pi * (300.0 + float(sys.argv[2]) * 70) * (np.arange(48000 * 2, dtype=np.float32) / 48000)), 48000, format="MP3", subtype="MPEG_LAYER_III")
print(json.dumps({"ok": True}))
""", [copy.path, String(n)])
        many.append(try! Indexer.probe(copy))
    }
    many.append(wavAsset)
    let bulkDir = dir.appendingPathComponent("index-bulk")
    let bulkStore = try! Store(directory: bulkDir)
    for asset in many { try! bulkStore.upsert(asset) }
    let bulkLibrary = LibraryStore(directory: bulkDir)
    let mp3Files = (1...3).map { dir.appendingPathComponent("bulk\($0).mp3") }
    let wavBefore = try! Data(contentsOf: wav)
    let result = bulkLibrary.setField("album", to: "Shared Album", assetIDs: many.map(\.id))
    check(result.saved == 3 && result.skipped.count == 1 && result.failure == nil, "an album set for three MP3s and a WAV saves three and skips one (\(result))")
    check(result.skipped.keys.first?.contains("not an MP3") == true, "the skipped one is the WAV, with the reason")
    for file in mp3Files {
        check(await eventually(20) { fileState(file)["album"] as? String == "Shared Album" }, "\(file.lastPathComponent) holds the shared album")
    }
    check((try! Data(contentsOf: wav)) == wavBefore, "the WAV is byte for byte unchanged")
    check(bulkLibrary.assets.filter { ColumnValues.text($0, "album") == "Shared Album" }.count == 3, "the library shows the album on exactly three recordings")

    // A bad value changes nothing at all, for every recording.
    let before3 = mp3Files.map { try! Data(contentsOf: $0) }
    let bad = bulkLibrary.setField("year", to: "99", assetIDs: many.map(\.id))
    check(bad.saved == 0 && bad.failure == "Year must be four digits, like 1999.", "a bad year is refused once, before any recording changes (\(bad))")
    try? await Task.sleep(for: .seconds(1))
    check(mp3Files.map { try! Data(contentsOf: $0) } == before3 && bulkLibrary.assets.allSatisfy { ColumnValues.text($0, "year") == "" }, "no file and no library entry changed")

    // Score for all four: the WAV takes it too, in the library.
    let scores = bulkLibrary.setField("rating", to: "6.5", assetIDs: many.map(\.id))
    check(scores.saved == 4 && scores.skipped.isEmpty, "a score is set on all four, the WAV included (\(scores))")
    check(await eventually(20) { mp3Files.allSatisfy { fileState($0)["rating"] as? Int == 1 + (65 * 254 + 50) / 100 } }, "the three MP3s hold the score as POPM")
    check(bulkLibrary.assets.allSatisfy { $0.tech?.ratingScore == 6.5 }, "and the library shows 6.5 on every one")

    // Emptying a field removes it from every recording that has it.
    let cleared = bulkLibrary.setField("album", to: "", assetIDs: many.map(\.id))
    check(cleared.saved == 3 && bulkLibrary.assets.allSatisfy { ColumnValues.text($0, "album") == "" }, "an empty album removes it from all three (\(cleared))")
    check(await eventually(20) { mp3Files.allSatisfy { fileState($0)["album"] is NSNull || fileState($0)["album"] == nil } }, "and from their files")
    check(bulkLibrary.setField("title", to: "x", assetIDs: []).saved == 0, "an empty selection saves nothing")

    print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
}
Task { @MainActor in await run() }
RunLoop.main.run()
