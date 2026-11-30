import Foundation

/// Running capability calls: one plugin job at a time (docs/PLUGINS.md, "Memory").
extension PluginHost {
    struct JobFailure: LocalizedError {
        let code: Int
        let errorDescription: String?
        var isCancelled: Bool { code == PluginSession.RPCError.cancelledCode }
    }

    /// Runs one capability call, for example ("songbench", "evaluate.song"), and returns its result object. Cancelling the
    /// calling task cancels the job: a queued job is dropped, a running one is sent `cancel`.
    func run(_ pluginId: String, _ method: String, params: [String: Any],
             progress: PluginSession.Progress? = nil) async throws -> [String: Any] {
        if Task.isCancelled {
            throw JobFailure(code: PluginSession.RPCError.cancelledCode, errorDescription: "Cancelled")
        }
        let token = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let job = PendingJob(token: token, pluginId: pluginId, method: method, params: params, progress: progress) { result in
                    continuation.resume(with: result.mapError { JobFailure(code: $0.code, errorDescription: $0.message) })
                }
                enqueue(job)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel(token) }
        }
    }

    /// Keeps a plugin's process loaded between jobs while its caller works through a batch. Call with `false` when the
    /// batch is over: the process then ends (after `lingerSeconds`) instead of holding its model in memory.
    func setBatch(_ id: String, active: Bool) {
        if active { batches.insert(id); stopTokens[id] = nil } else { batches.remove(id); scheduleStop(id) }
    }

    private func enqueue(_ job: PendingJob) {
        if cancelledEarly.remove(job.token) != nil {
            job.completion(.failure(.init(code: PluginSession.RPCError.cancelledCode, message: "Cancelled")))
            return
        }
        guard isActive(job.pluginId) else {
            job.completion(.failure(.init(code: -32001, message: "\(job.pluginId) is not installed")))
            return
        }
        jobQueue.append(job)
        pump()
    }

    private func cancel(_ token: UUID) {
        if let index = jobQueue.firstIndex(where: { $0.token == token }) {
            let job = jobQueue.remove(at: index)
            job.completion(.failure(.init(code: PluginSession.RPCError.cancelledCode, message: "Cancelled")))
            return
        }
        if var running = runningJob, running.token == token {
            running.cancelRequested = true
            runningJob = running
            if let id = running.requestId { sessions[running.pluginId]?.cancel(id) }
            return
        }
    }

    private func pump() {
        guard runningJob == nil, !jobQueue.isEmpty else { return }
        let job = jobQueue.removeFirst()
        runningJob = RunningJob(token: job.token, pluginId: job.pluginId)
        stopTokens[job.pluginId] = nil
        Task { [weak self] in
            guard let self else { return }
            if self.hasUpdate(job.pluginId), let latest = self.bundled.first(where: { $0.id == job.pluginId }) {
                await self.install(latest).value
            }
            await self.makeRoom(for: job.pluginId)
            guard let session = await self.session(for: job.pluginId) else {
                self.finish(job, .failure(.init(code: -32004, message: "\(job.pluginId) could not start")))
                return
            }
            guard self.runningJob?.token == job.token, self.runningJob?.cancelRequested != true else {
                self.finish(job, .failure(.init(code: PluginSession.RPCError.cancelledCode, message: "Cancelled")))
                return
            }
            let id = session.call(job.method, params: job.params, progress: job.progress) { [weak self] result in
                self?.finish(job, result)
            }
            if self.runningJob?.token == job.token {
                self.runningJob?.requestId = id
                if self.runningJob?.cancelRequested == true { session.cancel(id) }
            }
        }
    }

    private func finish(_ job: PendingJob, _ result: Result<[String: Any], PluginSession.RPCError>) {
        if runningJob?.token == job.token { runningJob = nil }
        recordMemory(job.pluginId)
        job.completion(result)
        scheduleStop(job.pluginId)
        pump()
    }

    /// Opens or returns a long-lived session (e.g. `streamR`) that pushes JSON-RPC notifications.
    func persistentSession(for id: String,
                           onNotification: @escaping (_ method: String, _ params: [String: Any]) -> Void) async -> PluginSession? {
        guard isActive(id) else { return nil }
        batches.insert(id)
        stopTokens[id] = nil
        guard let session = await session(for: id) else {
            batches.remove(id)
            return nil
        }
        session.onNotification = onNotification
        return session
    }

    /// The running session for a plugin, started and initialised on first use.
    /// Automatically upgrades an already-installed plugin when the app bundle ships a newer version (reusing cached venv & weights).
    func session(for id: String) async -> PluginSession? {
        if let existing = sessions[id], existing.isRunning { return existing }
        if let pending = starting[id] { return await pending.value }
        let task = Task<PluginSession?, Never> { [weak self] in
            guard let self, let manifest = self.installed[id] else { return nil }
            return await self.launch(manifest, in: self.versionFolder(manifest), allowNetwork: false)
        }
        starting[id] = task
        let session = await task.value
        starting[id] = nil
        if let session { sessions[id] = session }
        return session
    }

    /// The environment of a plugin process. Only `setup` may use the network; every other session runs offline.
    func environment(for manifest: PluginManifest, in folder: URL, allowNetwork: Bool) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        for key in ["PYTHONPATH", "PYTHONHOME", "HF_HUB_OFFLINE", "TRANSFORMERS_OFFLINE"] { env.removeValue(forKey: key) }
        env["PLUGIN_HOME"] = folder.path
        env["PLUGIN_DATA"] = dataFolder(manifest.id).path
        env["PLUGIN_BLOB_STORE"] = blobStoreFolder.path
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONNOUSERSITE"] = "1"
        env["HF_HUB_DISABLE_PROGRESS_BARS"] = "1"
        env["TQDM_DISABLE"] = "1"
        if !allowNetwork {
            env["HF_HUB_OFFLINE"] = "1"
            env["TRANSFORMERS_OFFLINE"] = "1"
        } else {
            env["PLUGIN_ALLOW_NETWORK"] = "1"
        }
        return env
    }

    /// Starts `manifest.run` in `folder` and completes the `initialize` handshake.
    func launch(_ manifest: PluginManifest, in folder: URL, allowNetwork: Bool) async -> PluginSession? {
        guard let executable = manifest.run.first else { return nil }
        try? FileManager.default.createDirectory(at: dataFolder(manifest.id), withIntermediateDirectories: true)
        let session = PluginSession(pluginId: manifest.id, executable: folder.appendingPathComponent(executable),
                                    arguments: Array(manifest.run.dropFirst()), directory: folder,
                                    environment: environment(for: manifest, in: folder, allowNetwork: allowNetwork))
        session.onLog = { [weak self] line in self?.log("[\(manifest.id)] \(line)") }
        session.onExit = { [weak self, weak session] status in
            guard let self else { return }
            if let session, self.sessions[manifest.id] === session { self.sessions[manifest.id] = nil }
            if status != 0 { self.log("\(manifest.name) stopped with status \(status)", error: true) }
        }
        do { try session.start() } catch {
            log("Could not start \(manifest.name): \(error.localizedDescription)", error: true)
            return nil
        }
        let hello = await withCheckedContinuation { continuation in
            session.call("initialize", params: ["protocol": Self.protocolVersion,
                                                "host": ["name": "mpR", "version": Self.appVersion]]) {
                continuation.resume(returning: $0)
            }
        }
        switch hello {
        case .success(let info) where info["protocol"] as? Int == Self.protocolVersion:
            return session
        case .success(let info):
            log("\(manifest.name) speaks protocol \(info["protocol"] ?? "?"), not \(Self.protocolVersion)", error: true)
        case .failure(let error):
            log("\(manifest.name) did not start: \(error.message)", error: true)
        }
        session.kill()
        return nil
    }

    private static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    /// Ends a plugin process `lingerSeconds` after its last job, unless its caller holds a batch open or another job for
    /// it is queued. Only an idle process is ended.
    func scheduleStop(_ id: String) {
        guard sessions[id] != nil, !isWanted(id) else { return }
        guard lingerSeconds > 0 else { sessions.removeValue(forKey: id)?.shutdown(); return }
        let token = UUID()
        stopTokens[id] = token
        DispatchQueue.main.asyncAfter(deadline: .now() + lingerSeconds) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.stopTokens[id] == token, !self.isWanted(id) else { return }
                self.stopTokens[id] = nil
                self.sessions.removeValue(forKey: id)?.shutdown()
            }
        }
    }

    private func isWanted(_ id: String) -> Bool {
        batches.contains(id) || runningJob?.pluginId == id || jobQueue.contains { $0.pluginId == id }
    }

    /// Ends the plugin's process (freeing its memory), cancels any startup/running job, and fails its queued jobs.
    func stop(_ id: String) {
        stopTokens[id] = nil
        starting.removeValue(forKey: id)?.cancel()
        let dropped = jobQueue.filter { $0.pluginId == id }
        jobQueue.removeAll { $0.pluginId == id }
        dropped.forEach { $0.completion(.failure(.stopped)) }
        if runningJob?.pluginId == id {
            runningJob?.cancelRequested = true
            if let req = runningJob?.requestId { sessions[id]?.cancel(req) }
            sessions.removeValue(forKey: id)?.kill()
        } else {
            sessions.removeValue(forKey: id)?.shutdown()
        }
    }

    /// Ends every plugin process cleanly (used by tests and normal teardown).
    func stopAll() { for id in Array(Set(sessions.keys).union(starting.keys)) { stop(id) } }

    /// Terminates every plugin process tree synchronously on app quit so busy plugins and child pools cannot outlive mpR.
    func stopAllImmediately() {
        stopTokens.removeAll()
        for (_, task) in starting { task.cancel() }
        starting.removeAll()
        let dropped = jobQueue; jobQueue.removeAll()
        dropped.forEach { $0.completion(.failure(.stopped)) }
        runningJob = nil
        for (_, session) in sessions { session.terminateTree() }
        sessions.removeAll()
    }
}
