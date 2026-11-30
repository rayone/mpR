import Foundation

/// Planning and bookkeeping for "Move to Trash", as pure functions over values so they can be tested without a
/// library on disk. `LibraryStore` owns the state and the persistence and calls these.
enum Trash {
    struct Result: Equatable { let path: String; let error: String? }

    /// A take's name without its encoding suffix, so "Song 4.1.6.mp3", "Song 4.1.6_raw.wav" and "Song 4.1.6.abc" match.
    static func takeStem(_ url: URL) -> String {
        var s = url.deletingPathExtension().lastPathComponent
        for suffix in ["_raw", "_Wider", "_wider"] where s.hasSuffix(suffix) { s.removeLast(suffix.count) }
        return s
    }

    /// Pure string normalisation: the answer must not depend on whether the file still exists, because the keys are
    /// built before the move and compared after it ("/private/var/..." and "/var/..." are one place).
    static func canon(_ p: String) -> String {
        let s = URL(fileURLWithPath: p).standardizedFileURL.path
        return s.hasPrefix("/private/") ? String(s.dropFirst(8)) : s
    }

    /// Every file a move would touch, in order: each recorded location of the selected recordings, plus (only when
    /// asked) files in the same folder that share the take's name stem.
    static func plan(assets: [Asset], ids: Set<Asset.ID>, siblings: Bool) -> [URL] {
        var out: [URL] = [], seen = Set<String>()
        func add(_ u: URL) { if seen.insert(u.standardizedFileURL.path).inserted { out.append(u.standardizedFileURL) } }
        for a in assets where ids.contains(a.id) {
            for l in a.locations {
                let u = (try? l.resolvedURL()) ?? URL(fileURLWithPath: l.path)
                add(u)
                guard siblings else { continue }
                let dir = u.deletingLastPathComponent(), stem = takeStem(u)
                for name in ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted() where !name.hasPrefix(".") {
                    let s = dir.appendingPathComponent(name)
                    if takeStem(s) == stem,
                       (try? s.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { add(s) }
                }
            }
        }
        return out
    }

    /// Which stored paths each resolved path stands for. Built before anything moves: afterwards a bookmark resolves to
    /// the file's new place in the Trash, and /var vs /private/var can differ, so match canonically.
    static func storedPaths(of assets: [Asset]) -> [String: [String]] {
        var stored: [String: [String]] = [:]
        for a in assets { for l in a.locations { stored[canon((try? l.resolvedURL().path) ?? l.path), default: []].append(canon(l.path)) } }
        return stored
    }

    /// Removes the locations that went to the Trash from every asset (a sibling such as "_raw.wav" is usually indexed on
    /// its own, so the sweep covers all of them, not just the selected ones) and drops assets left with none.
    /// Returns the ids of the dropped assets.
    static func sweep(assets: inout [Asset], gone: Set<String>) -> [Asset.ID] {
        var dropped: [Asset.ID] = []
        for i in assets.indices.reversed() {
            let before = assets[i].locations.count
            assets[i].locations.removeAll { gone.contains(canon($0.path)) }
            if assets[i].locations.count != before, assets[i].locations.isEmpty { dropped.append(assets[i].id); assets.remove(at: i) }
        }
        return dropped
    }
}
