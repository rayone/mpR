import Foundation
import Observation

/// Installs, launches and schedules local plugins (docs/PLUGINS.md).
///
/// Plugin source ships inside the app (`Resources/plugins/<id>/`) and is installed on request into
/// `~/Library/Application Support/mpR/plugins/<id>/<version>/` with its own Python environment. A plugin process starts on
/// its first job and ends when the caller has no more work for it, so a multi-GB model is resident only while it is used.
@MainActor @Observable
final class PluginHost {
    enum Activity: Equatable {
        case installing(stage: String, fraction: Double?)
        case failed(String)
    }

    static let protocolVersion = 1

    /// Plugins this build can install.
    private(set) var bundled: [PluginManifest] = []
    /// The newest installed version of each plugin, by id.
    private(set) var installed: [String: PluginManifest] = [:]
    /// Install progress or the last install failure, by id.
    var activity: [String: Activity] = [:]
    /// Installed plugins the user has switched on.
    private(set) var enabled: Set<String>
    /// Cached label for the active set builder (`AppNames.setBuilder` or configured override), updated on `refresh()` / `setEnabled()`.
    private(set) var cachedSetBuilderName: String = AppNames.setBuilder

    /// Console output: plugin stderr and host events. `isError` marks failures.
    @ObservationIgnored var onLog: ((_ isError: Bool, _ message: String) -> Void)?

    /// How long a plugin process stays loaded after its last job when the caller holds no batch open. Zero: a model that
    /// is needed only while analysing must not sit in memory afterwards.
    @ObservationIgnored var lingerSeconds: TimeInterval = 0

    let root: URL
    let bundleRoot: URL
    let uv: URL?
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored var sessions: [String: PluginSession] = [:]
    @ObservationIgnored var starting: [String: Task<PluginSession?, Never>] = [:]
    @ObservationIgnored var stopTokens: [String: UUID] = [:]
    /// Plugins whose caller is in the middle of a batch: their process stays loaded between jobs.
    @ObservationIgnored var batches: Set<String> = []
    @ObservationIgnored var jobQueue: [PendingJob] = []
    @ObservationIgnored var runningJob: RunningJob?
    @ObservationIgnored var cancelledEarly: Set<UUID> = []
    @ObservationIgnored var installTasks: [String: Task<Void, Never>] = [:]
    /// Memory a new job can use; replaceable to test low-memory behaviour.
    @ObservationIgnored var memoryAvailable: () -> UInt64 = SystemMemory.availableBytes

    struct PendingJob {
        let token: UUID
        let pluginId: String
        let method: String
        let params: [String: Any]
        let progress: PluginSession.Progress?
        let completion: PluginSession.Completion
    }
    struct RunningJob {
        let token: UUID
        let pluginId: String
        var requestId: Int?
        var cancelRequested = false
    }

    private static let enabledKey = "enabledPlugins"

    init(root: URL, bundleRoot: URL, uv: URL?, defaults: UserDefaults = .standard) {
        self.root = root
        self.bundleRoot = bundleRoot
        self.uv = uv
        self.defaults = defaults
        enabled = Set(defaults.stringArray(forKey: Self.enabledKey) ?? [])
        refresh()
    }

    /// The host for the running app: bundled plugin source and `uv` come from the app's Resources, and plugins install
    /// under `root`.
    static func forApp(root: URL) -> PluginHost {
        let resources = Bundle.main.resourceURL
        let source = ProcessInfo.processInfo.environment["MPR_PLUGIN_SOURCE"].map { URL(fileURLWithPath: $0) }
            ?? resources?.appendingPathComponent("plugins") ?? URL(fileURLWithPath: "/nonexistent")
        let tool = resources?.appendingPathComponent("uv").path
        let uv = tool.flatMap { FileManager.default.isExecutableFile(atPath: $0) ? URL(fileURLWithPath: $0) : nil }
        return PluginHost(root: root, bundleRoot: source, uv: uv)
    }

    /// Installed and switched on: the app may hand it work.
    func isActive(_ id: String) -> Bool { installed[id] != nil && enabled.contains(id) }

    /// Active (installed + enabled) plugin advertising a given JSON-RPC capability (e.g. `dj.interpret`).
    func plugin(providing capability: String) -> PluginManifest? {
        installed.values
            .filter { enabled.contains($0.id) && $0.capabilities.contains(capability) }
            .sorted { $0.id < $1.id }
            .first
    }

    /// Bundled plugin advertising a given capability, whether installed yet or not.
    func bundledPlugin(providing capability: String) -> PluginManifest? {
        bundled.first { $0.capabilities.contains(capability) }
    }

    func isCapabilityActive(_ capability: String) -> Bool { plugin(providing: capability) != nil }

    /// True when the bundled manifest has a newer version than the currently installed copy.
    func hasUpdate(_ id: String) -> Bool {
        guard let latest = bundled.first(where: { $0.id == id }),
              let current = installed[id] else { return false }
        return current.version.compare(latest.version, options: .numeric) == .orderedAscending
    }

