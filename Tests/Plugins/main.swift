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
setenv("MPR_TEST_SITE", runtime + "/site-packages", 1)
guard fm.isExecutableFile(atPath: runtime + "/python/bin/python3") else {
    print("SKIP: no bundled Python runtime at \(runtime)"); exit(0)
}

let tmp = fm.temporaryDirectory.appendingPathComponent("mpr-plugins-\(UUID().uuidString)")
let pluginsRoot = tmp.appendingPathComponent("plugins")
try! fm.createDirectory(at: pluginsRoot, withIntermediateDirectories: true)

/// Lays out an installed plugin the way `install` leaves it, except `venv/bin/python3` links to the bundled runtime so
/// no network or uv is needed. `run` is the manifest's run command.
func installStub(id: String, version: String = "1.0.0", minOS: String = "26.0", run: [String]? = nil) -> URL {
    let folder = pluginsRoot.appendingPathComponent(id).appendingPathComponent(version)
    try! fm.createDirectory(at: folder.appendingPathComponent("src"), withIntermediateDirectories: true)
    try! fm.createDirectory(at: folder.appendingPathComponent("venv/bin"), withIntermediateDirectories: true)
    try! fm.createSymbolicLink(atPath: folder.appendingPathComponent("venv/bin/python3").path,
                               withDestinationPath: runtime + "/python/bin/python3")
    for (from, to) in [("/Tests/Plugins/stub/plugin.py", "plugin.py"), ("/Resources/plugins/sdk/plugin_rpc.py", "plugin_rpc.py"),
                       ("/Resources/plugins/songbench/src/score_tags.py", "score_tags.py")] {
        try! fm.copyItem(atPath: root + from, toPath: folder.appendingPathComponent("src/" + to).path)
    }
    let manifest: [String: Any] = [
        "id": id, "name": id, "version": version, "protocol": 1, "capabilities": ["stub.echo", "evaluate.song"],
        "run": run ?? ["venv/bin/python3", "src/plugin.py"], "python": "3.12",
        "platform": ["os": "macos", "arch": "arm64", "min_os": minOS],
        "license": ["name": "Test", "file": "LICENSE.txt", "commercial_use": true],
        "models": [], "memory_estimate_bytes": 100_000_000,
    ]
    try! JSONSerialization.data(withJSONObject: manifest).write(to: folder.appendingPathComponent("plugin.json"))
    return folder
}

@MainActor func eventually(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while !condition() { if Date() > end { return false }; try? await Task.sleep(for: .milliseconds(50)) }
    return true
}

@MainActor func makeHost(_ name: String) -> PluginHost {
    let defaults = UserDefaults(suiteName: "mpr-plugin-test-\(UUID().uuidString)")!
    let host = PluginHost(root: pluginsRoot, bundleRoot: tmp.appendingPathComponent("none"), uv: nil, defaults: defaults)
    host.onLog = { isError, message in if isError { print("    [host error] \(message)") } else { print("    [host] \(message)") } }
    return host
}

