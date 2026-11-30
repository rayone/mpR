/// User-facing names shared by the views, messages and tests, so a rename is one edit.
enum AppNames {
    /// The set builder (the sheet, its button and every message that mentions it). Named after the default on-device LLM
    /// configured by the `planR` plugin, Spark-X2.6-1.7B ("DJ Spark"); `PluginHost.activeSetBuilderName` updates dynamically
    /// when another LLM (e.g. "DJ Gemini", "DJ Qwen") is configured in `planR`.
    static let setBuilder = "DJ Spark"
}
