import Foundation

/// Pure-Swift ID3v2.3 / ID3v2.4 tag reader and atomic writer for MP3 files.
///
/// Preserves every unrelated frame (cover art `APIC`, SongBench `TXXX:SB_*`, `TXXX:GEN_STYLE`,
/// other applications' `POPM` frames, etc.) byte-for-byte, preserves the audio payload unchanged,
/// and writes via a hidden sibling temp file + atomic replace so a crash can never corrupt audio.
enum NativeID3Tagger {
    struct Failure: LocalizedError { let errorDescription: String? }

    static let ratingEmail = "rating@mpr.local"
    static let appPrefix = "mpR."
    static let editableFrames: Set<String> = ["title", "artist", "album", "genre", "year", "track", "comment"]

    // agent-allow-static-list: ID3v2 frame protocol mapping between TagService keys and TXXX descriptions
    static let txxxFields: [String: String] = [
        "approachability": "MPR_APPROACHABILITY", "engagement": "MPR_ENGAGEMENT",
        "danceability": "MPR_DANCEABILITY", "danceabilityML": "MPR_DANCEABILITY_ML",
        "moodThemes": "MPR_MOOD_THEMES", "discogsStyles": "MPR_DISCOGS_STYLES",
        "jamendoGenres": "MPR_JAMENDO_GENRES", "mttTags": "MPR_MTT_TAGS",
        "instruments": "MPR_INSTRUMENTS", "moodAggressive": "MPR_MOOD_AGGRESSIVE",
        "moodHappy": "MPR_MOOD_HAPPY", "moodParty": "MPR_MOOD_PARTY",
        "moodRelaxed": "MPR_MOOD_RELAXED", "moodSad": "MPR_MOOD_SAD",
        "vocalPresence": "MPR_VOCAL_PRESENCE", "vocalGender": "MPR_VOCAL_GENDER",
        "acoustic": "MPR_ACOUSTIC", "electronic": "MPR_ELECTRONIC",
        "timbre": "MPR_TIMBRE", "tonal": "MPR_TONAL", "analysisVersion": "MPR_ANALYSIS_VERSION",
    ]
    private static let frameIDs: [String: String] = [
        "title": "TIT2", "artist": "TPE1", "album": "TALB", "genre": "TCON", "track": "TRCK",
    ]
    private static let v22ToV23: [String: String] = [
        "TT2": "TIT2", "TP1": "TPE1", "TAL": "TALB", "TCO": "TCON", "TRK": "TRCK", "TYE": "TYER", "COM": "COMM",
    ]

    struct Frame {
        var id: String
        var flags: (UInt8, UInt8) = (0, 0)
        var body: Data
    }

    // MARK: Public Operations

    static func readTags(path: String) throws -> [String: String] {
        let parsed = try parseFile(path: path)
        var out: [String: String] = [:]
        for frame in parsed.frames {
            if frame.id == "TXXX", let (desc, value) = decodeTXXX(frame.body) {
                out["TXXX:\(desc)"] = value
            } else if frame.id == "COMM", let (lang, desc, text) = decodeCOMM(frame.body) {
                out["COMM:\(desc):\(lang)"] = text
            } else if frame.id == "POPM", let (email, rating, count) = decodePOPM(frame.body) {
                out["POPM:\(email)"] = "\(rating)/\(count)"
            } else if frame.id.hasPrefix("T"), let text = decodeTextFrame(frame.body) {
                out[frame.id] = text
            }
        }
        return out
    }

