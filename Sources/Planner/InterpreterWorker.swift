import Foundation

/// Runs the bundled Spark request interpreter (`worker/interpreter.py`) as a newline-delimited JSON process.
/// `extract` blocks (call it off the main actor) and `terminate` from any thread cancels it. The model holds about
/// 2 GB, so the process is stopped after a short idle period and reloaded on the next request. Isolated from
/// analysis: its own site-packages and model, and it never sees the user's audio or library.
final class InterpreterWorker: @unchecked Sendable {
    typealias Failure = NDJSONProcess.Failure

    private let process = NDJSONProcess(label: "The interpreter", idleTimeout: 45) {
        guard let root = BundledRuntime.root else {
            throw Failure(errorDescription: "The request interpreter is not installed (run worker/setup.sh, then ./build.command)")
        }
        let model = root.appendingPathComponent("models/interpreter-spark-1.7b")
        guard FileManager.default.fileExists(atPath: model.appendingPathComponent("model.safetensors").path) else {
            throw Failure(errorDescription: "The request interpreter model is missing from this installation")
        }
        return .init(executable: BundledRuntime.python(in: root),
                     arguments: [root.appendingPathComponent("interpreter.py").path],
                     environment: BundledRuntime.environment(root: root, sitePackages: "interpreter/site-packages", extra: [
                        "MPR_INTERPRETER_MODEL": model.path, "HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1"]))
    }

    /// The raw fields the model extracts. Deterministic Swift validates and resolves these;
    /// the model never sets a duration in seconds, a resolved clock time, or an energy number.
    struct Extraction: Decodable, Sendable {
        struct Stage: Decodable, Sendable {
            var styles: [String] = []
            var moods: [String] = []
            var energy: Double?
            var timingPhrase: String?
            private enum CodingKeys: String, CodingKey { case styles, moods, energy, timingPhrase = "timing_phrase" }
        }
        struct MetricRule: Decodable, Sendable {
            var field: String
            var op: String?
            var value: Double?
            var band: String?
        }
        var stages: [Stage] = []
        var excludedStyles: [String] = []
        var vocalPreference: String?
        var transitionPreference: String?
        var allowRepeats: Bool?
        var durationPhrase: String?
        var deadlinePhrase: String?
        var endingPhrase: String?
        var endingChoice: String?
        var metricFilters: [MetricRule]?
        var model: String?
        private enum CodingKeys: String, CodingKey {
            case stages, excludedStyles = "excluded_styles", vocalPreference = "vocal_preference",
                 transitionPreference = "transition_preference", allowRepeats = "allow_repeats",
                 durationPhrase = "duration_phrase", deadlinePhrase = "deadline_phrase",
                 endingPhrase = "ending_phrase", endingChoice = "ending_choice",
                 metricFilters = "metric_filters", model
        }
    }

    func terminate() { process.terminate() }

    /// Extracts a request from the listener's prose. Throws Failure when the model is missing or
    /// returns nothing valid: there is no rules-based fallback, so the caller must report the error
    /// rather than present invented cues.
    func extract(_ text: String) throws -> Extraction {
        try JSONDecoder().decode(Extraction.self, from: process.call(["text": text]))
    }

    /// What went to the model and what it said, for tests and diagnostics.
    struct Trace: Decodable, Sendable { var system: String; var user: String; var prompt: String; var reply: String }

    /// Like `extract`, and also returns the exact prompt the model saw and its raw reply.
    func extractTraced(_ text: String) throws -> (Extraction, Trace) {
        let data = try process.call(["text": text, "trace": true])
        struct Wrapper: Decodable { var trace: Trace; enum CodingKeys: String, CodingKey { case trace = "_trace" } }
        return (try JSONDecoder().decode(Extraction.self, from: data), try JSONDecoder().decode(Wrapper.self, from: data).trace)
    }
}
