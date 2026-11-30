import Foundation

/// Serializable snapshot of the listener's queue, playback position, active single-file track,
/// selected library, local volume, and planR draft so restarting mpR resumes where they left off.
struct SessionSnapshot: Codable, Equatable, Sendable {
    static let currentVersion = 1

    struct Item: Codable, Equatable, Sendable {
        let id: UUID
        let assetID: UUID
        let audioRevision: String
        let locationPath: String
    }

    var version = Self.currentVersion
    var queue: [Item] = []
    var setPlan: MixPlan?
    var autoBuiltIDs: [UUID]?
    var resumeIndex: Int = 0
    var resumeSeconds: Double = 0
    var auditionAssetID: UUID?
    var auditionRevision: String?
    var auditionLocationPath: String?
    var auditionSeconds: Double = 0
    var selectedLibrary: UUID?
    var localVolume: Float = 1
    var spec: SetSpec = SetSpec()
    var describeText: String = ""
}

enum SessionPersistence {
    static let filename = "session-state.json"

    static func url(in directory: URL) -> URL {
        directory.appendingPathComponent(filename)
    }

    static func save(_ snapshot: SessionSnapshot, to directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: url(in: directory), options: .atomic)
    }

    static func load(from directory: URL) -> SessionSnapshot? {
        guard let data = try? Data(contentsOf: url(in: directory)),
              let decoded = try? JSONDecoder().decode(SessionSnapshot.self, from: data),
              decoded.version == SessionSnapshot.currentVersion else { return nil }
        return decoded
    }
}
