import Foundation

/// Portable export (spec section 3): M3U8, music copy and the versioned mix plan. Everything
/// is staged beside the destination and published by rename, so a failed export never
/// damages an existing one.
enum Exporter {
    enum Mode: String, CaseIterable, Identifiable {
        case playlistOnly = "Playlist only", musicOnly = "Music files only", musicWithPlaylist = "Music files with playlist"
        var id: String { rawValue }
    }
    struct Item: Hashable {
        var id: UUID
        var revision: String
        var title: String
        var source: URL?
        var sampleRate: Int
        var duration: Double
        var tags: [String: String] = [:]
    }
    struct Outcome { var folder: URL; var playlist: URL?; var plan: URL?; var copied: Int; var files: [String: String] }
    enum Failure: LocalizedError {
        case missing([String]), verifyFailed(String), notWritable(String), empty
        var errorDescription: String? {
            switch self {
            case .missing(let n): "Source unavailable for: " + n.joined(separator: ", ")
            case .verifyFailed(let m): "Verification failed: \(m)"
            case .notWritable(let p): "Cannot write to \(p)"
            case .empty: "Nothing to export"
            }
        }
    }

    /// Items whose source file is not reachable right now. Shown before anything is written.
    static func preflight(_ items: [Item]) -> [Item] {
        items.filter { $0.source.map { !FileManager.default.fileExists(atPath: $0.path) } ?? true }
    }

    /// The playlist items for a plan, in plan order, or nil when an entry's recording is not in `assets`. Each source is
    /// resolved through the location's bookmark like playback and analysis do: the stored path is stale once a file has moved.
    static func items(for plan: MixPlan, assets: [Asset]) -> [Item]? {
        var items: [Item] = []
        for e in plan.entries {
            guard let planned = plan.assets.first(where: { $0.id == e.asset }),
                  let asset = assets.first(where: { $0.audioRevision == planned.revision }) else { return nil }
            let source = asset.locations.first(where: \.available).flatMap { try? $0.resolvedURL() }
            items.append(Item(id: asset.id, revision: planned.revision, title: asset.name, source: source,
                              sampleRate: Int(asset.sampleRate), duration: Double(e.outputFrames[1] - e.outputFrames[0]) / Double(plan.outputRateHz)))
        }
        return items
    }

