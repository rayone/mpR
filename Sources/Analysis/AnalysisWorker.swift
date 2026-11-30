import Foundation

/// The bundled analysis worker (`worker/analyze.py`): audio analysis plus tag read and write, as a
/// newline-delimited JSON process. `run` and `call` block, so call them from a detached task; `terminate`
/// from any thread cancels. The process starts on first use, restarts after a crash and exits when idle.
/// Calls on one instance are serialised.
final class AnalysisWorker: @unchecked Sendable {
    typealias Failure = NDJSONProcess.Failure

    private let process: NDJSONProcess

    init(cacheDir: URL) {
        process = NDJSONProcess(label: "Analysis worker", idleTimeout: 60) {
            guard let root = BundledRuntime.root else {
                throw Failure(errorDescription: "Analysis runtime not found (run worker/setup.sh, then ./build.command)")
            }
            try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            return .init(executable: BundledRuntime.python(in: root),
                         arguments: [root.appendingPathComponent("analyze.py").path],
                         environment: BundledRuntime.environment(root: root, extra: ["NUMBA_CACHE_DIR": cacheDir.path]))
        }
    }

    func terminate() { process.terminate() }

    /// Returns the raw JSON of the `result` object for an analysis request.
    func run(path: String) throws -> Data { try call(["path": path]) }

    /// Sends one request (`op` defaults to "analyse" in the worker) and returns the result JSON.
    func call(_ fields: [String: Any]) throws -> Data { try process.call(fields) }
}