    static func writeTags(path: String, fields: [String: String]) throws -> (written: [String: String], kept: [String: String]) {
        guard URL(fileURLWithPath: path).pathExtension.lowercased() == "mp3" else {
            throw Failure(errorDescription: "Native tag writing supports MP3 files only")
        }
        let parsed = try parseFile(path: path)
        var frames = parsed.frames
        var written: [String: String] = [:], kept: [String: String] = [:]

        func existingText(_ id: String) -> String {
            guard let f = frames.first(where: { $0.id == id }), let text = decodeTextFrame(f.body) else { return "" }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func setText(_ id: String, _ text: String) {
            frames.removeAll { $0.id == id }
            frames.append(Frame(id: id, body: encodeTextFrame(text, version: 4)))
        }
        func setTXXX(_ desc: String, _ text: String) {
            frames.removeAll { $0.id == "TXXX" && decodeTXXX($0.body)?.0 == desc }
            frames.append(Frame(id: "TXXX", body: encodeTXXX(desc: desc, text: text, version: 4)))
        }
        func putStandard(_ name: String, _ id: String, onlyWhenEmpty: Bool = false) {
            guard let value = fields[name] else { return }
            let existing = existingText(id)
            if onlyWhenEmpty && !existing.isEmpty { kept[name] = existing; return }
            if !existing.isEmpty && existing != value && !onlyWhenEmpty && (id == "TBPM" || id == "TKEY" || id == "TMOO") {
                setTXXX(appPrefix + "inferred." + name, value)
                kept[name] = existing
                return
            }
            setText(id, value)
            written[name] = value
        }

        putStandard("bpm", "TBPM")
        putStandard("key", "TKEY")
        putStandard("mood", "TMOO")
        putStandard("genre", "TCON", onlyWhenEmpty: true)
        for (name, desc) in txxxFields where fields[name] != nil && desc != "GEN_STYLE" {
            let value = fields[name]!
            setTXXX(desc, value)
            written[name] = value
        }
        let known = Set(["bpm", "key", "mood", "genre"]).union(txxxFields.keys)
        for (name, value) in fields where !known.contains(name) {
            let upper = name.uppercased()
            guard upper != "GEN_STYLE" && upper != "COMM" && upper != "POPM" else { continue }
            setTXXX(appPrefix + name, value)
            written[name] = value
        }
        try saveAtomic(path: path, frames: frames, version: 4, audioPayload: parsed.audioPayload)
        return (written, kept)
    }

    static func readRating(path: String) throws -> Double? {
        let parsed = try parseFile(path: path)
        guard let frame = parsed.frames.first(where: { $0.id == "POPM" && decodePOPM($0.body)?.0 == ratingEmail }),
              let (_, byte, _) = decodePOPM(frame.body),
              let tenths = byteToTenths(byte) else { return nil }
        return Double(tenths) / 10.0
    }

    @discardableResult
    static func writeRating(path: String, score: Double?) throws -> Bool {
        let wanted: Int? = try score.map { try validatedTenths($0) }
        let parsed = try parseFile(path: path)
        var frames = parsed.frames
        let idx = frames.firstIndex { $0.id == "POPM" && decodePOPM($0.body)?.0 == ratingEmail }
        let current = idx.flatMap { decodePOPM(frames[$0].body).flatMap { byteToTenths($0.1) } }
        if current == wanted { return false }

        if let wanted {
            let byte = tenthsToByte(wanted)
            let countBytes: Data = idx.flatMap { popmCounterBytes(frames[$0].body) } ?? Data([0, 0, 0, 0])
            let body = encodePOPM(email: ratingEmail, rating: byte, counterBytes: countBytes)
            if let idx { frames[idx] = Frame(id: "POPM", body: body) }
            else { frames.append(Frame(id: "POPM", body: body)) }
        } else if let idx {
            frames.remove(at: idx)
        }
        let version: UInt8 = parsed.majorVersion == 4 ? 4 : 3
        try saveAtomic(path: path, frames: frames, version: version, audioPayload: parsed.audioPayload)
        return true
    }

    static func readFrames(path: String) throws -> [String: String?] {
        let parsed = try parseFile(path: path)
        var out: [String: String?] = [:]
        for name in editableFrames { out[name] = frameValue(in: parsed.frames, name: name) }
        return out
    }

    @discardableResult
    static func writeFrames(path: String, edits: [String: String?]) throws -> Bool {
        let unknown = edits.keys.filter { !editableFrames.contains($0) }
        guard unknown.isEmpty else { throw Failure(errorDescription: "not an editable field: \(unknown.joined(separator: ", "))") }
        var wanted: [String: String?] = [:]
        for (k, v) in edits { wanted[k] = try cleanFrameValue(name: k, value: v) }

        let parsed = try parseFile(path: path)
        var frames = parsed.frames
        if wanted.allSatisfy({ frameValue(in: frames, name: $0.key) == $0.value }) { return false }

        let version: UInt8 = parsed.majorVersion == 4 ? 4 : 3
        for (name, value) in wanted {
            guard frameValue(in: frames, name: name) != value else { continue }
            if name == "comment" {
                frames.removeAll { $0.id == "COMM" && decodeCOMM($0.body)?.1 == "" }
                if let value { frames.append(Frame(id: "COMM", body: encodeCOMM(lang: "eng", desc: "", text: value, version: version))) }
            } else if name == "year" {
                frames.removeAll { $0.id == "TDRC" || $0.id == "TYER" }
                if let value {
                    let fid = version == 4 ? "TDRC" : "TYER"
                    frames.append(Frame(id: fid, body: encodeTextFrame(value, version: version)))
                }
            } else if let fid = frameIDs[name] {
                frames.removeAll { $0.id == fid }
                if let value { frames.append(Frame(id: fid, body: encodeTextFrame(value, version: version))) }
            }
        }
        try saveAtomic(path: path, frames: frames, version: version, audioPayload: parsed.audioPayload)
        return true
    }

    // MARK: Rating Math & Validation

    static func validatedTenths(_ score: Double) throws -> Int {
        guard score.isFinite else { throw Failure(errorDescription: "rating must be a number from 0 to 10") }
        let tenths = Int((score * 10).rounded())
        guard (0...100).contains(tenths), abs(score * 10 - Double(tenths)) <= 1e-6 else {
            throw Failure(errorDescription: "rating must be from 0 to 10 in steps of 0.1, got \(score)")
        }
        return tenths
    }

    static func tenthsToByte(_ tenths: Int) -> UInt8 { UInt8(1 + (tenths * 254 + 50) / 100) }

    static func byteToTenths(_ byte: UInt8) -> Int? {
        byte == 0 ? nil : ((Int(byte) - 1) * 200 + 254) / 508
    }

    private static func cleanFrameValue(name: String, value: String?) throws -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if name != "comment", trimmed.contains("\n") || trimmed.contains("\r") {
            throw Failure(errorDescription: "\(name) must be one line")
        }
        if name == "year", trimmed.range(of: #"^\d{4}$"#, options: .regularExpression) == nil {
            throw Failure(errorDescription: "year must be four digits")
        }
        if name == "track", trimmed.range(of: #"^\d{1,4}(/\d{1,4})?$"#, options: .regularExpression) == nil {
            throw Failure(errorDescription: "track must be a number or number/total")
        }
        return trimmed
    }

