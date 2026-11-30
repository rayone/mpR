import Foundation
import CryptoKit

setvbuf(stdout, nil, _IOLBF, 0)
var failures = 0
func check(_ ok: Bool, _ message: String, line: Int = #line) {
    if ok { print("  ok: \(message)") } else { print("  FAIL (line \(line)): \(message)"); failures += 1 }
}

func makeBytes(_ count: Int, seed: UInt8) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) }) }
func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

let urlA = URL(string: "https://example.test/a.bin")!, urlB = URL(string: "https://example.test/b.bin")!
let dataA = makeBytes(3000, seed: 1), dataB = makeBytes(5000, seed: 2)
let served = [urlA: dataA, urlB: dataB]

func makePack(shaOfA: String? = nil, sizeOfA: Int = 3000) -> ModelPack {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mpr-components-\(UUID().uuidString)")
    return ModelPack(id: "test", directory: dir, files: [
        .init(name: "a.bin", url: urlA, sha256: shaOfA ?? hex(dataA), bytes: Int64(sizeOfA)),
        .init(name: "b.bin", url: urlB, sha256: hex(dataB), bytes: Int64(dataB.count))])
}
func file(_ pack: ModelPack, _ name: String) -> URL { pack.directory.appendingPathComponent(name) }
func read(_ pack: ModelPack, _ name: String) -> Data? { try? Data(contentsOf: file(pack, name)) }
func exists(_ pack: ModelPack, _ name: String) -> Bool { FileManager.default.fileExists(atPath: file(pack, name).path) }
func plant(_ pack: ModelPack, _ name: String, _ data: Data) throws {
    try FileManager.default.createDirectory(at: pack.directory, withIntermediateDirectories: true)
    try data.write(to: file(pack, name))
}
func install(_ pack: ModelPack, _ transport: PackTransport) async throws {
    try await ModelPackInstaller.install(pack, transport: transport) { _, _ in }
}
func message(_ error: Error) -> String { (error as? ModelPackInstaller.Failure)?.errorDescription ?? "\(error)" }

final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock(); private var all: [(Int64, Int64)] = []
    func add(_ done: Int64, _ total: Int64) { lock.lock(); all.append((done, total)); lock.unlock() }
    var last: (Int64, Int64)? { lock.lock(); defer { lock.unlock() }; return all.last }
}

// An empty folder lacks both files; the download size is the sum of the pinned sizes.
let fresh = makePack()
check(!fresh.isInstalled && fresh.missing.count == 2 && fresh.downloadBytes == 8000, "an empty folder lacks both files (8000 bytes to fetch)")

// A complete download is verified, published under its final names and leaves no partial file.
let log = ProgressLog()
let full = MemoryTransport(served)
try await ModelPackInstaller.install(fresh, transport: full) { log.add($0, $1) }
check(fresh.isInstalled && read(fresh, "a.bin") == dataA && read(fresh, "b.bin") == dataB, "a full download installs both files byte for byte")
check(!exists(fresh, "a.bin.part") && !exists(fresh, "b.bin.part"), "no .part file is left behind")
check(log.last?.0 == 8000 && log.last?.1 == 8000, "progress ends at 8000 of 8000")

// Files that are already present are not fetched again.
let again = MemoryTransport(served)
try await install(fresh, again)
check(again.offsets.isEmpty, "installing over a complete pack opens no connection")

// A file with the right name and the wrong size is not trusted, and is replaced.
let wrongSize = makePack()
try plant(wrongSize, "a.bin", Data(count: 10))
check(wrongSize.missing.map(\.name) == ["a.bin", "b.bin"], "a file of the wrong size counts as missing")
try await install(wrongSize, MemoryTransport(served))
check(read(wrongSize, "a.bin") == dataA, "the wrong-size file was replaced by the real one")

// A dropped connection leaves a partial file, and the next attempt asks only for the rest.
let dropped = makePack()
let flaky = MemoryTransport(served, cutAfter: 1400)
do { try await install(dropped, flaky); check(false, "a dropped connection should throw") } catch {
    check(error is MemoryTransport.Dropped, "a dropped connection reports the transport error (\(message(error)))")
}
check(!exists(dropped, "a.bin") && (read(dropped, "a.bin.part")?.count ?? 0) == 1400, "the 1400 bytes received are kept as a.bin.part")
let resume = MemoryTransport(served)
try await install(dropped, resume)
check(resume.offsets.first == 1400, "the resumed request starts at byte 1400 (asked from \(resume.offsets.first ?? -1))")
check(dropped.isInstalled && read(dropped, "a.bin") == dataA && read(dropped, "b.bin") == dataB, "the resumed download is byte for byte the original")

// A server that ignores Range sends the whole file; the installer starts over instead of appending to the old bytes.
let noRange = makePack()
try plant(noRange, "a.bin.part", dataA.prefix(1000))
try await install(noRange, MemoryTransport(served, ignoreRange: true))
check(read(noRange, "a.bin") == dataA, "a server without range support still yields the right file")

// A download whose bytes do not match the pinned hash is discarded, never installed.
let tampered = makePack(shaOfA: hex(makeBytes(3000, seed: 99)))
do { try await install(tampered, MemoryTransport(served)); check(false, "a checksum mismatch should throw") } catch {
    check(message(error).contains("checksum"), "a checksum mismatch says so (\(message(error)))")
}
check(!exists(tampered, "a.bin") && !exists(tampered, "a.bin.part"), "the mismatching file is not installed and its partial is removed")

