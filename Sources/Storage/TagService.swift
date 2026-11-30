import Foundation

/// Persisted, serialised, retryable tag writes (spec section 3). A write is queued in the same
/// database transaction that publishes the analysis or edit, runs natively in Swift via
/// `NativeID3Tagger` (atomic sibling temp copy + replace) against the expected audio revision,
/// then verifies the audio payload is unchanged. A read-only or offline file keeps its row as
/// `blocked` with the reason; `retryBlocked` retries.
final class TagService: @unchecked Sendable {
    enum State: String { case pending, done, blocked, stale }
    struct Row { var id: Int64; var asset: UUID; var path: String; var expected: String; var fields: [String: String]; var state: State; var reason: String? }

    private let store: Store
    private let queue = DispatchQueue(label: "mpr.tagwrites")     // one drain at a time; per-file exclusion is `PathGate`
    /// Called after a write has been verified, so the owner of the location records its new size and modification date.
    var didWrite: (@Sendable (_ asset: UUID, _ path: String) -> Void)?

    init(store: Store, worker: AnalysisWorker? = nil) { self.store = store }

    /// Portable fields for an analysed asset, named as `worker/tags.py` `write_tags` reads them. Only a confident key and a
    /// measured tempo are written; the plugin's own `keyConfident` is what decides the key, and a version 3 row falls back to
    /// the margin rule inside `keyIsConfident`.
    static func fields(for m: Measures, tags: [AssetTag] = []) -> [String: String] {
        var f: [String: String] = [:]
        if let b = m.bpm { f["bpm"] = String(Int(b.rounded())) }
        if m.keyIsConfident, let k = m.keyName { f["key"] = k }
        let moods = tags.filter { $0.facet == "mood" && $0.rank <= 3 }.sorted { $0.rank < $1.rank }
        if !moods.isEmpty { f["mood"] = moods.map(\.tag).joined(separator: "; ") }
        let styles = tags.filter { $0.facet == "style" && $0.rank <= 2 }.sorted { $0.rank < $1.rank }
        if !styles.isEmpty { f["genre"] = styles.map(\.tag).joined(separator: "; ") }
        func put(_ name: String, _ value: String?) { if let value, !value.isEmpty { f[name] = value } }
        func num(_ name: String, _ value: Double?, digits: Int = 3) { if let value { put(name, String(format: "%.\(digits)f", value)) } }
        func percent(_ name: String, _ value: Double?) { if let value { put(name, String(Int((value * 100).rounded()))) } }
        num("approachability", m.approachability)
        num("engagement", m.engagement)
        num("danceability", m.danceabilityDFA)
        percent("danceabilityML", m.danceabilityML)
        let themes = tags.filter { $0.facet == "mood" && $0.rank <= 5 }.sorted { $0.rank < $1.rank }
        if !themes.isEmpty { put("moodThemes", themes.map { "\($0.tag):\(String(format: "%.3f", $0.score))" }.joined(separator: "; ")) }
        let stylesFull = tags.filter { $0.facet == "style" }.sorted { $0.rank < $1.rank }.prefix(3)
        if !stylesFull.isEmpty { put("discogsStyles", stylesFull.map { "\($0.tag):\(String(format: "%.3f", $0.score))" }.joined(separator: "; ")) }
        let genresFull = tags.filter { $0.facet == "genre" && $0.rank <= 5 }.sorted { $0.rank < $1.rank }
        if !genresFull.isEmpty { put("jamendoGenres", genresFull.map { "\($0.tag):\(String(format: "%.3f", $0.score))" }.joined(separator: "; ")) }
        let mttFull = tags.filter { $0.facet == "mtt" && $0.rank <= 5 }.sorted { $0.rank < $1.rank }
        if !mttFull.isEmpty { put("mttTags", mttFull.map { "\($0.tag):\(String(format: "%.3f", $0.score))" }.joined(separator: "; ")) }
        let instruments = tags.filter { $0.facet == "instrument" && $0.rank <= 5 }.sorted { $0.rank < $1.rank }
        if !instruments.isEmpty { put("instruments", instruments.map { "\($0.tag):\(String(format: "%.3f", $0.score))" }.joined(separator: "; ")) }
        num("moodAggressive", m.vibe?["aggressive"])
        num("moodHappy", m.vibe?["uplifting"])
        num("moodParty", m.vibe?["energetic"])
        num("moodRelaxed", m.vibe?["calm"])
        num("moodSad", m.vibe?["dark"])
        put("vocalPresence", m.vocalClass)
        put("vocalGender", m.vocalGender)
        num("acoustic", m.acousticProb)
        num("electronic", m.electronicProb)
        if let bucket = m.timbreBucket, let score = m.timbreBrightProb { put("timbre", "\(bucket):\(String(format: "%.3f", score))") }
        num("tonal", m.tonalProb)
        f["analysisVersion"] = String(m.version)
        return f
    }