    private static func frameValue(in frames: [Frame], name: String) -> String? {
        if name == "comment" {
            guard let f = frames.first(where: { $0.id == "COMM" && decodeCOMM($0.body)?.1 == "" }),
                  let text = decodeCOMM(f.body)?.2, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return text
        }
        if name == "year" {
            for fid in ["TDRC", "TYER"] {
                if let f = frames.first(where: { $0.id == fid }), let t = decodeTextFrame(f.body), !t.isEmpty { return t }
            }
            return nil
        }
        guard let fid = frameIDs[name], let f = frames.first(where: { $0.id == fid }),
              let t = decodeTextFrame(f.body), !t.isEmpty else { return nil }
        return t
    }

    // MARK: ID3 Binary Parsing & Serialization

    private struct ParsedFile {
        let majorVersion: UInt8?
        let frames: [Frame]
        let audioPayload: Data
    }

    private static func parseFile(path: String) throws -> ParsedFile {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        if data.count >= 10, data[0] == 0x49, data[1] == 0x44, data[2] == 0x33 {
            let major = data[3], flags = data[5]
            let tagSize = decodeSyncsafe(data[6..<10])
            let footer = (flags & 0x10) != 0 ? 10 : 0
            let headerEnd = min(data.count, 10 + tagSize)
            let audioStart = min(data.count, 10 + tagSize + footer)
            var offset = 10
            if (flags & 0x40) != 0, offset + 4 <= headerEnd {
                let extSize = major == 4 ? decodeSyncsafe(data[offset..<(offset + 4)]) : decodeBE32(data[offset..<(offset + 4)]) + 4
                offset = min(headerEnd, offset + extSize)
            }
            let frames = parseFrames(data[offset..<headerEnd], major: major)
            return ParsedFile(majorVersion: major, frames: frames, audioPayload: data[audioStart...])
        }
        // No ID3v2 header: import ID3v1 fields if present while leaving the original bytes untouched in audioPayload.
        var frames: [Frame] = []
        if data.count >= 128 {
            let tail = data[(data.count - 128)...]
            if tail[tail.startIndex] == 0x54, tail[tail.startIndex + 1] == 0x41, tail[tail.startIndex + 2] == 0x47 {
                let s = tail.startIndex
                func v1(_ lo: Int, _ hi: Int) -> String {
                    String(decoding: tail[(s + lo)..<(s + hi)], as: UTF8.self)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\0 "))
                }
                let title = v1(3, 33), artist = v1(33, 63), album = v1(63, 93), year = v1(93, 97)
                if !title.isEmpty { frames.append(Frame(id: "TIT2", body: encodeTextFrame(title, version: 3))) }
                if !artist.isEmpty { frames.append(Frame(id: "TPE1", body: encodeTextFrame(artist, version: 3))) }
                if !album.isEmpty { frames.append(Frame(id: "TALB", body: encodeTextFrame(album, version: 3))) }
                if !year.isEmpty { frames.append(Frame(id: "TYER", body: encodeTextFrame(year, version: 3))) }
            }
        }
        return ParsedFile(majorVersion: nil, frames: frames, audioPayload: data)
    }