// A corrupt partial file of full length must not trap the installer in a loop: it is rejected once, then fetched afresh.
let corrupt = makePack()
try plant(corrupt, "a.bin.part", makeBytes(3000, seed: 77))
do { try await install(corrupt, MemoryTransport(served)); check(false, "a corrupt partial should throw") } catch {
    check(message(error).contains("checksum"), "a corrupt full-length partial is rejected by its checksum")
}
let retry = MemoryTransport(served)
try await install(corrupt, retry)
check(retry.offsets.first == 0 && read(corrupt, "a.bin") == dataA, "the next attempt downloads from byte 0 and succeeds")

// More bytes than pinned: refuse and drop the partial.
let tooLong = makePack(sizeOfA: 2900)
do { try await install(tooLong, MemoryTransport(served)); check(false, "an overlong download should throw") } catch {
    check(message(error).contains("longer than expected") && !exists(tooLong, "a.bin.part"), "an overlong download is refused and discarded")
}

// Cancelling keeps what was fetched, throws CancellationError, and a later run resumes from there.
let cancelled = makePack()
let slow = MemoryTransport(served, stall: true)
let job = Task { try await ModelPackInstaller.install(cancelled, transport: slow) { _, _ in } }
var waited = 0
func partSize() -> Int { ((try? FileManager.default.attributesOfItem(atPath: file(cancelled, "a.bin.part").path))?[.size] as? NSNumber)?.intValue ?? 0 }
while partSize() < 700 && waited < 100 { try await Task.sleep(for: .milliseconds(50)); waited += 1 }
job.cancel()
let outcome = await job.result
if case .failure(let error) = outcome { check(error is CancellationError, "cancelling throws CancellationError (\(error))") } else { check(false, "cancelling should throw") }
check(!exists(cancelled, "a.bin") && partSize() >= 700, "the cancelled download keeps its partial file (\(partSize()) bytes)")
let afterCancel = MemoryTransport(served)
try await install(cancelled, afterCancel)
check(afterCancel.offsets.first.map { $0 >= 700 } == true && cancelled.isInstalled && read(cancelled, "a.bin") == dataA,
      "after a cancel the next run resumes from the partial file (asked from \(afterCancel.offsets.first ?? -1))")

// Which optional parts an analysis request offers.
func plan(sound: Bool = false, bench: Bool = false, analysis: Bool = false, mp3: Bool = true, declined: Set<Component> = []) -> [Component] {
    ComponentPlan.needed(soundPackInstalled: sound, songBenchInstalled: bench, analysisInstalled: analysis, mp3ScoresMissing: mp3, declined: declined)
}
check(plan() == [.analysisPlugin, .soundPack, .songBench], "with nothing installed and an unscored MP3, all three parts are offered")
check(plan(sound: true, bench: true, analysis: true).isEmpty, "with everything installed, nothing is offered")
check(plan(mp3: false) == [.analysisPlugin, .soundPack], "SongBench is not offered when no requested file is an unscored MP3")
check(plan(declined: [.soundPack]) == [.analysisPlugin, .songBench], "a part the listener turned down is not offered again")
check(plan(sound: true, analysis: true) == [.songBench] && plan(bench: true, analysis: true) == [.soundPack], "an installed part is not offered")
check(ComponentPlan.defaultChoice([.analysisPlugin, .soundPack, .songBench]) == [.analysisPlugin, .soundPack], "the sheet starts with analysis and the sound pack on, and SongBench off")
check(ComponentPlan.defaultChoice([.songBench]).isEmpty, "when only SongBench is offered, nothing is switched on, so the button stays disabled")

// The pins used by the downloader match the pins `analyzeR` checks before loading DCLAP.
let root = ProcessInfo.processInfo.environment["MPR_ROOT"] ?? FileManager.default.currentDirectoryPath
let source = (try? String(contentsOfFile: root + "/Resources/plugins/analyzer/src/artifact.py", encoding: .utf8)) ?? ""
let pattern = try! NSRegularExpression(
    pattern: "\"(model_epoch_36\\.onnx(?:\\.data)?|clap_text_model\\.onnx|tokenizer\\.json)\"[^)]*\"([0-9a-f]{64})\"",
    options: [.dotMatchesLineSeparators]
)
var pinned: [String: String] = [:]
for match in pattern.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
    pinned[String(source[Range(match.range(at: 1), in: source)!])] = String(source[Range(match.range(at: 2), in: source)!])
}
let swiftPins = Dictionary(uniqueKeysWithValues: ModelPack.dclap.files.map { ($0.name, $0.sha256) })
check(!pinned.isEmpty && pinned == swiftPins, "ModelPack.dclap and analyzer/src/artifact.py pin the same four SHA-256 values")

// If the real pack is on this machine, its files must match the Swift pins in size and hash. That proves the pinned sizes.
let real = ModelPack.dclap
if real.isInstalled {
    var allMatch = true
    for pinnedFile in real.files {
        let digest = (try? Data(contentsOf: real.directory.appendingPathComponent(pinnedFile.name), options: .mappedIfSafe)).map(hex)
        if digest != pinnedFile.sha256 { allMatch = false; print("  note: \(pinnedFile.name) hashes to \(digest ?? "nil")") }
    }
    check(allMatch, "the installed DCLAP pack matches the Swift pins in size and SHA-256")
} else {
    print("  note: no DCLAP pack on this machine, so the real files were not compared with the pins")
}

print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
