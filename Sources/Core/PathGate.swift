import Foundation

/// One writer per file. A plugin job that rewrites a song's tags and the app's own tag writer must never touch the same
/// file at once. Acquiring never blocks: a caller that finds the file busy leaves its work pending and tries again later,
/// so a 40 s plugin job on one song cannot stall tag writes to every other song.
final class PathGate: @unchecked Sendable {
    static let shared = PathGate()

    private let lock = NSLock()
    private var held = Set<String>()

    /// True when the caller now owns `path` and must call `release`. False when someone else holds it.
    func tryAcquire(_ path: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return held.insert(Self.key(path)).inserted
    }

    func release(_ path: String) {
        lock.lock(); defer { lock.unlock() }
        held.remove(Self.key(path))
    }

    /// Runs `body` while holding `path`, or returns nil without running it when the file is busy.
    func withPath<T>(_ path: String, _ body: () throws -> T) rethrows -> T? {
        guard tryAcquire(path) else { return nil }
        defer { release(path) }
        return try body()
    }

    /// Two spellings of one file (a symlink, a `..`) must meet at the same gate.
    private static func key(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }
}
