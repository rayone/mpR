print("SKIP: analysis moved to the mpr-analysis plugin; the worker no longer analyses a file")
exit(0)
import Foundation
setvbuf(stdout, nil, _IOLBF, 0)
// Every extension the indexer accepts (`AudioFiles.extensions`) must also be analysable: a file the Library lists but the worker
// cannot decode never gets tempo, key or loudness, and DJ Spark plans it blind. One 20 s fixture per extension, analysed by the
// real worker. The list comes from AudioFiles, so adding a format there without a decoder fails here.
var failures = 0
func check(_ ok: Bool, _ message: String) { if ok { print("  ok: \(message)") } else { print("  FAIL: \(message)"); failures += 1 } }
let fm = FileManager.default
let root = ProcessInfo.processInfo.environment["MPR_ROOT"] ?? fm.currentDirectoryPath
if ProcessInfo.processInfo.environment["MPR_RUNTIME"] == nil { setenv("MPR_RUNTIME", root + "/worker/runtime", 1) }
guard let runtime = BundledRuntime.root else { print("SKIP: no bundled analysis runtime (run worker/setup.sh)"); exit(0) }
let dir = fm.temporaryDirectory.appendingPathComponent("mpr-formats-\(UUID().uuidString)")
try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: dir) }

func run(_ executable: String, _ arguments: [String], environment: [String: String] = [:]) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: executable)
    p.arguments = arguments
    p.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
    p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
    try! p.run(); p.waitUntilExit()
    return p.terminationStatus == 0
}

// 20 s at 48 kHz stereo: a 220 Hz tone with a click on every beat at 120 BPM, so there is pitch and pulse to analyse.
let seconds = 20.0
let source = dir.appendingPathComponent("source.wav")
check(run(BundledRuntime.python(in: runtime).path, ["-c", """
import numpy as np, soundfile as sf, sys
sr = 48000; t = np.arange(int(sr * 20)) / sr
x = 0.2 * np.sin(2 * np.pi * 220 * t)
for b in np.arange(0, 20, 0.5): i = int(b * sr); x[i:i + 480] += 0.6 * np.exp(-np.arange(480) / 60)
sf.write(sys.argv[1], np.stack([x, x], axis=1).astype(np.float32), sr, subtype="PCM_16")
""", source.path], environment: ["PYTHONPATH": runtime.appendingPathComponent("site-packages").path]), "the source fixture is written")

/// How each extension's fixture is made: afconvert file and data formats, or nil to let soundfile write it.
let afconvertFormat: [String: (file: String, data: String)] = [
    "wav": ("WAVE", "LEI16@48000"), "aif": ("AIFF", "BEI16@48000"), "aiff": ("AIFF", "BEI16@48000"), "caf": ("caff", "LEI16@48000"),
    "m4a": ("m4af", "aac"), "aac": ("adts", "aac"), "flac": ("flac", "flac"),
]
for ext in AudioFiles.extensions.sorted() {
    let file = dir.appendingPathComponent("fixture.\(ext)")
    let made: Bool
    if let f = afconvertFormat[ext] {
        made = run("/usr/bin/afconvert", ["-f", f.file, "-d", f.data, source.path, file.path])
    } else if ext == "mp3" {
        made = run(BundledRuntime.python(in: runtime).path, ["-c", "import soundfile as sf, sys; x, sr = sf.read(sys.argv[1]); sf.write(sys.argv[2], x, sr, format='MP3', subtype='MPEG_LAYER_III')", source.path, file.path],
                   environment: ["PYTHONPATH": runtime.appendingPathComponent("site-packages").path])
    } else {
        check(false, "\(ext): the test has no way to make a fixture; add one here"); continue
    }
    guard made else { check(false, "\(ext): fixture could not be written"); continue }
    let worker = AnalysisWorker(cacheDir: dir.appendingPathComponent("nc"))
    defer { worker.terminate() }
    do {
        let result = try JSONSerialization.jsonObject(with: worker.run(path: file.path)) as? [String: Any] ?? [:]
        let duration = result["durationSeconds"] as? Double ?? 0
        let lufs = result["lufs"] as? Double
        check(abs(duration - seconds) < 0.2 && lufs != nil && result["camelot"] as? String != nil,
              String(format: "%@ is analysed: %.2f s, %@ LUFS, key %@", ext, duration, lufs.map { String(format: "%.1f", $0) } ?? "none", result["camelot"] as? String ?? "none"))
    } catch {
        check(false, "\(ext) is analysed: \(error.localizedDescription)")
    }
}
print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
