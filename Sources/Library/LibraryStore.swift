import Foundation
import Observation

/// Library state on the main actor. Indexing runs in a cancellable detached task and
/// publishes results in batches; the index is saved atomically.
@MainActor @Observable
final class LibraryStore {
    private(set) var assets: [Asset] = [] {
        didSet {
            assetIndex = Dictionary(uniqueKeysWithValues: assets.enumerated().map { ($1.id, $0) })
            refreshEnergyBounds()
        }
    }
    @ObservationIgnored private var assetIndex: [Asset.ID: Int] = [:]
    private(set) var energyBounds: (lo: Double, hi: Double) = (0, 1)

    func asset(for id: Asset.ID) -> Asset? {
        guard let idx = assetIndex[id], assets.indices.contains(idx) else { return nil }
        return assets[idx]
    }

    func calibratedEnergy(_ raw: Double?) -> Double? {
        raw.map { EnergyScale.calibrate($0, bounds: energyBounds) }
    }

    private func refreshEnergyBounds() {
        energyBounds = EnergyScale.bounds(values: assets.compactMap { $0.hasPlanningAnalysis ? $0.current?.energy : nil })
    }
    private(set) var scanned = 0
    private(set) var total = 0
    private(set) var isIndexing = false
    private(set) var failures: [String] = []
    private var task: Task<Void, Never>?
    private var tagReadTask: Task<Void, Never>?
    private var pendingTagIDs = Set<Asset.ID>()
    private var scoreTask: Task<Void, Never>?
    private var pendingScoreIDs = Set<Asset.ID>()
    /// SongBench loads a multi-GB model per file, so it runs only after the listener asks for it (`requestSongBenchScoring`),
    /// never as a side effect of launch, import or analysis. Cleared when the requested batch is done or cancelled.
    private var scoringRequested = false
    /// A scorer needs roughly 11 to 22 GB on the CPU path; it is not started with less than this free. Tests lower it.
    var songBenchMemoryFloor: UInt64 = 24 << 30
    static let songBenchID = "songbench"
    /// Standardized JSON-RPC 2.0 plugin IDs.
    static let analysisPluginID = "analyzer"
    static let planPluginID = "planr"
    static let streamPluginID = "streamr"
    static let pedalboardPluginID = "pedalboard"
    /// Tracks per `analyse.batch` call. The plugin keeps its pool alive between calls of one run.
    static let analysisChunk = 10
    /// Optional features that run as their own process (docs/PLUGINS.md).
    let plugins: PluginHost
    private var installTask: Task<Void, Never>?
    var songBenchInstalled: Bool { plugins.isActive(Self.songBenchID) }
    var songBenchInstalling: Bool {
        if case .installing? = plugins.activity[Self.songBenchID] { return true }
        return false
    }

    // MARK: Unified First-Use Plugin Setup Prompts

    struct PluginSetupPrompt: Identifiable {
        let id = UUID()
        let icon: String
        let headline: String
        let subtitle: String
        let benefits: [String]
        let pluginIDs: [String]
        let defaultSelected: Set<String>
        let confirmLabel: String
        let analyseAfterIDs: Set<Asset.ID>
        let scoreAfterIDs: Set<Asset.ID>
        let onReady: (@MainActor () -> Void)?
        var startedIDs: [String] = []
    }
    var pluginSetupPrompt: PluginSetupPrompt?
    private var declinedPluginIDs = Set<String>()
    private var planInstallAfterAnalysis = false

    // MARK: Optional components (legacy approval flow kept for tests)

    struct ComponentPrompt: Identifiable {
        let id = UUID()
        let components: [Component]
        let ids: Set<Asset.ID>
    }
    var componentPrompt: ComponentPrompt?
    private var declinedComponents = Set<Component>()
    var soundPack = ModelPack.dclap { didSet { soundPackReady = soundPack.isInstalled } }
    var packTransport: PackTransport = URLSessionTransport()
    private(set) var soundPackReady = ModelPack.dclap.isInstalled
    private(set) var soundPackDone: Int64 = 0
    private(set) var soundPackTotal: Int64 = 0
    private(set) var soundPackError: String?
    private var soundPackTask: Task<Void, Never>?
    var soundPackInstalling: Bool { soundPackTask != nil }
    private var soundIDsAfterAnalysis: Set<Asset.ID>?
    private(set) var songBenchCurrentName: String?
    private(set) var songBenchError: String?
    let store: Store
    private(set) var storeError: String?
    private(set) var removedCount = 0
    let directory: URL
    private(set) var embeddingDone = 0
    private(set) var embeddingTotal = 0
    private(set) var embeddingError: String?
    private var analysisTask: Task<Void, Never>?
    private(set) var analysisDone = 0
    private(set) var analysisTotal = 0
    private(set) var isAnalysing = false
    private(set) var analysisFailures: [String] = []
    private(set) var analysisCurrentID: Asset.ID?
    private(set) var analysisCurrentName: String?
    private(set) var analysisErrors: [Asset.ID: String] = [:]
    private(set) var analysisNotice: String?
    private(set) var requestedAnalysisIDs = Set<Asset.ID>()
    var requestedSongBenchNeedsModule: Bool {
        !songBenchInstalled && !songBenchInstalling && assets.contains {
            requestedAnalysisIDs.contains($0.id) && $0.isAvailable && $0.songBenchScore == nil
        }
    }
    private var analysisQueue: [Asset.ID] = []
    private var analysisRetried = Set<Asset.ID>()
    private var roundFailedIDs = Set<Asset.ID>()
    private var sessionFailedAutoIDs = Set<Asset.ID>()
    private var analysisInstallTask: Task<Void, Never>?
    /// True whenever plugins can be installed or are already installed (zero dependency on a bundled Python runtime).
    var runtimeAvailable: Bool { plugins.uv != nil || !plugins.installed.isEmpty || !plugins.bundled.isEmpty }
    var pendingAnalysis: Int { assets.filter { !$0.hasPlanningAnalysis && $0.isAvailable }.count }

    var unavailableCount: Int { assets.filter { !$0.isAvailable }.count }

