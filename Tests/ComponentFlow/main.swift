import Foundation
import CryptoKit

setvbuf(stdout, nil, _IOLBF, 0)
var failures = 0
func check(_ ok: Bool, _ message: String, line: Int = #line) {
    if ok { print("  ok: \(message)") } else { print("  FAIL (line \(line)): \(message)"); failures += 1 }
}
// No Python runtime: nothing here may start a worker. Analysis and sound reading then only record what was asked.
setenv("MPR_RUNTIME", "/nonexistent", 1)

let fm = FileManager.default
let tmp = fm.temporaryDirectory.appendingPathComponent("mpr-component-flow-\(UUID().uuidString)")
try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: tmp) }

func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
let url = URL(string: "https://example.test/model.bin")!
let model = Data((0..<4000).map { UInt8(truncatingIfNeeded: $0 &* 7) })

@MainActor func eventually(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while !condition() { if Date() > end { return false }; try? await Task.sleep(for: .milliseconds(50)) }
    return true
}

/// A library holding one asset per file name, with no plugin installed and a test pack served from memory.
@MainActor func makeLibrary(_ name: String, files: [String], transport: PackTransport) throws -> (LibraryStore, [Asset], ModelPack) {
    let dir = tmp.appendingPathComponent(name)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let store = try Store(directory: dir)
    let assets = files.map { file -> Asset in
        let path = dir.appendingPathComponent(file).path
        return Asset(audioRevision: "\(name)-\(file)", name: file, duration: 60, sampleRate: 48000, channels: 2,
                     locations: [Location(path: path, size: 1, modified: .distantPast)])
    }
    for asset in assets { try store.upsert(asset) }
    let defaults = UserDefaults(suiteName: "mpr-flow-\(UUID().uuidString)")!
    let host = PluginHost(root: dir.appendingPathComponent("plugins"), bundleRoot: dir.appendingPathComponent("none"),
                          uv: nil, defaults: defaults)
    let library = LibraryStore(directory: dir, plugins: host)
    let pack = ModelPack(id: "test", directory: dir.appendingPathComponent("pack"), files: [
        .init(name: "model.bin", url: url, sha256: hex(model), bytes: Int64(model.count))])
    library.soundPack = pack
    library.packTransport = transport
    return (library, assets, pack)
}

