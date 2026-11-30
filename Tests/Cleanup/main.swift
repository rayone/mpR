import Foundation
var failures = 0
func check(_ c: Bool, _ m: String) { if !c { print("  FAIL: \(m)"); failures += 1 } else { print("  ok: \(m)") } }
func asset(_ name: String, _ dur: Double, codec: String, kbps: Double, size: Int64, path: String? = nil, avail: Bool = true, tags: [String: String] = [:], tech: Bool = true) -> Asset {
    Asset(audioRevision: UUID().uuidString, name: name, duration: dur, sampleRate: 48000, channels: 2,
          locations: [Location(path: path ?? "/tmp/example/output/\(name)", size: size, modified: .now, available: avail)],
          tech: tech ? Tech(codec: codec, formatID: codec, bitDepth: codec == "PCM" ? 16 : nil, bitrateKbps: kbps, frames: 0, tags: tags, tagReaderVersion: 1) : nil)
}
let all = [
    asset("Snowbear 3.0.1_raw", 120.0, codec: "PCM", kbps: 1536, size: 23_000_000),
    asset("Snowbear 3.0.1", 120.2, codec: "MP3", kbps: 320, size: 4_800_000),
    asset("song_20260817_151349", 200, codec: "MP3", kbps: 320, size: 8_000_000),
    asset("song_20260817_151349", 200, codec: "PCM", kbps: 1536, size: 38_000_000),
    asset("Snowbear 4.0", 180, codec: "MP3", kbps: 320, size: 7_000_000),
    asset("Snowbear 4.0 remix", 180, codec: "MP3", kbps: 320, size: 7_000_000),   // different title: not a duplicate
    asset("easter_egg_tick", 4, codec: "MP3", kbps: 128, size: 60_000),
    asset("scipy test", 90, codec: "PCM", kbps: 700, size: 1_000_000, path: "/tmp/example/venv/lib/python3.14/site-packages/scipy/io/tests/data/t.wav"),
    asset("gone", 100, codec: "MP3", kbps: 192, size: 1_000_000, avail: false),
]
// Real sibling-take patterns: same prompt, consecutive numeric suffixes, identical durations. Never duplicates.
let sib = [asset("Snowbear 2.1.1", 120, codec: "MP3", kbps: 320, size: 4_800_000), asset("Snowbear 2.1.2", 120, codec: "MP3", kbps: 320, size: 4_800_000),
           asset("Snowbear 2.1.3", 120, codec: "MP3", kbps: 320, size: 4_800_000), asset("Snowbear bay.1", 120, codec: "MP3", kbps: 320, size: 4_800_000),
           asset("Snowbear bay.2", 120, codec: "MP3", kbps: 320, size: 4_800_000), asset("Untitled.9_raw", 120, codec: "PCM", kbps: 1536, size: 23_000_000)]
check(Cleanup.analyze(sib).groups.isEmpty, "numeric-suffix sibling takes are never proposed as duplicates")
let r = Cleanup.analyze(all)
check(r.groups.count == 2, "two duplicate groups (the _raw/.mp3 twin and the WAV+MP3 pair): \(r.groups.count)")
let keepNames = Set(r.groups.map { "\($0.keep.name)|\($0.keep.codec)" })
check(keepNames == ["Snowbear 3.0.1_raw|PCM", "song_20260817_151349|PCM"], "highest quality keeps the lossless copy: \(keepNames)")
check(r.byCategory[.duplicates]!.count == 2, "two recordings proposed for removal")
let small = Cleanup.analyze(all, keep: .smallest)
check(Set(small.groups.map { "\($0.keep.codec)" }) == ["MP3"], "smallest-file mode keeps the MP3")
check(!r.byCategory[.duplicates]!.contains(all[5].id) && !r.byCategory[.duplicates]!.contains(all[4].id), "different titles are not duplicates")
check(r.byCategory[.short]! == [all[6].id], "short clip found")
check(r.byCategory[.codeFolders]! == [all[7].id], "file inside site-packages/tests found")
check(r.byCategory[.unavailable]! == [all[8].id], "unavailable file found")
check(Cleanup.suggested == [.duplicates, .short, .codeFolders], "title and artist gaps stay unselected")
let titled = asset("file-name-only", 140, codec: "MP3", kbps: 320, size: 5_000_000, tags: ["Title": "  Snowbear  ", "artist": "\n \t"])
let blank = asset("blank-tags", 140, codec: "MP3", kbps: 320, size: 5_000_000, tags: ["title": "  \n", "artist": " ", "album": "Named album"])
let framed = asset("id3", 140, codec: "MP3", kbps: 320, size: 5_000_000, tags: ["title": "   ", "TIT2": "Take", "TPE2": "Album credit"])
let atoms = asset("m4a-atoms", 140, codec: "AAC", kbps: 256, size: 4_000_000, tags: ["©nam": "Atom title", "©ART": " Atom artist "])
let prose = asset("comments-only", 140, codec: "MP3", kbps: 320, size: 5_000_000, tags: ["genre": "Electropop", "comments": "English, 90 BPM", "TXXX:SB_SCORE_OVERALL": "6.3"])
let bare = asset("no-tech", 140, codec: "MP3", kbps: 320, size: 5_000_000, tech: false)
var unchecked = asset("unchecked", 140, codec: "MP3", kbps: 320, size: 5_000_000)
unchecked.tech?.tagReaderVersion = nil
let meta = Cleanup.analyze([titled, blank, framed, atoms, prose, bare, unchecked])
check(meta.byCategory[.missingTitle]! == [blank.id, prose.id], "file name, genre, comment and whitespace-only title are not a title")
check(meta.byCategory[.missingArtist]! == [titled.id, blank.id, prose.id], "whitespace-only artist stays missing; album artist frame and MP4 atom count")
check(!meta.byCategory[.missingTitle]!.contains(titled.id) && !meta.byCategory[.missingTitle]!.contains(framed.id) && !meta.byCategory[.missingTitle]!.contains(atoms.id), "populated title, TIT2 and ©nam are titles")
check(!meta.byCategory[.missingArtist]!.contains(framed.id) && !meta.byCategory[.missingArtist]!.contains(atoms.id), "TPE2 and ©ART count as an artist")
check(!meta.byCategory[.missingTitle]!.contains(bare.id) && !meta.byCategory[.missingArtist]!.contains(unchecked.id),
      "unchecked metadata never proposes a recording for removal")
check(Set(r.byCategory[.missingTitle]!) == Set(all.map(\.id)) && Set(r.byCategory[.missingArtist]!) == Set(all.map(\.id)), "untagged recordings are missing both human fields")
print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
