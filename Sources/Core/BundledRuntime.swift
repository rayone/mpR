import Foundation

/// The pinned Python runtime shipped inside the app (or pointed to by `MPR_RUNTIME` in development).
/// Layout: `<root>/python/bin/python3` (a link to the bundled version), `<root>/site-packages`, `<root>/interpreter/site-packages`,
/// `<root>/models/…` and the worker scripts. Every Python child process of the app is launched from here.
enum BundledRuntime {
    /// The first candidate that has an executable interpreter, or nil when the runtime is not installed.
    static var root: URL? {
        var candidates: [URL] = []
        if let env = ProcessInfo.processInfo.environment["MPR_RUNTIME"] { candidates.append(URL(fileURLWithPath: env)) }
        if let r = Bundle.main.resourceURL { candidates.append(r.appendingPathComponent("runtime")) }
        return candidates.first { FileManager.default.isExecutableFile(atPath: python(in: $0).path) }
    }

    static func python(in root: URL) -> URL { root.appendingPathComponent("python/bin/python3") }

    /// A clean environment for a worker: only the bundled packages, no user site, no bytecode, unbuffered stdio.
    /// `extra` wins over the defaults.
    static func environment(root: URL, sitePackages: String = "site-packages", extra: [String: String] = [:]) -> [String: String] {
        var env = [
            "PYTHONPATH": root.appendingPathComponent(sitePackages).path,
            "PYTHONDONTWRITEBYTECODE": "1", "PYTHONNOUSERSITE": "1", "PYTHONUNBUFFERED": "1",
            "LANG": "en_US.UTF-8",
        ]
        env.merge(extra) { _, new in new }
        return env
    }
}