@MainActor func run() async throws {
    let idle = MemoryTransport([url: model])

    // An MP3 with no score and no sound pack: Analyse asks about both, and downloads nothing by itself.
    let (library, assets, pack) = try makeLibrary("both", files: ["a.mp3"], transport: idle)
    check(library.componentPrompt == nil && !pack.isInstalled, "before Analyse there is no prompt and no pack")
    library.analyzeRequested(ids: Set(assets.map(\.id)))
    check(library.componentPrompt?.components == [.analysisPlugin, .soundPack, .songBench], "Analyse on an unscored MP3 offers analysis, the sound pack and SongBench")
    check(library.componentPrompt?.ids == Set(assets.map(\.id)), "the prompt remembers which recordings were requested")
    check(idle.offsets.isEmpty && !library.soundPackInstalling, "nothing is downloaded before the listener answers")

    // Not now: the prompt closes, nothing is fetched, and the next Analyse does not nag again.
    let shown = library.componentPrompt!
    library.decline(shown.components)
    check(library.componentPrompt == nil && idle.offsets.isEmpty, "Not now closes the prompt and fetches nothing")
    library.analyzeRequested(ids: Set(assets.map(\.id)))
    check(library.componentPrompt == nil, "a second Analyse does not ask again after Not now")

    // Only a WAV: SongBench scores MP3 only, so only the sound pack is offered.
    let (wavLibrary, wavAssets, _) = try makeLibrary("wav", files: ["a.wav"], transport: idle)
    wavLibrary.analyzeRequested(ids: Set(wavAssets.map(\.id)))
    check(wavLibrary.componentPrompt?.components == [.analysisPlugin, .soundPack], "a WAV-only request offers analysis and the sound pack, not SongBench")
    wavLibrary.decline([.analysisPlugin])

    // Approve the sound pack: it downloads, verifies and installs, and the library notices.
    let served = MemoryTransport([url: model])
    let (approver, approvedAssets, approvedPack) = try makeLibrary("approve", files: ["a.wav"], transport: served)
    approver.analyzeRequested(ids: Set(approvedAssets.map(\.id)))
    let prompt = approver.componentPrompt!
    approver.approve([.soundPack], for: prompt.ids)
    check(approver.componentPrompt == nil && approver.soundPackInstalling, "approving closes the prompt and starts the download")
    approver.analyzeRequested(ids: Set(approvedAssets.map(\.id)))
    check(approver.componentPrompt?.components == [.analysisPlugin], "the sound pack is not offered again while it is downloading")
    approver.componentPrompt = nil
    check(await eventually(15) { approver.soundPackReady && !approver.soundPackInstalling }, "the download finishes")
    check(approvedPack.isInstalled && (try? Data(contentsOf: approvedPack.directory.appendingPathComponent("model.bin"))) == model,
          "the pack on disk is the served file, verified")
    check(approver.soundPackError == nil && approver.soundPackDone == Int64(model.count), "no error, progress reached \(approver.soundPackDone) bytes")
    approver.analyzeRequested(ids: Set(approvedAssets.map(\.id)))
    check(approver.componentPrompt?.components == [.analysisPlugin], "with the pack installed and no MP3, only the analysis plugin is still offered")
    approver.decline([.analysisPlugin])

    // A failed download reports its reason and leaves the pack uninstalled, ready to retry.
    let corrupt = MemoryTransport([url: Data(model.reversed())])
    let (failing, failingAssets, failingPack) = try makeLibrary("fail", files: ["a.wav"], transport: corrupt)
    failing.installSoundPack(readingSoundOf: Set(failingAssets.map(\.id)))
    check(await eventually(15) { !failing.soundPackInstalling }, "the failing download ends")
    check(!failingPack.isInstalled && failing.soundPackError?.contains("checksum") == true && !failing.soundPackReady,
          "a corrupt download is refused with a checksum message: \(failing.soundPackError ?? "none")")
    failing.packTransport = MemoryTransport([url: model])
    failing.installSoundPack()
    check(await eventually(15) { failing.soundPackReady }, "a retry with good bytes installs it")
    check(failing.soundPackError == nil, "the earlier error is cleared by the retry")

    // Unified first-use onboarding flow with real bundled plugins (analyzeR, planR, streamR, Pedalboard, SongBench).
    let root = ProcessInfo.processInfo.environment["MPR_ROOT"] ?? fm.currentDirectoryPath
    let bundlePlugins = URL(fileURLWithPath: root + "/Resources/plugins")
    if fm.fileExists(atPath: bundlePlugins.appendingPathComponent("analyzer/plugin.json").path) {
        let obDir = tmp.appendingPathComponent("onboarding")
        try fm.createDirectory(at: obDir, withIntermediateDirectories: true)
        let obHost = PluginHost(root: obDir.appendingPathComponent("plugins"), bundleRoot: bundlePlugins, uv: nil,
                                defaults: UserDefaults(suiteName: "mpr-ob-\(UUID().uuidString)")!)
        check(Set(obHost.bundled.map(\.id)) == Set(["analyzer", "planr", "streamr", "pedalboard", "songbench"]),
              "all 5 standardized plugins are discovered in Resources/plugins: \(obHost.bundled.map(\.id).sorted())")
        check(obHost.activeSetBuilderName == "DJ Spark", "activeSetBuilderName resolves to DJ Spark from planR config.json (llm_name: Spark)")
        check(obHost.activeSetBuilderPluginName == "planR", "activeSetBuilderPluginName resolves to planR (plugin/process name)")
        let obLib = LibraryStore(directory: obDir, plugins: obHost)
        let fakeID = UUID()
        obLib.offerLibraryOnboarding(for: [fakeID])
        check(obLib.pluginSetupPrompt?.pluginIDs == ["analyzer", "planr"],
              "library onboarding offers analyzeR + planR together")
        obLib.declinePlugins(["analyzer", "planr"])
        check(obLib.pluginSetupPrompt == nil, "Not now dismisses onboarding prompt")
        obLib.offerLibraryOnboarding(for: [fakeID])
        check(obLib.pluginSetupPrompt == nil, "onboarding does not nag again after Not now")

        obLib.promptStreamR()
        check(obLib.pluginSetupPrompt?.pluginIDs == ["streamr"], "first-use Cast prompts streamR")
        obLib.pluginSetupPrompt = nil
        obLib.promptPedalboard()
        check(obLib.pluginSetupPrompt?.pluginIDs == ["pedalboard"], "first-use VST3 prompts Pedalboard")
        obLib.pluginSetupPrompt = nil
        obLib.promptPlanR()
        check(obLib.pluginSetupPrompt?.pluginIDs == ["planr"], "first-use AI DJ prompts planR")
        check(obLib.pluginSetupPrompt?.headline == "Download planR?", "planR setup headline names the planR plugin")
        obLib.pluginSetupPrompt = nil

        // Prompt stays open during install, auto-closes & fires onReady on completion, and stays open on failure.
        let flowBundle = tmp.appendingPathComponent("flow-bundle")
        try fm.createDirectory(at: flowBundle.appendingPathComponent("sdk"), withIntermediateDirectories: true)
        try fm.copyItem(atPath: root + "/Resources/plugins/sdk/plugin_rpc.py",
                        toPath: flowBundle.appendingPathComponent("sdk/plugin_rpc.py").path)
        let pyBin = fm.isExecutableFile(atPath: root + "/worker/runtime/python/bin/python3")
            ? root + "/worker/runtime/python/bin/python3" : "/usr/bin/python3"
        let flowUV = tmp.appendingPathComponent("flow-uv")
        try """
        #!/bin/sh
        if [ "$1" = venv ]; then mkdir -p "$4/bin" && ln -s "\(pyBin)" "$4/bin/python3"; else sleep 0.2; fi
        exit 0
        """.write(to: flowUV, atomically: true, encoding: .utf8)
        chmod(flowUV.path, 0o755)
        func makePlanRLib(_ tag: String, displayName: String? = nil, llmName: String = "Spark", failSetup: Bool) throws -> LibraryStore {
            let pFolder = flowBundle.appendingPathComponent("planr")
            try? fm.removeItem(at: pFolder)
            try fm.createDirectory(at: pFolder.appendingPathComponent("src"), withIntermediateDirectories: true)
            try fm.copyItem(atPath: root + "/Tests/Plugins/stub/plugin.py", toPath: pFolder.appendingPathComponent("src/plugin.py").path)
            if failSetup { fm.createFile(atPath: pFolder.appendingPathComponent("src/fail_setup").path, contents: Data()) }
            try "mlx-lm==0.32.2\n".write(to: pFolder.appendingPathComponent("requirements.txt"), atomically: true, encoding: .utf8)
            var cfg: [String: String] = ["llm_name": llmName]
            if let displayName { cfg["display_name"] = displayName }
            try JSONSerialization.data(withJSONObject: cfg).write(to: pFolder.appendingPathComponent("config.json"))
            let manifest: [String: Any] = [
                "id": "planr", "name": "planR", "version": "1.0.0", "protocol": 1,
                "capabilities": ["dj.interpret"], "run": ["venv/bin/python3", "src/plugin.py"], "python": "3.14",
                "platform": ["os": "macos", "arch": "arm64", "min_os": "26.0"],
                "license": ["name": "Test", "file": "LICENSE.txt", "commercial_use": true], "models": [],
            ]
            try JSONSerialization.data(withJSONObject: manifest).write(to: pFolder.appendingPathComponent("plugin.json"))
            let dir = tmp.appendingPathComponent("flow-\(tag)")
            let host = PluginHost(root: dir.appendingPathComponent("plugins"), bundleRoot: flowBundle, uv: flowUV,
                                  defaults: UserDefaults(suiteName: "mpr-flow-\(UUID().uuidString)")!)
            return LibraryStore(directory: dir, plugins: host)
        }

        let okPlan = try makePlanRLib("ok", llmName: "Spark", failSetup: false)
        var opened = false
        okPlan.promptPlanR { opened = true }
        check(okPlan.pluginSetupPrompt?.startedIDs.isEmpty == true, "splash starts before install confirms")
        okPlan.confirmPlugins(["planr"], declined: [], prompt: okPlan.pluginSetupPrompt!)
        check(okPlan.pluginSetupPrompt?.startedIDs == ["planr"], "confirming keeps splash open during install")
        check(await eventually(15) { opened && okPlan.pluginSetupPrompt == nil && okPlan.plugins.isActive("planr") },
              "completed install closes splash and opens planR")
        check(okPlan.plugins.activeSetBuilderName == "DJ Spark", "once planR is active with Spark configured, user-facing DJ name is DJ Spark")
        check(okPlan.plugins.activeSetBuilderPluginName == "planR", "plugin/process name stays planR")

        // Changing data/config.json still supports overriding the DJ display name (e.g. DJ Gemini, DJ Qwen).
        let dataConfig = okPlan.plugins.dataFolder("planr").appendingPathComponent("config.json")
        try fm.createDirectory(at: dataConfig.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["llm_name": "Gemini"]).write(to: dataConfig)
        okPlan.plugins.refreshSetBuilderName()
        check(okPlan.plugins.activeSetBuilderName == "DJ Gemini", "activeSetBuilderName follows configured llm_name (DJ Gemini)")
        try JSONSerialization.data(withJSONObject: ["display_name": "DJ Qwen"]).write(to: dataConfig)
        okPlan.plugins.refreshSetBuilderName()
        check(okPlan.plugins.activeSetBuilderName == "DJ Qwen", "activeSetBuilderName follows configured display_name (DJ Qwen)")

        let failPlan = try makePlanRLib("fail", failSetup: true)
        var failOpened = false
        failPlan.promptPlanR { failOpened = true }
        failPlan.confirmPlugins(["planr"], declined: [], prompt: failPlan.pluginSetupPrompt!)
        let didFail = await eventually(15) {
            if case .failed? = failPlan.plugins.activity["planr"] { return true }
            return false
        }
        check(didFail && failPlan.pluginSetupPrompt != nil && !failOpened,
              "failed install keeps splash open and does not open planR")
        failPlan.dismissPluginSetupPrompt()
        check(failPlan.pluginSetupPrompt == nil, "clicking outside dismisses failed splash")
        failPlan.promptPlanR { failOpened = true }
        check(failPlan.pluginSetupPrompt != nil, "dismissing to background does not decline planR")
        failPlan.pluginSetupPrompt = nil
    }

    print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
}
Task { @MainActor in
    do { try await run() } catch { print("FAIL: \(error)"); exit(1) }
}
RunLoop.main.run()