    static func safeName(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|\u{0}").union(.controlCharacters)
        var out = s.unicodeScalars.map { bad.contains($0) ? "_" : Character($0) }.map(String.init).joined()
        out = out.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".")))
        return String(out.prefix(80)).isEmpty ? "track" : String(out.prefix(80))
    }

    /// One file name per distinct revision: "<title> [<revision8>].<ext>". Distinct assets with the
    /// same basename cannot collide; repeats of one revision share a name.
    static func fileName(for item: Item) -> String {
        let ext = item.source?.pathExtension ?? "audio"
        return "\(safeName(item.title)) [\(item.revision.prefix(8))].\(ext)"
    }

    static func relativePath(from dir: URL, to file: URL) -> String {
        let a = dir.standardizedFileURL.pathComponents, b = file.standardizedFileURL.pathComponents
        if a.count > 2, b.count > 2, a[1] == "Volumes", b[1] == "Volumes", a[2] != b[2] { return file.path }   // other volume: absolute
        var i = 0
        while i < a.count, i < b.count - 1, a[i] == b[i] { i += 1 }
        let ups = Array(repeating: "..", count: a.count - i)
        return (ups + b[i...]).joined(separator: "/")
    }

    static func m3u8(items: [Item], path: (Item) -> String) -> String {
        var s = "#EXTM3U\n"
        for it in items {
            s += "#EXTINF:\(Int(it.duration.rounded())),\(it.title.replacingOccurrences(of: "\n", with: " "))\n\(path(it))\n"
        }
        return s
    }

    /// `items` is the playlist in order and may contain the same revision more than once.
    /// `tagger` writes portable tags into a COPY; the original is never touched.
    static func export(items: [Item], plan: MixPlan?, mode: Mode, name: String, destination: URL,
                       tagger: ((URL, [String: String]) throws -> Void)? = nil) throws -> Outcome {
        guard !items.isEmpty else { throw Failure.empty }
        let missing = preflight(items)
        if !missing.isEmpty { throw Failure.missing(Array(Set(missing.map(\.title))).sorted()) }
        let fm = FileManager.default
        let folderName = safeName(name)
        let final = destination.appendingPathComponent(folderName, isDirectory: true)

        if mode == .playlistOnly {
            // No folder: one playlist file whose paths resolve from the playlist's own directory.
            let url = destination.appendingPathComponent(folderName + ".m3u8")
            let text = m3u8(items: items) { relativePath(from: destination, to: $0.source!) }
            let tmp = destination.appendingPathComponent(".mpr-\(UUID().uuidString).m3u8")
            try Data(text.utf8).write(to: tmp)
            if fm.fileExists(atPath: url.path) { _ = try fm.replaceItemAt(url, withItemAt: tmp) } else { try fm.moveItem(at: tmp, to: url) }
            return Outcome(folder: destination, playlist: url, plan: nil, copied: 0, files: [:])
        }

        let stage = destination.appendingPathComponent(".mpr-stage-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stage.appendingPathComponent("Music"), withIntermediateDirectories: true)
        var cleanup = true
        defer { if cleanup { try? fm.removeItem(at: stage) } }

        // Copy each distinct revision once, verify the audio payload, then apply tags to the copy.
        var fileFor: [String: String] = [:]
        for it in items where fileFor[it.revision] == nil {
            let rel = "Music/" + fileName(for: it)
            let dst = stage.appendingPathComponent(rel)
            try fm.copyItem(at: it.source!, to: dst)
            let size = (try fm.attributesOfItem(atPath: dst.path)[.size] as? NSNumber)?.int64Value ?? 0
            let got = try Indexer.audioRevision(of: dst, size: size)
            guard got == it.revision else { throw Failure.verifyFailed("\(it.title): copied audio does not match revision \(it.revision.prefix(8))") }
            if let tagger, !it.tags.isEmpty {
                try tagger(dst, it.tags)
                if dst.pathExtension.lowercased() == "mp3" {   // payload hash ignores ID3, so it must be unchanged
                    let size2 = (try fm.attributesOfItem(atPath: dst.path)[.size] as? NSNumber)?.int64Value ?? 0
                    guard try Indexer.audioRevision(of: dst, size: size2) == it.revision else {
                        throw Failure.verifyFailed("\(it.title): tag write changed the audio payload")
                    }
                }
            }
            fileFor[it.revision] = rel
        }
        var playlistURL: URL?, planURL: URL?
        if mode == .musicWithPlaylist {
            let text = m3u8(items: items) { fileFor[$0.revision]! }
            playlistURL = stage.appendingPathComponent(folderName + ".m3u8")
            try Data(text.utf8).write(to: playlistURL!)
            // Verify every playlist line points at the intended copy.
            let lines = text.split(separator: "\n").filter { !$0.hasPrefix("#") }
            for (line, it) in zip(lines, items) {
                guard String(line) == fileFor[it.revision], fm.fileExists(atPath: stage.appendingPathComponent(String(line)).path) else {
                    throw Failure.verifyFailed("playlist entry for \(it.title)")
                }
            }
            if var p = plan {
                for i in p.assets.indices {
                    guard let rel = fileFor[p.assets[i].revision] else { throw Failure.verifyFailed("plan asset \(p.assets[i].id) has no exported file") }
                    p.assets[i].path = rel
                }
                try PlanMath.validate(p, portable: true)
                let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                planURL = stage.appendingPathComponent("mixplan.json")
                try enc.encode(p).write(to: planURL!)
            }
        }
        // Publish by rename. An existing export is moved aside first and restored on failure.
        var backup: URL?
        if fm.fileExists(atPath: final.path) {
            backup = destination.appendingPathComponent(".mpr-old-\(UUID().uuidString)")
            try fm.moveItem(at: final, to: backup!)
        }
        do { try fm.moveItem(at: stage, to: final) }
        catch {
            if let backup { try? fm.moveItem(at: backup, to: final) }
            throw error
        }
        cleanup = false
        if let backup { try? fm.removeItem(at: backup) }
        return Outcome(folder: final, playlist: playlistURL.map { final.appendingPathComponent($0.lastPathComponent) },
                       plan: planURL.map { final.appendingPathComponent($0.lastPathComponent) }, copied: fileFor.count, files: fileFor)
    }
}

/// Reopens an exported set from wherever the folder now lives. Paths are relative to the plan,
/// identity is the audio digest, and a renamed file is found again by digest.
enum PlanReplay {
    enum Failure: LocalizedError {
        case noPlan, revisionMismatch(String), missingAsset(String)
        var errorDescription: String? {
            switch self {
            case .noPlan: "No mixplan.json in this folder"
            case .revisionMismatch(let a): "Audio for \(a) does not match the saved revision"
            case .missingAsset(let a): "Missing audio for \(a)"
            }
        }
    }
    struct Loaded { var plan: MixPlan; var urls: [String: URL] }

    static func load(folder: URL) throws -> Loaded {
        let planURL = folder.appendingPathComponent("mixplan.json")
        guard let data = try? Data(contentsOf: planURL) else { throw Failure.noPlan }
        let plan = try JSONDecoder().decode(MixPlan.self, from: data)
        try PlanMath.validate(plan, portable: true)
        var urls: [String: URL] = [:]
        var byDigest: [String: URL]?
        for a in plan.assets {
            var url = folder.appendingPathComponent(a.path)
            if !FileManager.default.fileExists(atPath: url.path) {
                if byDigest == nil {   // relink by audio identity
                    byDigest = [:]
                    for u in Indexer.enumerate([folder]) {
                        let size = ((try? FileManager.default.attributesOfItem(atPath: u.path)[.size]) as? NSNumber)?.int64Value ?? 0
                        if let d = try? Indexer.audioRevision(of: u, size: size) { byDigest![d] = u }
                    }
                }
                guard let found = byDigest?[a.revision] else { throw Failure.missingAsset(a.id) }
                url = found
            }
            let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            guard try Indexer.audioRevision(of: url, size: size) == a.revision else { throw Failure.revisionMismatch(a.id) }
            urls[a.id] = url
        }
        return Loaded(plan: plan, urls: urls)
    }
}