    private static func parseFrames(_ slice: Data, major: UInt8) -> [Frame] {
        var frames: [Frame] = []
        var i = slice.startIndex
        let end = slice.endIndex
        if major == 2 {
            while i + 6 <= end {
                if slice[i] == 0 { break }
                let rawID = String(decoding: slice[i..<(i + 3)], as: UTF8.self)
                let size = (Int(slice[i + 3]) << 16) | (Int(slice[i + 4]) << 8) | Int(slice[i + 5])
                i += 6
                guard size > 0, i + size <= end else { break }
                let body = Data(slice[i..<(i + size)])
                i += size
                if let mapped = v22ToV23[rawID] { frames.append(Frame(id: mapped, body: body)) }
            }
            return frames
        }
        while i + 10 <= end {
            if slice[i] == 0 { break }
            let id = String(decoding: slice[i..<(i + 4)], as: UTF8.self)
            let size = major == 4 ? decodeSyncsafe(slice[(i + 4)..<(i + 8)]) : decodeBE32(slice[(i + 4)..<(i + 8)])
            let f1 = slice[i + 8], f2 = slice[i + 9]
            i += 10
            guard size >= 0, i + size <= end else { break }
            frames.append(Frame(id: id, flags: (f1, f2), body: Data(slice[i..<(i + size)])))
            i += size
        }
        return frames
    }

