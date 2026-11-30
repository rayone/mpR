import Darwin
import Foundation

/// A long-lived child process that answers newline-delimited JSON requests one at a time:
/// `{"id": …, …fields}` in, `{"id": …, "ok": true, "result": …}` or `{"id": …, "ok": false, "error": …}` out.
///
/// - Started lazily, restarted after a crash or `terminate()`.
/// - `call` blocks, so run it off the main actor. Calls are serialised; `terminate()` may come from any thread and
///   unblocks the call in flight.
/// - Lines that are not a JSON object with the request's id (library chatter on stdout) are skipped.
/// - The last 4 KiB of stderr is kept and attached to the error when the process dies.
/// - A process that has been idle for `idleTimeout` seconds is stopped, so a resident model does not hold memory
///   between uses. `terminateAll()` stops every live instance when the app quits.
final class NDJSONProcess: @unchecked Sendable {
    struct Failure: LocalizedError { var errorDescription: String? }
    struct Launch { var executable: URL; var arguments: [String]; var environment: [String: String] }

    private static let stderrKept = 4096

    private let label: String
    private let idleTimeout: TimeInterval
    private let makeLaunch: () throws -> Launch

    /// Held for the whole of one request. `buffer` is only touched under it.
    private let callLock = NSLock()
    /// Guards everything below except `buffer`.
    private let lock = NSLock()
    private var proc: Process?
    private var stdin: FileHandle?
    private var stdout: FileHandle?
    private var stderr: FileHandle?
    private var errTail = Data()
    private var cancelled = false
    private var idle: DispatchWorkItem?
    private var buffer = Data()

    init(label: String, idleTimeout: TimeInterval, launch: @escaping () throws -> Launch) {
        self.label = label; self.idleTimeout = idleTimeout; makeLaunch = launch
        Registry.shared.add(self)
    }

    deinit { terminate() }

    // MARK: Requests

    /// Sends one request and returns the raw JSON of its `result`.
    func call(_ fields: [String: Any]) throws -> Data {
        callLock.lock(); defer { callLock.unlock() }
        try Task.checkCancellation()
        lock.lock(); cancelled = false; idle?.cancel(); idle = nil; lock.unlock()
        defer { scheduleIdleStop() }
        try startIfNeeded()

        let id = UUID().uuidString
        var body = fields; body["id"] = id
        let request = try JSONSerialization.data(withJSONObject: body) + Data("\n".utf8)
        lock.lock(); let w = stdin, r = stdout; lock.unlock()
        guard let w, let r else { throw Failure(errorDescription: "\(label) is not running") }
        do { try w.write(contentsOf: request) } catch { throw died("\(label) closed its input") }

        while true {
            guard let line = readLine(r) else { throw died("\(label) exited") }
            guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  obj["id"] as? String == id else { continue }
            if obj["ok"] as? Bool == true, let result = obj["result"] {
                return try JSONSerialization.data(withJSONObject: result, options: [.fragmentsAllowed])
            }
            throw Failure(errorDescription: obj["error"] as? String ?? "\(label) reported an unknown error")
        }
    }

    /// Kills the process. Any thread; a call in flight fails with "Cancelled".
    func terminate() {
        lock.lock(); cancelled = true; let p = proc; idle?.cancel(); idle = nil; lock.unlock()
        if p?.isRunning == true { p?.terminate() }
    }

    /// Stops every live instance. Called when the app quits so no model or sidecar outlives it.
    static func terminateAll() { Registry.shared.all().forEach { $0.terminate() } }

    // MARK: Lifecycle

    /// Reaps the process after a failed or cancelled request and builds the error.
    private func died(_ what: String) -> Failure {
        lock.lock()
        let wasCancelled = cancelled
        let tail = String(decoding: errTail, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        lock.unlock()
        stopProcess()
        buffer = Data()
        if wasCancelled { return Failure(errorDescription: "Cancelled") }
        return Failure(errorDescription: tail.isEmpty ? what : "\(what): \(tail.split(separator: "\n").suffix(3).joined(separator: " | "))")
    }

    /// Closes the pipes and terminates the process, if any.
    private func stopProcess() {
        lock.lock()
        let p = proc, i = stdin, o = stdout, e = stderr
        proc = nil; stdin = nil; stdout = nil; stderr = nil
        lock.unlock()
        e?.readabilityHandler = nil
        try? i?.close(); try? o?.close(); try? e?.close()
        if p?.isRunning == true { p?.terminate() }
    }

    private func startIfNeeded() throws {
        lock.lock(); defer { lock.unlock() }
        // Checked under the same lock as terminate(): stop-before-start cannot launch a new process.
        try Task.checkCancellation()
        if cancelled { throw CancellationError() }
        if proc?.isRunning == true { return }
        let launch = try makeLaunch()
        let p = Process()
        p.executableURL = launch.executable; p.arguments = launch.arguments; p.environment = launch.environment
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe; p.standardOutput = outPipe; p.standardError = errPipe
        errTail = Data()
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            guard !chunk.isEmpty else { h.readabilityHandler = nil; return }
            self?.appendStderr(chunk)
        }
        _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        do {
            try p.run()
        } catch {
            errPipe.fileHandleForReading.readabilityHandler = nil
            throw error
        }
        proc = p; stdin = inPipe.fileHandleForWriting; stdout = outPipe.fileHandleForReading; stderr = errPipe.fileHandleForReading
        buffer = Data()
    }

    private func appendStderr(_ chunk: Data) {
        lock.lock(); defer { lock.unlock() }
        errTail.append(chunk)
        if errTail.count > Self.stderrKept { errTail = Data(errTail.suffix(Self.stderrKept)) }
    }

    private func readLine(_ h: FileHandle) -> Data? {
        var scanFrom = buffer.startIndex
        while true {
            if let nl = buffer[scanFrom...].firstIndex(of: 0x0a) {
                let line = Data(buffer[buffer.startIndex..<nl])
                buffer.removeSubrange(buffer.startIndex...nl)
                return line
            }
            scanFrom = buffer.endIndex
            // availableData returns what has arrived (empty only at EOF); read(upToCount:) would block
            // until the whole count or EOF and never deliver a short line.
            let chunk = h.availableData
            guard !chunk.isEmpty else { return nil }
            buffer.append(chunk)
        }
    }

    // MARK: Idle shutdown

    private func scheduleIdleStop() {
        guard idleTimeout > 0 else { return }
        let w = DispatchWorkItem { [weak self] in self?.stopIfIdle() }
        lock.lock(); idle?.cancel(); idle = w; lock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + idleTimeout, execute: w)
    }

    private func stopIfIdle() {
        guard callLock.try() else { return }       // a request arrived meanwhile
        defer { callLock.unlock() }
        stopProcess()
        buffer = Data()
    }

    // MARK: Registry

    private final class Registry: @unchecked Sendable {
        static let shared = Registry()
        private struct Entry { weak var value: NDJSONProcess? }
        private let lock = NSLock()
        private var entries: [Entry] = []
        func add(_ p: NDJSONProcess) {
            lock.lock(); defer { lock.unlock() }
            entries.removeAll { $0.value == nil }
            entries.append(Entry(value: p))
        }
        func all() -> [NDJSONProcess] { lock.lock(); defer { lock.unlock() }; return entries.compactMap(\.value) }
    }
}
