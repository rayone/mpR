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

let dir = fm.temporaryDirectory.appendingPathComponent("mpr-rating-e2e-\(UUID().uuidString)")
try fm.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: dir) }

/// Runs a short Python script with the bundled runtime and returns the JSON it prints. Used to build fixtures and to read the file
/// back with mutagen, a separate reader from the code under test.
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
let probe = """
import sys, json
from mutagen.id3 import ID3
t = ID3(sys.argv[1]); k = "POPM:rating@mpr.local"
print(json.dumps({"ours": [t[k].rating, t[k].count] if k in t else None,
                  "other": [t["POPM:other@app.example"].rating, t["POPM:other@app.example"].count] if "POPM:other@app.example" in t else None,
                  "title": str(t["TIT2"].text[0]) if "TIT2" in t else None}))
"""
func fileState(_ url: URL) -> (ours: [Int]?, other: [Int]?, title: String?) {
    let r = python(probe, [url.path])
    return (r["ours"] as? [Int], r["other"] as? [Int], r["title"] as? String)
}

// A real MP3 that already holds a title and another program's rating with a play counter.
let mp3 = dir.appendingPathComponent("song.mp3")
_ = python("""
import sys, json, numpy as np, soundfile as sf
from mutagen.id3 import ID3, TIT2, POPM
t = np.arange(48000 * 3, dtype=np.float32) / 48000
sf.write(sys.argv[1], 0.05 * np.sin(2 * np.pi * 440 * t), 48000, format="MP3", subtype="MPEG_LAYER_III")
tags = ID3(); tags.add(TIT2(encoding=3, text=["Kept Title"])); tags.add(POPM(email="other@app.example", rating=200, count=42))
tags.save(sys.argv[1], v2_version=3)
print(json.dumps({"ok": True}))
""", [mp3.path])

@MainActor func eventually(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while !condition() { if Date() > end { return false }; try? await Task.sleep(for: .milliseconds(50)) }
    return true
}

