import Foundation
import AVFoundation
var failures = 0
func check(_ c: Bool, _ m: String, line: Int = #line) { if !c { print("  FAIL (line \(line)): \(m)"); failures += 1 } else { print("  ok: \(m)") } }

let fm = FileManager.default
let root = fm.temporaryDirectory.appendingPathComponent("mpr-export-\(UUID().uuidString)")
defer { try? fm.removeItem(at: root) }
let srcA = root.appendingPathComponent("driveA/Music"), srcB = root.appendingPathComponent("driveB/Music"), out = root.appendingPathComponent("out")
for d in [srcA, srcB, out] { try! fm.createDirectory(at: d, withIntermediateDirectories: true) }

func tone(_ url: URL, freq: Double, secs: Double) {
    let fmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: 2, interleaved: true)!
    let f = try! AVAudioFile(forWriting: url, settings: fmt.settings, commonFormat: .pcmFormatInt16, interleaved: true)
    let n = Int(secs * 48000); let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n))!
    buf.frameLength = AVAudioFrameCount(n)
    for i in 0..<n { let v = Int16(8000 * sin(2 * Double.pi * freq * Double(i) / 48000)); buf.int16ChannelData![0][2 * i] = v; buf.int16ChannelData![0][2 * i + 1] = v }
    try! f.write(from: buf)
}
// Two DISTINCT files with the identical basename on different drives.
let a = srcA.appendingPathComponent("intro.wav"), b = srcB.appendingPathComponent("intro.wav")
tone(a, freq: 440, secs: 30); tone(b, freq: 660, secs: 30)
func rev(_ u: URL) -> String { try! Indexer.audioRevision(of: u, size: (try! fm.attributesOfItem(atPath: u.path)[.size] as! NSNumber).int64Value) }
let ra = rev(a), rb = rev(b)
check(ra != rb, "same basename, different audio")
let ia = Exporter.Item(id: UUID(), revision: ra, title: "intro", source: a, sampleRate: 48000, duration: 30)
let ib = Exporter.Item(id: UUID(), revision: rb, title: "intro", source: b, sampleRate: 48000, duration: 30)
let items = [ia, ib, ia]    // repeated entry, intentionally

let plan = MixPlan(outputRateHz: 48000, endFrame: 3 * 30 * 48000 - 2 * 5 * 48000,
    assets: [.init(id: "a", path: a.path, revision: ra, sourceRateHz: 48000), .init(id: "b", path: b.path, revision: rb, sourceRateHz: 48000)],
    entries: [.init(id: "e1", asset: "a", sourceFrames: [0, 1_440_000], outputFrames: [0, 1_440_000], rate: [[0, 1]]),
              .init(id: "e2", asset: "b", sourceFrames: [0, 1_440_000], outputFrames: [1_200_000, 2_640_000], rate: [[0, 1]]),
              .init(id: "e3", asset: "a", sourceFrames: [0, 1_440_000], outputFrames: [2_400_000, 3_840_000], rate: [[0, 1]])],
    transitions: [.init(from: "e1", to: "e2", outputFrames: [1_200_000, 1_440_000], curve: "equalPowerV1"),
                  .init(from: "e2", to: "e3", outputFrames: [2_400_000, 2_640_000], curve: "equalPowerV1")])
check((try? PlanMath.validate(plan, portable: false)) != nil, "source plan validates")

// Missing source is reported before anything is written.
let gone = Exporter.Item(id: UUID(), revision: "x", title: "ghost", source: root.appendingPathComponent("nope.wav"), sampleRate: 48000, duration: 1)
check(Exporter.preflight([ia, gone]).map(\.title) == ["ghost"], "preflight names the unavailable entry")
var failedClean = false
do { _ = try Exporter.export(items: [ia, gone], plan: nil, mode: .musicWithPlaylist, name: "Bad", destination: out) } catch { failedClean = !fm.fileExists(atPath: out.appendingPathComponent("Bad").path) }
check(failedClean, "missing-source failure publishes nothing")
check((try? fm.contentsOfDirectory(atPath: out.path).filter { $0.hasPrefix(".mpr-") }.isEmpty) == true, "no staging debris after failure")

