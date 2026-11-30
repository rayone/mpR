import Foundation

/// `plugin.json` (docs/PLUGINS.md, "Manifest"). A plugin is code that runs as the user, so the host checks the manifest
/// before it executes anything the manifest names.
struct PluginManifest: Decodable, Identifiable, Equatable, Sendable {
    struct License: Decodable, Equatable, Sendable {
        let name: String
        let file: String
        let commercialUse: Bool
        let summary: String?

        private enum CodingKeys: String, CodingKey {
            case name, file, summary
            case commercialUse = "commercial_use"
        }
    }
    struct Model: Decodable, Equatable, Sendable {
        let repo: String
        let revision: String
        let bytes: Int64
    }
    struct Platform: Decodable, Equatable, Sendable {
        let system: String
        let arch: String
        let minOS: String

        private enum CodingKeys: String, CodingKey {
            case arch
            case system = "os"
            case minOS = "min_os"
        }
    }

    let id: String
    let name: String
    let displayName: String?
    let icon: String?
    let version: String
    let protocolVersion: Int
    let description: String?
    let capabilities: [String]
    let run: [String]
    let python: String?
    let platform: Platform?
    let license: License
    let models: [Model]
    let memoryEstimateBytes: Int64?

    private enum CodingKeys: String, CodingKey {
        case id, name, icon, version, description, capabilities, run, python, platform, license, models
        case displayName = "display_name"
        case memoryEstimateBytes = "memory_estimate_bytes"
        case protocolVersion = "protocol"
    }

    var uiTitle: String {
        guard let displayName, !displayName.isEmpty else { return name }
        return displayName
    }

    var downloadBytes: Int64 { models.reduce(0) { $0 + $1.bytes } }

    struct Rejection: LocalizedError, Equatable { let errorDescription: String? }

    /// Throws why this manifest must not be installed or run. `folderName` is the folder it was found in: an installed
    /// plugin's id and version must match the folders the host built its paths from.
    func validate(protocolVersion expected: Int, folderName: String? = nil, versionFolder: URL? = nil,
                  osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) throws {
        func reject(_ why: String) -> Rejection { Rejection(errorDescription: "\(name): \(why)") }
        guard id.range(of: #"^[a-z0-9][a-z0-9-]*$"#, options: .regularExpression) != nil else {
            throw reject("the id may use only lowercase letters, digits and -")
        }
        guard version.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) != nil else {
            throw reject("the version must look like 1.2.3")
        }
        if let folderName, folderName != id { throw reject("the folder name does not match the id") }
        guard protocolVersion == expected else { throw reject("it speaks protocol \(protocolVersion), not \(expected)") }
        guard let executable = run.first, !executable.isEmpty else { throw reject("it has no run command") }
        if let platform {
            guard platform.system == "macos", platform.arch == "arm64" else {
                throw reject("it is not built for macOS on Apple silicon")
            }
            guard let minimum = Self.version(platform.minOS) else { throw reject("min_os is not a version") }
            guard Self.atLeast(osVersion, minimum) else { throw reject("it needs macOS \(platform.minOS) or later") }
        }
        if license.file.isEmpty || license.file.hasPrefix("/") || license.file.split(separator: "/").contains("..") {
            throw reject("the license file path leaves the plugin folder")
        }
        if let versionFolder {
            // The run command must stay inside the plugin's own folder lexically: never ../../ or an absolute path.
            // Do not resolve symlinks on the executable itself because venv/bin/python3 is a symlink to the shared Python interpreter.
            let rootPath = versionFolder.standardizedFileURL.path
            let inside = versionFolder.appendingPathComponent(executable).standardizedFileURL.path
            guard !executable.hasPrefix("/"), inside.hasPrefix(rootPath + "/") else {
                throw reject("the run command leaves the plugin folder")
            }
        }
    }

    private static func version(_ text: String) -> OperatingSystemVersion? {
        let parts = text.split(separator: ".").compactMap { Int($0) }
        guard (1...3).contains(parts.count), parts.count == text.split(separator: ".").count else { return nil }
        return OperatingSystemVersion(majorVersion: parts[0], minorVersion: parts.count > 1 ? parts[1] : 0,
                                      patchVersion: parts.count > 2 ? parts[2] : 0)
    }

    private static func atLeast(_ have: OperatingSystemVersion, _ need: OperatingSystemVersion) -> Bool {
        (have.majorVersion, have.minorVersion, have.patchVersion)
            >= (need.majorVersion, need.minorVersion, need.patchVersion)
    }
}