@MainActor func run() async {
    let storeDir = dir.appendingPathComponent("index")
    let asset = try! Indexer.probe(mp3)
    try! Store(directory: storeDir).upsert(asset)
    let library = LibraryStore(directory: storeDir)
    let id = asset.id, revision = asset.audioRevision
    func current() -> Asset { library.assets.first { $0.id == id }! }
    /// The byte the file must hold for a rating: 1 + score * 254 / 10, rounded half up (5.4 is 138).
    func waitForFile(_ expected: Double?) async -> Bool {
        await eventually(20) { fileState(mp3).ours?.first == expected.map { 1 + (Int(($0 * 10).rounded()) * 254 + 50) / 100 } }
    }
    check(fileState(mp3).other == [200, 42] && current().tech?.ratingScore == nil, "the fixture starts with no rating of ours and another program's rating (200, played 42 times)")

    // none -> 0.0 -> 10.0 -> none, through the same call the player's popup makes.
    check(library.setUserRating(0, assetID: id, revision: revision), "0.0 is accepted")
    check(current().tech?.ratingScore == 0 && Tech.ratingLabel(current().tech?.ratingScore) == "0.0", "the library shows 0.0, not a dash")
    check(await waitForFile(0), "the file holds byte 1 (0/10)")
    check(library.setUserRating(10, assetID: id, revision: revision), "10/10 is accepted")
    check(await waitForFile(10), "the file holds byte 255 (10/10)")
    check(library.setUserRating(nil, assetID: id, revision: revision), "clearing the rating is accepted")
    check(await eventually(20) { fileState(mp3).ours == nil } && Tech.ratingLabel(current().tech?.ratingScore) == "—", "clearing removes our frame and the library shows a dash, not text")
    let end = fileState(mp3)
    check(end.other == [200, 42] && end.title == "Kept Title", "the other program's rating, its play counter and the title survive all three edits")

    // The database and the file agree after a restart, and the file's new size and date are recorded.
    _ = library.setUserRating(7, assetID: id, revision: revision)
    check(await waitForFile(7), "7/10 reaches the file")
    let onDisk = try! WrittenFile.stamp(mp3)
    check(await eventually(10) { current().locations[0].size == onDisk.size && current().locations[0].modified == onDisk.modified },
          "the library records the file's new size and date, so the next job does not call it changed")
    let reopened = LibraryStore(directory: storeDir)
    check(reopened.assets.first?.tech?.ratingScore == 7, "after reopening the library the rating is still 7")

    // 5.4: the rating that needs the 0.1 scale. Byte 138 in the file, 5.4 after reopening, and not 5 or 5.5.
    check(library.setUserRating(5.4, assetID: id, revision: revision), "5.4/10 is accepted")
    check(await waitForFile(5.4) && fileState(mp3).ours?.first == 138, "the file holds byte 138 for 5.4")
    check(current().tech?.ratingScore == 5.4 && Tech.ratingLabel(current().tech?.ratingScore) == "5.4", "the library shows 5.4")
    check(LibraryStore(directory: storeDir).assets.first?.tech?.ratingScore == 5.4, "after reopening the library the rating is still 5.4")
    check(!library.setUserRating(5.55, assetID: id, revision: revision) && !library.setUserRating(10.1, assetID: id, revision: revision)
          && !library.setUserRating(-0.1, assetID: id, revision: revision) && current().tech?.ratingScore == 5.4,
          "5.55, 10.1 and -0.1 are refused and the rating stays 5.4")
    _ = library.setUserRating(7, assetID: id, revision: revision)
    check(await waitForFile(7), "back to 7/10 for the checks that follow")
    check(try! Indexer.audioRevision(of: mp3, size: onDisk.size) == revision, "the audio payload is unchanged by all of it")

    // The file is the record: a rating changed in the file behind the library's back is read in. Byte 85 is 3.3 (1 + 3.3 * 254 / 10).
    _ = python("""
import sys, json
from mutagen.id3 import ID3, POPM
t = ID3(sys.argv[1]); f = t["POPM:rating@mpr.local"]; f.rating = 85; t.save(sys.argv[1], v2_version=3)
print(json.dumps({"ok": True}))
""", [mp3.path])
    check(current().tech?.ratingScore == 7, "before reading, the library still shows the old 7.0")
    library.syncRatingsFromFiles(ids: [id])
    check(await eventually(20) { current().tech?.ratingScore == 3.3 }, "after reading the file, the library shows the file's 3.3")
    check(LibraryStore(directory: storeDir).assets.first?.tech?.ratingScore == 3.3, "and the value was saved: reopening still shows 3.3")
    check(await eventually(5) { ((try? library.store.db.query("SELECT COUNT(*) FROM tag_write WHERE state IN ('pending','blocked')") { $0.int(0) }.first) ?? 1) == 0 },
          "reading the rating queued no write back to the file")
    // A file with no rating of ours does not erase the library's value, and nothing is written to it.
    _ = python("""
import sys, json
from mutagen.id3 import ID3
t = ID3(sys.argv[1]); del t["POPM:rating@mpr.local"]; t.save(sys.argv[1], v2_version=3)
print(json.dumps({"ok": True}))
""", [mp3.path])
    let beforeBytes = try! Data(contentsOf: mp3)
    library.syncRatingsFromFiles(ids: [id])
    try? await Task.sleep(for: .seconds(3))
    check(current().tech?.ratingScore == 3.3 && (try! Data(contentsOf: mp3)) == beforeBytes, "a file with no rating of ours leaves the library's 3.3 alone and is not written")
    _ = library.setUserRating(7, assetID: id, revision: revision)
    check(await waitForFile(7), "back to 7.0 for the checks that follow")

    // A rating write still waiting wins over the file: the library is the newer value.
    let waitingFile = dir.appendingPathComponent("waiting.mp3")
    try! fm.copyItem(at: mp3, to: waitingFile)
    let waitingAsset = try! Indexer.probe(waitingFile)
    let waitingDir = dir.appendingPathComponent("index4")
    try! Store(directory: waitingDir).upsert(waitingAsset)
    let waitingLibrary = LibraryStore(directory: waitingDir)
    chmod(waitingFile.path, 0o444)
    _ = waitingLibrary.setUserRating(4, assetID: waitingAsset.id, revision: waitingAsset.audioRevision)
    try? await Task.sleep(for: .seconds(2))
    chmod(waitingFile.path, 0o644)
    _ = python("""
import sys, json
from mutagen.id3 import ID3, POPM
t = ID3(sys.argv[1]); t.add(POPM(email="rating@mpr.local", rating=230, count=0)); t.save(sys.argv[1], v2_version=3)
print(json.dumps({"ok": True}))
""", [waitingFile.path])
    waitingLibrary.syncRatingsFromFiles(ids: [waitingAsset.id])
    try? await Task.sleep(for: .seconds(3))
    check(waitingLibrary.assets.first?.tech?.ratingScore == 4, "while its own write is still waiting, the library keeps its 4.0 and does not take the file's 9.0")
    waitingLibrary.retryTagWrites()
    check(await eventually(20) { fileState(waitingFile).ours?.first == 103 }, "then the waiting write lands: the file holds 4.0 (byte 103)")

    // A file that cannot be written keeps its rating in the library and the write waits to be retried.
    let locked = dir.appendingPathComponent("locked.mp3")
    try! fm.copyItem(at: mp3, to: locked)
    let lockedAsset = try! Indexer.probe(locked)
    let lockedDir = dir.appendingPathComponent("index2")
    try! Store(directory: lockedDir).upsert(lockedAsset)
    let lockedLibrary = LibraryStore(directory: lockedDir)
    chmod(locked.path, 0o444)
    check(lockedLibrary.setUserRating(4, assetID: lockedAsset.id, revision: lockedAsset.audioRevision), "a read-only file still takes the rating in the library")
    try? await Task.sleep(for: .seconds(2))
    check(lockedLibrary.assets.first?.tech?.ratingScore == 4 && lockedLibrary.pendingTagWrites >= 1, "the file write waits (blocked) instead of being lost (\(lockedLibrary.pendingTagWrites) waiting)")
    chmod(locked.path, 0o644)
    lockedLibrary.retryTagWrites()
    check(await eventually(20) { fileState(locked).ours?.first == 103 }, "once the file is writable the retry stores 4/10")

    // A rating set while the file is offline (its drive unplugged) is kept and written when the file comes back.
    let away = dir.appendingPathComponent("away.mp3"), awayHidden = dir.appendingPathComponent("away.mp3.hidden")
    try! fm.copyItem(at: mp3, to: away)
    let awayAsset = try! Indexer.probe(away)
    let awayDir = dir.appendingPathComponent("index3")
    try! Store(directory: awayDir).upsert(awayAsset)
    let awayLibrary = LibraryStore(directory: awayDir)
    try! fm.moveItem(at: away, to: awayHidden)
    check(awayLibrary.setUserRating(9, assetID: awayAsset.id, revision: awayAsset.audioRevision), "an offline file still takes the rating in the library")
    try? await Task.sleep(for: .seconds(2))
    let waiting = (try? awayLibrary.store.db.query("SELECT reason FROM tag_write WHERE state='blocked'") { $0.text(0) }) ?? []
    check(awayLibrary.assets.first?.tech?.ratingScore == 9 && waiting.contains { $0.contains("offline") },
          "the write is kept as blocked with the reason \"offline\" (\(waiting))")
    try! fm.moveItem(at: awayHidden, to: away)
    awayLibrary.retryTagWrites()
    check(await eventually(20) { fileState(away).ours?.first == 230 }, "when the file is back, the retry stores 9/10 (byte 230)")

    // The one-time tag read takes the rating from the file; later scans do not read it again.
    let fresh = dir.appendingPathComponent("fresh.mp3")
    try! fm.copyItem(at: mp3, to: fresh)
    _ = python("""
import sys, json
from mutagen.id3 import ID3, POPM
t = ID3(sys.argv[1]); t.add(POPM(email="rating@mpr.local", rating=138, count=0)); t.save(sys.argv[1], v2_version=3)
print(json.dumps({"ok": True}))
""", [fresh.path])
    let freshAsset = try! Indexer.probe(fresh)
    let freshDir = dir.appendingPathComponent("index5")
    try! Store(directory: freshDir).upsert(freshAsset)
    let freshLibrary = LibraryStore(directory: freshDir)
    check(freshLibrary.assets.first?.tech?.ratingScore == nil && freshLibrary.assets.first?.tech?.tagReaderVersion == nil, "a file read for the first time starts with no rating and no tag-read version")
    freshLibrary.readEmbeddedTags(ids: [freshAsset.id])
    check(await eventually(30) { freshLibrary.assets.first?.tech?.tagReaderVersion == 2 }, "the tag read finishes at version 2")
    check(freshLibrary.assets.first?.tech?.ratingScore == 5.4, "and it took the file's rating, byte 138, as 5.4 (\(freshLibrary.assets.first?.tech?.ratingScore.map { String($0) } ?? "nil"))")
    check(((try? freshLibrary.store.db.query("SELECT COUNT(*) FROM tag_write") { $0.int(0) }.first) ?? 1) == 0, "reading it queued no write to the file")
    _ = python("""
import sys, json
from mutagen.id3 import ID3
t = ID3(sys.argv[1]); t["POPM:rating@mpr.local"].rating = 230; t.save(sys.argv[1], v2_version=3)
print(json.dumps({"ok": True}))
""", [fresh.path])
    freshLibrary.readEmbeddedTags(ids: [freshAsset.id])
    try? await Task.sleep(for: .seconds(3))
    check(freshLibrary.assets.first?.tech?.ratingScore == 5.4, "a second tag read (what a scan triggers) leaves it alone: the file is not read again, so still 5.4")
    freshLibrary.syncRatingsFromFiles(ids: [freshAsset.id])
    check(await eventually(20) { freshLibrary.assets.first?.tech?.ratingScore == 9 }, "the explicit refresh does read the file again: now 9.0 (byte 230)")

    print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
}
Task { @MainActor in await run() }
RunLoop.main.run()
