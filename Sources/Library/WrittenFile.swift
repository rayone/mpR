import Foundation

/// What the library must do after something other than the indexer rewrote a file's tags (the tag writer, or a plugin).
///
/// A tag write changes the file's size and modification date but not its sound. The library keeps both: the revision
/// identifies the audio, and the size and date let a later job notice that someone else changed the file. After a write,
/// the revision must be unchanged, and the stored size and date must move to the new values. Otherwise the next job
/// refuses the file as "changed since indexing".
enum WrittenFile {
    struct Stamp: Equatable, Sendable {
        let size: Int64
        let modified: Date
    }
    struct Failure: LocalizedError { let errorDescription: String? }

    static func stamp(_ url: URL) throws -> Stamp {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = (attributes[.size] as? NSNumber)?.int64Value,
              let modified = attributes[.modificationDate] as? Date else {
            throw Failure(errorDescription: "\(url.lastPathComponent) could not be read")
        }
        return Stamp(size: size, modified: modified)
    }

    /// The file's new size and date, provided its audio still has `revision`. Throws when the audio changed, or when the
    /// file changed again while it was being hashed.
    static func verifiedStamp(of url: URL, revision: String) throws -> Stamp {
        let before = try stamp(url)
        guard try Indexer.audioRevision(of: url, size: before.size) == revision else {
            throw Failure(errorDescription: "The audio of \(url.lastPathComponent) changed during the write; check the file")
        }
        guard try stamp(url) == before else {
            throw Failure(errorDescription: "\(url.lastPathComponent) changed again while it was checked")
        }
        return before
    }

    /// Only MP3 keeps its revision through a tag write: `Indexer.audioRevision` skips its ID3 blocks and hashes the whole
    /// file for every other format. A tag write to those would change the revision, so they are refused until the
    /// revision strips their tags too.
    static func keepsRevisionThroughTagWrite(_ url: URL) -> Bool { url.pathExtension.lowercased() == "mp3" }
}
