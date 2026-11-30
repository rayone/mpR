import Foundation
setvbuf(stdout, nil, _IOLBF, 0)
// Embeds a COPY of the real library with the DCLAP worker, so measurements (Tests/DJSparkReal with MPR_LIBRARY_DIR) can use sound
// vectors without touching the live database or the running app. The copy lives at a fixed path and is reused: a run embeds only
// the revisions that are still missing, so the first run takes minutes and later runs seconds.
//   MPR_SCRATCH_LIBRARY  where the copy lives (default /tmp/mpr-dclap-lib)
//   MPR_LIBRARY_DIR      the library to copy from (default ~/Library/Application Support/mpR)
// Not part of the ordinary run: it copies a library and takes minutes. Set MPR_SOUND_HARNESS=1 to run it.
guard ProcessInfo.processInfo.environment["MPR_SOUND_HARNESS"] == "1" else {
    print("SKIP: sound harness is off (set MPR_SOUND_HARNESS=1 to copy a library and embed it)"); exit(0)
}
let fm = FileManager.default
let repoRoot = ProcessInfo.processInfo.environment["MPR_ROOT"] ?? fm.currentDirectoryPath
if ProcessInfo.processInfo.environment["MPR_RUNTIME"] == nil { setenv("MPR_RUNTIME", repoRoot + "/worker/runtime", 1) }
guard BundledRuntime.root != nil, SoundWorker.packAvailable else {
    print("SKIP: the bundled runtime or the DCLAP model pack (\(SoundWorker.packDirectory.path)) is not installed"); exit(0)
}
let source = ProcessInfo.processInfo.environment["MPR_LIBRARY_DIR"] ?? NSHomeDirectory() + "/Library/Application Support/mpR"
let scratch = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MPR_SCRATCH_LIBRARY"] ?? "/tmp/mpr-dclap-lib")
guard fm.fileExists(atPath: source + "/library.sqlite") || fm.fileExists(atPath: source + "/mpr.sqlite") else { print("SKIP: no library at \(source)"); exit(0) }
if !fm.fileExists(atPath: scratch.appendingPathComponent("library.sqlite").path) && !fm.fileExists(atPath: scratch.appendingPathComponent("mpr.sqlite").path) {
    try! fm.createDirectory(at: scratch, withIntermediateDirectories: true)
    for f in ["library.sqlite", "library.sqlite-wal", "library.sqlite-shm", "mpr.sqlite", "mpr.sqlite-wal", "mpr.sqlite-shm", "analysis.sqlite", "analysis.sqlite-wal", "analysis.sqlite-shm"] where fm.fileExists(atPath: source + "/" + f) {
        try! fm.copyItem(atPath: source + "/" + f, toPath: scratch.appendingPathComponent(f).path)
    }
    print("copied the library to \(scratch.path)")
}
let store = try! Store(directory: scratch)
let assets = ((try? store.loadAssets()) ?? []).filter { $0.isAvailable }
let done = store.embeddedRevisions(model: SoundEmbedding.currentModel, preprocessing: SoundEmbedding.currentPreprocessing)
var seen = Set<String>(), todo: [(revision: String, path: String)] = []
for a in assets where !done.contains(a.audioRevision) { if let p = a.playablePath, seen.insert(a.audioRevision).inserted { todo.append((a.audioRevision, p)) } }
print("\(assets.count) available recordings, \(done.count) revisions already embedded, \(todo.count) to do")
let worker = SoundWorker(cacheDir: scratch.appendingPathComponent("numba-cache"))
defer { worker.terminate() }
var failures = 0, windows = 0
let started = Date()
for (i, item) in todo.enumerated() {
    do {
        let e = try worker.embed(path: item.path)
        try store.publishEmbedding(e, revision: item.revision)
        windows += e.windowCount
    } catch { failures += 1; print("  FAIL \((item.path as NSString).lastPathComponent): \(error.localizedDescription)") }
    if (i + 1) % 20 == 0 || i + 1 == todo.count { print(String(format: "  %d / %d  (%.0f s)", i + 1, todo.count, Date().timeIntervalSince(started))) }
}
let seconds = Date().timeIntervalSince(started)
let total = store.embeddedRevisions(model: SoundEmbedding.currentModel, preprocessing: SoundEmbedding.currentPreprocessing).count
print(String(format: "embedded %d files, %d windows in %.0f s; %d failed; %d revisions now have vectors", todo.count - failures, windows, seconds, failures, total))
exit(failures == 0 ? 0 : 1)
