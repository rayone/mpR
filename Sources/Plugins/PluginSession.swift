import Foundation

/// One running plugin process speaking JSON-RPC 2.0, one message per line, over its stdin and stdout (docs/PLUGINS.md,
/// "Transport"). stderr goes to the host's console and is never parsed.
@MainActor
final class PluginSession {
    struct RPCError: Error {
        let code: Int
        let message: String
        static let stopped = RPCError(code: -32099, message: "The plugin stopped")
        static let cancelledCode = -32800
    }
    typealias Progress = (_ stage: String, _ fraction: Double?, _ message: String) -> Void
    typealias Completion = (Result<[String: Any], RPCError>) -> Void

    /// A cancelled request must answer within this long, or the process is killed.
    static let cancelGrace: TimeInterval = 10

    let pluginId: String
    var onLog: ((String) -> Void)?
    var onNotification: ((_ method: String, _ params: [String: Any]) -> Void)?
    var onExit: ((Int32) -> Void)?
    private(set) var isRunning = false

    private let process = Process()
    private let input = Pipe()
    private var nextId = 1
    private var pending: [Int: (progress: Progress?, completion: Completion)] = [:]
    private var outputClosed = false
    private var exitStatus: Int32?

    init(pluginId: String, executable: URL, arguments: [String], directory: URL, environment: [String: String]) {
        self.pluginId = pluginId
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = environment
    }

    var processIdentifier: Int32 { process.processIdentifier }

    func start() throws {
        let output = Pipe(), errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        // A write after the plugin exits must fail with EPIPE, not kill the app with SIGPIPE.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        LineReader.attach(to: output, onLines: { [weak self] lines in
            lines.forEach { self?.handle($0) }
        }, onEnd: { [weak self] in
            self?.outputClosed = true
            self?.finishIfDone()
        })
        LineReader.attach(to: errors, onLines: { [weak self] lines in
            lines.forEach { self?.onLog?($0) }
        })
        process.terminationHandler = { [weak self] finished in
            let status = finished.terminationStatus
            weak let weakSelf = self
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let s = weakSelf else { return }
                    s.exitStatus = status
                    s.finishIfDone()
                }
            }
        }
        do {
            try process.run()
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            errors.fileHandleForReading.readabilityHandler = nil
            throw error
        }
        isRunning = true
    }

    /// Sends a request. `progress` receives the plugin's progress notifications for it and `completion` runs exactly once,
    /// with the result or the error. Returns the request id.
    @discardableResult
    func call(_ method: String, params: [String: Any] = [:], progress: Progress? = nil,
              completion: @escaping Completion) -> Int {
        let id = nextId
        nextId += 1
        guard isRunning else {
            completion(.failure(.stopped))
            return id
        }
        pending[id] = (progress, completion)
        send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        return id
    }

    /// Asks the plugin to stop a running request; it answers that request with -32800. A plugin that has not answered after
    /// `cancelGrace` seconds is killed.
    func cancel(_ id: Int) {
        guard pending[id] != nil else { return }
        send(["jsonrpc": "2.0", "method": "cancel", "params": ["request_id": id]])
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.cancelGrace) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.pending[id] != nil else { return }
                self.onLog?("Plugin \(self.pluginId) did not stop after cancel; killing it")
                self.kill()
            }
        }
    }

    /// Asks the plugin to exit, which frees its memory. Kills it if it is still running 10 s later.
    func shutdown() {
        guard isRunning else { return }
        call("shutdown") { _ in }
        try? input.fileHandleForWriting.close()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.cancelGrace) { [weak self] in
            MainActor.assumeIsolated { if self?.process.isRunning == true { self?.kill() } }
        }
    }

    /// SIGTERM to the process and its descendants, then SIGKILL after 3 s.
    func kill() {
        let pid = process.processIdentifier
        let children = PluginHost.descendantPIDs(of: pid)
        for child in children { Darwin.kill(child, SIGTERM) }
        if process.isRunning { process.terminate() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            MainActor.assumeIsolated {
                for child in PluginHost.descendantPIDs(of: pid) { Darwin.kill(child, SIGKILL) }
                if self?.process.isRunning == true { Darwin.kill(pid, SIGKILL) }
            }
        }
    }

    /// Synchronous process-tree termination used on app quit so busy plugins and child worker pools cannot outlive mpR.
    func terminateTree() {
        let pid = process.processIdentifier
        let children = PluginHost.descendantPIDs(of: pid)
        for child in children { Darwin.kill(child, SIGTERM) }
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
    }

    private func send(_ message: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: message) else { return }
        data.append(0x0A)
        do {
            try input.fileHandleForWriting.write(contentsOf: data)
        } catch {
            onLog?("Could not send to plugin \(pluginId): \(error.localizedDescription)")
        }
    }

    private func handle(_ line: String) {
        guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)),
              let message = object as? [String: Any], message["jsonrpc"] as? String == "2.0" else {
            // stdout must carry only protocol messages. A stray line is a plugin bug: report it and keep reading.
            onLog?("Plugin \(pluginId) wrote non-protocol output: \(line.prefix(200))")
            return
        }
        if let method = message["method"] as? String, message["id"] == nil {
            let params = message["params"] as? [String: Any] ?? [:]
            if method == "progress" {
                guard let id = params["request_id"] as? Int, let entry = pending[id] else { return }
                entry.progress?(params["stage"] as? String ?? "", params["fraction"] as? Double, params["message"] as? String ?? "")
            } else {
                onNotification?(method, params)
            }
            return
        }
        guard let id = message["id"] as? Int, let entry = pending.removeValue(forKey: id) else {
            if let error = message["error"] as? [String: Any] {
                onLog?("Plugin \(pluginId) error: \(error["message"] as? String ?? "unknown")")
            }
            return
        }
        if let error = message["error"] as? [String: Any] {
            entry.completion(.failure(RPCError(code: error["code"] as? Int ?? -32603,
                                               message: error["message"] as? String ?? "Plugin error")))
        } else if let result = message["result"] as? [String: Any] {
            entry.completion(.success(result))
        } else {
            entry.completion(.success(message["result"].map { ["value": $0] } ?? [:]))
        }
    }

    /// The session ends once the process has exited and its stdout is drained, so a reply written just before exit is still
    /// delivered. Requests still waiting then fail.
    private func finishIfDone() {
        guard isRunning, outputClosed, let status = exitStatus else { return }
        isRunning = false
        let waiting = pending.values
        pending.removeAll()
        waiting.forEach { $0.completion(.failure(.stopped)) }
        onExit?(status)
    }
}