    /// True when `path` is a format whose embedded tags can be written without mutating its audio revision.
    static func supportsPath(_ path: String) -> Bool { URL(fileURLWithPath: path).pathExtension.lowercased() == "mp3" }

    /// Queue one write per available MP3 location. Idempotent per (path, expected revision, fields).
    /// Non-MP3 files are skipped because their audio revision cannot stay constant across tag writes.
    func enqueue(asset: UUID, revision: String, locations: [String], fields: [String: String]) throws {
        let writable = locations.filter(Self.supportsPath)
        guard !writable.isEmpty else { return }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]), as: UTF8.self)
        try store.db.transaction {
            for p in writable {
                let n = try store.db.query("SELECT COUNT(*) FROM tag_write WHERE path=? AND expected_revision=? AND fields=? AND state IN ('pending','done','blocked')",
                                           [.text(p), .text(revision), .text(json)]) { $0.int(0) }.first ?? 0
                if n == 0 {
                    try store.db.run("INSERT INTO tag_write(asset,path,expected_revision,fields,state,created) VALUES(?,?,?,?,'pending',?)",
                                     [.text(asset.uuidString), .text(p), .text(revision), .text(json), .double(Date().timeIntervalSinceReferenceDate)])
                }
            }
        }
    }

    /// The field that marks a queued write as "set the listener's rating". Its value is the rating in whole tenths ("54" for 5.4,
    /// "0" to "100"), or "none" to clear it. Tenths, not a decimal string, so no rounding decides what is written. A rating is not
    /// an analysis field, so it never goes through `writeTags`.
    static let ratingField = "popmRatingTenths"
    /// The field 0.2.17 used, whose value was a whole score ("8" meant 8/10). A row queued then and not yet written keeps that
    /// meaning: it is read as a whole score, never as tenths. New rows never use it.
    static let legacyRatingField = "popmRating"

    /// Queues the rating write for each location. A newer rating replaces any older one still waiting (pending or blocked) for the
    /// same file, and is never skipped as a repeat of an earlier one: 5, then 7, then 5 again must write 5 the second time. Call it in
    /// the same transaction as the database change, so the two are saved together. `score` must be 0.0 to 10.0 in steps of 0.1.
    func enqueueRating(asset: UUID, revision: String, locations: [String], score: Double?) throws {
        let value: String
        if let score {
            guard let tenths = Tech.ratingTenths(score) else { throw Database.Failure(errorDescription: "Rating \(score) is not from 0 to 10 in steps of 0.1") }
            value = String(tenths)
        } else { value = "none" }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: [Self.ratingField: value], options: [.sortedKeys]), as: UTF8.self)
        try store.db.transaction {
            for path in locations {
                try store.db.run("DELETE FROM tag_write WHERE path=? AND state IN ('pending','blocked') AND (fields LIKE ? OR fields LIKE ?)",
                                 [.text(path), .text("%\"\(Self.ratingField)\"%"), .text("%\"\(Self.legacyRatingField)\"%")])
                try store.db.run("INSERT INTO tag_write(asset,path,expected_revision,fields,state,created) VALUES(?,?,?,?,'pending',?)",
                                 [.text(asset.uuidString), .text(path), .text(revision), .text(json),
                                  .double(Date().timeIntervalSinceReferenceDate)])
            }
        }
    }

    /// Marks a queued write as "set one standard text field" (title, artist, album, genre, year, track, comment). The key is
    /// `frame:<field>` and the value is the text, with "" meaning remove the frame. One row per field, so editing the title and then
    /// the artist of one file queues two independent writes.
    static let framePrefix = "frame:"
    /// The fields a queued edit may name. Anything else, above all an analysis field, is refused before a row is written.
    static let editableFrames: Set<String> = ["title", "artist", "album", "genre", "year", "track", "comment"]

    /// Queues one field edit for each location. A newer edit of the same field replaces an older one still waiting for that file,
    /// and is never skipped as a repeat. Call it in the same transaction as the database change, so the two are saved together.
    func enqueueFrame(asset: UUID, revision: String, locations: [String], field: String, text: String) throws {
        guard Self.editableFrames.contains(field) else {
            throw Database.Failure(errorDescription: "\(field) is not an editable tag field")
        }
        let key = Self.framePrefix + field
        let json = String(decoding: try JSONSerialization.data(withJSONObject: [key: text], options: [.sortedKeys]), as: UTF8.self)
        try store.db.transaction {
            for path in locations {
                try store.db.run("DELETE FROM tag_write WHERE path=? AND state IN ('pending','blocked') AND fields LIKE ?",
                                 [.text(path), .text("%\"\(key)\"%")])
                try store.db.run("INSERT INTO tag_write(asset,path,expected_revision,fields,state,created) VALUES(?,?,?,?,'pending',?)",
                                 [.text(asset.uuidString), .text(path), .text(revision), .text(json),
                                  .double(Date().timeIntervalSinceReferenceDate)])
            }
        }
    }

    func rows(_ states: [State]) throws -> [Row] {
        let q = states.map { "'\($0.rawValue)'" }.joined(separator: ",")
        return try store.db.query("SELECT id,asset,path,expected_revision,fields,state,reason FROM tag_write WHERE state IN (\(q)) ORDER BY id") { r in
            let f = (try? JSONSerialization.jsonObject(with: Data(r.text(4).utf8)) as? [String: String]) ?? [:]
            return Row(id: r.int(0), asset: UUID(uuidString: r.text(1)) ?? UUID(), path: r.text(2), expected: r.text(3), fields: f,
                       state: State(rawValue: r.text(5)) ?? .pending, reason: r.isNull(6) ? nil : r.text(6))
        }
    }

    /// What a file's rating frame holds, in whole tenths (54 is 5.4). `tenths` is nil when the file has no rating of ours.
    struct FileRating { let tenths: Int? }

    /// Reads the rating out of the file itself (our POPM frame) natively in Swift, not from the database.
    func fileRating(path: String) throws -> FileRating {
        FileRating(tenths: Tech.ratingTenths(try NativeID3Tagger.readRating(path: path)))
    }

    /// True while a rating write for `path` is still queued or blocked. The library's value is then newer than the file's, so
    /// reading the file must not overwrite it.
    func hasWaitingRating(path: String) -> Bool {
        let waiting = try? store.db.query("SELECT COUNT(*) FROM tag_write WHERE path=? AND state IN ('pending','blocked') AND (fields LIKE ? OR fields LIKE ?)",
                                          [.text(path), .text("%\"\(Self.ratingField)\"%"), .text("%\"\(Self.legacyRatingField)\"%")]) { $0.int(0) }.first
        return (waiting ?? 0) > 0
    }

    /// Runs every pending row. Safe to call repeatedly and after a crash: rows are only marked
    /// done after verification.
    @discardableResult
    func drain() -> (done: Int, blocked: Int, stale: Int) {
        _ = pruneUnsupported()
        return queue.sync {
            var done = 0, blocked = 0, stale = 0
            for row in (try? rows([.pending])) ?? [] {
                switch PathGate.shared.withPath(row.path, { attempt(row) }) ?? .pending {
                case .done: done += 1
                case .blocked: blocked += 1
                case .stale: stale += 1
                case .pending: break
                }
            }
            return (done, blocked, stale)
        }
    }

    /// Re-queues blocked rows (for example after a read-only volume becomes writable) and drains.
    @discardableResult
    func retryBlocked() -> (done: Int, blocked: Int, stale: Int) {
        _ = pruneUnsupported()
        queue.sync { _ = try? store.db.run("UPDATE tag_write SET state='pending', reason=NULL WHERE state='blocked'") }
        return drain()
    }

    /// Deletes queued or blocked rows for formats whose audio revision cannot survive tag writes (e.g. legacy WAV rows).
    @discardableResult
    func pruneUnsupported() -> Int {
        queue.sync {
            let waiting = (try? rows([.pending, .blocked])) ?? []
            let bad = waiting.filter { !Self.supportsPath($0.path) }
            guard !bad.isEmpty else { return 0 }
            try? store.db.transaction {
                for row in bad { _ = try store.db.run("DELETE FROM tag_write WHERE id=?", [.int(row.id)]) }
            }
            return bad.count
        }
    }

    /// Dismisses all waiting or blocked tag writes (e.g. offline/read-only files the user chooses not to retry).
    func clearWaiting() {
        queue.sync { _ = try? store.db.run("DELETE FROM tag_write WHERE state IN ('pending','blocked')") }
    }

    private func mark(_ id: Int64, _ s: State, _ reason: String? = nil) {
        _ = try? store.db.run("UPDATE tag_write SET state=?, reason=? WHERE id=?", [.text(s.rawValue), reason.map { .text($0) } ?? .null, .int(id)])
    }

    private func revision(of path: String) throws -> String {
        let size = (try FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0
        return try Indexer.audioRevision(of: URL(fileURLWithPath: path), size: size)
    }

    private func attempt(_ row: Row) -> State {
        let fm = FileManager.default
        guard fm.fileExists(atPath: row.path) else { mark(row.id, .blocked, "Source is offline or missing"); return .blocked }
        guard fm.isWritableFile(atPath: row.path) else { mark(row.id, .blocked, "Source is read-only or locked"); return .blocked }
        do {
            // Write only against the expected audio revision: if the audio changed, the analysis is stale.
            guard try revision(of: row.path) == row.expected else { mark(row.id, .stale, "Audio changed since analysis"); return .stale }
            let isRating = row.fields[Self.ratingField] != nil || row.fields[Self.legacyRatingField] != nil
            let frameEdit = row.fields.first { $0.key.hasPrefix(Self.framePrefix) }
            // Whole tenths ("54"), or "none". A 0.2.17 row holds a whole score ("8"), which is 80 tenths.
            let rating: String? = row.fields[Self.ratingField]
                ?? row.fields[Self.legacyRatingField].flatMap { $0 == "none" ? $0 : Int($0).map { String($0 * 10) } }
            let wantedTenths = rating.flatMap { Int($0) }
            if let frameEdit {
                let field = String(frameEdit.key.dropFirst(Self.framePrefix.count))
                _ = try NativeID3Tagger.writeFrames(path: row.path, edits: [field: frameEdit.value])
            } else if isRating {
                guard let rating, wantedTenths != nil || rating == "none" else {
                    mark(row.id, .blocked, "Unreadable queued rating"); return .blocked
                }
                _ = try NativeID3Tagger.writeRating(path: row.path, score: wantedTenths.map { Double($0) / 10 })
            } else {
                _ = try NativeID3Tagger.writeTags(path: row.path, fields: row.fields)
            }
            guard try revision(of: row.path) == row.expected else {
                mark(row.id, .blocked, "Audio payload changed during the tag write; inspect the file")
                return .blocked
            }
            if let frameEdit {
                // Done only when the file, reopened, holds the text (or none), as the writer trimmed it.
                let field = String(frameEdit.key.dropFirst(Self.framePrefix.count))
                let back = try NativeID3Tagger.readFrames(path: row.path)
                let stored = (back[field] ?? nil) ?? ""
                guard stored == frameEdit.value.trimmingCharacters(in: .whitespacesAndNewlines) else {
                    mark(row.id, .blocked, "The \(field) was not found in the file on read-back"); return .blocked
                }
            } else if isRating {
                // A rating row is done only when the file, reopened, holds that rating (or none), compared as whole tenths.
                let storedTenths = Tech.ratingTenths(try NativeID3Tagger.readRating(path: row.path))
                guard storedTenths == wantedTenths else {
                    mark(row.id, .blocked, "The rating was not found in the file on read-back"); return .blocked
                }
            } else {
                let back = try NativeID3Tagger.readTags(path: row.path)
                if row.fields["key"] != nil, back.keys.first(where: { $0.hasPrefix("TKEY") || $0.contains("key") }) == nil {
                    mark(row.id, .blocked, "Written fields were not found on read-back"); return .blocked
                }
            }
            mark(row.id, .done)
            didWrite?(row.asset, row.path)
            return .done
        } catch {
            mark(row.id, .blocked, error.localizedDescription); return .blocked
        }
    }
}

