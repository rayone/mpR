import Foundation
import AVFoundation
setvbuf(stdout, nil, _IOLBF, 0)
var failures = 0
func check(_ ok: Bool, _ message: String, line: Int = #line) {
    if ok { print("  ok: \(message)") } else { print("  FAIL (line \(line)): \(message)"); failures += 1 }
}

// MARK: the rule, with no audio
check(PlayCounter.threshold(length: 240) == 30 && PlayCounter.threshold(length: 20) == 10 && PlayCounter.threshold(length: 0) == 30,
      "a play is 30 s of listening, or half of a recording shorter than a minute")
var counter = PlayCounter()
var fired = 0
for _ in 0..<(30 * 20) { if counter.hear("a", step: 0.05, length: 240) != nil { fired += 1 } }
check(fired == 1, "30 s of listening to a 4-minute recording counts once, and more listening does not count again (\(fired))")
counter = PlayCounter()
fired = 0
for _ in 0..<(29 * 20) { if counter.hear("a", step: 0.05, length: 240) != nil { fired += 1 } }
check(fired == 0, "29 s of listening does not count")
counter = PlayCounter()
check(counter.hear("a", step: 30, length: 240) == nil && counter.hear("a", step: -3, length: 240) == nil && counter.hear("a", step: 0, length: 240) == nil,
      "a jump of 30 s (a seek), a step backwards and a pause (no movement) add no listening")
counter = PlayCounter()
check(counter.hear("a", step: 0.5, length: 1) != nil, "a one-second recording counts after half a second")
counter = PlayCounter()
for _ in 0..<(20 * 20) { _ = counter.hear("a", step: 0.05, length: 240) }
for _ in 0..<(15 * 20) { _ = counter.hear("b", step: 0.05, length: 240) }
check(counter.hear("a", step: 0.05, length: 240) == nil && counter.hear("b", step: 0.05, length: 240) == nil, "two recordings in a handoff are counted separately")
counter.reset()
var again = 0
for _ in 0..<(30 * 20) { if counter.hear("a", step: 0.05, length: 240) != nil { again += 1 } }
check(again == 1, "after a stop the same recording can count again on its next start")

// MARK: saved plays belong to the audio that was heard
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mpr-plays-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }
func tone(_ name: String, _ hz: Double, _ secs: Double) -> Asset {
    let url = dir.appendingPathComponent(name)
    do {
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let f = try! AVAudioFile(forWriting: url, settings: fmt.settings)
        let n = Int(secs * 48000); let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n))!; b.frameLength = AVAudioFrameCount(n)
        for i in 0..<n { let v = Float(0.1 * sin(2 * Double.pi * hz * Double(i) / 48000)); b.floatChannelData![0][i] = v; b.floatChannelData![1][i] = v }
        try! f.write(from: b)
    }
    return try! Indexer.probe(url)
}
@MainActor func pump(_ s: TimeInterval) async { try? await Task.sleep(for: .seconds(s)) }

@MainActor func run() async {
    let short = tone("short.wav", 330, 2), long = tone("long.wav", 440, 8)
    let storeDir = dir.appendingPathComponent("index")
    let store = try! Store(directory: storeDir)
    try! store.upsert(short); try! store.upsert(long)
    var library = LibraryStore(directory: storeDir)
    check(library.assets.allSatisfy { $0.plays == 0 }, "a new library has no plays")
    library.recordPlay(revision: short.audioRevision, started: Date(), seconds: 31)
    library.recordPlay(revision: short.audioRevision, started: Date(), seconds: 31)
    library.recordPlay(revision: "no such revision", started: Date(), seconds: 31)
    func plays(_ name: String) -> Int { library.assets.first { $0.name == name }?.plays ?? -1 }
    check(plays("short") == 2 && plays("long") == 0, "two plays of one recording show on that recording only (short \(plays("short")), long \(plays("long")))")
    library = LibraryStore(directory: storeDir)
    check(plays("short") == 2, "the count survives reopening the library (\(plays("short")))")
    var replaced = short; replaced.audioRevision = "replaced-audio"
    try! store.upsert(replaced)
    library = LibraryStore(directory: storeDir)
    check(plays("short") == 0, "when the file's audio is replaced the old plays are not counted against the new audio (\(plays("short")))")

    // MARK: a real playback through the session
    let session = SessionModel()
    session.setMuted(true)
    var events: [(String, Double)] = []
    session.onPlayed = { revision, _, seconds in events.append((revision, seconds)) }
    session.audition(short)
    session.setMuted(true)
    await pump(3.2)
    check(events.count == 1 && events.first?.0 == short.audioRevision, "a 2 s recording played to the end reports exactly one play (\(events.count))")
    check((events.first?.1 ?? 0) >= 1.0 && (events.first?.1 ?? 9) < 1.6, String(format: "...after half its length, heard %.2f s", events.first?.1 ?? 0))

    events.removeAll()
    session.audition(long)
    session.setMuted(true)
    await pump(0.8)
    session.toggle()
    check(!session.isPlaying, "the recording is paused")
    await pump(5.0)
    check(events.isEmpty, "5 s of pause adds no listening, so an 8 s recording heard for under 1 s has no play (\(events.count))")
    session.toggle(); session.setMuted(true)
    await pump(3.6)
    check(events.count == 1 && events.first?.0 == long.audioRevision, "resumed and heard for half of it, the recording counts once (\(events.count))")
    session.stop()
    events.removeAll()
    session.audition(long)
    session.setMuted(true)
    await pump(1.0)
    session.seek(toSeconds: 6)
    await pump(1.2)
    session.stop()
    check(events.isEmpty, "a seek forward does not count the skipped part as heard (about 2 s heard of 8)")
    print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
}
Task { @MainActor in await run() }
RunLoop.main.run()