// Combined export with a tagger.
var tagged: [String] = []
let o = try! Exporter.export(items: items.map { var i = $0; i.tags = ["TBPM": "123"]; return i }, plan: plan, mode: .musicWithPlaylist, name: "My Set", destination: out) { url, tags in tagged.append(url.lastPathComponent) }
check(o.copied == 2, "repeated revision copied once (2 files for 3 entries)")
let music = try! fm.contentsOfDirectory(atPath: o.folder.appendingPathComponent("Music").path).sorted()
check(music.count == 2 && Set(music).count == 2, "colliding basenames get distinct names: \(music)")
let m3u = try! String(contentsOf: o.playlist!)
let lines = m3u.split(separator: "\n").filter { !$0.hasPrefix("#") }.map(String.init)
check(lines.count == 3 && lines[0] == lines[2] && lines[0] != lines[1], "playlist keeps order and the intentional repeat")
check(lines.allSatisfy { !$0.hasPrefix("/") && !$0.contains("..") }, "playlist paths are relative")
check(m3u.hasPrefix("#EXTM3U"), "M3U8 header")
check(tagged.count == 2, "tags applied to copies only, once per file")
check(rev(a) == ra && rev(b) == rb, "originals untouched")

// Move the export, delete the sources, replay.
let moved = root.appendingPathComponent("elsewhere/Renamed Folder")
try! fm.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
try! fm.moveItem(at: o.folder, to: moved)
try! fm.removeItem(at: root.appendingPathComponent("driveA")); try! fm.removeItem(at: root.appendingPathComponent("driveB"))
let loaded = try! PlanReplay.load(folder: moved)
check(loaded.plan.endFrame == plan.endFrame && loaded.plan.entries.count == 3, "plan reopens from the moved folder with sources gone")
check(loaded.plan.assets.allSatisfy { !$0.path.hasPrefix("/") }, "stored plan paths are portable")
var frames: Int64 = 0
let rep = try! MixRenderer.renderOffline(plan: loaded.plan, resolve: { loaded.urls[$0.id] }) { _, _, n in frames += Int64(n) }
check(rep.frames == plan.endFrame && frames == 3_840_000, "replay renders exactly \(plan.endFrame) frames")

// A renamed audio file is found again by its digest.
let musicDir = moved.appendingPathComponent("Music")
let first = try! fm.contentsOfDirectory(atPath: musicDir.path).sorted()[0]
try! fm.moveItem(at: musicDir.appendingPathComponent(first), to: musicDir.appendingPathComponent("renamed-by-user.wav"))
check((try? PlanReplay.load(folder: moved)) != nil, "renamed file relinked by audio digest")
// Corrupt audio is rejected rather than silently substituted.
let victim = musicDir.appendingPathComponent("renamed-by-user.wav")
var d = try! Data(contentsOf: victim); d[d.count - 100] ^= 0xFF; try! d.write(to: victim)
var rejected = false; do { _ = try PlanReplay.load(folder: moved) } catch { rejected = true }
check(rejected, "changed audio revision is identified before replay")

// An existing export survives a failed replacement.
try! fm.createDirectory(at: srcA, withIntermediateDirectories: true); tone(a, freq: 440, secs: 30)   // sources were removed above
let keep = try! Exporter.export(items: [ia], plan: nil, mode: .musicOnly, name: "Keep", destination: out) { _, _ in }
fm.createFile(atPath: keep.folder.appendingPathComponent("marker.txt").path, contents: Data("old".utf8))
let before = (try? fm.contentsOfDirectory(atPath: keep.folder.path).sorted()) ?? []
var threw = false
var tia = ia; tia.tags = ["TBPM": "1"]
do { _ = try Exporter.export(items: [tia], plan: nil, mode: .musicOnly, name: "Keep", destination: out) { _, _ in throw CocoaError(.fileWriteUnknown) } } catch { threw = true }
check(threw && ((try? fm.contentsOfDirectory(atPath: keep.folder.path).sorted()) ?? []) == before, "failed replacement preserves the existing export")

// Playlist only: absolute-or-relative path resolves from the playlist's own directory.
let src2 = out.appendingPathComponent("loose.wav"); tone(src2, freq: 300, secs: 5)
let i2 = Exporter.Item(id: UUID(), revision: rev(src2), title: "loose", source: src2, sampleRate: 48000, duration: 5)
let po = try! Exporter.export(items: [i2], plan: nil, mode: .playlistOnly, name: "List", destination: out)
let pl = try! String(contentsOf: po.playlist!).split(separator: "\n").filter { !$0.hasPrefix("#") }.map(String.init)
check(fm.fileExists(atPath: out.appendingPathComponent(pl[0]).path), "playlist-only path resolves from the playlist directory (\(pl[0]))")

print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