/// User knowledge that survives reanalysis (spec section 3). Each value records the audio revision
/// it was made against and an optional time scope; a changed revision flags time-based ones for review.
extension Store {
    typealias Override = UserOverride

    func setOverride(asset: UUID, field: String, value: String, revision: String?, scope: String? = nil) throws {
        try db.run("INSERT OR REPLACE INTO user_override(asset,field,value,revision,scope,created,stale) VALUES(?,?,?,?,?,?,0)",
                   [.text(asset.uuidString), .text(field), .text(value), revision.map { .text($0) } ?? .null, scope.map { .text($0) } ?? .null,
                    .double(Date().timeIntervalSinceReferenceDate)])
    }
    func clearOverride(asset: UUID, field: String) throws {
        try db.run("DELETE FROM user_override WHERE asset=? AND field=?", [.text(asset.uuidString), .text(field)])
    }
    func overrides(for asset: UUID) throws -> [Override] {
        try db.query("SELECT field,value,revision,scope,stale FROM user_override WHERE asset=?", [.text(asset.uuidString)]) {
            Override(field: $0.text(0), value: $0.text(1), revision: $0.isNull(2) ? nil : $0.text(2), scope: $0.isNull(3) ? nil : $0.text(3), stale: $0.int(4) != 0)
        }
    }
    /// After an asset's audio changes, keep every override but flag time-based ones (cues, protected
    /// regions, energy corrections) whose recorded revision differs. Tag-only changes never call this.
    func flagStaleOverrides(asset: UUID, newRevision: String) throws {
        try db.run("UPDATE user_override SET stale=1 WHERE asset=? AND revision IS NOT NULL AND revision<>? AND field IN ('cues','protected','energyScale')",
                   [.text(asset.uuidString), .text(newRevision)])
    }
}
