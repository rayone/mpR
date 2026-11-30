import Foundation

/// Persistence for libraries, assets, analysis, overrides, pending tag writes, plans and
/// play events. Schema is versioned with PRAGMA user_version; migrations run in one
/// transaction each. The first migration imports the legacy JSON index once.
///
/// Two databases, both WAL with synchronous=NORMAL (set by `Database`):
/// `library.sqlite` holds user data and the scalar summary; `analysis.sqlite` holds the
/// regenerable blobs. A folder that still has `mpr.sqlite` is renamed, journal files included,
/// after a backup copy.
final class Store: @unchecked Sendable {
    /// User data and scalar summaries.
    let db: Database
    /// Embeddings, curves, cues and full scores, keyed by audio revision. Losing it only costs a re-analysis.
    let analysis: Database
    static let schemaVersion = 7
    /// What a published result is recorded under. The plugin is the only producer.
    static let analysisConfig = "mpr-analysis"

    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Self.adoptLegacyDatabase(in: directory)
        db = try Database(path: directory.appendingPathComponent("library.sqlite").path)
        analysis = try Database(path: directory.appendingPathComponent("analysis.sqlite").path)
        try migrate(legacyDirectory: directory)
    }

    /// `mpr.sqlite` (and its `-wal`/`-shm`) becomes `library.sqlite`. A copy is taken first, so a bad migration can be put back by
    /// hand. A folder that already has `library.sqlite` is left alone.
    private static func adoptLegacyDatabase(in directory: URL) throws {
        let fm = FileManager.default
        let legacy = directory.appendingPathComponent("mpr.sqlite")
        let modern = directory.appendingPathComponent("library.sqlite")
        guard fm.fileExists(atPath: legacy.path), !fm.fileExists(atPath: modern.path) else { return }
        let backup = directory.appendingPathComponent("mpr-before-split.sqlite")
        if !fm.fileExists(atPath: backup.path) {
            for suffix in ["", "-wal", "-shm"] where fm.fileExists(atPath: legacy.path + suffix) {
                try fm.copyItem(at: URL(fileURLWithPath: legacy.path + suffix), to: URL(fileURLWithPath: backup.path + suffix))
            }
        }
        for suffix in ["", "-wal", "-shm"] where fm.fileExists(atPath: legacy.path + suffix) {
            try fm.moveItem(at: URL(fileURLWithPath: legacy.path + suffix), to: URL(fileURLWithPath: modern.path + suffix))
        }
    }

    private func migrate(legacyDirectory: URL) throws {
        try prepareAnalysis()
        let v = try db.userVersion
        guard v < Self.schemaVersion else {
            if v > Self.schemaVersion { throw Database.Failure(errorDescription: "Database is from a newer mpR (schema \(v))") }
            return
        }
        // An existing database keeps a copy from before the migration, so a failed or unwanted upgrade can be rolled back by hand.
        if v >= 1 {
            let backup = legacyDirectory.appendingPathComponent("library-before-v\(Self.schemaVersion).sqlite")
            if !FileManager.default.fileExists(atPath: backup.path) {
                try db.exec("VACUUM INTO '\(backup.path.replacingOccurrences(of: "'", with: "''"))'")
            }
        }
        try db.transaction {
            if v < 1 { try createBase(); try importLegacy(from: legacyDirectory) }
            if v < 2 {
                // Items the user removed from a library. Keyed by path and by audio revision so a rescan or re-add
                // of the same folder does not bring them back. Files on disk are never touched.
                try db.exec("CREATE TABLE ignored(kind TEXT NOT NULL, key TEXT NOT NULL, name TEXT, created REAL NOT NULL, PRIMARY KEY(kind, key));")
            }
            if v < 3 {
                try db.exec("CREATE TABLE analysis_failure(asset TEXT PRIMARY KEY REFERENCES asset(id) ON DELETE CASCADE, revision TEXT NOT NULL, reason TEXT NOT NULL)")
            }
            if v < 4 {
                // Sound-similarity vectors (DCLAP trial): one row per audio revision and model, never per asset, so two copies of the
                // same audio share it and a tag-only edit keeps it. `starts`/`ends` are JSON arrays of seconds; `vectors` is
                // float16 little-endian, `windows x dimensions`. A new model or preprocessing version adds a row; the old one stays.
                try db.exec("""
                CREATE TABLE sound_embedding(revision TEXT NOT NULL, model TEXT NOT NULL, preprocessing TEXT NOT NULL,
                    dimensions INTEGER NOT NULL, windows INTEGER NOT NULL, starts TEXT NOT NULL, ends TEXT NOT NULL,
                    vectors BLOB NOT NULL, created REAL NOT NULL, PRIMARY KEY(revision, model, preprocessing));
                """)
            }
            if v < 5 { try migrateToSplit() }
            if v < 6 {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS grouping(id TEXT PRIMARY KEY, name TEXT NOT NULL, version INTEGER NOT NULL,
                    json BLOB NOT NULL, created REAL NOT NULL, modified REAL NOT NULL);
                """)
            }
            if v < 7 {
                let cols = Set(try db.query("PRAGMA table_info(library)") { $0.text(1) })
                if !cols.contains("notes") { try db.exec("ALTER TABLE library ADD COLUMN notes TEXT NOT NULL DEFAULT ''") }
                if !cols.contains("color_tag") { try db.exec("ALTER TABLE library ADD COLUMN color_tag TEXT") }
                if !cols.contains("auto_rescan") { try db.exec("ALTER TABLE library ADD COLUMN auto_rescan INTEGER NOT NULL DEFAULT 1") }
                if !cols.contains("created") { try db.exec("ALTER TABLE library ADD COLUMN created REAL") }
            }
            try db.setUserVersion(Self.schemaVersion)
        }
    }

    private func createBase() throws {
        try db.exec("""
        CREATE TABLE library(id TEXT PRIMARY KEY, name TEXT NOT NULL, notes TEXT NOT NULL DEFAULT '',
            color_tag TEXT, auto_rescan INTEGER NOT NULL DEFAULT 1, created REAL, sort INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE library_source(library TEXT NOT NULL REFERENCES library(id) ON DELETE CASCADE,
            path TEXT NOT NULL, is_folder INTEGER NOT NULL, bookmark BLOB, PRIMARY KEY(library, path));
        CREATE TABLE asset(id TEXT PRIMARY KEY, revision TEXT NOT NULL, name TEXT NOT NULL,
            duration REAL NOT NULL, sample_rate REAL NOT NULL, channels INTEGER NOT NULL,
            tech BLOB, measures BLOB, family TEXT, banned INTEGER NOT NULL DEFAULT 0);
        CREATE INDEX asset_revision ON asset(revision);
        CREATE TABLE asset_location(asset TEXT NOT NULL REFERENCES asset(id) ON DELETE CASCADE,
            path TEXT NOT NULL, bookmark BLOB, size INTEGER NOT NULL, modified REAL NOT NULL,
            created REAL, available INTEGER NOT NULL DEFAULT 1, PRIMARY KEY(asset, path));
        CREATE INDEX location_path ON asset_location(path);
        CREATE TABLE library_member(library TEXT NOT NULL REFERENCES library(id) ON DELETE CASCADE,
            asset TEXT NOT NULL REFERENCES asset(id) ON DELETE CASCADE, PRIMARY KEY(library, asset));
        -- Kept so a database copied from before the split still has its detail blobs until they are moved across.
        CREATE TABLE analysis_revision(revision TEXT NOT NULL, config TEXT NOT NULL, version INTEGER NOT NULL,
            created REAL NOT NULL, detail BLOB NOT NULL, PRIMARY KEY(revision, config));
        CREATE TABLE user_override(asset TEXT NOT NULL REFERENCES asset(id) ON DELETE CASCADE,
            field TEXT NOT NULL, value TEXT NOT NULL, revision TEXT, scope TEXT, created REAL NOT NULL,
            stale INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(asset, field));
        CREATE TABLE tag_write(id INTEGER PRIMARY KEY AUTOINCREMENT, asset TEXT NOT NULL,
            path TEXT NOT NULL, expected_revision TEXT NOT NULL, fields TEXT NOT NULL,
            state TEXT NOT NULL DEFAULT 'pending', reason TEXT, created REAL NOT NULL);
        CREATE INDEX tag_write_state ON tag_write(state);
        CREATE TABLE mix_plan(id TEXT PRIMARY KEY, name TEXT NOT NULL, created REAL NOT NULL, json BLOB NOT NULL);
        CREATE TABLE play_event(id INTEGER PRIMARY KEY AUTOINCREMENT, asset TEXT NOT NULL,
            revision TEXT NOT NULL, started REAL NOT NULL, seconds REAL NOT NULL, plan TEXT);
        CREATE TABLE descriptor(word TEXT PRIMARY KEY, vector BLOB NOT NULL, model TEXT NOT NULL);
        """)
    }

    /// Schema 5: scalar columns and `asset_tag` live here; the dense blobs move to `analysis.sqlite`. A version 3 measures blob is
    /// copied into the new columns so the library still shows its BPM and key. It stays version 3, below `Measures.minimumVersion`,
    /// so the recording reads "Update needed" until the plugin has analysed it.
    private func migrateToSplit() throws {
        try db.exec("""
        CREATE TABLE IF NOT EXISTS analysis_summary(revision TEXT PRIMARY KEY, version INTEGER NOT NULL, analyzed_at REAL NOT NULL,
            bpm REAL, bpm_confidence REAL, grid_stability REAL, meter INTEGER, beat_count INTEGER,
            key TEXT, scale TEXT, camelot TEXT, key_correlation REAL, key_margin_far REAL, key_confident INTEGER, tonal_prob REAL, tuning_cents REAL,
            lufs_integrated REAL, lufs_body_p90 REAL, true_peak_db REAL, lra_lu REAL, sample_peak_db REAL, clipped_samples INTEGER,
            leading_silence_sec REAL, trailing_silence_sec REAL, intro_kind TEXT, ending_kind TEXT,
            danceability_dfa REAL, danceability_ml REAL, energy_mean REAL, approachability REAL, engagement REAL,
            acoustic_prob REAL, electronic_prob REAL, timbre_bright_prob REAL,
            vocal_class TEXT, vocal_gender TEXT, vocal_pct REAL, first_vocal_sec REAL, last_vocal_sec REAL,
            primary_genre TEXT, primary_style TEXT, primary_mood TEXT, timbre_bucket TEXT, texture_bucket TEXT, energy_band TEXT, dance_band TEXT,
            onset_rate_hz REAL, centroid_hz REAL, fingerprint TEXT);
        CREATE TABLE IF NOT EXISTS asset_tag(audio_rev TEXT NOT NULL, facet TEXT NOT NULL, tag TEXT NOT NULL,
            score REAL NOT NULL, rank INTEGER NOT NULL, source TEXT NOT NULL, PRIMARY KEY(audio_rev, facet, tag));
        CREATE INDEX IF NOT EXISTS idx_asset_tag_facet_tag ON asset_tag(facet, tag, score DESC);
        """)
        let dec = JSONDecoder()
        for row in try db.query("SELECT revision,measures FROM asset WHERE measures IS NOT NULL", [], { ($0.text(0), $0.blob(1)) }) {
            guard let m = try? dec.decode(Measures.self, from: row.1), m.revision == row.0 else { continue }
            try writeSummary(m)
        }
        // The detail blobs move across inside this migration. A blob that does not decode as AnalysisDetail stays in
        // `analysis_revision`, which `analysisDetail` still reads.
        let details = try db.query("SELECT revision,version,created,detail FROM analysis_revision") {
            ($0.text(0), Int($0.int(1)), $0.double(2), $0.blob(3))
        }
        var carried: [(revision: String, version: Int, created: Double, detail: Data)] = []
        for row in details where (try? dec.decode(AnalysisDetail.self, from: row.3)) != nil { carried.append(row) }
        if !carried.isEmpty {
            try analysis.transaction {
                for row in carried { try writeDetail(revision: row.revision, version: row.version, created: row.created, detail: row.detail) }
            }
        }
    }

    private func prepareAnalysis() throws {
        try analysis.exec("""
        CREATE TABLE IF NOT EXISTS analysis(audio_rev TEXT NOT NULL, analysis_version INTEGER NOT NULL,
            created REAL NOT NULL, effnet_mean_f16 BLOB, effnet_windows_f16 BLOB, dclap_mean_f16 BLOB, dclap_windows_f16 BLOB,
            beats_f32 BLOB, downbeats_f32 BLOB, cues_json TEXT NOT NULL, cens_fingerprint BLOB,
            vocal_curve_f16 BLOB, energy_curve_f16 BLOB, subbass_curve_f16 BLOB, full_scores_json TEXT NOT NULL,
            detail BLOB NOT NULL, PRIMARY KEY(audio_rev, analysis_version));
        """)
    }

    // MARK: Legacy import (library.json + libraries.json, kept on disk as a backup)

    private func importLegacy(from dir: URL) throws {
        let dec = JSONDecoder()
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("library.json")),
              let assets = try? dec.decode([Asset].self, from: data) else { return }
        for a in assets { try upsert(a) }
        // Legacy per-revision detail (beats, per-second series) lives in analysis/<revision>.json. Without it the
        // scalar measures survive but the planner has no energy series. The JSON files stay as a backup.
        let adir = dir.appendingPathComponent("analysis", isDirectory: true)
        for a in assets {
            guard let m = a.measures, m.revision == a.audioRevision,
                  let blob = try? Data(contentsOf: adir.appendingPathComponent("\(a.audioRevision).json")) else { continue }
            try db.run("INSERT OR IGNORE INTO analysis_revision(revision,config,version,created,detail) VALUES(?,?,?,?,?)",
                       [.text(a.audioRevision), .text("legacy-json"), .int(Int64(m.version)),
                        .double(m.analyzedAt.timeIntervalSinceReferenceDate), .blob(blob)])
        }
        var libs = (try? Data(contentsOf: dir.appendingPathComponent("libraries.json"))).flatMap { try? dec.decode([Library].self, from: $0) } ?? []
        if libs.isEmpty, !assets.isEmpty { libs = [Library(name: "Previous import", assetIDs: Set(assets.map(\.id)))] }
        let known = Set(assets.map(\.id))
        for (i, l) in libs.enumerated() {
            var copy = l; copy.assetIDs = l.assetIDs.intersection(known)
            try upsert(copy, sort: i)
        }
    }

    // MARK: Assets

    /// Writes identity, format and locations. `measures` is set only when the row is first inserted (legacy import);
    /// afterwards only `publishAnalysis` may change it, so a stale in-memory snapshot can never erase a newer result.
    func upsert(_ a: Asset) throws {
        let enc = JSONEncoder()
        try db.transaction {
            try db.run("""
            INSERT INTO asset(id,revision,name,duration,sample_rate,channels,tech,measures) VALUES(?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET revision=excluded.revision,name=excluded.name,duration=excluded.duration,
              sample_rate=excluded.sample_rate,channels=excluded.channels,tech=excluded.tech
            """, [.text(a.id.uuidString), .text(a.audioRevision), .text(a.name), .double(a.duration), .double(a.sampleRate),
                  .int(Int64(a.channels)), a.tech.flatMap { try? enc.encode($0) }.map(Database.Value.blob) ?? .null,
                  a.measures.flatMap { try? enc.encode($0) }.map(Database.Value.blob) ?? .null])
            try db.run("DELETE FROM asset_location WHERE asset=?", [.text(a.id.uuidString)])
            for l in a.locations {
                try db.run("INSERT OR REPLACE INTO asset_location(asset,path,bookmark,size,modified,created,available) VALUES(?,?,?,?,?,?,?)",
                    [.text(a.id.uuidString), .text(l.path), l.bookmark.map(Database.Value.blob) ?? .null, .int(l.size),
                     .double(l.modified.timeIntervalSinceReferenceDate), l.created.map { .double($0.timeIntervalSinceReferenceDate) } ?? .null,
                     .int(l.available ? 1 : 0)])
            }
        }
    }

    func upsert(_ l: Library, sort: Int? = nil) throws {
        try db.transaction {
            try db.run("""
            INSERT INTO library(id,name,notes,color_tag,auto_rescan,created,sort)
            VALUES(?,?,?,?,?,?,COALESCE(?,(SELECT COALESCE(MAX(sort),-1)+1 FROM library)))
            ON CONFLICT(id) DO UPDATE SET name=excluded.name,notes=excluded.notes,color_tag=excluded.color_tag,
                auto_rescan=excluded.auto_rescan,created=COALESCE(library.created,excluded.created)
            """, [.text(l.id.uuidString), .text(l.name), .text(l.notes),
                  l.colorTag.map(Database.Value.text) ?? .null,
                  .int(l.autoRescanOnLaunch ? 1 : 0),
                  l.createdAt.map { .double($0.timeIntervalSinceReferenceDate) } ?? .null,
                  sort.map { .int(Int64($0)) } ?? .null])
            try db.run("DELETE FROM library_source WHERE library=?", [.text(l.id.uuidString)])
            for s in l.sources {
                try db.run("INSERT INTO library_source(library,path,is_folder,bookmark) VALUES(?,?,?,?)",
                           [.text(l.id.uuidString), .text(s.path), .int(s.isFolder ? 1 : 0), s.bookmark.map(Database.Value.blob) ?? .null])
            }
            try db.run("DELETE FROM library_member WHERE library=?", [.text(l.id.uuidString)])
            for id in l.assetIDs {
                try db.run("INSERT OR IGNORE INTO library_member(library,asset) SELECT ?,id FROM asset WHERE id=?",
                           [.text(l.id.uuidString), .text(id.uuidString)])
            }
        }
    }

    func addMembers(_ ids: [UUID], to library: UUID) throws {
        try db.transaction {
            for id in ids {
                try db.run("INSERT OR IGNORE INTO library_member(library,asset) SELECT ?,id FROM asset WHERE id=?",
                           [.text(library.uuidString), .text(id.uuidString)])
            }
        }
    }

    /// Writes only the given modified assets and indexed libraries in a single transaction.
    func saveDirty(assets: [Asset], libraries: [(index: Int, library: Library)]) throws {
        try db.transaction {
            for a in assets { try upsert(a) }
            for entry in libraries { try upsert(entry.library, sort: entry.index) }
        }
    }

    func deleteAssets(_ ids: [UUID]) throws {
        try db.transaction { for id in ids { try db.run("DELETE FROM asset WHERE id=?", [.text(id.uuidString)]) } }
    }

    func deleteLibrary(_ id: UUID) throws { try db.run("DELETE FROM library WHERE id=?", [.text(id.uuidString)]) }

    func loadAssets() throws -> [Asset] {
        let dec = JSONDecoder()
        let plays = playCounts()
        let summaries = loadSummaries()
        var locs: [String: [Location]] = [:]
        try db.query("SELECT asset,path,bookmark,size,modified,created,available FROM asset_location") { r in
            (r.text(0), Location(path: r.text(1), bookmark: r.isNull(2) ? nil : r.blob(2), size: r.int(3),
                                 modified: Date(timeIntervalSinceReferenceDate: r.double(4)),
                                 created: r.isNull(5) ? nil : Date(timeIntervalSinceReferenceDate: r.double(5)),
                                 available: r.int(6) != 0))
        }.forEach { locs[$0.0, default: []].append($0.1) }
        return try db.query("SELECT id,revision,name,duration,sample_rate,channels,tech,measures FROM asset") { r in
            let id = r.text(0)
            let rev = r.text(1)
            let blobMeasures = r.isNull(7) ? nil : (try? dec.decode(Measures.self, from: r.blob(7)))
            var resolved = summaries[rev] ?? blobMeasures
            if var summary = resolved, let blob = blobMeasures {
                // `analysis_summary` does not have dedicated columns for the 5 mood-head scores yet; restore them from the asset's measures blob.
                summary.moodAggressive = summary.moodAggressive ?? blob.moodAggressive ?? blob.vibe?["aggressive"]
                summary.moodHappy = summary.moodHappy ?? blob.moodHappy ?? blob.vibe?["uplifting"]
                summary.moodParty = summary.moodParty ?? blob.moodParty ?? blob.vibe?["energetic"]
                summary.moodRelaxed = summary.moodRelaxed ?? blob.moodRelaxed ?? blob.vibe?["calm"]
                summary.moodSad = summary.moodSad ?? blob.moodSad ?? blob.vibe?["dark"]
                if let blobVibe = blob.vibe {
                    var merged = summary.vibe ?? [:]
                    for (k, v) in blobVibe { merged[k] = max(merged[k] ?? 0, v) }
                    summary.vibe = MoodDescriptor.enrich(merged, measures: summary)
                } else {
                    summary.vibe = MoodDescriptor.enrich(summary.vibe ?? [:], measures: summary)
                }
                if summary.vibe?.isEmpty == true { summary.vibe = nil }
                resolved = summary
            }
            var asset = Asset(id: UUID(uuidString: id) ?? UUID(), audioRevision: rev, name: r.text(2), duration: r.double(3),
                              sampleRate: r.double(4), channels: Int(r.int(5)), locations: locs[id] ?? [],
                              tech: r.isNull(6) ? nil : try? dec.decode(Tech.self, from: r.blob(6)),
                              measures: resolved)
            asset.plays = UUID(uuidString: id).flatMap { plays[$0] } ?? 0
            return asset
        }
    }

    /// Reads the typed scalar `analysis_summary` table in `library.sqlite` (and attaches mood tags as `vibe`).
    private func loadSummaries() -> [String: Measures] {
        var tagsByRev: [String: [(facet: String, tag: String, score: Double)]] = [:]
        if let rows = try? db.query("SELECT audio_rev,facet,tag,score FROM asset_tag WHERE facet IN ('mood','genre','style','mtt')", [], { ($0.text(0), $0.text(1), $0.text(2), $0.double(3)) }) {
            for (rev, facet, tag, score) in rows { tagsByRev[rev, default: []].append((facet, tag, score)) }
        }
        var out: [String: Measures] = [:]
        let sql = """
        SELECT revision,version,analyzed_at,bpm,bpm_confidence,grid_stability,meter,beat_count,
               key,scale,camelot,key_correlation,key_margin_far,key_confident,tonal_prob,tuning_cents,
               lufs_integrated,lufs_body_p90,true_peak_db,lra_lu,sample_peak_db,clipped_samples,
               leading_silence_sec,trailing_silence_sec,intro_kind,ending_kind,
               danceability_dfa,danceability_ml,energy_mean,approachability,engagement,
               acoustic_prob,electronic_prob,timbre_bright_prob,
               vocal_class,vocal_gender,vocal_pct,first_vocal_sec,last_vocal_sec,
               primary_genre,primary_style,primary_mood,timbre_bucket,texture_bucket,energy_band,dance_band,
               onset_rate_hz,centroid_hz,fingerprint
        FROM analysis_summary
        """
        guard let rows = try? db.query(sql, [], { r -> Measures in
            func dbl(_ i: Int32) -> Double? { r.isNull(i) ? nil : r.double(i) }
            func int(_ i: Int32) -> Int? { r.isNull(i) ? nil : Int(r.int(i)) }
            func txt(_ i: Int32) -> String? { r.isNull(i) ? nil : r.text(i) }
            func flag(_ i: Int32) -> Bool? { r.isNull(i) ? nil : r.int(i) != 0 }
            let rev = r.text(0)
            var m = Measures()
            m.revision = rev
            m.version = Int(r.int(1))
            m.analyzedAt = Date(timeIntervalSinceReferenceDate: r.double(2))
            m.bpm = dbl(3); m.bpmConfidence = dbl(4); m.beatStability = dbl(5); m.meter = int(6); m.beatCount = Int(r.int(7))
            m.key = txt(8); m.scale = txt(9); m.camelot = txt(10); m.keyCorrelation = dbl(11); m.keyMarginFar = dbl(12)
            m.keyConfident = flag(13); m.tonalProb = dbl(14); m.tuningCents = dbl(15)
            m.lufs = dbl(16); m.lufsBodyP90 = dbl(17); m.truePeakDb = dbl(18); m.lraLU = dbl(19); m.samplePeakDb = dbl(20); m.clippedSamples = int(21)
            m.leadingSilence = dbl(22); m.trailingSilence = dbl(23); m.introKind = txt(24); m.endingKind = txt(25)
            m.danceabilityDFA = dbl(26); m.danceabilityML = dbl(27); m.energy = dbl(28); m.approachability = dbl(29); m.engagement = dbl(30)
            m.acousticProb = dbl(31); m.electronicProb = dbl(32); m.timbreBrightProb = dbl(33)
            m.vocalClass = txt(34); m.vocalGender = txt(35); m.vocalPct = dbl(36); m.firstVocalSec = dbl(37); m.lastVocalSec = dbl(38)
            m.primaryGenre = txt(39); m.primaryStyle = txt(40); m.primaryMood = txt(41); m.timbreBucket = txt(42); m.textureBucket = txt(43)
            m.energyBand = txt(44); m.danceBand = txt(45); m.onsetRateHz = dbl(46); m.spectralCentroidHz = dbl(47); m.fingerprint = txt(48)
            let enriched = MoodDescriptor.enrich(measures: m, tags: tagsByRev[rev] ?? [])
            if !enriched.isEmpty { m.vibe = enriched }
            return m
        }) else { return out }
        for m in rows { out[m.revision] = m }
        return out
    }

    func loadLibraries() throws -> [Library] {
        var members: [String: Set<UUID>] = [:]
        try db.query("SELECT library,asset FROM library_member") { ($0.text(0), UUID(uuidString: $0.text(1))) }
            .forEach { if let u = $0.1 { members[$0.0, default: []].insert(u) } }
        var sources: [String: [Library.Source]] = [:]
        try db.query("SELECT library,path,is_folder,bookmark FROM library_source ORDER BY rowid") {
            ($0.text(0), Library.Source(path: $0.text(1), isFolder: $0.int(2) != 0, bookmark: $0.isNull(3) ? nil : $0.blob(3)))
        }.forEach { sources[$0.0, default: []].append($0.1) }
        return try db.query("SELECT id,name,notes,color_tag,auto_rescan,created FROM library ORDER BY sort") {
            Library(id: UUID(uuidString: $0.text(0)) ?? UUID(), name: $0.text(1), sources: sources[$0.text(0)] ?? [],
                    assetIDs: members[$0.text(0)] ?? [], notes: $0.text(2),
                    colorTag: $0.isNull(3) ? nil : $0.text(3),
                    autoRescanOnLaunch: $0.int(4) != 0,
                    createdAt: $0.isNull(5) ? nil : Date(timeIntervalSinceReferenceDate: $0.double(5)))
        }
    }

    // MARK: Analysis revisions

    /// Publishes a complete analysis revision. The library side (summary, tags, the asset's measures) commits in one
    /// transaction first, so a stale revision writes nothing anywhere; the blobs follow in their own transaction. A crash
    /// between the two leaves a summary without blobs, and `analysedRevisions` will not skip that revision.
    func publishAnalysis(assetID: UUID, revision: String, config: String, version: Int, measures: Measures, detail: Data) throws {
        var published = PublishedAnalysis(measures: measures, tags: [], record: AnalysisRecord(
            revision: revision, version: version, effnetMean: nil, effnetWindows: nil, dclapMean: nil, dclapWindows: nil,
            beats: nil, downbeats: nil, cuesJSON: "{}", fingerprint: nil, vocalCurve: nil, energyCurve: nil, subbassCurve: nil,
            fullScoresJSON: "{}", detail: AnalysisDetail(beatFrames: [], sampleRate: 0, frames: 0,
                series: .init(hopSeconds: 1, energy: [], rmsDb: [], onsetRateHz: [], centroidHz: []))))
        published.detailBytes = detail
        try publishChunk([(assetID, revision, published)])
    }

    /// One batch from the plugin. Every track's library rows commit together, then every track's blobs. A stale revision
    /// anywhere in the chunk rolls the library transaction back, so a chunk is never half-visible in `library.sqlite`.
    /// `source='user'` tag rows are kept; a plugin tag that repeats one is not written over it. `revision` is the audio the
    /// result was computed for: it must still be the asset's revision, or the whole chunk is refused.
    func publishChunk(_ items: [(id: UUID, revision: String, published: PublishedAnalysis)]) throws {
        let enc = JSONEncoder()
        try db.transaction {
            for item in items {
                try writeSummary(item.published.measures)
                try db.run("DELETE FROM asset_tag WHERE audio_rev=? AND source='auto'", [.text(item.revision)])
                for tag in item.published.tags where tag.source == "auto" {
                    try db.run("""
                    INSERT INTO asset_tag(audio_rev,facet,tag,score,rank,source) VALUES(?,?,?,?,?,'auto')
                    ON CONFLICT(audio_rev,facet,tag) DO UPDATE SET score=excluded.score, rank=excluded.rank, source='auto'
                    WHERE asset_tag.source='auto'
                    """, [.text(item.revision), .text(tag.facet), .text(tag.tag), .double(tag.score), .int(Int64(tag.rank))])
                }
                let blob = try enc.encode(item.published.measures)
                let n = try db.run("UPDATE asset SET measures=? WHERE id=? AND revision=?",
                                   [.blob(blob), .text(item.id.uuidString), .text(item.revision)])
                if n == 0 { throw Database.Failure(errorDescription: "Asset changed during analysis") }
            }
        }
        let now = Date().timeIntervalSinceReferenceDate
        try analysis.transaction {
            for item in items {
                let bytes = item.published.detailBytes ?? ((try? enc.encode(item.published.record.detail)) ?? Data())
                try writeRecord(item.published.record, created: now, detail: bytes)
            }
        }
    }

    /// A tag a person added. The next analysis replaces only `source='auto'` rows, so this one stays.
    func addUserTag(revision: String, facet: String, tag: String) throws {
        try db.run("INSERT OR REPLACE INTO asset_tag(audio_rev,facet,tag,score,rank,source) VALUES(?,?,?,1,1,'user')",
                   [.text(revision), .text(facet), .text(tag)])
    }

    func tags(revision: String) -> [AssetTag] {
        (try? db.query("SELECT facet,tag,score,rank,source FROM asset_tag WHERE audio_rev=? ORDER BY facet,rank", [.text(revision)]) {
            AssetTag(facet: $0.text(0), tag: $0.text(1), score: $0.double(2), rank: Int($0.int(3)), source: $0.text(4))
        }) ?? []
    }

    /// How many recordings carry each tag of one facet, highest first. What a facet sidebar lists.
    func facetCounts(facet: String) -> [(tag: String, count: Int)] {
        (try? db.query("SELECT tag,COUNT(*) FROM asset_tag WHERE facet=? GROUP BY tag ORDER BY COUNT(*) DESC, tag", [.text(facet)]) {
            ($0.text(0), Int($0.int(1)))
        }) ?? []
    }

    /// Tag facets every complete current-version analysis must populate in `asset_tag`.
    /// Adding a new facet head here automatically causes launch rescan (`idsNeedingAnalysis`) to queue
    /// recordings that were analysed before that head existed.
    static let requiredTagFacets: [String] = ["style", "genre", "mood", "mtt", "instrument"]

    /// Revisions stored at `version` in both databases with every required `asset_tag` facet present.
    /// A revision missing blobs or any required facet is analysed again on launch/rescan.
    func analysedRevisions(version: Int, requiredFacets: [String] = Store.requiredTagFacets) -> Set<String> {
        let library = Set((try? db.query("SELECT revision FROM analysis_summary WHERE version=?", [.int(Int64(version))]) { $0.text(0) }) ?? [])
        let vectors = Set((try? analysis.query("SELECT audio_rev FROM analysis WHERE analysis_version=?", [.int(Int64(version))]) { $0.text(0) }) ?? [])
        let both = library.intersection(vectors)
        guard !requiredFacets.isEmpty else { return both }
        let placeholders = requiredFacets.map { _ in "?" }.joined(separator: ",")
        let args = requiredFacets.map(Database.Value.text) + [.int(Int64(requiredFacets.count))]
        let sql = "SELECT audio_rev FROM asset_tag WHERE facet IN (\(placeholders)) GROUP BY audio_rev HAVING COUNT(DISTINCT facet) = ?"
        let tagged = Set((try? db.query(sql, args) { $0.text(0) }) ?? [])
        return both.intersection(tagged)
    }

    func analysisDetail(revision: String) -> Data? {
        if let row = try? analysis.query("SELECT detail FROM analysis WHERE audio_rev=? ORDER BY analysis_version DESC LIMIT 1", [.text(revision)], { $0.blob(0) }).first {
            return row
        }
        return try? db.query("SELECT detail FROM analysis_revision WHERE revision=? ORDER BY created DESC LIMIT 1", [.text(revision)]) { $0.blob(0) }.first
    }

    // MARK: Plans and events

    func savePlan(id: UUID, name: String, json: Data) throws {
        try db.run("INSERT OR REPLACE INTO mix_plan(id,name,created,json) VALUES(?,?,?,?)",
                   [.text(id.uuidString), .text(name), .double(Date().timeIntervalSinceReferenceDate), .blob(json)])
    }
    func renamePlan(id: UUID, name: String) throws {
        try db.run("UPDATE mix_plan SET name=? WHERE id=?", [.text(name), .text(id.uuidString)])
    }
    func loadPlans() throws -> [(id: UUID, name: String, created: Date, json: Data)] {
        try db.query("SELECT id,name,created,json FROM mix_plan ORDER BY created DESC") {
            (UUID(uuidString: $0.text(0)) ?? UUID(), $0.text(1), Date(timeIntervalSinceReferenceDate: $0.double(2)), $0.blob(3))
        }
    }
    func deletePlan(_ id: UUID) throws { try db.run("DELETE FROM mix_plan WHERE id=?", [.text(id.uuidString)]) }

    // MARK: Library groupings

    func saveGrouping(id: UUID, name: String, version: Int, json: Data, created: Date = Date(), modified: Date = Date()) throws {
        try db.run("""
            INSERT INTO grouping(id,name,version,json,created,modified) VALUES(?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET name=excluded.name, version=excluded.version, json=excluded.json, modified=excluded.modified
            """,
            [.text(id.uuidString), .text(name), .int(Int64(version)), .blob(json),
             .double(created.timeIntervalSinceReferenceDate), .double(modified.timeIntervalSinceReferenceDate)])
    }

    func loadGroupings() throws -> [(id: UUID, name: String, version: Int, json: Data, created: Date, modified: Date)] {
        try db.query("SELECT id,name,version,json,created,modified FROM grouping ORDER BY modified DESC, name ASC") {
            (UUID(uuidString: $0.text(0)) ?? UUID(), $0.text(1), Int($0.int(2)), $0.blob(3),
             Date(timeIntervalSinceReferenceDate: $0.double(4)), Date(timeIntervalSinceReferenceDate: $0.double(5)))
        }
    }

    func deleteGrouping(_ id: UUID) throws { try db.run("DELETE FROM grouping WHERE id=?", [.text(id.uuidString)]) }

    func recordPlay(asset: UUID, revision: String, started: Date, seconds: Double, plan: UUID?) throws {
        try db.run("INSERT INTO play_event(asset,revision,started,seconds,plan) VALUES(?,?,?,?,?)",
                   [.text(asset.uuidString), .text(revision), .double(started.timeIntervalSinceReferenceDate), .double(seconds),
                    plan.map { .text($0.uuidString) } ?? .null])
    }
    /// Plays of each recording's current audio. An event recorded against an earlier revision of the same file is not counted: the
    /// audio that was heard is not the audio that is there now.
    func playCounts() -> [UUID: Int] {
        var m: [UUID: Int] = [:]
        (try? db.query("""
            SELECT p.asset,COUNT(*) FROM play_event p JOIN asset a ON a.id=p.asset AND a.revision=p.revision GROUP BY p.asset
            """) { (UUID(uuidString: $0.text(0)), Int($0.int(1))) })?
            .forEach { if let u = $0.0 { m[u] = $0.1 } }
        return m
    }
}


extension Store {
    struct Ignored { var kind: String; var key: String; var name: String }
    func ignore(paths: [String], revisions: [String], name: String = "") throws {
        try db.transaction {
            let now = Date().timeIntervalSinceReferenceDate
            for p in paths { try db.run("INSERT OR IGNORE INTO ignored(kind,key,name,created) VALUES('path',?,?,?)", [.text(p), .text(name), .double(now)]) }
            for r in revisions { try db.run("INSERT OR IGNORE INTO ignored(kind,key,name,created) VALUES('revision',?,?,?)", [.text(r), .text(name), .double(now)]) }
        }
    }
    func ignoredKeys() -> (paths: Set<String>, revisions: Set<String>) {
        var p = Set<String>(), r = Set<String>()
        for x in (try? db.query("SELECT kind,key FROM ignored") { ($0.text(0), $0.text(1)) }) ?? [] { if x.0 == "path" { p.insert(x.1) } else { r.insert(x.1) } }
        return (p, r)
    }
    func ignoredCount() -> Int { (try? db.query("SELECT COUNT(*) FROM ignored WHERE kind='revision'") { Int($0.int(0)) }.first) ?? 0 }
    func clearIgnored() throws { try db.run("DELETE FROM ignored") }
    func restoreIgnored(paths: [String], revision: String) throws {
        try db.transaction {
            for path in paths { try db.run("DELETE FROM ignored WHERE kind='path' AND key=?", [.text(path)]) }
            try db.run("DELETE FROM ignored WHERE kind='revision' AND key=?", [.text(revision)])
        }
    }
}

extension Store {
    /// Stores the vectors for one audio revision, replacing an earlier row for the same model and preprocessing.
    func publishEmbedding(_ e: SoundEmbedding, revision: String) throws {
        let starts = String(decoding: try JSONEncoder().encode(e.starts), as: UTF8.self)
        let ends = String(decoding: try JSONEncoder().encode(e.ends), as: UTF8.self)
        try db.run("INSERT OR REPLACE INTO sound_embedding(revision,model,preprocessing,dimensions,windows,starts,ends,vectors,created) VALUES(?,?,?,?,?,?,?,?,?)",
                   [.text(revision), .text(e.model), .text(e.preprocessing), .int(Int64(e.dimensions)), .int(Int64(e.starts.count)),
                    .text(starts), .text(ends), .blob(e.packedVectors()), .double(Date().timeIntervalSinceReferenceDate)])
    }

    /// The vectors of one revision for the given model, or nil when that revision has not been embedded by it.
    /// Reads v4 `analysis.sqlite` (`dclap_windows_f16`) first so single-pass `analyzeR` embeddings are used directly,
    /// falling back to legacy `library.sqlite:sound_embedding` rows.
    func embedding(revision: String, model: String, preprocessing: String) -> SoundEmbedding? {
        if let fromAnalysis = readAnalysisDCLAP(revision: revision, model: model, preprocessing: preprocessing) {
            return fromAnalysis
        }
        return try? db.query("SELECT dimensions,starts,ends,vectors FROM sound_embedding WHERE revision=? AND model=? AND preprocessing=?",
                             [.text(revision), .text(model), .text(preprocessing)]) { r in
            SoundEmbedding(model: model, preprocessing: preprocessing, dimensions: Int(r.int(0)),
                           starts: (try? JSONDecoder().decode([Double].self, from: Data(r.text(1).utf8))) ?? [],
                           ends: (try? JSONDecoder().decode([Double].self, from: Data(r.text(2).utf8))) ?? [],
                           packed: r.blob(3))
        }.first ?? nil
    }

    /// Reads DCLAP window vectors stored by `analyzeR` in `analysis.sqlite`.
    private func readAnalysisDCLAP(revision: String, model: String, preprocessing: String) -> SoundEmbedding? {
        guard let row = try? analysis.query(
            "SELECT dclap_windows_f16, full_scores_json FROM analysis WHERE audio_rev=? AND dclap_windows_f16 IS NOT NULL ORDER BY analysis_version DESC LIMIT 1",
            [.text(revision)], { ($0.blob(0), $0.text(1)) }
        ).first, !row.0.isEmpty else { return nil }
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(row.1.utf8))) as? [String: Any],
              let dclap = obj["dclap"] as? [String: Any],
              dclap["model"] as? String == model,
              dclap["preprocessing"] as? String == preprocessing,
              let starts = dclap["starts"] as? [Double],
              let ends = dclap["ends"] as? [Double],
              starts.count == ends.count, !starts.isEmpty else { return nil }
        let dims = 512
        guard row.0.count == starts.count * dims * MemoryLayout<Float16>.size else { return nil }
        return SoundEmbedding(model: model, preprocessing: preprocessing, dimensions: dims, starts: starts, ends: ends, packed: row.0)
    }

    /// Revisions already embedded by this model across both `analysis.sqlite` and legacy `sound_embedding`.
    func embeddedRevisions(model: String, preprocessing: String) -> Set<String> {
        var found = Set((try? db.query("SELECT revision FROM sound_embedding WHERE model=? AND preprocessing=?", [.text(model), .text(preprocessing)]) { $0.text(0) }) ?? [])
        let sql = """
        SELECT audio_rev FROM analysis
        WHERE dclap_windows_f16 IS NOT NULL AND length(dclap_windows_f16) > 0
          AND json_extract(full_scores_json, '$.dclap.model') = ?
          AND json_extract(full_scores_json, '$.dclap.preprocessing') = ?
        """
        if let rows = try? analysis.query(sql, [.text(model), .text(preprocessing)], { $0.text(0) }) {
            found.formUnion(rows)
        }
        return found
    }
}

extension Store {
    /// The scalar columns, written the same way by a publish and by the migration.
    fileprivate func writeSummary(_ m: Measures) throws {
        func d(_ x: Double?) -> Database.Value { x.map { .double($0) } ?? .null }
        func i(_ x: Int?) -> Database.Value { x.map { .int(Int64($0)) } ?? .null }
        func t(_ x: String?) -> Database.Value { x.map { .text($0) } ?? .null }
        func b(_ x: Bool?) -> Database.Value { x.map { .int($0 ? 1 : 0) } ?? .null }
        try db.run("""
        INSERT OR REPLACE INTO analysis_summary(revision,version,analyzed_at,bpm,bpm_confidence,grid_stability,meter,beat_count,
            key,scale,camelot,key_correlation,key_margin_far,key_confident,tonal_prob,tuning_cents,
            lufs_integrated,lufs_body_p90,true_peak_db,lra_lu,sample_peak_db,clipped_samples,
            leading_silence_sec,trailing_silence_sec,intro_kind,ending_kind,
            danceability_dfa,danceability_ml,energy_mean,approachability,engagement,
            acoustic_prob,electronic_prob,timbre_bright_prob,
            vocal_class,vocal_gender,vocal_pct,first_vocal_sec,last_vocal_sec,
            primary_genre,primary_style,primary_mood,timbre_bucket,texture_bucket,energy_band,dance_band,
            onset_rate_hz,centroid_hz,fingerprint)
        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
        """, [.text(m.revision), .int(Int64(m.version)), .double(m.analyzedAt.timeIntervalSinceReferenceDate),
              d(m.bpm), d(m.bpmConfidence), d(m.beatStability), i(m.meter), .int(Int64(m.beatCount)),
              t(m.key), t(m.scale), t(m.camelot), d(m.keyCorrelation), d(m.keyMarginFar), b(m.keyConfident), d(m.tonalProb), d(m.tuningCents),
              d(m.lufs), d(m.lufsBodyP90), d(m.truePeakDb), d(m.lraLU), d(m.samplePeakDb), i(m.clippedSamples),
              d(m.leadingSilence), d(m.trailingSilence), t(m.introKind), t(m.endingKind),
              d(m.danceabilityDFA), d(m.danceabilityML), d(m.energy), d(m.approachability), d(m.engagement),
              d(m.acousticProb), d(m.electronicProb), d(m.timbreBrightProb),
              t(m.vocalClass), t(m.vocalGender), d(m.vocalPct), d(m.firstVocalSec), d(m.lastVocalSec),
              t(m.primaryGenre), t(m.primaryStyle), t(m.primaryMood), t(m.timbreBucket), t(m.textureBucket), t(m.energyBand), t(m.danceBand),
              d(m.onsetRateHz), d(m.spectralCentroidHz), t(m.fingerprint)])
    }

    /// A carried-over detail blob with no embeddings. Used while moving `analysis_revision` across.
    fileprivate func writeDetail(revision: String, version: Int, created: Double, detail: Data) throws {
        try analysis.run("""
        INSERT OR REPLACE INTO analysis(audio_rev,analysis_version,created,cues_json,full_scores_json,detail) VALUES(?,?,?,'{}','{}',?)
        """, [.text(revision), .int(Int64(version)), .double(created), .blob(detail)])
    }

    fileprivate func writeRecord(_ r: AnalysisRecord, created: Double, detail: Data) throws {
        func blob(_ data: Data?) -> Database.Value { data.map { .blob($0) } ?? .null }
        try analysis.run("""
        INSERT OR REPLACE INTO analysis(audio_rev,analysis_version,created,effnet_mean_f16,effnet_windows_f16,dclap_mean_f16,dclap_windows_f16,
            beats_f32,downbeats_f32,cues_json,cens_fingerprint,vocal_curve_f16,energy_curve_f16,subbass_curve_f16,full_scores_json,detail)
        VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
        """, [.text(r.revision), .int(Int64(r.version)), .double(created), blob(r.effnetMean), blob(r.effnetWindows),
              blob(r.dclapMean), blob(r.dclapWindows), blob(r.beats), blob(r.downbeats), .text(r.cuesJSON), blob(r.fingerprint),
              blob(r.vocalCurve), blob(r.energyCurve), blob(r.subbassCurve), .text(r.fullScoresJSON), .blob(detail)])
    }
}