    init(directory: URL? = nil, plugins: PluginHost? = nil) {
        let dir = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("mpR", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.directory = dir
        self.plugins = plugins ?? PluginHost.forApp(root: dir.appendingPathComponent("plugins", isDirectory: true))
        do { store = try Store(directory: dir) }
        catch {
            storeError = error.localizedDescription
            store = try! Store(directory: FileManager.default.temporaryDirectory.appendingPathComponent("mpr-fallback-\(UUID().uuidString)"))
        }
        assets = ((try? store.loadAssets()) ?? []).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        assetIndex = Dictionary(uniqueKeysWithValues: assets.enumerated().map { ($1.id, $0) })
        refreshEnergyBounds()
        libraries = (try? store.loadLibraries()) ?? []
        customGroupings = Self.decodeGroupings(from: store)
        removedCount = store.ignoredCount()
        analysisErrors = (try? store.analysisFailures()) ?? [:]
        refreshPendingEmbeddings()
        refreshPendingTagWrites()
    }

    // MARK: Libraries

    private(set) var libraries: [Library] = []
    private(set) var customGroupings: [Grouping] = []
    var allGroupings: [Grouping] { BuiltinGroupings.all + customGroupings }

    static func decodeGroupings(from store: Store) -> [Grouping] {
        guard let rows = try? store.loadGroupings() else { return [] }
        let decoder = JSONDecoder()
        return rows.compactMap { row in
            // Refuse definitions from newer schema versions safely rather than mis-interpreting them.
            guard row.version <= Grouping.currentVersion,
                  var g = try? decoder.decode(Grouping.self, from: row.json),
                  g.version <= Grouping.currentVersion else { return nil }
            g.isBuiltin = false
            return g
        }
    }

    func grouping(for id: UUID?) -> Grouping? {
        guard let id else { return nil }
        return allGroupings.first { $0.id == id }
    }

    func saveGrouping(_ grouping: Grouping) {
        var clean = grouping
        clean.isBuiltin = false
        clean.version = Grouping.currentVersion
        let trimmed = clean.name.trimmingCharacters(in: .whitespacesAndNewlines)
        clean.name = trimmed.isEmpty ? "Untitled grouping" : trimmed
        guard let data = try? JSONEncoder().encode(clean) else { return }
        if let idx = customGroupings.firstIndex(where: { $0.id == clean.id }) {
            customGroupings[idx] = clean
        } else {
            customGroupings.insert(clean, at: 0)
        }
        try? store.saveGrouping(id: clean.id, name: clean.name, version: clean.version, json: data)
    }

    func deleteGrouping(_ id: UUID) {
        customGroupings.removeAll { $0.id == id }
        try? store.deleteGrouping(id)
    }

    @discardableResult
    func duplicateGrouping(_ source: Grouping) -> Grouping {
        var copy = source
        copy.id = UUID()
        copy.isBuiltin = false
        copy.name = "\(source.name) Copy"
        saveGrouping(copy)
        return copy
    }
    var tagWritesEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "writeTagsAfterAnalysis") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "writeTagsAfterAnalysis") }
    }
    @ObservationIgnored private var _tagService: TagService?
    private var tagService: TagService {
        if let s = _tagService { return s }
        let s = TagService(store: store)
        s.didWrite = { [weak self] asset, path in Task { @MainActor in self?.restamp(asset: asset, path: path) } }
        _tagService = s
        return s
    }

    /// A tag write changes a file's size and modification date but not its sound. Record the new values, or the next job
    /// refuses the file as "changed since indexing".
    private func restamp(asset id: UUID, path: String) {
        guard let index = assets.firstIndex(where: { $0.id == id }),
              let slot = assets[index].locations.firstIndex(where: { $0.path == path }),
              let stamp = try? WrittenFile.stamp(URL(fileURLWithPath: path)) else { return }
        let known = assets[index].locations[slot]
        guard known.size != stamp.size || known.modified != stamp.modified else { return }
        var updated = assets[index]
        updated.locations[slot].size = stamp.size
        updated.locations[slot].modified = stamp.modified
        try? store.upsert(updated)
        assets[index] = updated
    }

    /// One play of the recording with this audio revision: saved as a `play_event` and added to the count the Library shows. A
    /// revision that is no longer in the library (the file was replaced while it played) is ignored: its play belongs to audio that is gone.
    func recordPlay(revision: String, started: Date, seconds: Double) {
        guard let index = assets.firstIndex(where: { $0.audioRevision == revision }) else { return }
        do { try store.recordPlay(asset: assets[index].id, revision: revision, started: started, seconds: seconds, plan: nil) }
        catch { failures.append("Could not save a play of \(assets[index].name): \(error.localizedDescription)"); return }
        assets[index].plays += 1
    }

    func library(_ id: Library.ID) -> Library? { libraries.first { $0.id == id } }

    /// Recordings in one library, or all of them for nil.
    func assets(in id: Library.ID?) -> [Asset] {
        guard let id, let lib = library(id) else { return assets }
        return assets.filter { lib.assetIDs.contains($0.id) }
    }

    @discardableResult
    func createLibrary(name: String, notes: String = "", colorTag: String? = nil,
                       autoRescanOnLaunch: Bool = true, roots: [URL] = []) -> Library.ID {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let lib = Library(name: n.isEmpty ? "Untitled" : n,
                          notes: notes.trimmingCharacters(in: .whitespacesAndNewlines),
                          colorTag: colorTag,
                          autoRescanOnLaunch: autoRescanOnLaunch,
                          createdAt: Date())
        libraries.append(lib)
        try? store.upsert(lib)
        if !roots.isEmpty { add(roots, to: lib.id) }
        return lib.id
    }

    /// Updates a library's title, metadata, and optional folder/file additions or source removals.
    func updateLibrary(_ id: Library.ID, name: String, notes: String, colorTag: String?,
                       autoRescanOnLaunch: Bool, addedRoots: [URL] = [], removedSourcePaths: Set<String> = []) {
        guard let idx = libraries.firstIndex(where: { $0.id == id }) else { return }
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        libraries[idx].name = n.isEmpty ? "Untitled" : n
        libraries[idx].notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        libraries[idx].colorTag = colorTag
        libraries[idx].autoRescanOnLaunch = autoRescanOnLaunch
        if !removedSourcePaths.isEmpty {
            libraries[idx].sources.removeAll { removedSourcePaths.contains($0.path) }
        }
        try? store.upsert(libraries[idx], sort: idx)
        if !addedRoots.isEmpty { add(addedRoots, to: id) }
    }

    /// Removes the library. Recordings that belong to no other library leave the index;
    /// files on disk are never touched.
    func removeLibrary(_ id: Library.ID) {
        guard let lib = library(id) else { return }
        libraries.removeAll { $0.id == id }
        let kept = Set(libraries.flatMap(\.assetIDs))
        let gone = lib.assetIDs.filter { !kept.contains($0) }
        assets.removeAll { gone.contains($0.id) }
        try? store.deleteLibrary(id)
        try? store.deleteAssets(Array(gone))
    }

    /// Re-reads only the sources the user added to this library, and queues any unanalysed, incomplete,
    /// or missing-metric recordings when `analyzeR` is installed.
    func rescan(_ id: Library.ID, userInitiated: Bool = false) {
        guard let lib = library(id) else { return }
        if userInitiated { sessionFailedAutoIDs.subtract(lib.assetIDs) }
        if lib.sources.isEmpty {
            Task { @MainActor [weak self] in
                await self?.refreshAvailabilityAsync(ids: lib.assetIDs)
                self?.analyzeMissingIfInstalled(in: lib.assetIDs)
            }
            return
        }
        add(lib.sources.map { URL(fileURLWithPath: $0.path) }, to: id, restoreExplicitFiles: false, offerOnboarding: false, rescanMissingAnalysis: true, refreshAvailabilityScope: lib.assetIDs)
    }

    /// Available recordings in `scope` (or the whole library) that are unanalysed, outdated,
    /// missing any newly introduced metric, missing `analysis.sqlite` blobs, or missing DCLAP embeddings.
    func idsNeedingAnalysis(in scope: Set<Asset.ID>? = nil) -> Set<Asset.ID> {
        let completeInStore = store.analysedRevisions(version: analysisVersion)
        let embedded = soundSearchAvailable
            ? store.embeddedRevisions(model: SoundEmbedding.currentModel, preprocessing: SoundEmbedding.currentPreprocessing)
            : Set<String>()
        var needed = Set<Asset.ID>()
        for asset in assets where asset.isAvailable && (scope?.contains(asset.id) ?? true) {
            if asset.needsAnalysis
                || !completeInStore.contains(asset.audioRevision)
                || (soundSearchAvailable && !embedded.contains(asset.audioRevision)) {
                needed.insert(asset.id)
            }
        }
        return needed
    }

    /// Starts analysis for any recordings needing initial analysis or metric backfill when `analyzeR` is active.
    func analyzeMissingIfInstalled(in scope: Set<Asset.ID>? = nil) {
        guard analysisPluginInstalled else { return }
        let missing = idsNeedingAnalysis(in: scope).subtracting(sessionFailedAutoIDs)
        if !missing.isEmpty { analyzePending(ids: missing) }
    }

    /// Relink only after the picker-selected file passes the original payload check.
    func relink(assetID: Asset.ID, path: String, to url: URL) async throws {
        guard let original = assets.first(where: { $0.id == assetID }) else { return }
        let probe = try await Task.detached { try Indexer.probe(url) }.value
        guard probe.audioRevision == original.audioRevision else {
            throw WrittenFile.Failure(errorDescription: "The selected file has different audio; the recording was not relinked.")
        }
        guard let i = assets.firstIndex(where: { $0.id == assetID && $0.audioRevision == original.audioRevision }),
              let j = assets[i].locations.firstIndex(where: { $0.path == path }) else { return }
        assets[i].locations[j] = probe.locations[0]
        try store.upsert(assets[i])
    }

    /// Adds the chosen files and folders to a library and indexes them in place.
    func add(_ roots: [URL], to libraryID: Library.ID, restoreExplicitFiles: Bool = true, offerOnboarding: Bool = true, rescanMissingAnalysis: Bool = false, refreshAvailabilityScope: Set<Asset.ID>? = nil) {
        guard !roots.isEmpty, let li = libraries.firstIndex(where: { $0.id == libraryID }) else { return }
        var explicitPaths = Set<String>()
        for u in roots {
            let isDir = (try? u.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? u.hasDirectoryPath
            if restoreExplicitFiles && !isDir { explicitPaths.insert(u.resolvingSymlinksInPath().path) }
            guard !libraries[li].sources.contains(where: { $0.path == u.path }) else { continue }
            libraries[li].sources.append(.init(path: u.path, isFolder: isDir, bookmark: try? u.bookmarkData()))
        }
        let selectedPaths = explicitPaths
        let failedIDs: Set<Asset.ID> = rescanMissingAnalysis ? Set(analysisErrors.keys) : []
        let prev = task
        isIndexing = true
        task = Task { @MainActor [weak self] in
            await prev?.value
            guard let self else { return }
            if let refreshAvailabilityScope {
                await self.refreshAvailabilityAsync(ids: refreshAvailabilityScope)
            }
            let known = Dictionary(self.assets.filter { $0.tech != nil && !failedIDs.contains($0.id) }.flatMap { a in
                a.locations.map { ($0.path, (id: a.id, size: $0.size, modified: $0.modified)) }
            }, uniquingKeysWith: { a, _ in a })
            let ig = await Task.detached(priority: .utility) { [store = self.store] in store.ignoredKeys() }.value
            let (files, ignoredAliases) = await Task.detached {
                var aliases: [String: [String]] = [:]
                if !selectedPaths.isEmpty {
                    for path in ig.paths {
                        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
                        if selectedPaths.contains(resolved) { aliases[resolved, default: []].append(path) }
                    }
                }
                let files = Indexer.enumerate(roots).filter {
                    !ig.paths.contains($0.path) || selectedPaths.contains($0.resolvingSymlinksInPath().path)
                }
                return (files, aliases)
            }.value
            var changedOrNew = Set<Asset.ID>()
            var dirtyIDs = Set<Asset.ID>()
            var byRev: [String: Int] = Dictionary(self.assets.enumerated().map { ($1.audioRevision, $0) }, uniquingKeysWith: { a, _ in a })
            var byPath: [String: Int] = Dictionary(self.assets.enumerated().flatMap { idx, a in a.locations.map { ($0.path, idx) } }, uniquingKeysWith: { a, _ in a })
            self.total += files.count
            // Check files in bounded batches rather than starting a detached task and searching the entire
            // library for every unchanged location. Full payload hashing still runs only for changed files.
            for start in stride(from: 0, to: files.count, by: 64) {
                if Task.isCancelled { break }
                let batch = Array(files[start..<min(start + 64, files.count)])
                let results = await Task.detached {
                    batch.map { url -> (URL, Asset.ID?, Result<Asset?, Error>) in
                        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
                        if let k = known[url.path], k.size == (attrs?[.size] as? NSNumber)?.int64Value,
                           k.modified == (attrs?[.modificationDate] as? Date) {
                            return (url, k.id, .success(nil))
                        }
                        return (url, nil, Result { try Indexer.probe(url) })
                    }
                }.value
                for (url, knownID, result) in results {
                    if Task.isCancelled { break }
                    let id: Asset.ID?
                    if let knownID { self.scanned += 1; id = knownID }
                    else {
                        let restorePaths: [String]?
                        if selectedPaths.isEmpty {
                            restorePaths = nil
                        } else {
                            let resolved = url.resolvingSymlinksInPath().path
                            restorePaths = selectedPaths.contains(resolved) ? (ignoredAliases[resolved] ?? []) + [url.path] : nil
                        }
                        id = self.merge(result, url: url, restorePaths: restorePaths, ignoredRevs: ig.revisions,
                                        byRev: &byRev, byPath: &byPath, dirtyIDs: &dirtyIDs)
                    }
                    if let id {
                        let alreadyMember = self.libraries.first(where: { $0.id == libraryID })?.assetIDs.contains(id) ?? false
                        self.attach(id, to: libraryID)
                        // Unchanged files already in this library must not re-trigger analysis or onboarding on launch rescan,
                        // unless an explicit Rescan requested retrying failed tracks.
                        if knownID == nil || !alreadyMember || failedIDs.contains(id) { changedOrNew.insert(id) }
                    }
                }
            }
            await self.finish(imported: changedOrNew, dirtyIDs: dirtyIDs, analyse: !Task.isCancelled, offerOnboarding: offerOnboarding,
                              checkMissingIn: rescanMissingAnalysis ? libraryID : nil)
        }
    }

    /// Forgets everything the user removed, so those files can be added again.
    func restoreRemoved() { try? store.clearIgnored(); removedCount = 0 }

    func cancel() { task?.cancel(); tagReadTask?.cancel() }

    private func attach(_ id: Asset.ID, to libraryID: Library.ID) {
        if let i = libraries.firstIndex(where: { $0.id == libraryID }) { libraries[i].assetIDs.insert(id) }
    }

    /// Merges one probe result and returns the asset it belongs to.
    private func merge(_ result: Result<Asset?, Error>, url: URL, restorePaths: [String]?, ignoredRevs: Set<String>,
                       byRev: inout [String: Int], byPath: inout [String: Int], dirtyIDs: inout Set<Asset.ID>) -> Asset.ID? {
        scanned += 1
        switch result {
        case .success(nil):
            if let idx = byPath[url.path], assets.indices.contains(idx) { return assets[idx].id }
            return nil
        case .failure(let e):
            failures.append("\(url.lastPathComponent): \(e.localizedDescription)")
            return nil
        case .success(let new?):
            if let restorePaths {
                do {
                    try store.restoreIgnored(paths: restorePaths, revision: new.audioRevision)
                    removedCount = store.ignoredCount()
                } catch {
                    failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
                    return nil
                }
            } else if ignoredRevs.contains(new.audioRevision) {
                return nil
            }
            if let i = byRev[new.audioRevision], assets.indices.contains(i) {
                if var tech = new.tech {
                    tech.songBenchComputed = assets[i].tech?.songBenchComputed
                    tech.userKey = assets[i].tech?.userKey
                    tech.userRating = assets[i].tech?.userRating
                    tech.userRatingScale = assets[i].tech?.userRatingScale
                    assets[i].tech = tech
                }
                for loc in new.locations {
                    if let j = assets[i].locations.firstIndex(where: { $0.path == loc.path }) {
                        assets[i].locations[j] = loc
                    } else {
                        assets[i].locations.append(loc)
                        byPath[loc.path] = i
                    }
                }
                dirtyIDs.insert(assets[i].id)
                return assets[i].id
            } else if let i = byPath[url.path], assets.indices.contains(i) {
                // Same place, new audio: keep the asset's identity, update its revision, and flag time-based overrides as stale.
                let oldRev = assets[i].audioRevision
                byRev.removeValue(forKey: oldRev)
                var a = new; a.id = assets[i].id; a.plays = 0; assets[i] = a
                byRev[a.audioRevision] = i
                for loc in a.locations { byPath[loc.path] = i }
                try? store.flagStaleOverrides(asset: a.id, newRevision: a.audioRevision)
                dirtyIDs.insert(a.id)
                return a.id
            }
            let newIdx = assets.count
            assets.append(new)
            byRev[new.audioRevision] = newIdx
            for loc in new.locations { byPath[loc.path] = newIdx }
            dirtyIDs.insert(new.id)
            return new.id
        }
    }

    private func finish(imported: Set<Asset.ID>, dirtyIDs: Set<Asset.ID>, analyse: Bool,
                        offerOnboarding: Bool = false, checkMissingIn: Library.ID? = nil) async {
        assets.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let dirtyAssets = assets.filter { dirtyIDs.contains($0.id) }
        let indexedLibs = Array(libraries.enumerated()).map { (index: $0.offset, library: $0.element) }
        let errorMsg: String? = await Task.detached(priority: .utility) { [store = self.store] in
            do {
                try store.saveDirty(assets: dirtyAssets, libraries: indexedLibs)
                return nil
            } catch {
                return error.localizedDescription
            }
        }.value
        if let errorMsg { storeError = errorMsg }
        isIndexing = false; scanned = 0; total = 0
        task = nil
        refreshPendingEmbeddings()
        if analyse {
            if analysisPluginInstalled {
                var toAnalyse = imported
                if let checkMissingIn, let scope = library(checkMissingIn)?.assetIDs {
                    toAnalyse.formUnion(idsNeedingAnalysis(in: scope).subtracting(sessionFailedAutoIDs))
                }
                if !toAnalyse.isEmpty { analyzePending(ids: toAnalyse) }
            } else if offerOnboarding, !imported.isEmpty {
                offerLibraryOnboarding(for: imported)
            }
        }
        readEmbeddedTags(ids: imported)
    }

    private var ratingSyncTask: Task<Void, Never>?
    private var pendingRatingSyncIDs = Set<Asset.ID>()

    /// Reads each MP3's own rating (our POPM frame) and makes the library show it, whatever the tag-read version says. A scan does not
    /// call this: the one-time tag read (`readEmbeddedTags`, version 2) already takes the rating from the file, so a launch rescan of an
    /// unchanged library reads nothing. This is the explicit refresh behind the Library menu's "Read embedded metadata", for a rating
    /// changed in the file since. Two cases leave the library's value alone: a rating write for that file is still queued (the library
    /// is newer), and a file with no rating of ours (nothing is erased, and nothing is written back).
    func syncRatingsFromFiles(ids: Set<Asset.ID>) {
        pendingRatingSyncIDs.formUnion(ids)
        guard ratingSyncTask == nil else { return }
        let requested = pendingRatingSyncIDs
        pendingRatingSyncIDs.removeAll()
        let jobs: [(id: Asset.ID, revision: String, path: String)] = assets.compactMap { asset in
            guard requested.contains(asset.id),
                  let location = asset.locations.first(where: { $0.available && WrittenFile.keepsRevisionThroughTagWrite(URL(fileURLWithPath: $0.path)) })
            else { return nil }
            return (asset.id, asset.audioRevision, location.path)
        }
        guard !jobs.isEmpty else { return }
        let service = tagService
        ratingSyncTask = Task { [weak self] in
            for job in jobs {
                guard !Task.isCancelled else { break }
                let rating: TagService.FileRating? = await Task.detached(priority: .utility) {
                    if service.hasWaitingRating(path: job.path) { return nil }
                    // A file a plugin is rewriting right now is skipped; the next scan reads it.
                    let gated: TagService.FileRating?? = PathGate.shared.withPath(job.path) { try? service.fileRating(path: job.path) }
                    guard let inner = gated, let read = inner else { return nil }
                    return read
                }.value
                guard let rating, let self else { continue }
                self.applyFileRating(rating.tenths, assetID: job.id, revision: job.revision, path: job.path)
            }
            guard let self else { return }
            self.ratingSyncTask = nil
            if !self.pendingRatingSyncIDs.isEmpty { self.syncRatingsFromFiles(ids: []) }
        }
    }

    private func applyFileRating(_ tenths: Int?, assetID: Asset.ID, revision: String, path: String) {
        // No rating in the file: keep the library's value. A write queued since the read: the library is newer.
        guard let tenths, !tagService.hasWaitingRating(path: path),
              let index = assets.firstIndex(where: { $0.id == assetID && $0.audioRevision == revision }),
              var tech = assets[index].tech, Tech.ratingTenths(tech.ratingScore) != tenths else { return }
        var updated = assets[index]
        tech.userRating = Double(tenths) / 10
        tech.userRatingScale = Tech.ratingScale
        updated.tech = tech
        do {
            try store.upsert(updated)          // the database only: the file already holds this rating, so nothing is queued
            assets[index] = updated
        } catch {
            storeError = "Could not save the rating read from \(URL(fileURLWithPath: path).lastPathComponent): \(error.localizedDescription)"
        }
    }
    /// Explicit and resumable metadata backfill, independent of audio analysis.
    func readEmbeddedTags(ids: Set<Asset.ID>) {
        // SongBench is not started from here: reading tags must not load a model.
        pendingTagIDs.formUnion(ids)
        guard tagReadTask == nil else { return }
        let requested = pendingTagIDs
        pendingTagIDs.removeAll()
        // Version 2 also reads the file's rating. A file already read at version 2 is never read again by a scan (a changed file is
        // probed afresh with no version, so it is), which keeps a launch rescan of an unchanged library free of file and worker reads.
        let pending = assets.filter {
            requested.contains($0.id) && $0.tech != nil && ($0.tech?.tagReaderVersion ?? 0) < 2
                && $0.locations.contains(where: \.available)
        }
        guard !pending.isEmpty else { return }
        let service = tagService
        tagReadTask = Task { [weak self] in
            for asset in pending {
                guard !Task.isCancelled, let self,
                      let location = asset.locations.first(where: \.available) else { break }
                let work = Task.detached(priority: .utility) { () -> (tags: [String: String], rating: Int?) in
                    let url = try location.resolvedURL()
                    let before = try FileManager.default.attributesOfItem(atPath: url.path)
                    guard (before[.size] as? NSNumber)?.int64Value == location.size,
                          (before[.modificationDate] as? Date) == location.modified else {
                        throw WrittenFile.Failure(errorDescription: "File changed since indexing; rescan it before reading metadata")
                    }
                    let tags = try await Indexer.embeddedID3Tags(url)
                    let after = try FileManager.default.attributesOfItem(atPath: url.path)
                    guard (before[.size] as? NSNumber) == (after[.size] as? NSNumber),
                          (before[.modificationDate] as? Date) == (after[.modificationDate] as? Date) else {
                        throw WrittenFile.Failure(errorDescription: "File changed while reading tags")
                    }
                    // The rating comes out of the same file in the same pass. Skipped while a rating write for the file is still
                    // queued (the library holds the newer value) and while a plugin has the file; the next explicit read picks those up.
                    var rating: Int?
                    if WrittenFile.keepsRevisionThroughTagWrite(url), !service.hasWaitingRating(path: location.path) {
                        let gated: TagService.FileRating?? = PathGate.shared.withPath(location.path) { try? service.fileRating(path: location.path) }
                        if let outer = gated, let inner = outer { rating = inner.tenths }
                    }
                    return (tags, rating)
                }
                do {
                    let read = try await withTaskCancellationHandler {
                        try await work.value
                    } onCancel: { work.cancel() }
                    guard !Task.isCancelled,
                          let index = self.assets.firstIndex(where: { $0.id == asset.id && $0.audioRevision == asset.audioRevision }),
                          self.assets[index].locations.contains(where: { $0.path == location.path }),
                          var tech = self.assets[index].tech else { continue }
                    tech.tags.merge(read.tags) { _, new in new }
                    tech.tagReaderVersion = 2
                    // The file's rating wins, unless a write of the library's own is still waiting for that file. A file with no
                    // rating of ours keeps the library's value and nothing is written back.
                    if let tenths = read.rating, !self.tagService.hasWaitingRating(path: location.path),
                       Tech.ratingTenths(tech.ratingScore) != tenths {
                        tech.userRating = Double(tenths) / 10
                        tech.userRatingScale = Tech.ratingScale
                    }
                    var updated = self.assets[index]
                    updated.tech = tech
                    try self.store.upsert(updated)
                    self.assets[index] = updated
                    self.scoreMissingSongBench(ids: [asset.id])
                } catch {
                    if !Task.isCancelled { self.failures.append("\(asset.name): metadata: \(error.localizedDescription)") }
                }
            }
            self?.tagReadTask = nil
            // A request whose tags were still being read must outlive the first, empty scoring pass: the tag read above
            // starts scoring for each file it finishes, and that needs the request still open.
            if let self, self.pendingScoreIDs.isEmpty, self.scoreTask == nil { self.scoringRequested = false }
            if !Task.isCancelled, let self, !self.pendingTagIDs.isEmpty {
                self.readEmbeddedTags(ids: [])
            }
        }
    }

    /// Installs the SongBench plugin after an explicit request. If the pre-plugin module left weights in
    /// `Application Support/mpR/songbench/artifact`, the plugin verifies each file against its pinned digest and hard-links
    /// it into its own `data/` folder instead of downloading it again. That old folder is never touched: the user can
    /// delete it by hand once the plugin works.
    func installSongBench(ids: Set<Asset.ID>, thenScore: Bool = false) {
        guard !songBenchInstalling else { return }
        guard let manifest = plugins.bundled.first(where: { $0.id == Self.songBenchID }) else {
            songBenchError = "This build does not include the SongBench plugin."
            return
        }
        songBenchError = nil
        let install = plugins.install(manifest, importFrom: legacyImportDirectory(for: Self.songBenchID))
        installTask = Task { [weak self] in
            await install.value
            guard let self else { return }
            if case .failed(let message)? = self.plugins.activity[manifest.id] {
                self.songBenchError = message
            } else if self.songBenchInstalled {
                self.finishPromptIfComplete()
                if thenScore { self.requestSongBenchScoring(ids: ids) } else { self.readEmbeddedTags(ids: ids) }
            }
            self.installTask = nil
        }
    }

    func cancelSongBench() {
        pendingScoreIDs.removeAll(); scoringRequested = false
        scoreTask?.cancel()
        plugins.cancelInstall(Self.songBenchID)
    }

    /// Starts SongBench scoring for `ids`, after reading their embedded tags. The only way scoring begins. The plugin
    /// writes the scores into each file's tags, so asking for a score is asking for that write.
    func requestSongBenchScoring(ids: Set<Asset.ID>) {
        guard songBenchInstalled else { return }
        scoringRequested = true
        readEmbeddedTags(ids: ids)
        scoreMissingSongBench(ids: ids)
    }

    /// Score only files already checked for embedded tags; an absent plugin never blocks analysis.
    private func scoreMissingSongBench(ids: Set<Asset.ID>) {
        guard songBenchInstalled, scoringRequested else { return }
        pendingScoreIDs.formUnion(ids)
        guard scoreTask == nil, !isAnalysing else { return }
        scoreTask = Task { [weak self] in
            await self?.scorePending()
            self?.scoreTask = nil
        }
    }

    private enum ScoreOutcome { case done, busy, stop }

    private func scorePending() async {
        // The plugin process stays loaded between the tracks of this batch and ends with it: SongBench is needed only
        // while scoring, so its model must not sit in memory afterwards.
        plugins.setBatch(Self.songBenchID, active: true)
        defer { plugins.setBatch(Self.songBenchID, active: false) }
        batch: while !Task.isCancelled, !isAnalysing, !pendingScoreIDs.isEmpty {
            let requested = pendingScoreIDs
            pendingScoreIDs.removeAll()
            let pending = assets.filter {
                requested.contains($0.id) && $0.tech != nil && ($0.tech?.tagReaderVersion ?? 0) >= 1
                    && $0.songBenchScore == nil && $0.locations.contains(where: \.available)
            }
            var deferred = false
            for (position, asset) in pending.enumerated() {
                if isAnalysing {
                    pendingScoreIDs.formUnion(pending[position...].map(\.id))
                    break
                }
                guard !Task.isCancelled else { break batch }
                switch await score(asset) {
                case .done: break
                case .busy: pendingScoreIDs.insert(asset.id); deferred = true
                case .stop: pendingScoreIDs.removeAll(); break batch
                }
            }
            // A file another writer holds is retried shortly, without spinning on it.
            if deferred { try? await Task.sleep(for: .seconds(2)) }
        }
        // Keep the request alive when analysis interrupted the batch; `finishAnalysis` resumes what is still pending.
        // Keep the request alive while tags are still being read: `readEmbeddedTags` starts scoring for each file it finishes.
        if pendingScoreIDs.isEmpty, tagReadTask == nil { scoringRequested = false }
    }

    /// Scores one recording through the plugin, which rewrites the file's tags. Afterwards the library confirms the audio
    /// is unchanged and records the file's new size and date together with the scores.
    private func score(_ asset: Asset) async -> ScoreOutcome {
        guard let location = asset.locations.first(where: \.available) else { return .done }
        // Only MP3 keeps its audio revision through a tag write (`Indexer.audioRevision` strips ID3 tags for MP3 alone).
        guard WrittenFile.keepsRevisionThroughTagWrite(URL(fileURLWithPath: location.path)) else {
            songBenchError = "\(asset.name): SongBench saves its scores in the file's tags, which would change the "
                + "audio fingerprint of anything but an MP3. Not scored."
            return .done
        }
        if SystemMemory.availableBytes() < songBenchMemoryFloor {
            let free = ByteCountFormatter.string(fromByteCount: Int64(SystemMemory.availableBytes()), countStyle: .memory)
            let need = ByteCountFormatter.string(fromByteCount: Int64(songBenchMemoryFloor), countStyle: .memory)
            songBenchError = "SongBench needs about \(need) free and only \(free) is available. Close other apps and score again."
            return .stop
        }
        guard PathGate.shared.tryAcquire(location.path) else { return .busy }
        defer {
            PathGate.shared.release(location.path)
            // `TagService.drain` skips a file a plugin job holds and leaves its row pending. Nothing else retries that row,
            // so run the queue again now that the file is free.
            if pendingTagWrites > 0 { drainTagWritesAsync() }
        }
        songBenchCurrentName = asset.name
        defer { songBenchCurrentName = nil }
        do {
            let url = try location.resolvedURL()
            let revision = asset.audioRevision
            let expected = WrittenFile.Stamp(size: location.size, modified: location.modified)
            try await Task.detached(priority: .utility) {
                guard try WrittenFile.stamp(url) == expected else {
                    throw WrittenFile.Failure(errorDescription: "File changed since indexing; rescan it before scoring")
                }
            }.value
            let result = try await plugins.run(Self.songBenchID, "evaluate.song", params: ["audio_path": url.path])
            guard result["schema"] as? String == "evaluate.song/2", let tags = result["tags"] as? [String: String],
                  let overall = Double(tags["SB_SCORE_OVERALL"] ?? ""), overall.isFinite, (1...10).contains(overall) else {
                throw WrittenFile.Failure(errorDescription: "SongBench returned a result this version of mpR does not understand")
            }
            let written = result["tags_written"] as? Bool == true
            // The file now holds the scores. Its audio must be the audio that was indexed; if not, keep nothing.
            let stamp = written
                ? try await Task.detached(priority: .utility) { try WrittenFile.verifiedStamp(of: url, revision: revision) }.value
                : nil
            guard let index = assets.firstIndex(where: { $0.id == asset.id && $0.audioRevision == revision }),
                  let slot = assets[index].locations.firstIndex(where: { $0.path == location.path }),
                  var tech = assets[index].tech else { return .done }
            var updated = assets[index]
            if let stamp {
                updated.locations[slot].size = stamp.size
                updated.locations[slot].modified = stamp.modified
                // The plugin replaces the file with a new one (new file ID), so the old bookmark no longer follows it.
                updated.locations[slot].bookmark = try? url.bookmarkData()
            }
            tech.songBenchComputed = Dictionary(uniqueKeysWithValues: tags.map { ("TXXX:" + $0.key, $0.value) })
            updated.tech = tech
            try store.upsert(updated)
            assets[index] = updated
            if !written {
                songBenchError = "\(asset.name): scored, but the scores could not be saved in the file: "
                    + (result["tag_error"] as? String ?? "unknown reason")
            }
        } catch {
            let cancelled = error is CancellationError || (error as? PluginHost.JobFailure)?.isCancelled == true
            if !cancelled, !Task.isCancelled { songBenchError = "\(asset.name): \(error.localizedDescription)" }
        }
        return .done
    }

    // MARK: Analysis

    func analysisStatus(for asset: Asset) -> String {
        if analysisCurrentID == asset.id { return "Analysing" }
        if analysisQueue.contains(asset.id) { return "Queued" }
        if analysisErrors[asset.id] != nil { return "Failed — retry" }
        if !asset.isAvailable { return "Unavailable" }
        if asset.hasPlanningAnalysis { return "Ready" }
        return asset.current == nil ? "Not analysed" : "Update needed"
    }

    /// Explicit user requests also recover embedded scores and retry genuinely absent keys.
    /// Uncertain estimates remain marked until the listener confirms a key.
    func analyzeRequested(ids: Set<Asset.ID>) {
        requestedAnalysisIDs = ids
        let requested = assets.filter { ids.contains($0.id) && $0.isAvailable }
        guard !requested.isEmpty else {
            analysisNotice = "No available recordings selected for analysis."
            return
        }
        analysisNotice = requested.contains { !$0.hasPlanningAnalysis || ($0.tech?.userKey == nil && $0.current?.keyName == nil) }
            ? nil : "Core analysis is up to date. Keys marked ? can be confirmed in the inspector."
        analyzePending(ids: ids, includeMissingKey: true)
        readEmbeddedTags(ids: ids)
        offerMissingComponents(for: ids)
        // An explicit analysis request also reads the sound of these recordings when the pack is there.
        if soundPackReady { embedPending(ids: ids) }
    }

    /// Explicit requests and launch/rescan backfills enqueue unanalysed, incomplete, or missing-metric tracks.
    func analyzePending(ids: Set<Asset.ID>? = nil, includeMissingKey: Bool = false) {
        guard analysisPluginInstalled else { return }
        let missingIDs = idsNeedingAnalysis(in: ids)
        let pending = assets.filter { asset in
            (ids?.contains(asset.id) ?? true) && asset.isAvailable && !analysisQueue.contains(asset.id)
                && (missingIDs.contains(asset.id) || (includeMissingKey && asset.tech?.userKey == nil && asset.current?.keyName == nil))
        }.map(\.id)
        analysisQueue.append(contentsOf: pending)
        guard !analysisQueue.isEmpty else { return }
        if analysisTask != nil {
            analysisTotal += pending.count
            return
        }
        analysisDone = 0; analysisTotal = analysisQueue.count; analysisFailures = []
        analysisRetried.removeAll(); roundFailedIDs.removeAll()
        isAnalysing = true
        analysisTask = Task { [weak self] in
            await self?.runAnalysis()
            self?.finishAnalysis()
        }
    }

    /// Installed and switched on. Without it an analysis request only offers the install.
    var analysisPluginInstalled: Bool { plugins.isActive(Self.analysisPluginID) }
    var analysisPluginInstalling: Bool { if case .installing? = plugins.activity[Self.analysisPluginID] { return true }; return false }

    /// Sends the queue to the plugin ten tracks at a time, then automatically re-probes and retries failed tracks once.
    private func runAnalysis() async {
        plugins.setBatch(Self.analysisPluginID, active: true)
        defer { plugins.setBatch(Self.analysisPluginID, active: false) }
        while !Task.isCancelled {
            while !Task.isCancelled && !analysisQueue.isEmpty {
                var chunk: [(asset: Asset, path: String)] = []
                while chunk.count < Self.analysisChunk, !analysisQueue.isEmpty {
                    let id = analysisQueue.removeFirst()
                    guard let asset = assets.first(where: { $0.id == id }), let path = asset.playablePath else { continue }
                    chunk.append((asset, path))
                }
                guard !chunk.isEmpty else { continue }
                analysisCurrentID = chunk[0].asset.id
                analysisCurrentName = chunk[0].asset.name
                let doneBeforeChunk = analysisDone
                let result = await analyseChunk(chunk, doneBeforeChunk: doneBeforeChunk)
                if Task.isCancelled { break }
                apply(result, chunk: chunk, doneBeforeChunk: doneBeforeChunk)
            }
            let retryIDs = roundFailedIDs.subtracting(analysisRetried)
            roundFailedIDs.removeAll()
            guard !Task.isCancelled, !retryIDs.isEmpty else { break }
            analysisRetried.formUnion(retryIDs)
            let requeued = await reprobeForRetry(retryIDs)
            guard !Task.isCancelled, !requeued.isEmpty else { break }
            analysisTotal += requeued.count
            analysisQueue.append(contentsOf: requeued)
        }
    }

    /// Re-probes tracks that failed in this run so any stale audio revisions are refreshed before the automatic retry pass.
    private func reprobeForRetry(_ ids: Set<Asset.ID>) async -> [Asset.ID] {
        let targets: [(id: Asset.ID, path: String)] = assets.compactMap { a in
            ids.contains(a.id) ? a.playablePath.map { (a.id, $0) } : nil
        }
        guard !targets.isEmpty else { return [] }
        let probed = await Task.detached {
            targets.map { ($0.id, $0.path, try? Indexer.probe(URL(fileURLWithPath: $0.path))) }
        }.value
        var requeued: [Asset.ID] = []
        for (id, path, fresh) in probed {
            guard let index = assets.firstIndex(where: { $0.id == id }) else { continue }
            if let fresh { applyRetryProbe(fresh, at: index, path: path) }
            analysisErrors[id] = nil
            let prefix = "\(assets[index].name): "
            analysisFailures.removeAll { $0.hasPrefix(prefix) }
            if assets[index].isAvailable { requeued.append(id) }
        }
        return requeued
    }

    private func applyRetryProbe(_ fresh: Asset, at index: Int, path: String) {
        var updated = assets[index]
        let oldRevision = updated.audioRevision
        updated.audioRevision = fresh.audioRevision
        updated.duration = fresh.duration
        updated.sampleRate = fresh.sampleRate
        updated.channels = fresh.channels
        if var tech = fresh.tech {
            tech.songBenchComputed = updated.tech?.songBenchComputed
            tech.userKey = updated.tech?.userKey
            tech.userRating = updated.tech?.userRating
            tech.userRatingScale = updated.tech?.userRatingScale
            updated.tech = tech
        }
        if let loc = fresh.locations.first {
            if let slot = updated.locations.firstIndex(where: { $0.path == path }) { updated.locations[slot] = loc }
            else { updated.locations.append(loc) }
        }
        assets[index] = updated
        try? store.upsert(updated)
        if oldRevision != updated.audioRevision { try? store.flagStaleOverrides(asset: updated.id, newRevision: updated.audioRevision) }
    }

    private func analyseChunk(_ chunk: [(asset: Asset, path: String)], doneBeforeChunk: Int) async -> Result<[String: Any], Error> {
        var tracks: [[String: String]] = []
        for item in chunk {
            let url = (try? item.asset.locations.first { $0.path == item.path }?.resolvedURL()) ?? URL(fileURLWithPath: item.path)
            tracks.append(["audio_path": url.path, "audio_rev": item.asset.audioRevision])
        }
        var params: [String: Any] = ["tracks": tracks, "write_tags": tagWritesEnabled]
        if soundPackReady { params["dclap_dir"] = soundPack.directory.path }
        let chunkCount = chunk.count
        do {
            let reply = try await plugins.run(Self.analysisPluginID, "analyse.batch", params: params) { [weak self] _, fraction, message in
                let done = fraction
                Task { @MainActor in
                    guard let self else { return }
                    if !message.isEmpty { self.analysisCurrentName = message }
                    if let done {
                        let inChunk = Int((min(max(done, 0), 1) * Double(chunkCount)).rounded())
                        self.analysisDone = min(self.analysisTotal, doneBeforeChunk + inChunk)
                    }
                }
            }
            return .success(reply)
        } catch {
            return .failure(error)
        }
    }

    /// Commits one chunk. A track the plugin lists in `failures` keeps its previous analysis and shows the message.
    private func apply(_ outcome: Result<[String: Any], Error>, chunk: [(asset: Asset, path: String)], doneBeforeChunk: Int) {
        switch outcome {
        case .failure(let error):
            let cancelled = error is CancellationError || (error as? PluginHost.JobFailure)?.isCancelled == true
            if cancelled { return }
            for item in chunk { fail(item.asset, error.localizedDescription) }
        case .success(let reply):
            guard let decoded = try? AnalysisDecode.batch(reply) else {
                for item in chunk { fail(item.asset, "The analysis plugin returned a result this version of mpR does not understand") }
                analysisDone = min(analysisTotal, doneBeforeChunk + chunk.count)
                return
            }
            var rows: [(id: UUID, revision: String, published: PublishedAnalysis)] = []
            var writtenByPlugin = Set<String>()
            var decodeFailedRevs = Set<String>()
            for track in decoded.tracks {
                guard let item = chunk.first(where: { $0.asset.audioRevision == track.audioRev }) else { continue }
                if track.tagWrite?.written == true {
                    writtenByPlugin.insert(track.audioRev)
                    restamp(asset: item.asset.id, path: item.path)
                }
                guard assets.contains(where: { $0.id == item.asset.id && $0.audioRevision == item.asset.audioRevision }) else {
                    decodeFailedRevs.insert(track.audioRev)
                    continue
                }
                do {
                    var built = try AnalysisDecode.publish(track)
                    built.detailBytes = try? JSONEncoder().encode(built.record.detail)
                    rows.append((item.asset.id, item.asset.audioRevision, built))
                } catch {
                    decodeFailedRevs.insert(track.audioRev)
                    fail(item.asset, error.localizedDescription)
                }
            }
            let publishedRows = publishAnalyzedRows(rows, writtenByPlugin: writtenByPlugin)
            for row in publishedRows {
                guard let index = assets.firstIndex(where: { $0.id == row.id && $0.audioRevision == row.published.measures.revision }) else { continue }
                assets[index].measures = row.published.measures
                analysisErrors[row.id] = nil
            }
            if tagWritesEnabled, !publishedRows.isEmpty {
                refreshPendingTagWrites()
                drainTagWritesAsync()
            }
            for failure in decoded.failures {
                if let asset = chunk.first(where: { $0.asset.audioRevision == failure.rev })?.asset { fail(asset, failure.message) }
            }
            let reported = Set(publishedRows.map(\.revision) + decoded.failures.map(\.rev) + Array(decodeFailedRevs))
            for item in chunk where !reported.contains(item.asset.audioRevision) {
                if assets.contains(where: { $0.id == item.asset.id && $0.audioRevision == item.asset.audioRevision }) {
                    fail(item.asset, "The analysis plugin returned nothing for this recording")
                }
            }
        }
        analysisDone = min(analysisTotal, doneBeforeChunk + chunk.count)
        analysisCurrentName = chunk.last?.asset.name
    }

    /// Publishes an analysis chunk atomically; if one stale/removed track rolls back the batch, retries each row individually
    /// so valid tracks in the same batch are not lost.
    private func publishAnalyzedRows(_ rows: [(id: UUID, revision: String, published: PublishedAnalysis)],
                                     writtenByPlugin: Set<String>) -> [(id: UUID, revision: String, published: PublishedAnalysis)] {
        guard !rows.isEmpty else { return [] }
        do {
            try commitAnalyzedSubset(rows, writtenByPlugin: writtenByPlugin)
            return rows
        } catch {
            guard rows.count > 1 else {
                if let asset = assets.first(where: { $0.id == rows[0].id }) { fail(asset, error.localizedDescription) }
                return []
            }
            var published: [(id: UUID, revision: String, published: PublishedAnalysis)] = []
            for row in rows {
                do {
                    try commitAnalyzedSubset([row], writtenByPlugin: writtenByPlugin)
                    published.append(row)
                } catch {
                    if let asset = assets.first(where: { $0.id == row.id && $0.audioRevision == row.revision }) {
                        fail(asset, error.localizedDescription)
                    }
                }
            }
            return published
        }
    }

    private func commitAnalyzedSubset(_ rows: [(id: UUID, revision: String, published: PublishedAnalysis)],
                                      writtenByPlugin: Set<String>) throws {
        let writeTags = tagWritesEnabled
        try store.db.transaction {
            try store.publishChunk(rows)
            for row in rows {
                try store.recordAnalysisFailure(asset: row.id, revision: row.published.measures.revision, reason: nil)
                if writeTags, !writtenByPlugin.contains(row.revision),
                   let asset = assets.first(where: { $0.id == row.id && $0.audioRevision == row.published.measures.revision }) {
                    let paths = asset.locations
                        .filter { $0.available && WrittenFile.keepsRevisionThroughTagWrite(URL(fileURLWithPath: $0.path)) }
                        .map(\.path)
                    if !paths.isEmpty {
                        try tagService.enqueue(asset: row.id, revision: row.published.measures.revision, locations: paths,
                                               fields: TagService.fields(for: row.published.measures, tags: row.published.tags))
                    }
                }
            }
        }
    }

    private func fail(_ asset: Asset, _ reason: String) {
        roundFailedIDs.insert(asset.id)
        if analysisRetried.contains(asset.id) { sessionFailedAutoIDs.insert(asset.id) }
        analysisErrors[asset.id] = reason
        analysisFailures.append("\(asset.name): \(reason)")
        try? store.recordAnalysisFailure(asset: asset.id, revision: asset.audioRevision, reason: reason)
    }

    func cancelAnalysis() {
        analysisQueue.removeAll()
        soundIDsAfterAnalysis = nil
        analysisTask?.cancel()
    }

    private func finishAnalysis() {
        isAnalysing = false; analysisTask = nil
        refreshPendingEmbeddings()
        analysisCurrentID = nil; analysisCurrentName = nil
        scoreMissingSongBench(ids: [])
        if planInstallAfterAnalysis {
            planInstallAfterAnalysis = false
            let djID = plugins.pluginID(providing: "dj.interpret") ?? Self.planPluginID
            if !plugins.isCapabilityActive("dj.interpret") { installPlugin(djID) }
        }
        if let ids = soundIDsAfterAnalysis { soundIDsAfterAnalysis = nil; embedPending(ids: ids) }
    }

    // MARK: Unified First-Use Plugin Onboarding & Install

    /// Shown when a user adds a library and `analyzeR` is not yet installed.
    /// Explains benefits, what will download, and chains: install analyzeR -> analyse library (DB + file) -> install planR.
    func offerLibraryOnboarding(for ids: Set<Asset.ID>) {
        guard pluginSetupPrompt == nil, !analysisPluginInstalled, !analysisPluginInstalling,
              !declinedPluginIDs.contains(Self.analysisPluginID) else { return }
        let djPluginName = plugins.activeSetBuilderPluginName
        let djID = plugins.pluginID(providing: "dj.interpret") ?? Self.planPluginID
        var offered = [Self.analysisPluginID]
        if !plugins.isCapabilityActive("dj.interpret"), plugins.bundled.contains(where: { $0.id == djID }) {
            offered.append(djID)
        }
        guard plugins.bundled.contains(where: { $0.id == Self.analysisPluginID }) else { return }
        pluginSetupPrompt = PluginSetupPrompt(
            icon: "waveform.badge.magnifyingglass",
            headline: "Enable AI Analysis & \(djPluginName)?",
            subtitle: "mpR works as a fast local media player right now. Installing analyzeR measures your newly added music offline and saves metadata to both the database and your audio files — then sets up \(djPluginName) for automatic DJ sets.",
            benefits: [
                "Measures tempo, beat grids, musical key, loudness, vocals, mood, style and sound similarity offline.",
                "Saves portable analysis tags back to your audio files without changing audio payloads.",
                "Unlocks \(djPluginName), the local AI DJ for timed, beatmatched sets from plain-language prompts."
            ],
            pluginIDs: offered,
            defaultSelected: Set(offered),
            confirmLabel: "Accept licences & download",
            analyseAfterIDs: ids,
            scoreAfterIDs: [],
            onReady: nil
        )
    }

    func promptPlanR(onReady: (@MainActor () -> Void)? = nil) {
        let djID = plugins.pluginID(providing: "dj.interpret") ?? Self.planPluginID
        guard pluginSetupPrompt == nil, !plugins.isCapabilityActive("dj.interpret"),
              plugins.bundled.contains(where: { $0.id == djID }) else { return }
        let djPluginName = plugins.activeSetBuilderPluginName
        pluginSetupPrompt = PluginSetupPrompt(
            icon: "sparkles",
            headline: "Download \(djPluginName)?",
            subtitle: "\(djPluginName) is mpR's local AI DJ on Apple Silicon, turning plain-language descriptions into structured DJ set cues — completely offline.",
            benefits: [
                "Reads styles, moods, energy arcs, vocal preferences and clock deadlines from plain text.",
                "Runs 100% offline on Apple MLX and never uploads your library.",
                "Names your DJ after whichever local LLM is configured."
            ],
            pluginIDs: [djID],
            defaultSelected: [djID],
            confirmLabel: "Accept licence & download",
            analyseAfterIDs: [],
            scoreAfterIDs: [],
            onReady: onReady,
            startedIDs: installingIDs(among: [djID])
        )
    }

    func promptStreamR(onReady: (@MainActor () -> Void)? = nil) {
        guard pluginSetupPrompt == nil, !plugins.isActive(Self.streamPluginID),
              plugins.bundled.contains(where: { $0.id == Self.streamPluginID }) else { return }
        pluginSetupPrompt = PluginSetupPrompt(
            icon: "airplayaudio",
            headline: "Enable streamR Network Casting?",
            subtitle: "streamR discovers AirPlay, DLNA/UPnP, HEOS and Google Cast receivers on your local network and streams the live mix to them.",
            benefits: [
                "No model weights required — installs a lightweight Python environment only.",
                "Starts lazily only when you open Cast and stops cleanly when mpR quits."
            ],
            pluginIDs: [Self.streamPluginID],
            defaultSelected: [Self.streamPluginID],
            confirmLabel: "Accept licence & install",
            analyseAfterIDs: [],
            scoreAfterIDs: [],
            onReady: onReady,
            startedIDs: installingIDs(among: [Self.streamPluginID])
        )
    }

    func promptPedalboard(onReady: (@MainActor () -> Void)? = nil) {
        guard pluginSetupPrompt == nil, !plugins.isActive(Self.pedalboardPluginID),
              plugins.bundled.contains(where: { $0.id == Self.pedalboardPluginID }) else { return }
        pluginSetupPrompt = PluginSetupPrompt(
            icon: "slider.horizontal.3",
            headline: "Enable Spotify Pedalboard (VST3)?",
            subtitle: "Pedalboard hosts and inspects VST3 and Audio Unit plug-ins out-of-process over JSON-RPC 2.0, including VST3 plug-ins without an Audio Unit twin.",
            benefits: [
                "Inspects parameters of any installed .vst3 or .component plug-in.",
                "Processes audio files through VST3 plugins or built-in studio DSP chains."
            ],
            pluginIDs: [Self.pedalboardPluginID],
            defaultSelected: [Self.pedalboardPluginID],
            confirmLabel: "Accept licence & install",
            analyseAfterIDs: [],
            scoreAfterIDs: [],
            onReady: onReady,
            startedIDs: installingIDs(among: [Self.pedalboardPluginID])
        )
    }

    func promptSongBench(ids: Set<Asset.ID>) {
        guard pluginSetupPrompt == nil, !songBenchInstalled,
              plugins.bundled.contains(where: { $0.id == Self.songBenchID }) else { return }
        pluginSetupPrompt = PluginSetupPrompt(
            icon: "star.leadinghalf.filled",
            headline: "Download SongBench Quality Scorer?",
            subtitle: "SongBench scores MP3 files from 1 to 10 on melody, arrangement, mixing and structure and saves SB_* tags into each MP3 file.",
            benefits: [
                "Scores MP3 recordings offline using MuQ + SongBench.",
                "Non-MP3 files are left untouched so audio fingerprints never change."
            ],
            pluginIDs: [Self.songBenchID],
            defaultSelected: [Self.songBenchID],
            confirmLabel: "Accept licence & download",
            analyseAfterIDs: [],
            scoreAfterIDs: ids,
            onReady: nil,
            startedIDs: installingIDs(among: [Self.songBenchID])
        )
    }

    private func installingIDs(among ids: [String]) -> [String] {
        ids.filter {
            if case .installing? = plugins.activity[$0] { return true }
            return false
        }
    }

    func dismissPluginSetupPrompt() {
        pluginSetupPrompt = nil
    }

    func cancelPluginSetup(_ prompt: PluginSetupPrompt) {
        for id in prompt.startedIDs {
            if id == Self.songBenchID { cancelSongBench() } else { plugins.cancelInstall(id) }
        }
        if pluginSetupPrompt?.id == prompt.id { pluginSetupPrompt = nil }
    }

    func declinePlugins(_ ids: [String]) {
        declinedPluginIDs.formUnion(ids)
        pluginSetupPrompt = nil
    }

    func confirmPlugins(_ selected: [String], declined: [String], prompt: PluginSetupPrompt) {
        declinedPluginIDs.formUnion(declined)
        let djID = plugins.pluginID(providing: "dj.interpret") ?? Self.planPluginID
        let wantsAnalyzer = selected.contains(Self.analysisPluginID)
        let wantsPlanR = selected.contains(djID)
        let immediateIDs = (wantsAnalyzer && wantsPlanR) ? [Self.analysisPluginID] : selected
        if pluginSetupPrompt?.id == prompt.id { pluginSetupPrompt?.startedIDs = immediateIDs }
        for id in selected {
            if id == Self.analysisPluginID {
                installPlugin(id, thenAnalyse: prompt.analyseAfterIDs, thenInstallPlanR: wantsPlanR, onReady: prompt.onReady)
            } else if id == djID && wantsAnalyzer {
                // Handled automatically once analyzeR finishes analysing the newly added library.
                continue
            } else if id == Self.songBenchID {
                installSongBench(ids: prompt.scoreAfterIDs, thenScore: !prompt.scoreAfterIDs.isEmpty)
            } else {
                installPlugin(id, onReady: prompt.onReady)
            }
        }
    }

    private func finishPromptIfComplete() {
        guard let prompt = pluginSetupPrompt, !prompt.startedIDs.isEmpty else { return }
        let anyInstalling = prompt.startedIDs.contains {
            if case .installing? = plugins.activity[$0] { return true }
            return false
        }
        guard !anyInstalling else { return }
        let allActive = prompt.startedIDs.allSatisfy { id in
            id == Self.songBenchID ? songBenchInstalled : plugins.isActive(id)
        }
        if allActive { pluginSetupPrompt = nil }
    }

    func installPlugin(_ id: String, thenAnalyse ids: Set<Asset.ID> = [], thenInstallPlanR: Bool = false,
                       onReady: (@MainActor () -> Void)? = nil) {
        if case .installing? = plugins.activity[id] { return }
        guard let manifest = plugins.bundled.first(where: { $0.id == id }) else {
            analysisNotice = "This build does not include the \(id) plugin."
            return
        }
        let importURL = legacyImportDirectory(for: id)
        let install = plugins.install(manifest, importFrom: importURL)
        Task { [weak self] in
            await install.value
            guard let self else { return }
            if self.plugins.isActive(id) {
                self.refreshPendingEmbeddings()
                if id == Self.analysisPluginID {
                    if thenInstallPlanR { self.planInstallAfterAnalysis = true }
                    if !ids.isEmpty {
                        self.analyzePending(ids: ids)
                    } else if thenInstallPlanR && !self.plugins.isCapabilityActive("dj.interpret") {
                        self.planInstallAfterAnalysis = false
                        let djID = self.plugins.pluginID(providing: "dj.interpret") ?? Self.planPluginID
                        self.installPlugin(djID)
                    }
                }
                self.finishPromptIfComplete()
                onReady?()
            }
        }
    }

    private func legacyImportDirectory(for id: String) -> URL? {
        let fm = FileManager.default
        let supportParent = directory.deletingLastPathComponent()
        let backups = ((try? fm.contentsOfDirectory(at: supportParent, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("mpR.backup-") }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        let bases = [directory] + backups
        let relativePaths: [String]
        let extraAbsolute: [URL]
        switch id {
        case Self.analysisPluginID:
            relativePaths = ["plugins/analyzer/data", "plugins/mpr-analysis/data", "models/essentia", "models/dclap"]
            extraAbsolute = []
        case Self.planPluginID:
            relativePaths = ["plugins/planr/data/model", "plugins/aidj/data/model", "models/interpreter-spark-1.7b"]
            extraAbsolute = [URL(fileURLWithPath: "/Applications/mpR.app/Contents/Resources/runtime/models/interpreter-spark-1.7b")]
        case Self.songBenchID:
            relativePaths = ["songbench/artifact", "plugins/songbench/data"]
            extraAbsolute = []
        default:
            return nil
        }
        let candidates = bases.flatMap { base in relativePaths.map { base.appendingPathComponent($0, isDirectory: true) } } + extraAbsolute
        return candidates.first { fm.fileExists(atPath: $0.path) }
    }

    // MARK: Component downloads (legacy compatibility + unified trigger)

    func offerMissingComponents(for ids: Set<Asset.ID>) {
        if !analysisPluginInstalled && !analysisPluginInstalling && !declinedPluginIDs.contains(Self.analysisPluginID)
            && plugins.bundled.contains(where: { $0.id == Self.analysisPluginID }) {
            offerLibraryOnboarding(for: ids)
            return
        }
        let requested = assets.filter { ids.contains($0.id) && $0.isAvailable }
        let scorable = requested.contains { asset in
            asset.songBenchScore == nil && (asset.locations.first(where: \.available).map {
                WrittenFile.keepsRevisionThroughTagWrite(URL(fileURLWithPath: $0.path))
            } ?? false)
        }
        let needed = ComponentPlan.needed(soundPackInstalled: soundSearchAvailable || soundPackReady || soundPackInstalling,
                                          songBenchInstalled: songBenchInstalled || songBenchInstalling,
                                          analysisInstalled: analysisPluginInstalled || analysisPluginInstalling,
                                          mp3ScoresMissing: scorable, declined: declinedComponents)
        guard !needed.isEmpty, componentPrompt == nil else { return }
        componentPrompt = ComponentPrompt(components: needed, ids: Set(requested.map(\.id)))
    }

    func approve(_ components: [Component], for ids: Set<Asset.ID>) {
        componentPrompt = nil
        for component in components {
            switch component {
            case .soundPack: installSoundPack(readingSoundOf: ids)
            case .songBench: installSongBench(ids: ids, thenScore: true)
            case .analysisPlugin: installAnalysisPlugin(thenAnalyse: ids)
            }
        }
    }

    func decline(_ components: [Component]) {
        declinedComponents.formUnion(components)
        componentPrompt = nil
    }

    func installSoundPack(readingSoundOf ids: Set<Asset.ID> = []) {
        let pack = soundPack, transport = packTransport
        guard soundPackTask == nil, !pack.isInstalled else { soundPackReady = pack.isInstalled; return }
        soundPackError = nil; soundPackDone = 0; soundPackTotal = pack.downloadBytes
        soundPackTask = Task { [weak self] in
            weak let weakSelf = self
            do {
                try await ModelPackInstaller.install(pack, transport: transport) { done, total in
                    Task { @MainActor in
                        guard let owner = weakSelf, owner.soundPackTask != nil else { return }
                        owner.soundPackDone = max(owner.soundPackDone, done)
                        owner.soundPackTotal = total
                    }
                }
                self?.soundPackReady = pack.isInstalled
                self?.refreshPendingEmbeddings()
                if !ids.isEmpty { self?.embedPending(ids: ids) }
            } catch {
                if !Task.isCancelled { self?.soundPackError = error.localizedDescription }
            }
            self?.soundPackTask = nil
        }
    }

    func cancelSoundPackInstall() { soundPackTask?.cancel() }

    func installAnalysisPlugin(thenAnalyse ids: Set<Asset.ID> = []) {
        installPlugin(Self.analysisPluginID, thenAnalyse: ids)
    }

    // MARK: Sound similarity (powered by analyzeR's DCLAP audio + embed.text)

    /// True when `analyzeR` is installed and active (provides both `analyse.batch` DCLAP audio and `embed.text`).
    var soundSearchAvailable: Bool { plugins.isCapabilityActive("embed.text") }

    private func revisionsMissingEmbedding(ids: Set<Asset.ID>? = nil) -> [(revision: String, path: String)] {
        let done = store.embeddedRevisions(model: SoundEmbedding.currentModel, preprocessing: SoundEmbedding.currentPreprocessing)
        var seen = Set<String>()
        var missing: [(revision: String, path: String)] = []
        for asset in assets where asset.isAvailable && (ids?.contains(asset.id) ?? true) && !done.contains(asset.audioRevision) {
            if let path = asset.playablePath, seen.insert(asset.audioRevision).inserted { missing.append((asset.audioRevision, path)) }
        }
        return missing
    }

    private(set) var pendingEmbeddings = 0

    func refreshPendingEmbeddings() {
        pendingEmbeddings = soundSearchAvailable ? revisionsMissingEmbedding().count : 0
    }

    /// Re-runs `analyzeR` for tracks missing DCLAP embeddings (DCLAP runs inside `analyse.batch`).
    func embedPending(ids: Set<Asset.ID>? = nil) {
        guard soundSearchAvailable else { return }
        if isAnalysing { soundIDsAfterAnalysis = (soundIDsAfterAnalysis ?? []).union(ids ?? Set(assets.map(\.id))); return }
        let missing = Set(revisionsMissingEmbedding(ids: ids).map(\.revision))
        let targetIDs = Set(assets.filter { missing.contains($0.audioRevision) }.map(\.id))
        guard !targetIDs.isEmpty else { return }
        analyzePending(ids: targetIDs)
    }

    func cancelEmbedding() {
        cancelAnalysis()
    }

    /// Scores for planning via `analyzeR`'s `embed.text` JSON-RPC 2.0 capability.
    func soundScoresAsync(tracks: [PlanningTrack], queries: [String]) async throws -> [String: [Double?]] {
        guard let plugin = plugins.plugin(providing: "embed.text") else {
            throw SoundScorer.Failure(errorDescription: "analyzeR is not installed")
        }
        let store = self.store
        let plugins = self.plugins
        return try await SoundScorer.scores(
            tracks: tracks,
            queries: queries,
            embeddingFor: { rev in
                store.embedding(revision: rev, model: SoundEmbedding.currentModel, preprocessing: SoundEmbedding.currentPreprocessing)
            },
            embedTexts: { missing in
                let reply = try await plugins.run(plugin.id, "embed.text", params: ["texts": missing])
                guard let model = reply["model"] as? String,
                      let dims = reply["dimensions"] as? Int,
                      let b64 = reply["vectors"] as? String,
                      let rows = SoundEmbedding.rows(base64: b64, dimensions: dims) else {
                    throw SoundScorer.Failure(errorDescription: "analyzeR returned an unreadable text embedding reply")
                }
                return (model: model, vectors: rows)
            }
        )
    }

    /// Listener corrections are indexed against the current audio revision, never an inferred tag.
    func setUserKey(_ key: UserKey?, for id: Asset.ID) {
        guard let i = assets.firstIndex(where: { $0.id == id }), var tech = assets[i].tech else { return }
        guard key == nil || key?.camelot != nil else { return }
        var updated = assets[i]
        tech.userKey = key
        updated.tech = tech
        do {
            try store.upsert(updated)
            assets[i] = updated
        } catch {
            storeError = "Could not save key: \(error.localizedDescription)"
        }
    }
    /// The listener's rating belongs to the indexed audio revision, not the SongBench model score. A number from 0.0 to 10.0 in
    /// steps of 0.1, or nil to clear it. For an MP3 the rating is also queued as a POPM frame in the file, in the same transaction as
    /// the database change, so the two cannot disagree after a crash. Every MP3 location is queued, available or not: a write to an
    /// offline or read-only file stays `blocked` with its reason and `retryTagWrites` sends it when the file is back.
    @discardableResult func setUserRating(_ score: Double?, assetID: Asset.ID, revision: String) -> Bool {
        let tenths = Tech.ratingTenths(score)
        if score != nil, tenths == nil { return false }               // not 0 to 10 in steps of 0.1
        guard let i = assets.firstIndex(where: { $0.id == assetID && $0.audioRevision == revision }),
              var tech = assets[i].tech else { return false }
        let stored = tenths.map { Double($0) / 10 }                    // 5.4 is kept as exactly 54 / 10
        if tech.userRating == stored && tech.userRatingScale == (stored == nil ? nil : Tech.ratingScale) { return true }   // unchanged: write nothing
        var updated = assets[i]
        tech.userRating = stored
        tech.userRatingScale = stored == nil ? nil : Tech.ratingScale
        updated.tech = tech
        let mp3Paths = updated.locations.filter { WrittenFile.keepsRevisionThroughTagWrite(URL(fileURLWithPath: $0.path)) }.map(\.path)
        do {
            try store.db.transaction {
                try store.upsert(updated)
                try tagService.enqueueRating(asset: assetID, revision: revision, locations: mp3Paths, score: stored)
            }
            assets[i] = updated
            if !mp3Paths.isEmpty { drainTagWritesAsync() }
            return true
        } catch {
            storeError = "Could not save rating: \(error.localizedDescription)"
            return false
        }
    }

    /// Why the last `setField` was refused, for the table to show. nil after a success.
    private(set) var fieldEditError: String?

    /// Sets one editable field of one recording from a double-click in the Library: Title, Artist, Album, Genre, Year, Track,
    /// Comment, or Score. Only these standard fields are editable; analysis fields are refused. The text is checked first
    /// (`ColumnValues.check`), then the library's copy and the queued file write are saved in one transaction, like the rating:
    /// a locked or offline file keeps its write waiting and `retryTagWrites` sends it. Empty text removes the field.
    /// Returns false, with `fieldEditError` set, when the edit is not allowed or could not be saved.
    @discardableResult func setField(_ key: String, to raw: String, assetID: Asset.ID, revision: String) -> Bool {
        fieldEditError = nil
        if let current = assets.first(where: { $0.id == assetID }), let reason = ColumnValues.editBlocker(current, key) { fieldEditError = reason; return false }
        guard ColumnValues.editable.contains(key) else { fieldEditError = "\(ColumnValues.label(key)) is measured, not tagged, so it cannot be edited."; return false }
        let value: String
        switch ColumnValues.check(key, raw) {
        case .value(let text): value = text
        case .failure(let reason): fieldEditError = reason; return false
        }
        if key == "rating" {
            let ok = setUserRating(value.isEmpty ? nil : Double(value), assetID: assetID, revision: revision)
            if !ok { fieldEditError = "Could not save the score." }
            return ok
        }
        guard let i = assets.firstIndex(where: { $0.id == assetID && $0.audioRevision == revision }),
              var tech = assets[i].tech else { fieldEditError = "That recording changed; try again."; return false }
        if ColumnValues.editText(assets[i], key) == value { return true }          // unchanged: write nothing
        var updated = assets[i]
        tech.tags = ColumnValues.tags(afterSetting: key, to: value, in: tech.tags)
        updated.tech = tech
        let mp3Paths = updated.locations.filter { WrittenFile.keepsRevisionThroughTagWrite(URL(fileURLWithPath: $0.path)) }.map(\.path)
        do {
            try store.db.transaction {
                try store.upsert(updated)
                try tagService.enqueueFrame(asset: assetID, revision: revision, locations: mp3Paths, field: key, text: value)
            }
            assets[i] = updated
            if !mp3Paths.isEmpty { drainTagWritesAsync() }
            return true
        } catch {
            fieldEditError = "Could not save \(ColumnValues.label(key).lowercased()): \(error.localizedDescription)"
            return false
        }
    }

    /// What a multi-row edit did: how many recordings took the value, and why the others did not (a WAV's title, say).
    struct BulkEditResult: Equatable {
        var saved = 0
        var skipped: [String: Int] = [:]      // reason -> how many recordings
        var failure: String?                  // the first reason that stopped an edit for every recording (a bad value)
    }

    /// Applies one edit to several recordings. The value is checked once, before anything changes, so a bad value changes nothing.
    /// A recording that cannot take the edit (not an MP3, or changed since) is skipped with its reason; the others are saved, each
    /// with its own queued file write, exactly as a single edit is.
    @discardableResult func setField(_ key: String, to raw: String, assetIDs: [Asset.ID]) -> BulkEditResult {
        var result = BulkEditResult()
        if case .failure(let reason) = ColumnValues.check(key, raw) { result.failure = reason; fieldEditError = reason; return result }
        for id in assetIDs {
            guard let asset = assets.first(where: { $0.id == id }) else { result.skipped["That recording is no longer in the library.", default: 0] += 1; continue }
            if setField(key, to: raw, assetID: id, revision: asset.audioRevision) { result.saved += 1 }
            else { result.skipped[fieldEditError ?? "Not saved.", default: 0] += 1 }
        }
        fieldEditError = result.saved == 0 ? result.skipped.keys.sorted().first : nil
        return result
    }

    /// Dense data (beats, downbeats, sections, cues, series, passage vectors) for one asset.
    func detail(for asset: Asset) -> AnalysisDetail? {
        store.analysisDetail(revision: asset.audioRevision).flatMap { try? JSONDecoder().decode(AnalysisDetail.self, from: $0) }
    }

    /// Blocked or pending tag writes, cached so SwiftUI redraws never query SQLite on `@MainActor`.
    private(set) var pendingTagWrites = 0
    private(set) var pendingTagWriteReason = ""
    func refreshPendingTagWrites() {
        let svc = tagService
        Task.detached(priority: .utility) { await self.publishTagWriteState(using: svc) }
    }
    private func drainTagWritesAsync() {
        let svc = tagService
        Task.detached(priority: .utility) {
            _ = svc.drain()
            await self.publishTagWriteState(using: svc)
        }
    }
    nonisolated private func publishTagWriteState(using svc: TagService) async {
        _ = svc.pruneUnsupported()
        let waiting = (try? svc.rows([.pending, .blocked])) ?? []
        let reasons = Array(Set(waiting.compactMap(\.reason).filter { !$0.isEmpty })).sorted().joined(separator: "\n")
        await MainActor.run {
            self.pendingTagWrites = waiting.count
            self.pendingTagWriteReason = reasons
        }
    }
    func retryTagWrites() {
        let svc = tagService
        Task.detached {
            _ = svc.retryBlocked()
            await MainActor.run { self.refreshPendingTagWrites() }
        }
    }
    func clearTagWrites() {
        let svc = tagService
        Task.detached {
            svc.clearWaiting()
            await MainActor.run { self.refreshPendingTagWrites() }
        }
    }

    /// Checks whether files still exist off the main actor, and follows bookmarks to files that moved.
    func refreshAvailabilityAsync(ids: Set<Asset.ID>? = nil) async {
        let targets: [(id: Asset.ID, locations: [Location])] = assets.compactMap { a in
            guard ids?.contains(a.id) ?? true else { return nil }
            return (a.id, a.locations)
        }
        guard !targets.isEmpty else { return }
        let updated = await Task.detached(priority: .utility) {
            targets.map { item -> (Asset.ID, [Location]) in
                let checked = item.locations.map { loc -> Location in
                    var copy = loc
                    if FileManager.default.fileExists(atPath: copy.path) { copy.available = true }
                    else if let moved = Indexer.resolve(copy) { copy.path = moved; copy.available = true }
                    else { copy.available = false }
                    return copy
                }
                return (item.id, checked)
            }
        }.value
        var touchedIDs = Set<Asset.ID>()
        for (id, locs) in updated {
            if let idx = assetIndex[id], assets.indices.contains(idx), assets[idx].locations != locs {
                assets[idx].locations = locs
                touchedIDs.insert(id)
            }
        }
        if !touchedIDs.isEmpty {
            let dirtyAssets = touchedIDs.compactMap { asset(for: $0) }
            try? await Task.detached(priority: .utility) { [store = self.store] in
                try store.saveDirty(assets: dirtyAssets, libraries: [])
            }.value
        }
    }

    /// Removes recordings from the library and remembers them, so rescanning or re-adding the same folder does not bring
    /// them back. Files on disk are never touched. `restoreRemoved()` forgets the list.
    func remove(_ ids: Set<Asset.ID>) {
        let gone = assets.filter { ids.contains($0.id) }
        try? store.ignore(paths: gone.flatMap { $0.locations.map(\.path) }, revisions: gone.map(\.audioRevision))
        removedCount = store.ignoredCount()
        assets.removeAll { ids.contains($0.id) }
        for i in libraries.indices { libraries[i].assetIDs.subtract(ids) }
        try? store.deleteAssets(Array(ids))
    }

    // MARK: Cull to the Trash (planning and sweeping live in Trash.swift)

    typealias TrashResult = Trash.Result
    nonisolated static func takeStem(_ url: URL) -> String { Trash.takeStem(url) }

    /// Every file that `moveToTrash` would move, in order. See `Trash.plan`.
    func trashPlan(_ ids: Set<Asset.ID>, siblings: Bool) -> [URL] { Trash.plan(assets: assets, ids: ids, siblings: siblings) }

    /// Moves the files to the Trash (recoverable in Finder) and drops recordings whose every location went.
    /// Unlike `remove`, nothing is added to the ignore list, so a file put back from the Trash returns on the
    /// next rescan. A recording keeps any location that failed. One result per file.
    @discardableResult
    func moveToTrash(_ ids: Set<Asset.ID>, siblings: Bool = false, planned: [URL]? = nil,
                     trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) -> [TrashResult] {
        let stored = Trash.storedPaths(of: assets)
        var results: [TrashResult] = [], gone = Set<String>()
        for u in planned ?? trashPlan(ids, siblings: siblings) {
            do {
                try trash(u)
                gone.insert(Trash.canon(u.path)); gone.formUnion(stored[Trash.canon(u.path)] ?? [])
                results.append(.init(path: u.path, error: nil))
            } catch { results.append(.init(path: u.path, error: error.localizedDescription)) }
        }
        let dropped = Trash.sweep(assets: &assets, gone: gone)
        for i in libraries.indices { libraries[i].assetIDs.subtract(dropped) }
        try? store.deleteAssets(dropped)
        save()
        return results
    }

    /// Writes the current in-memory state of the touched assets and libraries in one transaction.
    private func save() {
        do {
            try store.db.transaction {
                for a in assets { try store.upsert(a) }
                for (i, l) in libraries.enumerated() { try store.upsert(l, sort: i) }
            }
        } catch { storeError = error.localizedDescription }
    }
}