@MainActor func run() async {
    // MARK: Manifest validation: the host refuses what it must not execute.
    func manifest(_ patch: [String: Any]) -> PluginManifest {
        var base: [String: Any] = ["id": "good", "name": "Good", "version": "1.0.0", "protocol": 1, "capabilities": [],
                                   "run": ["venv/bin/python3"], "license": ["name": "x", "file": "x", "commercial_use": true],
                                   "models": [], "platform": ["os": "macos", "arch": "arm64", "min_os": "26.0"]]
        base.merge(patch) { _, new in new }
        return try! JSONDecoder().decode(PluginManifest.self, from: JSONSerialization.data(withJSONObject: base))
    }
    func rejects(_ patch: [String: Any], folder: String? = nil, versionFolder: URL? = nil) -> Bool {
        (try? manifest(patch).validate(protocolVersion: 1, folderName: folder, versionFolder: versionFolder)) == nil
    }
    let folder = URL(fileURLWithPath: "/tmp/p/good/1.0.0")
    check(!rejects([:], folder: "good", versionFolder: folder), "a well-formed manifest is accepted")
    check(rejects(["id": "../evil"]), "an id with path characters is rejected")
    check(rejects(["id": "Good"]), "an id with capitals is rejected")
    check(rejects([:], folder: "other"), "a folder name that differs from the id is rejected")
    check(rejects(["protocol": 2]), "another protocol version is rejected")
    check(rejects(["platform": ["os": "macos", "arch": "arm64", "min_os": "99.0"]]), "a plugin needing a newer macOS is rejected")
    check(rejects(["platform": ["os": "macos", "arch": "x86_64", "min_os": "26.0"]]), "an Intel-only plugin is rejected")
    check(rejects(["run": ["../../bin/sh"]], versionFolder: folder), "a run command that climbs out of the folder is rejected")
    check(rejects(["run": ["/bin/sh"]], versionFolder: folder), "an absolute run command is rejected")

    // MARK: Session, environment, errors.
    _ = installStub(id: "stub")
    let host = makeHost("stub")
    check(host.installed["stub"] != nil, "an installed plugin folder is discovered")
    var rejected = false
    host.onLog = { isError, message in if isError, message.contains("evil") { rejected = true } }
    _ = installStub(id: "evil", minOS: "99.0")
    host.refresh()
    check(host.installed["evil"] == nil && rejected, "an installed plugin that fails validation is ignored and logged")
    host.onLog = nil
    host.setEnabled("stub", true)
    check(host.isActive("stub"), "an enabled installed plugin is active")

    var progress: [String] = []
    do {
        let result = try await host.run("stub", "stub.echo", params: ["value": 41]) { stage, fraction, _ in
            progress.append("\(stage) \(fraction ?? -1)")
        }
        check(result["value"] as? Int == 41 && result["schema"] as? String == "stub.echo/1", "a job returns the plugin's result")
        check(progress == ["work 0.5"], "progress notifications reach the caller: \(progress)")
        check(result["offline"] as? String == "1", "a job runs with HF_HUB_OFFLINE set")
        check(result["network"] is NSNull, "a job is not given PLUGIN_ALLOW_NETWORK; only setup is")
        check((result["data"] as? String)?.hasSuffix("/stub/data") == true, "PLUGIN_DATA is the plugin's data folder")
        check(fm.fileExists(atPath: pluginsRoot.appendingPathComponent("stub/data/calls.log").path),
              "the plugin could write into its data folder")
    } catch { check(false, "stub.echo failed: \(error.localizedDescription) (stray stdout lines must not break a session)") }

    do {
        _ = try await host.run("stub", "stub.bad", params: [:])
        check(false, "stub.bad should fail")
    } catch let failure as PluginHost.JobFailure {
        check(failure.code == -32002 && failure.errorDescription == "That file is not music", "a plugin error keeps its code and message")
    } catch { check(false, "unexpected error \(error)") }

    do {
        _ = try await host.run("stub", "stub.nope", params: [:])
        check(false, "an unknown method should fail")
    } catch let failure as PluginHost.JobFailure { check(failure.code == -32601, "an unknown method is answered with -32601") }
    catch { check(false, "unexpected error \(error)") }

    // MARK: Cancel: the plugin stops a running job and answers -32800.
    let slow = Task { try await host.run("stub", "stub.slow", params: [:]) }
    _ = await eventually(5) { host.runningJob != nil && host.runningJob?.requestId != nil }
    let started = Date()
    slow.cancel()
    do {
        _ = try await slow.value
        check(false, "a cancelled job should throw")
    } catch let failure as PluginHost.JobFailure {
        check(failure.isCancelled && Date().timeIntervalSince(started) < 5, "cancel stops a running job promptly with -32800")
    } catch { check(false, "unexpected error \(error)") }
    do {
        _ = try await host.run("stub", "stub.echo", params: ["value": 1])
        check(true, "the session is still usable after a cancel")
    } catch { check(false, "session unusable after cancel: \(error.localizedDescription)") }

    // MARK: Lifetime: with no linger, a process ends with its last job; a batch keeps it between jobs.
    func pid(_ result: [String: Any]) -> Int { result["pid"] as? Int ?? -1 }
    host.stopAll()
    let first = pid(try! await host.run("stub", "stub.echo", params: [:]))
    _ = await eventually(5) { host.sessions["stub"] == nil }
    check(host.sessions["stub"] == nil, "with no batch the plugin process ends after its job, so its model is not held")
    let second = pid(try! await host.run("stub", "stub.echo", params: [:]))
    check(first != second, "the next job starts a fresh process (\(first) then \(second))")
    host.setBatch("stub", active: true)
    let third = pid(try! await host.run("stub", "stub.echo", params: [:]))
    let fourth = pid(try! await host.run("stub", "stub.echo", params: [:]))
    check(third == fourth && host.sessions["stub"] != nil, "inside a batch the process stays loaded between jobs")
    host.setBatch("stub", active: false)
    _ = await eventually(5) { host.sessions["stub"] == nil }
    check(host.sessions["stub"] == nil, "when the batch ends the process ends: nothing stays in memory")

    // MARK: Memory: the lifetime peak is measured from outside and kept.
    _ = try? await host.run("stub", "stub.big", params: [:])
    let measured = host.measurements("stub")
    check((measured?.jobPeakBytes ?? 0) >= 150_000_000, "the measured job peak covers the 200 MB the job touched: \(measured?.jobPeakBytes ?? 0)")
    check(host.memoryNeed("stub") == measured?.jobPeakBytes, "a measured peak replaces the manifest estimate")

    // MARK: SongBench through the library, with the real tag writer.
    _ = installStub(id: "songbench")
    host.refresh()
    host.setEnabled("songbench", true)
    let libDir = tmp.appendingPathComponent("library")
    let mp3 = tmp.appendingPathComponent("song.mp3"), wav = tmp.appendingPathComponent("song.wav")
    let make = Process()
    make.executableURL = URL(fileURLWithPath: runtime + "/python/bin/python3")
    make.environment = ProcessInfo.processInfo.environment.merging(["PYTHONPATH": runtime + "/site-packages"]) { _, new in new }
    make.arguments = ["-c", """
import numpy as np, soundfile as sf, sys
t = np.arange(48000 * 3, dtype=np.float32) / 48000
x = 0.05 * (np.sin(2 * np.pi * 440 * t) + np.sin(2 * np.pi * 660 * t))
sf.write(sys.argv[1], x, 48000, format="MP3", subtype="MPEG_LAYER_III")
sf.write(sys.argv[2], x, 48000)
""", mp3.path, wav.path]
    try! make.run(); make.waitUntilExit()
    check(make.terminationStatus == 0, "disposable MP3 and WAV fixtures are generated")

    let library = LibraryStore(directory: libDir, plugins: host)
    library.songBenchMemoryFloor = 0
    let lib = library.createLibrary(name: "Test")
    library.add([mp3, wav], to: lib)
    check(await eventually(60) { !library.isIndexing && !library.isAnalysing && library.assets.count == 2 }, "both files are indexed")
    let song = library.assets.first { $0.name.hasPrefix("song") && $0.locations[0].path.hasSuffix(".mp3") }!
    let wave = library.assets.first { $0.locations[0].path.hasSuffix(".wav") }!
    let revision = song.audioRevision
    let sizeBefore = song.locations[0].size
    check(song.songBenchScore == nil, "the fixture has no SongBench score yet")

    library.requestSongBenchScoring(ids: [song.id])
    let scored = await eventually(60) { library.assets.first { $0.id == song.id }?.songBenchScore != nil }
    let after = library.assets.first { $0.id == song.id }!
    check(scored && after.songBenchScore == 7.0, "the plugin's score reaches the library: \(String(describing: after.songBenchScore))")
    check(after.audioRevision == revision, "writing the scores into the MP3 left its audio revision unchanged")
    let onDisk = try! WrittenFile.stamp(URL(fileURLWithPath: after.locations[0].path))
    check(onDisk.size != sizeBefore, "the plugin really rewrote the file (size \(sizeBefore) to \(onDisk.size))")
    check(after.locations[0].size == onDisk.size && after.locations[0].modified == onDisk.modified,
          "the library stored the file's new size and date, so the next job does not call it changed")
    check(try! Indexer.audioRevision(of: URL(fileURLWithPath: after.locations[0].path), size: onDisk.size) == revision,
          "an independent recomputation of the audio revision matches")
    let tags = try! await Indexer.embeddedID3Tags(URL(fileURLWithPath: after.locations[0].path))
    check(tags["TXXX:SB_SCORE_OVERALL"] == "7" && tags["TXXX:SB_MELODY"] == "7", "an independent reader finds the SB_* tags in the file")
    check(await eventually(10) { host.sessions["songbench"] == nil && host.runningJob == nil },
          "SongBench's process has ended once the batch is done")

    // A repeat request does not run the plugin again for a file that already has its score.
    let calls = pluginsRoot.appendingPathComponent("songbench/data/calls.log")
    func evaluations() -> Int {
        ((try? String(contentsOf: calls, encoding: .utf8)) ?? "").split(separator: "\n").filter { $0 == "evaluate.song" }.count
    }
    check(evaluations() == 1, "one scored song ran the plugin once")
    library.requestSongBenchScoring(ids: [song.id])
    try? await Task.sleep(for: .seconds(1))
    check(evaluations() == 1, "asking again does not rescore a song that has its scores")

    // A WAV tag write would change its audio revision (`Indexer.audioRevision` strips ID3 tags from MP3 only), so
    // SongBench refuses it and leaves the file alone.
    let waveURL = URL(fileURLWithPath: wave.locations[0].path)
    let waveBytes = try! Data(contentsOf: waveURL)
    library.requestSongBenchScoring(ids: [wave.id])
    check(await eventually(30) { library.songBenchError?.contains("MP3") == true }, "a WAV is refused with a reason")
    check(try! Data(contentsOf: waveURL) == waveBytes && library.assets.first { $0.id == wave.id }?.songBenchScore == nil,
          "the refused WAV is untouched and unscored")
    check(evaluations() == 1, "the plugin was never asked to score the WAV")

    // Two more MP3s with different audio, so each is its own asset.
    func makeMP3(_ name: String, _ hertz: Double) -> URL {
        let url = tmp.appendingPathComponent(name)
        let generator = Process()
        generator.executableURL = URL(fileURLWithPath: runtime + "/python/bin/python3")
        generator.environment = ProcessInfo.processInfo.environment.merging(["PYTHONPATH": runtime + "/site-packages"]) { _, new in new }
        generator.arguments = ["-c", """
import numpy as np, soundfile as sf, sys
t = np.arange(48000 * 3, dtype=np.float32) / 48000
sf.write(sys.argv[1], 0.05 * np.sin(2 * np.pi * float(sys.argv[2]) * t), 48000, format="MP3", subtype="MPEG_LAYER_III")
""", url.path, String(hertz)]
        try! generator.run(); generator.waitUntilExit()
        return url
    }
    let busyFile = makeMP3("busy.mp3", 523), staleFile = makeMP3("stale.mp3", 784)
    library.add([busyFile, staleFile], to: lib)
    check(await eventually(90) { !library.isIndexing && !library.isAnalysing && library.assets.count == 4 },
          "two more MP3s are indexed")
    func asset(ending name: String) -> Asset { library.assets.first { $0.locations[0].path.hasSuffix(name) }! }
    let busy = asset(ending: "busy.mp3"), stale = asset(ending: "stale.mp3")
    check(await eventually(30) {
        [busy.id, stale.id].allSatisfy { id in (library.assets.first { $0.id == id }?.tech?.tagReaderVersion ?? 0) >= 1 }
    }, "embedded tags of both new files are read")

    // A file another writer holds (here: the gate that the tag writer also takes) is skipped and retried, never written
    // to at the same time.
    let busyPath = busy.locations[0].path
    check(PathGate.shared.tryAcquire(busyPath), "the test takes the file's gate, as the tag writer would")
    library.requestSongBenchScoring(ids: [busy.id])
    try? await Task.sleep(for: .seconds(1.5))
    check(library.assets.first { $0.id == busy.id }?.songBenchScore == nil && evaluations() == 1,
          "a file held by another writer is not scored meanwhile")
    PathGate.shared.release(busyPath)
    check(await eventually(30) { library.assets.first { $0.id == busy.id }?.songBenchScore == 7.0 },
          "once the other writer lets go, the file is scored")
    check(evaluations() == 2, "the plugin ran once for it")

    // A file that changed behind the library's back is refused, and the plugin never touches it.
    var grown = try! Data(contentsOf: staleFile)
    grown.append(Data(count: 64))
    try! grown.write(to: staleFile)
    library.requestSongBenchScoring(ids: [stale.id])
    check(await eventually(30) { library.songBenchError?.contains("changed since indexing") == true },
          "a file changed since indexing is refused with a reason")
    check(try! Data(contentsOf: staleFile) == grown && library.assets.first { $0.id == stale.id }?.songBenchScore == nil
          && evaluations() == 2, "the changed file is untouched, unscored and never sent to the plugin")

    // MARK: A request for a recording whose embedded tags were never read.
    // Scoring needs the tags read first. The request must stay open until that read has finished, or it scores nothing.
    let raceFile = makeMP3("race.mp3", 330)
    let raceDir = tmp.appendingPathComponent("race-library")
    let raceAsset = try! Indexer.probe(raceFile)
    try! Store(directory: raceDir).upsert(raceAsset)
    let raceLibrary = LibraryStore(directory: raceDir, plugins: host)
    raceLibrary.songBenchMemoryFloor = 0
    check(raceLibrary.assets.first?.tech?.tagReaderVersion == nil, "the recording's tags have not been read yet")
    raceLibrary.requestSongBenchScoring(ids: [raceAsset.id])
    check(await eventually(60) { raceLibrary.assets.first?.songBenchScore == 7.0 },
          "one request reads the tags and then scores a recording whose tags were never read")
    check(evaluations() == 3, "the plugin ran once for it")

    // MARK: Install and update, with a stand-in for uv so the real install code runs without a network.
    let bundle = tmp.appendingPathComponent("bundle")
    let installRoot = tmp.appendingPathComponent("install-root")
    try! fm.createDirectory(at: bundle.appendingPathComponent("sdk"), withIntermediateDirectories: true)
    try! fm.copyItem(atPath: root + "/Resources/plugins/sdk/plugin_rpc.py", toPath: bundle.appendingPathComponent("sdk/plugin_rpc.py").path)
    let uvLog = tmp.appendingPathComponent("uv.log")
    let fakeUV = tmp.appendingPathComponent("uv")
    try! """
    #!/bin/sh
    printf '%s\\n' "$*" >> "\(uvLog.path)"
    # venv --python <ver> <path>: a venv whose python is the bundled one. pip install: nothing to fetch.
    if [ "$1" = venv ]; then mkdir -p "$4/bin" && ln -s "\(runtime)/python/bin/python3" "$4/bin/python3"; fi
    exit 0
    """.write(to: fakeUV, atomically: true, encoding: .utf8)
    chmod(fakeUV.path, 0o755)
    func writeBundle(_ id: String, failSetup: Bool) {
        let folder = bundle.appendingPathComponent(id)
        try? fm.removeItem(at: folder)
        try! fm.createDirectory(at: folder.appendingPathComponent("src"), withIntermediateDirectories: true)
        for (from, name) in [("/Tests/Plugins/stub/plugin.py", "plugin.py"), ("/Resources/plugins/songbench/src/score_tags.py", "score_tags.py")] {
            try! fm.copyItem(atPath: root + from, toPath: folder.appendingPathComponent("src/" + name).path)
        }
        if failSetup { fm.createFile(atPath: folder.appendingPathComponent("src/fail_setup").path, contents: Data()) }
        fm.createFile(atPath: folder.appendingPathComponent("requirements.txt").path, contents: Data())
        let json: [String: Any] = [
            "id": id, "name": id, "version": "1.0.0", "protocol": 1, "capabilities": ["stub.echo"],
            "run": ["venv/bin/python3", "src/plugin.py"], "python": "3.12",
            "platform": ["os": "macos", "arch": "arm64", "min_os": "26.0"],
            "license": ["name": "Test", "file": "LICENSE.txt", "commercial_use": true], "models": [],
        ]
        try! JSONSerialization.data(withJSONObject: json).write(to: folder.appendingPathComponent("plugin.json"))
    }
    let installer = PluginHost(root: installRoot, bundleRoot: bundle, uv: fakeUV,
                               defaults: UserDefaults(suiteName: "mpr-plugin-install-\(UUID().uuidString)")!)
    writeBundle("inst", failSetup: false)
    installer.refresh()
    await installer.install(installer.bundled.first { $0.id == "inst" }!).value
    let installed = installRoot.appendingPathComponent("inst/1.0.0")
    check(installer.isActive("inst") && fm.fileExists(atPath: installed.appendingPathComponent("venv/bin/python3").path)
          && installer.activity["inst"] == nil, "an install builds the environment, runs setup and switches the plugin on")
    check(fm.fileExists(atPath: installed.appendingPathComponent("src/plugin_rpc.py").path),
          "the installed plugin carries its own copy of plugin_rpc.py")
    check(!fm.fileExists(atPath: installRoot.appendingPathComponent("inst/.install-1.0.0").path), "no staging folder is left behind")
    fm.createFile(atPath: installed.appendingPathComponent("KEEP").path, contents: Data())

    writeBundle("inst", failSetup: true)
    installer.refresh()
    await installer.install(installer.bundled.first { $0.id == "inst" }!).value
    check(fm.fileExists(atPath: installed.appendingPathComponent("KEEP").path) && installer.isActive("inst"),
          "a reinstall whose setup fails leaves the working version in place")
    if case .failed(let reason)? = installer.activity["inst"] {
        check(reason.contains("Download failed"), "the failure reason reaches the user: \(reason)")
    } else { check(false, "a failed reinstall reports its failure") }
    check(!fm.fileExists(atPath: installRoot.appendingPathComponent("inst/.install-1.0.0").path), "a failed install removes its staging folder")

    writeBundle("fresh", failSetup: true)
    installer.refresh()
    await installer.install(installer.bundled.first { $0.id == "fresh" }!).value
    check(!fm.fileExists(atPath: installRoot.appendingPathComponent("fresh/1.0.0").path) && installer.installed["fresh"] == nil
          && !installer.isActive("fresh"), "a first install whose setup fails leaves no version folder and no active plugin")
    check(!fm.fileExists(atPath: installRoot.appendingPathComponent("fresh").path),
          "a failed first install removes its empty plugin directory")

    writeBundle("inst", failSetup: false)
    installer.refresh()
    await installer.install(installer.bundled.first { $0.id == "inst" }!).value
    check(!fm.fileExists(atPath: installed.appendingPathComponent("KEEP").path) && installer.isActive("inst")
          && installer.activity["inst"] == nil, "a successful reinstall replaces the version folder")

    // requirements-nodeps.txt is installed with --no-deps after requirements.txt.
    try? Data().write(to: uvLog)
    writeBundle("nodeps", failSetup: false)
    let nodepsBundle = bundle.appendingPathComponent("nodeps")
    try! "mlx-lm==0.32.2\n".write(to: nodepsBundle.appendingPathComponent("requirements.txt"), atomically: true, encoding: .utf8)
    try! "spark-mlx-llm==0.1.0\n".write(to: nodepsBundle.appendingPathComponent("requirements-nodeps.txt"), atomically: true, encoding: .utf8)
    installer.refresh()
    await installer.install(installer.bundled.first { $0.id == "nodeps" }!).value
    let uvCalls = ((try? String(contentsOf: uvLog, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    check(installer.isActive("nodeps"), "a plugin with requirements-nodeps.txt installs cleanly")
    check(uvCalls.contains { $0.contains("pip install ") && !$0.contains("--no-deps") && $0.hasSuffix("requirements.txt") },
          "uv pip install runs for requirements.txt: \(uvCalls)")
    check(uvCalls.contains { $0.contains("pip install --no-deps ") && $0.hasSuffix("requirements-nodeps.txt") },
          "uv pip install --no-deps runs for requirements-nodeps.txt: \(uvCalls)")

    // Refresh discovers plugins installed on disk after PluginHost.init().
    let external = installRoot.appendingPathComponent("late/1.0.0")
    try! fm.createDirectory(at: external.appendingPathComponent("venv/bin"), withIntermediateDirectories: true)
    try! fm.createSymbolicLink(atPath: external.appendingPathComponent("venv/bin/python3").path,
                               withDestinationPath: runtime + "/python/bin/python3")
    let lateJSON: [String: Any] = [
        "id": "late", "name": "Late", "version": "1.0.0", "protocol": 1, "capabilities": ["stub.echo"],
        "run": ["venv/bin/python3", "src/plugin.py"], "python": "3.12",
        "platform": ["os": "macos", "arch": "arm64", "min_os": "26.0"],
        "license": ["name": "Test", "file": "LICENSE.txt", "commercial_use": true], "models": [],
    ]
    try! JSONSerialization.data(withJSONObject: lateJSON).write(to: external.appendingPathComponent("plugin.json"))
    check(installer.installed["late"] == nil, "before refresh(), an externally added plugin is not yet listed")
    installer.refresh()
    check(installer.installed["late"]?.version == "1.0.0", "refresh() discovers a newly installed plugin on disk")
    installer.stopAll()

    // Quitting ends every plugin process.
    host.stopAll()
    check(host.sessions.isEmpty, "stopAll leaves no plugin process")
    try? fm.removeItem(at: tmp)
    print(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
    exit(failures == 0 ? 0 : 1)
}
Task { @MainActor in await run() }
RunLoop.main.run()