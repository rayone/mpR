import Foundation

/// The sound-similarity process (DCLAP trial): the same `analyze.py` script as `AnalysisWorker`, in its own process.
/// It serves the `embed` and `embedText` operations of `worker/semantic.py`. A separate process keeps the ONNX models
/// (about 0.9 GB resident) out of the analysis worker, lets either one be cancelled alone, and frees the memory
/// when it has been idle for a minute. Calls on one instance are serialised; `terminate` may come from any thread.
final class SoundWorker: @unchecked Sendable {
    typealias Failure = NDJSONProcess.Failure

    private let process: NDJSONProcess

    /// Where the local model pack lives. `MPR_MODEL_PACK` overrides the default, as in `worker/semantic.py`.
    static var packDirectory: URL { ModelPack.dclap.directory }

    /// True when every model file is present at its pinned size. The worker checks their SHA-256 values before using them.
    static var packAvailable: Bool { ModelPack.dclap.isInstalled }

    init(cacheDir: URL) {
        process = NDJSONProcess(label: "Sound worker", idleTimeout: 60) {
            guard let root = BundledRuntime.root else {
                throw Failure(errorDescription: "Sound runtime not found (run worker/setup.sh, then ./build.command)")
            }
            try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            return .init(executable: BundledRuntime.python(in: root),
                         arguments: [root.appendingPathComponent("analyze.py").path],
                         environment: BundledRuntime.environment(root: root, extra: ["NUMBA_CACHE_DIR": cacheDir.path]))
        }
    }

    func terminate() { process.terminate() }

    /// Every 10 s window of one file, as the worker reports them.
    func embed(path: String) throws -> SoundEmbedding {
        let raw = try process.call(["op": "embed", "path": path])
        guard let reply = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let embedding = SoundEmbedding(workerReply: reply) else {
            throw Failure(errorDescription: "The sound worker returned a malformed result")
        }
        return embedding
    }

    /// Unit vectors for texts, in the same space as the audio windows. Row order follows `texts`.
    func embed(texts: [String]) throws -> (model: String, vectors: [[Float]]) {
        let raw = try process.call(["op": "embedText", "texts": texts])
        guard let reply = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let model = reply["model"] as? String, let dimensions = reply["dimensions"] as? Int,
              let text = reply["vectors"] as? String,
              let rows = SoundEmbedding.rows(base64: text, dimensions: dimensions), rows.count == texts.count else {
            throw Failure(errorDescription: "The sound worker returned a malformed text result")
        }
        return (model, rows)
    }
}
