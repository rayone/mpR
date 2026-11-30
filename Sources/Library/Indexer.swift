import Foundation
import AVFoundation
import AudioToolbox
import CryptoKit

/// Reads files in place. Pure functions with no shared state, so they run on any thread
/// and stop at the next file when the calling task is cancelled.
enum Indexer {
    /// Avoid traversing Music.app's library during broad folder scans. Explicitly selected
    /// files or folders are user-authorized and may be indexed in place.
    static var excludedRoot: String { NSHomeDirectory() + "/Music/Music" }
    static func isExcluded(_ path: String) -> Bool {
        path == excludedRoot || path.hasPrefix(excludedRoot + "/")
    }

    /// Expands files and folders (recursively) into unique audio file URLs.
    static func enumerate(_ roots: [URL]) -> [URL] {
        var seen = Set<String>()
        var out: [URL] = []
        func add(_ u: URL, allowMusicLibrary: Bool = false) {
            guard AudioFiles.isAudio(u), (allowMusicLibrary || !isExcluded(u.path)), seen.insert(u.resolvingSymlinksInPath().path).inserted else { return }
            out.append(u)
        }
        for root in roots {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles, .skipsPackageDescendants])
                while let u = e?.nextObject() as? URL { add(u, allowMusicLibrary: isExcluded(root.path)) }
            } else { add(root, allowMusicLibrary: true) }
        }
        return out
    }
    /// Read textual ID3 frames that AudioFile's information dictionary omits.
    /// Runs off the UI and audio threads; callers retain the security-scoped access.
    static func embeddedID3Tags(_ url: URL) async throws -> [String: String] {
        let asset = AVURLAsset(url: url)
        let formats = try await asset.load(.availableMetadataFormats)
        guard formats.contains(.id3Metadata) else { return [:] }
        let items = try await asset.loadMetadata(for: .id3Metadata)
        var result: [String: String] = [:]
        for item in items {
            try Task.checkCancellation()
            guard let identifier = item.identifier?.rawValue, identifier.hasPrefix("id3/"),
                  let value = try await item.load(.stringValue) else { continue }
            let frame = String(identifier.dropFirst(4))
            let attributes = try await item.load(.extraAttributes)
            let description = attributes?[.info] as? String
            let key = description.map { "\(frame):\($0)" } ?? frame
            if let existing = result[key], existing != value {
                result[key] = existing + "\n" + value
            } else {
                result[key] = value
            }
        }
        return result
    }

    static func probe(_ url: URL) throws -> Asset {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attrs[.modificationDate] as? Date) ?? .distantPast
        let file = try AVAudioFile(forReading: url)
        let sr = file.processingFormat.sampleRate
        let duration = sr > 0 ? Double(file.length) / sr : 0
        return Asset(audioRevision: try audioRevision(of: url, size: size),
                     name: url.deletingPathExtension().lastPathComponent,
                     duration: duration, sampleRate: sr,
                     channels: Int(file.processingFormat.channelCount),
                     locations: [Location(path: url.path, bookmark: try? url.bookmarkData(), size: size,
                                          modified: modified, created: attrs[.creationDate] as? Date)],
                     tech: tech(of: url, size: size, duration: duration, frames: file.length))
    }

    /// Header facts through AudioFile. Returns nil only if the file cannot be opened.
    static func tech(of url: URL, size: Int64, duration: Double, frames: Int64) -> Tech? {
        var opened: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &opened) == noErr, let id = opened else { return nil }
        defer { AudioFileClose(id) }

        func prop<T: BitwiseCopyable>(_ key: AudioFilePropertyID, _ zero: T) -> T? {
            var v = zero
            var n = UInt32(MemoryLayout<T>.size)
            return AudioFileGetProperty(id, key, &n, &v) == noErr ? v : nil
        }
        let asbd = prop(kAudioFilePropertyDataFormat, AudioStreamBasicDescription())
        let fourcc = asbd.map { fourCC($0.mFormatID) } ?? "????"
        let payload: Int64? = prop(kAudioFilePropertyAudioDataByteCount, UInt64(0)).map(Int64.init)
        let table = prop(kAudioFilePropertyPacketTableInfo, AudioFilePacketTableInfo())
        var kbps = (prop(kAudioFilePropertyBitRate, UInt32(0)) ?? 0).asDouble / 1000
        if kbps == 0, duration > 0 { kbps = Double(payload ?? size) * 8 / duration / 1000 }

        var tags: [String: String] = [:]
        var dict: Unmanaged<CFDictionary>?
        var n = UInt32(MemoryLayout<Unmanaged<CFDictionary>?>.size)
        if AudioFileGetProperty(id, kAudioFilePropertyInfoDictionary, &n, &dict) == noErr,
           let d = dict?.takeRetainedValue() as? [String: Any] {
            for (k, v) in d { tags[k] = "\(v)" }
        }
        return Tech(codec: codecName(fourcc), formatID: fourcc,
                    bitDepth: asbd.flatMap { $0.mBitsPerChannel > 0 ? Int($0.mBitsPerChannel) : nil },
                    bitrateKbps: kbps, frames: frames, audioBytes: payload,
                    primingFrames: table?.mPrimingFrames, remainderFrames: table?.mRemainderFrames,
                    tags: tags)
    }

    private static func fourCC(_ v: UInt32) -> String {
        let b = [UInt8(v >> 24 & 255), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)]
        return String(decoding: b, as: UTF8.self)
    }

    private static func codecName(_ f: String) -> String {
        switch f {
        case "lpcm": "PCM"; case ".mp3": "MP3"; case "aac ", "aach", "aacp": "AAC"
        case "alac": "ALAC"; case "flac": "FLAC"; default: f.trimmingCharacters(in: .whitespaces)
        }
    }

    /// SHA-256 of the audio payload. For MP3 the leading ID3v2 block and trailing ID3v1
    /// block are excluded so tag edits do not change identity. Other containers hash the
    /// whole file for now (see README: tag-stripping for m4a/flac is not done yet).
    static func audioRevision(of url: URL, size: Int64) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var start: Int64 = 0, end = size
        if url.pathExtension.lowercased() == "mp3" {
            if let head = try h.read(upToCount: 10), head.count == 10, head.prefix(3) == Data("ID3".utf8) {
                let n = head.subdata(in: 6..<10).reduce(Int64(0)) { ($0 << 7) | Int64($1 & 0x7f) }
                start = min(size, 10 + n + (head[5] & 0x10 != 0 ? 10 : 0))
            }
            if size - start >= 128 {
                try h.seek(toOffset: UInt64(size - 128))
                if let tail = try h.read(upToCount: 3), tail == Data("TAG".utf8) { end = size - 128 }
            }
        }
        try h.seek(toOffset: UInt64(start))
        var hasher = SHA256()
        var left = end - start
        while left > 0 {
            try Task.checkCancellation()
            guard let chunk = try h.read(upToCount: Int(min(left, 1 << 20))), !chunk.isEmpty else { break }
            hasher.update(data: chunk)
            left -= Int64(chunk.count)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Finds a moved file through its bookmark.
    static func resolve(_ loc: Location) -> String? {
        guard let data = loc.bookmark else { return nil }
        var stale = false
        guard let u = try? URL(resolvingBookmarkData: data, options: [.withoutUI],
                               relativeTo: nil, bookmarkDataIsStale: &stale),
              FileManager.default.fileExists(atPath: u.path) else { return nil }
        return u.path
    }
}

private extension UInt32 { var asDouble: Double { Double(self) } }