    private static func saveAtomic(path: String, frames: [Frame], version: UInt8, audioPayload: Data) throws {
        var body = Data()
        for frame in frames {
            guard frame.id.utf8.count == 4 else { continue }
            var serialized = frame.body
            if version == 3 && frame.id.hasPrefix("T"), !serialized.isEmpty, serialized[0] == 3 {
                // Re-encode UTF-8 text frames when writing ID3v2.3 so strict readers (mutagen/iTunes) accept them.
                if frame.id == "TXXX", let (d, v) = decodeTXXX(serialized) {
                    serialized = encodeTXXX(desc: d, text: v, version: 3)
                } else if let text = decodeTextFrame(serialized) {
                    serialized = encodeTextFrame(text, version: 3)
                }
            } else if version == 3 && frame.id == "COMM", !serialized.isEmpty, serialized[0] == 3,
                      let (lang, desc, text) = decodeCOMM(serialized) {
                serialized = encodeCOMM(lang: lang, desc: desc, text: text, version: 3)
            }
            body.append(contentsOf: frame.id.utf8)
            body.append(version == 4 ? encodeSyncsafe(serialized.count) : encodeBE32(serialized.count))
            body.append(contentsOf: [frame.flags.0, frame.flags.1])
            body.append(serialized)
        }
        var out = Data([0x49, 0x44, 0x33, version, 0x00, 0x00])
        out.append(encodeSyncsafe(body.count))
        out.append(body)
        out.append(audioPayload)

        let target = URL(fileURLWithPath: path)
        guard FileManager.default.isWritableFile(atPath: path) else {
            throw Failure(errorDescription: "file is read-only: \(target.lastPathComponent)")
        }
        let tmp = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).mpr-tag-\(UUID().uuidString).tmp")
        do {
            try out.write(to: tmp, options: .atomic)
            _ = try FileManager.default.replaceItemAt(target, withItemAt: tmp)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
    }

    // MARK: Frame Encoders / Decoders

    private static func decodeSyncsafe(_ bytes: Data) -> Int {
        let s = bytes.startIndex
        return ((Int(bytes[s]) & 0x7F) << 21) | ((Int(bytes[s + 1]) & 0x7F) << 14) |
               ((Int(bytes[s + 2]) & 0x7F) << 7) | (Int(bytes[s + 3]) & 0x7F)
    }

    private static func encodeSyncsafe(_ n: Int) -> Data {
        Data([UInt8((n >> 21) & 0x7F), UInt8((n >> 14) & 0x7F), UInt8((n >> 7) & 0x7F), UInt8(n & 0x7F)])
    }

    private static func decodeBE32(_ bytes: Data) -> Int {
        let s = bytes.startIndex
        return (Int(bytes[s]) << 24) | (Int(bytes[s + 1]) << 16) | (Int(bytes[s + 2]) << 8) | Int(bytes[s + 3])
    }

