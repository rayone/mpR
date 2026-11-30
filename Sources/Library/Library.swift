import Foundation

/// A named collection of individually added files and indexed folders. The library only
/// records what the user chose; it never discovers anything by itself. Membership is by
/// asset ID, so one recording can belong to several libraries.
struct Library: Codable, Identifiable, Hashable, Sendable {
    struct Source: Codable, Hashable, Sendable {
        var path: String
        var isFolder: Bool
        var bookmark: Data?
    }

    var id = UUID()
    var name: String
    var sources: [Source] = []
    var assetIDs: Set<UUID> = []
    var notes: String = ""
    var colorTag: String? = nil
    var autoRescanOnLaunch: Bool = true
    var createdAt: Date? = nil

    init(id: UUID = UUID(), name: String, sources: [Source] = [], assetIDs: Set<UUID> = [],
         notes: String = "", colorTag: String? = nil, autoRescanOnLaunch: Bool = true, createdAt: Date? = nil) {
        self.id = id
        self.name = name
        self.sources = sources
        self.assetIDs = assetIDs
        self.notes = notes
        self.colorTag = colorTag
        self.autoRescanOnLaunch = autoRescanOnLaunch
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id, name, sources, assetIDs, notes, colorTag, autoRescanOnLaunch, createdAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        sources = try c.decodeIfPresent([Source].self, forKey: .sources) ?? []
        assetIDs = try c.decodeIfPresent(Set<UUID>.self, forKey: .assetIDs) ?? []
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        colorTag = try c.decodeIfPresent(String.self, forKey: .colorTag)
        autoRescanOnLaunch = try c.decodeIfPresent(Bool.self, forKey: .autoRescanOnLaunch) ?? true
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt)
    }
}
