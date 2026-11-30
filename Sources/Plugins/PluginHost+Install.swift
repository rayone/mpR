import CryptoKit
import Foundation

/// Installing and removing plugins (docs/PLUGINS.md, "Install and update").
extension PluginHost {
    struct InstallError: LocalizedError { let errorDescription: String? }

    /// Installs a bundled plugin: copies its source into a hidden staging folder, builds its Python environment there, moves
    /// it into place, then runs the plugin's `setup` over a normal session, which downloads its weights or reuses them from
    /// `importFrom`. A failed install leaves no version folder behind. Weights `setup` already verified stay in `data/`.
    /// Returns the install task so a caller can wait for the outcome.
    @discardableResult
    func install(_ manifest: PluginManifest, importFrom: URL? = nil) -> Task<Void, Never> {
        if case .installing = activity[manifest.id], let running = installTasks[manifest.id] { return running }
        activity[manifest.id] = .installing(stage: "Preparing", fraction: nil)
        log("Installing \(manifest.name) \(manifest.version)")
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.performInstall(manifest, importFrom: importFrom)
                self.activity[manifest.id] = nil
                self.refresh()
                self.setEnabled(manifest.id, true)
                self.log("Installed \(manifest.name) \(manifest.version)")
            } catch {
                let cancelled = error is CancellationError
                self.activity[manifest.id] = cancelled ? nil : .failed(error.localizedDescription)
                self.log(cancelled ? "Install of \(manifest.name) cancelled"
                                   : "Installing \(manifest.name) failed: \(error.localizedDescription)", error: !cancelled)
                self.refresh()
            }
            self.installTasks[manifest.id] = nil
        }
        installTasks[manifest.id] = task
        return task
    }

    func cancelInstall(_ id: String) { installTasks[id]?.cancel() }

    /// Stops the plugin and deletes every installed version and its weights.
    func uninstall(_ id: String) {
        stop(id)
        setEnabled(id, false)
        try? FileManager.default.removeItem(at: root.appendingPathComponent(id, isDirectory: true))
        activity[id] = nil
        refresh()
        log("Uninstalled \(id)")
    }

    private func performInstall(_ manifest: PluginManifest, importFrom: URL?) async throws {
        let fm = FileManager.default
        guard let uv, fm.isExecutableFile(atPath: uv.path) else {
            throw InstallError(errorDescription: "The bundled package installer (uv) is missing")
        }
        let source = bundleRoot.appendingPathComponent(manifest.id, isDirectory: true)
        let pluginDir = root.appendingPathComponent(manifest.id, isDirectory: true)
        let staging = pluginDir.appendingPathComponent(".install-\(manifest.version)", isDirectory: true)
        let final = versionFolder(manifest)
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: pluginDir, withIntermediateDirectories: true)
        do {
            try fm.copyItem(at: source, to: staging)
            try copySharedSDK(into: staging.appendingPathComponent("src", isDirectory: true))
            try await buildEnvironment(manifest, in: staging, uv: uv)
            // `setup` runs from the staging folder, so a failed download or a quit half way leaves the installed version
            // untouched. It writes only to `data/`, which sits outside the version folder.
            try await runSetup(manifest, in: staging, importFrom: importFrom)
            try swapIn(staging, as: final, in: pluginDir, id: manifest.id)
            pruneOldVersions(in: pluginDir, keeping: manifest.version)
        } catch {
            try? fm.removeItem(at: staging)
            let dataDir = dataFolder(manifest.id)
            if (try? fm.contentsOfDirectory(atPath: dataDir.path))?.isEmpty == true {
                try? fm.removeItem(at: dataDir)
            }
            if (try? fm.contentsOfDirectory(atPath: pluginDir.path))?.isEmpty == true {
                try? fm.removeItem(at: pluginDir)
            }
            throw error
        }
    }

    private func copySharedSDK(into srcDir: URL) throws {
        let fm = FileManager.default
        let sdkDir = bundleRoot.appendingPathComponent("sdk", isDirectory: true)
        guard let files = try? fm.contentsOfDirectory(at: sdkDir, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension == "py" {
            let dst = srcDir.appendingPathComponent(file.lastPathComponent)
            try? fm.removeItem(at: dst)
            try fm.copyItem(at: file, to: dst)
        }
    }

    private func pruneOldVersions(in pluginDir: URL, keeping version: String) {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(at: pluginDir, includingPropertiesForKeys: nil)) ?? []
        for entry in entries {
            let name = entry.lastPathComponent
            if name == version || name == "data" || name.hasPrefix(".") { continue }
            try? fm.removeItem(at: entry)
        }
    }

    /// Puts the new version folder in place. The folder it replaces is kept aside until the move has worked, so a failure
    /// here restores it.
    private func swapIn(_ staging: URL, as final: URL, in pluginDir: URL, id: String) throws {
        let fm = FileManager.default
        stopTokens[id] = nil
        sessions.removeValue(forKey: id)?.shutdown()
        let aside = pluginDir.appendingPathComponent(".replaced-\(final.lastPathComponent)", isDirectory: true)
        try? fm.removeItem(at: aside)
        let hadPrevious = fm.fileExists(atPath: final.path)
        if hadPrevious { try fm.moveItem(at: final, to: aside) }
        do {
            try fm.moveItem(at: staging, to: final)
        } catch {
            if hadPrevious { try? fm.moveItem(at: aside, to: final) }
            throw error
        }
        try? fm.removeItem(at: aside)
    }

    /// Cargo-style content-addressed Python environment store: keyed by SHA-256 of `(python version, requirements.txt[, requirements-nodeps.txt])`.
    /// A code-only plugin update reuses the cached venv in milliseconds without re-fetching or reinstalling packages.
    private func buildEnvironment(_ manifest: PluginManifest, in folder: URL, uv: URL) async throws {
        let fm = FileManager.default
        let pyVer = manifest.python ?? "3.12"
        let reqURL = folder.appendingPathComponent("requirements.txt")
        let noDepsURL = folder.appendingPathComponent("requirements-nodeps.txt")
        let reqData = (try? Data(contentsOf: reqURL)) ?? Data()
        let noDepsData = (try? Data(contentsOf: noDepsURL)) ?? Data()
        var hasher = SHA256()
        hasher.update(data: Data("\(pyVer)\n".utf8))
        hasher.update(data: reqData)
        if !noDepsData.isEmpty {
            hasher.update(data: Data("\n--no-deps\n".utf8))
            hasher.update(data: noDepsData)
        }
        let envKey = hasher.finalize().map { String(format: "%02x", $0) }.joined().prefix(24)

        let storeEnvs = envStoreFolder
        try fm.createDirectory(at: storeEnvs, withIntermediateDirectories: true)
        let cachedEnv = storeEnvs.appendingPathComponent(String(envKey), isDirectory: true)
        let venvLink = folder.appendingPathComponent("venv", isDirectory: true)

        if !fm.isExecutableFile(atPath: cachedEnv.appendingPathComponent("bin/python3").path) {
            let shared = root.appendingPathComponent("_uv", isDirectory: true)
            var env = ProcessInfo.processInfo.environment
            env["UV_CACHE_DIR"] = shared.appendingPathComponent("cache").path
            env["UV_PYTHON_INSTALL_DIR"] = shared.appendingPathComponent("python").path
            env["MACOSX_DEPLOYMENT_TARGET"] = "26.0"
            let building = storeEnvs.appendingPathComponent(".build-\(envKey)-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try? fm.removeItem(at: building)
            do {
                stage(manifest, "Creating Python \(pyVer) environment")
                try await runTool(uv, ["venv", "--python", pyVer, building.path], environment: env)
                try await installRequirements(
                    manifest: manifest, reqURL: reqURL, reqData: reqData,
                    noDepsURL: noDepsURL, noDepsData: noDepsData,
                    python: building.appendingPathComponent("bin/python3").path, uv: uv, environment: env
                )
                if fm.fileExists(atPath: cachedEnv.path) {
                    try? fm.removeItem(at: building)
                } else {
                    try fm.moveItem(at: building, to: cachedEnv)
                }
            } catch {
                try? fm.removeItem(at: building)
                throw error
            }
        } else {
            stage(manifest, "Reusing cached Python environment")
        }
        try? fm.removeItem(at: venvLink)
        try fm.createSymbolicLink(at: venvLink, withDestinationURL: cachedEnv)
    }

    private func installRequirements(
        manifest: PluginManifest,
        reqURL: URL,
        reqData: Data,
        noDepsURL: URL,
        noDepsData: Data,
        python: String,
        uv: URL,
        environment: [String: String]
    ) async throws {
        guard !reqData.isEmpty || !noDepsData.isEmpty else { return }
        stage(manifest, "Installing Python packages")
        if !reqData.isEmpty {
            try await runTool(uv, ["pip", "install", "--python", python, "-r", reqURL.path], environment: environment)
        }
        if !noDepsData.isEmpty {
            try await runTool(uv, ["pip", "install", "--no-deps", "--python", python, "-r", noDepsURL.path], environment: environment)
        }
    }

    private func runSetup(_ manifest: PluginManifest, in folder: URL, importFrom: URL?) async throws {
        stage(manifest, "Starting \(manifest.name)")
        guard let session = await launch(manifest, in: folder, allowNetwork: true) else {
            throw InstallError(errorDescription: "\(manifest.name) did not start")
        }
        defer { session.shutdown() }
        let params: [String: Any] = importFrom.map { ["import_from": $0.path] } ?? [:]
        var requestId: Int?
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                requestId = session.call("setup", params: params, progress: { [weak self] stage, fraction, message in
                    let label = message.isEmpty ? Self.describe(stage) : message
                    self?.activity[manifest.id] = .installing(stage: label, fraction: fraction)
                }, completion: { continuation.resume(returning: $0) })
            }
        } onCancel: {
            Task { @MainActor in
                if let requestId { session.cancel(requestId) }
                session.kill()
            }
        }
        try Task.checkCancellation()
        switch result {
        case .failure(let error):
            throw InstallError(errorDescription: error.message)
        case .success(let status) where status["ready"] as? Bool != true:
            throw InstallError(errorDescription: status["message"] as? String ?? "\(manifest.name) is not ready")
        case .success:
            break
        }
    }

    private func stage(_ manifest: PluginManifest, _ text: String) {
        activity[manifest.id] = .installing(stage: text, fraction: nil)
    }

    /// "download model.safetensors" becomes "Download model.safetensors".
    private static func describe(_ stage: String) -> String {
        stage.isEmpty ? "Working" : stage.prefix(1).uppercased() + stage.dropFirst()
    }

    /// Runs a command off the main thread and throws with the end of its output on failure. Cancelling the task ends it.
    private func runTool(_ executable: URL, _ arguments: [String], environment: [String: String]) async throws {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        let tail = TailBuffer()
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { tail.append(data) }
        }
        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                do { try process.run() } catch { continuation.resume(throwing: error) }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        try Task.checkCancellation()
        guard status == 0 else {
            let lines = tail.text.split(separator: "\n").suffix(4).joined(separator: "\n")
            throw InstallError(errorDescription: lines.isEmpty ? "\(executable.lastPathComponent) failed" : lines)
        }
    }
}

/// The last 4 KiB of a child's output, for an error message. Appended from a pipe handler thread.
final class TailBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock(); defer { lock.unlock() }
        data.append(chunk)
        if data.count > 4096 { data = data.suffix(4096) }
    }

    var text: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}