    /// Cached label for the active AI DJ (`AppNames.setBuilder` = `"planR"`, or any explicit override in `data/config.json`).
    /// Never performs disk I/O when read from high-frequency SwiftUI views.
    var activeSetBuilderName: String { cachedSetBuilderName }

    /// Recomputes `cachedSetBuilderName` from active or bundled `dj.interpret` plugin configuration (`DJ <llm_name>`).
    func refreshSetBuilderName() {
        guard let target = plugin(providing: "dj.interpret") ?? bundledPlugin(providing: "dj.interpret") else {
            cachedSetBuilderName = AppNames.setBuilder
            return
        }
        if let configured = configuredDJName(for: target) {
            cachedSetBuilderName = configured
        } else if let display = target.displayName, !display.isEmpty {
            cachedSetBuilderName = display
        } else {
            cachedSetBuilderName = AppNames.setBuilder
        }
    }

    /// Name of the plugin providing `dj.interpret` (e.g. "planR").
    var activeSetBuilderPluginName: String {
        plugin(providing: "dj.interpret")?.name
            ?? bundledPlugin(providing: "dj.interpret")?.name
            ?? "planR"
    }

    /// ID of the active or bundled plugin providing a capability, if any.
    func pluginID(providing capability: String) -> String? {
        plugin(providing: capability)?.id ?? bundledPlugin(providing: capability)?.id
    }

    /// Install activity for whichever plugin provides a capability (e.g. `dj.interpret`).
    func activity(forCapability capability: String) -> Activity? {
        for manifest in bundled where manifest.capabilities.contains(capability) {
            if let state = activity[manifest.id] { return state }
        }
        return nil
    }

    private func configuredDJName(for manifest: PluginManifest) -> String? {
        let candidates = [
            dataFolder(manifest.id).appendingPathComponent("config.json"),
            versionFolder(manifest).appendingPathComponent("config.json"),
            bundleRoot.appendingPathComponent(manifest.id, isDirectory: true).appendingPathComponent("config.json"),
        ]
        for url in candidates {
            guard let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if let explicit = (obj["display_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicit.isEmpty,
               explicit.caseInsensitiveCompare(manifest.name) != .orderedSame {
                return explicit
            }
            if let llm = (obj["llm_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !llm.isEmpty {
                return llm.lowercased().hasPrefix("dj ") ? llm : "DJ \(llm)"
            }
        }
        return nil
    }

    var blobStoreFolder: URL { root.appendingPathComponent("_store/blobs", isDirectory: true) }
    var envStoreFolder: URL { root.appendingPathComponent("_store/envs", isDirectory: true) }

    func setEnabled(_ id: String, _ on: Bool) {
        if on { enabled.insert(id) } else { enabled.remove(id) }
        defaults.set(enabled.sorted(), forKey: Self.enabledKey)
        if !on { stop(id) }
        refreshSetBuilderName()
    }

    /// Rescans the bundled plugin sources and the installed versions. A manifest that fails validation is ignored and logged.
    func refresh() {
        let fm = FileManager.default
        bundled = ((try? fm.contentsOfDirectory(at: bundleRoot, includingPropertiesForKeys: nil)) ?? [])
            .compactMap { folder in manifest(in: folder, folderName: folder.lastPathComponent, checkRun: false) }
            .sorted { $0.name < $1.name }
        var found: [String: PluginManifest] = [:]
        for pluginDir in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            guard !pluginDir.lastPathComponent.hasPrefix("_"), !pluginDir.lastPathComponent.hasPrefix(".") else { continue }
            let versions = ((try? fm.contentsOfDirectory(at: pluginDir, includingPropertiesForKeys: nil)) ?? [])
                .filter { !$0.lastPathComponent.hasPrefix(".") && $0.lastPathComponent != "data" }
                .compactMap { manifest(in: $0, folderName: pluginDir.lastPathComponent, checkRun: true) }
            if let latest = versions.max(by: { $0.version.compare($1.version, options: .numeric) == .orderedAscending }) {
                found[latest.id] = latest
            }
        }
        installed = found
        refreshSetBuilderName()
    }

    func versionFolder(_ manifest: PluginManifest) -> URL {
        root.appendingPathComponent(manifest.id, isDirectory: true).appendingPathComponent(manifest.version, isDirectory: true)
    }

    func dataFolder(_ id: String) -> URL {
        root.appendingPathComponent(id, isDirectory: true).appendingPathComponent("data", isDirectory: true)
    }

    func log(_ message: String, error: Bool = false) { onLog?(error, message) }

    private func manifest(in folder: URL, folderName: String, checkRun: Bool) -> PluginManifest? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("plugin.json")) else { return nil }
        do {
            let manifest = try JSONDecoder().decode(PluginManifest.self, from: data)
            try manifest.validate(protocolVersion: Self.protocolVersion, folderName: folderName,
                                  versionFolder: checkRun ? folder : nil)
            return manifest
        } catch {
            log("Ignored plugin in \(folder.lastPathComponent): \(error.localizedDescription)", error: true)
            return nil
        }
    }
}