    private static func encodeBE32(_ n: Int) -> Data {
        Data([UInt8((n >> 24) & 0xFF), UInt8((n >> 16) & 0xFF), UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF)])
    }

    private static func encodeString(_ text: String, encoding: UInt8) -> Data {
        switch encoding {
        case 0: return text.data(using: .isoLatin1) ?? Data(text.utf8)
        case 1:
            var d = Data([0xFF, 0xFE])
            if let u = text.data(using: .utf16LittleEndian) { d.append(u) }
            return d
        default: return Data(text.utf8)
        }
    }

    private static func preferredEncoding(_ text: String, version: UInt8) -> UInt8 {
        if version == 4 { return 3 }
        return text.canBeConverted(to: .isoLatin1) ? 0 : 1
    }

    private static func decodeString(_ bytes: Data, encoding: UInt8) -> String {
        switch encoding {
        case 0: return (String(data: bytes, encoding: .isoLatin1) ?? String(decoding: bytes, as: UTF8.self)).trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
        case 1: return (String(data: bytes, encoding: .utf16) ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
        case 2: return (String(data: bytes, encoding: .utf16BigEndian) ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
        default: return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
        }
    }

    private static func splitTerminated(_ data: Data, encoding: UInt8) -> (Data, Data) {
        let wide = encoding == 1 || encoding == 2
        if wide {
            var i = data.startIndex
            while i + 1 < data.endIndex {
                if data[i] == 0 && data[i + 1] == 0 { return (Data(data[data.startIndex..<i]), Data(data[(i + 2)...])) }
                i += 2
            }
            return (data, Data())
        }
        if let zero = data.firstIndex(of: 0) {
            return (Data(data[data.startIndex..<zero]), Data(data[data.index(after: zero)...]))
        }
        return (data, Data())
    }

    private static func encodeTextFrame(_ text: String, version: UInt8) -> Data {
        let enc = preferredEncoding(text, version: version)
        return Data([enc]) + encodeString(text, encoding: enc)
    }

    private static func decodeTextFrame(_ body: Data) -> String? {
        guard !body.isEmpty else { return nil }
        let enc = body[body.startIndex]
        let payload = Data(body[body.index(after: body.startIndex)...])
        return decodeString(payload, encoding: enc)
    }

    private static func encodeTXXX(desc: String, text: String, version: UInt8) -> Data {
        let enc = preferredEncoding(desc + text, version: version)
        let sep: Data = (enc == 1 || enc == 2) ? Data([0, 0]) : Data([0])
        return Data([enc]) + encodeString(desc, encoding: enc) + sep + encodeString(text, encoding: enc)
    }

    private static func decodeTXXX(_ body: Data) -> (String, String)? {
        guard !body.isEmpty else { return nil }
        let enc = body[body.startIndex]
        let (d, v) = splitTerminated(Data(body[body.index(after: body.startIndex)...]), encoding: enc)
        return (decodeString(d, encoding: enc), decodeString(v, encoding: enc))
    }

    private static func encodeCOMM(lang: String, desc: String, text: String, version: UInt8) -> Data {
        let enc = preferredEncoding(desc + text, version: version)
        let sep: Data = (enc == 1 || enc == 2) ? Data([0, 0]) : Data([0])
        let langBytes = Data((lang.padding(toLength: 3, withPad: " ", startingAt: 0)).utf8.prefix(3))
        return Data([enc]) + langBytes + encodeString(desc, encoding: enc) + sep + encodeString(text, encoding: enc)
    }

    private static func decodeCOMM(_ body: Data) -> (String, String, String)? {
        guard body.count >= 4 else { return nil }
        let s = body.startIndex
        let enc = body[s]
        let lang = String(decoding: body[(s + 1)..<(s + 4)], as: UTF8.self)
        let (d, v) = splitTerminated(Data(body[(s + 4)...]), encoding: enc)
        return (lang, decodeString(d, encoding: enc), decodeString(v, encoding: enc))
    }

    private static func encodePOPM(email: String, rating: UInt8, counterBytes: Data) -> Data {
        var out = Data(email.utf8)
        out.append(0)
        out.append(rating)
        out.append(counterBytes)
        return out
    }

    private static func decodePOPM(_ body: Data) -> (String, UInt8, UInt64)? {
        guard let zero = body.firstIndex(of: 0), body.index(after: zero) < body.endIndex else { return nil }
        let email = String(decoding: body[body.startIndex..<zero], as: UTF8.self)
        let ratingIndex = body.index(after: zero)
        let rating = body[ratingIndex]
        var count: UInt64 = 0
        for b in body[body.index(after: ratingIndex)...] { count = (count << 8) | UInt64(b) }
        return (email, rating, count)
    }

    private static func popmCounterBytes(_ body: Data) -> Data? {
        guard let zero = body.firstIndex(of: 0), body.index(after: zero) < body.endIndex else { return nil }
        let ratingIndex = body.index(after: zero)
        let tail = body[body.index(after: ratingIndex)...]
        return tail.isEmpty ? Data([0, 0, 0, 0]) : Data(tail)
    }
}
