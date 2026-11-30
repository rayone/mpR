import SwiftUI

/// Every fact the library holds about the selected recording, grouped, selectable, and never truncated.
struct InspectorView: View {
    let assets: [Asset]
    let session: SessionModel
    let library: LibraryStore
    @Environment(\.palette) private var p
    @State private var selectedPath: String?
    @State private var locating = false
    @State private var locationError: String?
    @State private var similarFor: Asset.ID?
    @State private var similarFound: [SoundScorer.SimilarRecording] = []
    @State private var similarLoading = false
    @State private var loadedDetail: AnalysisDetail?
    @State private var loadedTags: [AssetTag] = []
    @State private var artwork: CoverArt.ArtworkInfo?

    private var selectionKey: String {
        guard let a = assets.first, assets.count == 1 else { return "none" }
        let loc = selectedLocation(a)
        let mod = loc?.modified.timeIntervalSince1970 ?? 0
        return "\(a.id.uuidString)-\(a.audioRevision)-\(a.measures?.version ?? 0)-\(loc?.path ?? "")-\(mod)"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if assets.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("No selection").font(.system(size: 14, weight: .semibold))
                        Text("Select a recording to see its cover art, format, timing, loudness, key, identity and tags.")
                            .font(.system(size: 12)).foregroundStyle(p.muted)
                    }
                } else if assets.count > 1 {
                    summary
                } else if let a = assets.first {
                    detail(a)
                }
            }
            .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(p.panel)
        .onChange(of: assets.first?.id) { _, _ in clearSelectionState() }
        .task(id: selectionKey) { await reloadSelectionDetails() }
        .fileImporter(isPresented: $locating, allowedContentTypes: [.audio]) { handleRelocate($0) }
    }

    private func clearSelectionState() {
        selectedPath = nil; locationError = nil
        similarFor = nil; similarFound = []; similarLoading = false
        artwork = nil
    }

    private func reloadSelectionDetails() async {
        guard let a = assets.first, assets.count == 1 else {
            loadedDetail = nil; loadedTags = []; artwork = nil; return
        }
        let store = library.store, rev = a.audioRevision, hasDetail = a.isAnalysed
        let artURL = selectedLocation(a).flatMap { try? $0.resolvedURL() }
        async let dt = Task.detached(priority: .userInitiated) { () -> (AnalysisDetail?, [AssetTag]) in
            let d = hasDetail ? store.analysisDetail(revision: rev).flatMap { try? JSONDecoder().decode(AnalysisDetail.self, from: $0) } : nil
            return (d, store.tags(revision: rev))
        }.value
        async let art: CoverArt.ArtworkInfo? = {
            guard let artURL else { return nil }
            return await CoverArt.inspect(url: artURL)
        }()
        let (result, loadedArt) = await (dt, art)
        guard !Task.isCancelled else { return }
        loadedDetail = result.0; loadedTags = result.1; artwork = loadedArt
    }

    private func handleRelocate(_ result: Result<URL, Error>) {
        guard let asset = assets.first, let location = selectedLocation(asset) else { return }
        if case .success(let url) = result {
            Task {
                do {
                    try await library.relink(assetID: asset.id, path: location.path, to: url)
                    selectedPath = url.path; locationError = nil
                } catch { locationError = error.localizedDescription }
            }
        }
    }

    private var summary: some View {
        group("\(assets.count) selected", [
            ("Total length", formatTime(assets.reduce(0) { $0 + $1.duration })),
            ("Total size", formatBytes(assets.reduce(0) { $0 + $1.sizeBytes })),
            ("Codecs", Set(assets.map(\.codec)).sorted().joined(separator: ", ")),
            ("Rates", Set(assets.map { Int($0.sampleRate) }).sorted().map { formatRate(Double($0)) }.joined(separator: ", "))])
    }

    private func f(_ v: Double?, _ fmt: String, _ unit: String = "") -> String { v.map { String(format: fmt, $0) + unit } ?? "–" }

    @ViewBuilder private func detail(_ a: Asset) -> some View {
        headerSection(a)
        artworkSection
        fileAndFormatGroups(a)
        analysisGroups(a)
        structureAndTagsGroups(a)
        identityAndLocationGroups(a)
    }

    @ViewBuilder private func headerSection(_ a: Asset) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(a.name).font(.system(size: 15, weight: .semibold)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            let location = selectedLocation(a)
            if library.analysisStatus(for: a) != "Ready" { Text(library.analysisStatus(for: a)).font(.system(size: 12, weight: .semibold)) }
            if let message = library.analysisErrors[a.id] { Text(message).font(.caption).foregroundStyle(p.warning).textSelection(.enabled) }
            if !a.hasPlanningAnalysis {
                Text(a.current == nil ? "No measurements have been saved for this recording." : "Earlier measurements are shown. Update analysis to add passage and beat data.")
                    .font(.caption).foregroundStyle(p.secondary)
            }
            Button(a.hasPlanningAnalysis ? "Re-analyse recording" : "Analyse recording") {
                library.analyzeRequested(ids: [a.id])
            }.buttonStyle(.flat).disabled(!library.runtimeAvailable || library.analysisCurrentID == a.id)
            if a.locations.count > 1 {
                MenuButton(label: location.map { URL(fileURLWithPath: $0.path).deletingLastPathComponent().lastPathComponent } ?? "Location", icon: "folder") {
                    ForEach(a.locations, id: \.path) { l in MenuItem(title: l.path, checked: l.path == location?.path) { selectedPath = l.path } }
                }
            }
            if let location {
                Text("File to open").font(.caption).foregroundStyle(p.secondary)
                Text(location.path).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                IconButton(system: "folder.badge.questionmark", size: 13, help: "Locate this file") { locating = true }
            }
            HStack(spacing: 8) {
                Button { session.audition(a, location: location) } label: { Label("Play", systemImage: "play.fill") }
                    .buttonStyle(.flatProminent).disabled(location?.available != true || !a.hasPlanningAnalysis)
                if a.hasPlanningAnalysis, let d = loadedDetail, let cue = d.entryCues?.max(by: { $0.score < $1.score }) {
                    Button { session.audition(a, from: Double(cue.frame) / a.sampleRate, location: location) } label: {
                        Label("Best entry", systemImage: "arrow.right.to.line")
                    }.buttonStyle(.flat).disabled(location?.available != true)
                }
            }
            if let message = locationError ?? session.error { Text(message).font(.caption).foregroundStyle(p.error).textSelection(.enabled) }
            if session.nowPlaying == a.name, let path = session.playingPath {
                Text("Opened: \(path)").font(.caption).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            similarSection(a)
            if a.isAnalysed, let d = loadedDetail { EnergyChart(values: d.series.energy, sections: d.sections ?? [], sampleRate: a.sampleRate).frame(height: 64) }
        }
    }

    @ViewBuilder private var artworkSection: some View {
        if let art = artwork {
            VStack(alignment: .leading, spacing: 8) {
                SectionLabel("Cover art")
                HStack(alignment: .center, spacing: 12) {
                    Image(decorative: art.image, scale: 1)
                        .resizable().scaledToFill()
                        .frame(width: 96, height: 96)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(p.hairline, lineWidth: 1))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(art.width) × \(art.height) px").font(.system(size: 12, weight: .semibold).monospacedDigit())
                        Text("\(art.format) · \(formatBytes(Int64(art.bytes)))").font(.system(size: 11.5)).foregroundStyle(p.secondary)
                    }.textSelection(.enabled)
                }
            }
        } else {
            group("Cover art", [("Embedded", "None")])
        }
    }

    @ViewBuilder private func fileAndFormatGroups(_ a: Asset) -> some View {
        group("Format", [("Codec", a.tech.map { "\($0.codec) (\($0.formatID))" } ?? "Not probed"), ("Sample rate", "\(Int(a.sampleRate)) Hz"),
                         ("Channels", "\(a.channels)"), ("Bit depth", a.bitDepth > 0 ? "\(a.bitDepth) bit" : "Compressed"),
                         ("Bitrate", a.bitrate > 0 ? String(format: "%.1f kbps", a.bitrate) : "–")])
        group("Timing", [("Duration", String(format: "%@ (%.3f s)", formatTime(a.duration), a.duration)), ("Frames", a.tech.map { "\($0.frames)" } ?? "–"),
                         ("Priming", a.tech?.primingFrames.map { "\($0) frames" } ?? "–"), ("Remainder", a.tech?.remainderFrames.map { "\($0) frames" } ?? "–")])
    }

    @ViewBuilder private func analysisGroups(_ a: Asset) -> some View {
        if let m = a.current {
            group("Rhythm", rhythmRows(m))
            harmonySection(a, measures: m)
            group("Loudness and condition", loudnessRows(m))
            group("Sound and moods", soundRows(m))
            group("Vocals and texture", [("Vocals", m.vocalClass ?? "–"), ("Gender", m.vocalGender ?? "–"),
                                         ("Vocal share", m.vocalPct.map { String(format: "%.0f%%", $0 * 100) } ?? "–"),
                                         ("First vocal", f(m.firstVocalSec, "%.1f", " s")), ("Last vocal", f(m.lastVocalSec, "%.1f", " s")),
                                         ("Texture", m.textureBucket ?? "–"), ("Timbre", m.timbreBucket ?? "–"),
                                         ("Genre", m.primaryGenre ?? "–"), ("Style", m.primaryStyle ?? "–"), ("Mood", m.primaryMood ?? "–")])
            group("Analysis", [("Version", "\(m.version)"), ("Computed", m.analyzedAt.formatted(date: .abbreviated, time: .shortened))])
        } else {
            group("Analysis", [("Status", a.measures == nil ? "Not analysed" : "Out of date: re-analysis needed")])
        }
    }

    private func rhythmRows(_ m: Measures) -> [(String, String)] {
        [("Tempo", f(m.bpm, "%.1f", " BPM") + ((m.bpmConfident ?? false) ? "" : "  (low confidence)")),
         ("BPM conf.", f(m.bpmConfidence, "%.2f")),
         ("Meter", m.meter.map { "\($0) beats per bar" } ?? "–"),
         ("Beats", "\(m.beatCount)"),
         ("Downbeats", loadedDetail?.downbeatFrames.map { "\($0.count)" } ?? "–"),
         ("Stability", f(m.beatStability, "%.2f")), ("Onset rate", f(m.onsetRateHz, "%.2f", " /s")),
         ("Dance (DFA)", m.danceabilityDFA.map { String(format: "%.0f%%", $0 * 100) } ?? "–"),
         ("Dance (learned)", m.danceabilityML.map { String(format: "%.0f%%", $0 * 100) } ?? "–"),
         ("Tuning", m.tuningCents.map { String(format: "%+.0f cents", $0) } ?? "–")]
    }

    @ViewBuilder private func harmonySection(_ a: Asset, measures m: Measures) -> some View {
        group("Harmony", [("Key", a.tech?.userKey.map { "\($0.name) (confirmed)" } ?? m.keyName.map { $0 + (m.keyIsConfident ? "" : " (estimate)") } ?? "Unknown"),
                          ("Key confident", m.keyIsConfident ? "Yes" : "No"),
                          ("Camelot", a.keyLabel.isEmpty ? "–" : a.camelot),
                          ("Correlation", f(m.keyCorrelation, "%.3f")),
                          ("Key margin", f(m.keyMarginFar, "%.3f")),
                          ("Tonal", f(m.tonalProb, "%.2f"))])
        if a.tech?.userKey == nil {
            HStack(spacing: 8) {
                if let tonic = m.key, UserKey.tonics.contains(tonic) {
                    let estimate = UserKey(tonic: tonic, minor: m.scale == "minor")
                    Button { library.setUserKey(estimate, for: a.id) } label: { Label("Accept \(estimate.name)", systemImage: "checkmark") }
                        .buttonStyle(.flat).disabled(a.tech == nil).help("Use the estimate as this recording's key")
                }
                MenuButton(label: "Other key", icon: "tuningfork") {
                    MenuGroup(title: "Major") { ForEach(UserKey.tonics, id: \.self) { tonic in MenuItem(title: tonic) { library.setUserKey(UserKey(tonic: tonic, minor: false), for: a.id) } } }
                    MenuGroup(title: "Minor") { ForEach(UserKey.tonics, id: \.self) { tonic in MenuItem(title: "\(tonic)m") { library.setUserKey(UserKey(tonic: tonic, minor: true), for: a.id) } } }
                }.disabled(a.tech == nil)
            }
            if !m.keyIsConfident {
                Text(String(format: "Best fit %@, correlation %.2f, tonal %.2f. %@ ignores it for harmonic matching until you accept it or pick another key.",
                            m.keyName ?? "none", m.keyCorrelation ?? 0, m.tonalProb ?? 0, AppNames.setBuilder))
                    .font(.caption).foregroundStyle(p.secondary)
            }
        } else {
            IconButton(system: "arrow.uturn.backward", size: 12, help: "Go back to the automatic estimate") { library.setUserKey(nil, for: a.id) }
        }
    }

    private func loudnessRows(_ m: Measures) -> [(String, String)] {
        [("Integrated", f(m.lufs, "%.2f", " LUFS")), ("Body", f(m.lufsBodyP90, "%.2f", " LUFS")),
         ("Range", f(m.lraLU, "%.2f", " LU")), ("True peak", f(m.truePeakDb, "%.2f", " dBTP")),
         ("Sample peak", f(m.samplePeakDb, "%.2f", " dBFS")),
         ("Clipped", m.clippedSamples.map { "\($0) samples" } ?? "–"), ("Lead-in", f(m.leadingSilence, "%.2f", " s")),
         ("Tail", f(m.trailingSilence, "%.2f", " s")), ("Intro", m.introKind ?? "–"), ("Ending", m.endingKind ?? "–")]
    }

    private func soundRows(_ m: Measures) -> [(String, String)] {
        let energyText = m.energy.map { raw in
            let cal = library.calibratedEnergy(raw) ?? raw
            return String(format: "%.0f%% (%.3f)", cal * 100, raw)
        } ?? "–"
        return [("Energy", energyText), ("Band", m.energyBand ?? "–"), ("Dance band", m.danceBand ?? "–"),
         ("Approachable", f(m.approachability, "%.2f")), ("Engaging", f(m.engagement, "%.2f")),
         ("Acoustic", f(m.acousticProb, "%.2f")), ("Electronic", f(m.electronicProb, "%.2f")),
         ("Bright timbre", f(m.timbreBrightProb, "%.2f")), ("Centroid", f(m.spectralCentroidHz, "%.0f", " Hz")),
         ("Aggressive", f(m.moodAggressive, "%.2f")), ("Happy", f(m.moodHappy, "%.2f")),
         ("Party", f(m.moodParty, "%.2f")), ("Relaxed", f(m.moodRelaxed, "%.2f")), ("Sad", f(m.moodSad, "%.2f"))]
        + (m.vibe ?? [:]).sorted { $0.value > $1.value }.map { ("Vibe · \($0.key)", String(format: "%.2f", $0.value)) }
    }

    @ViewBuilder private func structureAndTagsGroups(_ a: Asset) -> some View {
        if let d = loadedDetail {
            let sr = max(a.sampleRate, 1)
            let secRows = (d.sections ?? []).enumerated().map { idx, s -> (String, String) in
                let span = "\(formatTime(Double(s.startFrame) / sr))–\(formatTime(Double(s.endFrame) / sr))"
                let lbl = s.label.map { "\($0) · " } ?? ""
                return ("Section \(idx + 1)", "\(lbl)\(span) (\(String(format: "%.2f", s.confidence)))")
            }
            if !secRows.isEmpty { group("Structure", secRows) }
            let cueRows = (d.entryCues ?? []).enumerated().map { idx, c in ("Entry \(idx + 1)", formatCue(c, rate: sr)) }
                + (d.exitCues ?? []).enumerated().map { idx, c in ("Exit \(idx + 1)", formatCue(c, rate: sr)) }
            if !cueRows.isEmpty { group("Cues", cueRows) }
        }
        if !loadedTags.isEmpty {
            let byFacet = Dictionary(grouping: loadedTags, by: \.facet)
            let facetRows = byFacet.keys.sorted().map { facet -> (String, String) in
                let joined = (byFacet[facet] ?? []).sorted { $0.rank < $1.rank }.map {
                    let src = $0.source == "user" ? " · user" : ""
                    return String(format: "%@ (%.2f%@)", $0.tag, $0.score, src)
                }.joined(separator: ", ")
                return (facet.capitalized, joined)
            }
            group("Measured tags", facetRows)
        }
    }

    private func formatCue(_ c: CueCandidate, rate: Double) -> String {
        var flags: [String] = []
        if c.onDownbeat { flags.append("downbeat") }
        if c.sectionBoundary { flags.append("section") }
        let suffix = flags.isEmpty ? "" : " [\(flags.joined(separator: ", "))]"
        return "\(formatTime(Double(c.frame) / rate)) · \(String(format: "%.2f", c.score))\(suffix)"
    }

    @ViewBuilder private func identityAndLocationGroups(_ a: Asset) -> some View {
        let scoreNames = ["overall", "melody", "arrangement", "musicality", "vocal", "instrumental", "mixing", "structure"]
        let baseRows: [(String, String)] = scoreNames.map { name in
            let key = name == "overall" ? "SCORE_OVERALL" : name.uppercased()
            return (name.capitalized, a.songBenchValue(key) ?? "Not available")
        }
        let knownSB = Set(scoreNames.map { "TXXX:SB_" + ($0 == "overall" ? "SCORE_OVERALL" : $0.uppercased()) })
        let extraSB = (a.tech?.songBenchComputed ?? [:]).filter { !knownSB.contains($0.key.uppercased()) }
            .sorted { $0.key < $1.key }.map { ($0.key.replacingOccurrences(of: "TXXX:", with: ""), $0.value) }
        group("SongBench", baseRows + extraSB)
        group("Identity and file", [
            ("Personal rating", a.tech?.ratingScore.map { String(format: "%.1f / 10", $0) } ?? "–"),
            ("Combined score", a.combinedScore.map { String(format: "%.1f / 10", $0) } ?? "–"),
            ("Audio payload", a.tech?.audioBytes.map { formatBytes($0) } ?? "–"),
            ("Plays", "\(a.plays)"),
            ("Tag reader", a.tech?.tagReaderVersion.map { "v\($0)" } ?? "–"),
            ("Asset ID", a.id.uuidString),
            ("Audio revision", a.audioRevision),
            ("Fingerprint", a.current?.fingerprint ?? "–")
        ])
        ForEach(Array(a.locations.enumerated()), id: \.offset) { i, l in
            group("Location \(i + 1)\(l.available ? "" : " · unavailable")", [("Path", l.path), ("Size", "\(l.size) bytes (\(formatBytes(l.size)))"),
                ("Modified", l.modified.formatted(date: .abbreviated, time: .standard)), ("Created", l.created?.formatted(date: .abbreviated, time: .standard) ?? "–")])
        }
        if let tags = a.tech?.tags, !tags.isEmpty { group("Embedded tags (\(tags.count))", tags.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }) }
    }

    @ViewBuilder private func similarSection(_ a: Asset) -> some View {
        if library.soundSearchAvailable {
            HStack(spacing: 6) {
                IconButton(system: "waveform.badge.magnifyingglass", size: 13, help: "Find recordings that sound like this one") {
                    if similarFor == a.id { similarFor = nil; similarFound = []; similarLoading = false } else { findSimilar(to: a) }
                }
                if similarFor == a.id { Text("Sounds like this").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(p.secondary) }
                if similarLoading { ProgressView().controlSize(.small) }
            }
            if similarFor == a.id, !similarLoading {
                if similarFound.isEmpty {
                    Text("No sound vectors for this recording yet. Use the sound icon in the Library status bar to read the library.")
                        .font(.caption).foregroundStyle(p.secondary)
                } else {
                    ForEach(similarFound, id: \.asset.id) { match in
                        Button { session.audition(match.asset, from: match.startSeconds) } label: {
                            HStack(spacing: 8) {
                                Text(String(format: "%.2f", match.score)).font(.system(size: 11).monospacedDigit()).foregroundStyle(p.muted)
                                Text(match.asset.name).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text(formatTime(match.startSeconds)).font(.system(size: 11).monospacedDigit()).foregroundStyle(p.secondary)
                            }.font(.system(size: 12)).contentShape(Rectangle())
                        }.buttonStyle(.plain).help("Play from the best-matching passage")
                    }
                }
            }
        }
    }

    private func findSimilar(to asset: Asset) {
        similarFor = asset.id; similarFound = []; similarLoading = true
        let everything = library.assets, store = library.store, revision = asset.audioRevision, id = asset.id
        Task {
            let found = await Task.detached(priority: .userInitiated) {
                SoundScorer.similar(to: revision, among: everything, embeddingFor: { rev in
                    store.embedding(revision: rev, model: SoundEmbedding.currentModel, preprocessing: SoundEmbedding.currentPreprocessing)
                }, takeStem: Variants.takeStem, limit: 8)
            }.value
            guard similarFor == id else { return }
            similarFound = found; similarLoading = false
        }
    }

    private func selectedLocation(_ asset: Asset) -> Location? {
        if let selectedPath { return asset.locations.first { $0.path == selectedPath } }
        return asset.locations.first(where: \.available) ?? asset.locations.first
    }

    private func group(_ title: String, _ rows: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            SectionLabel(title)
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { i, r in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(r.0).foregroundStyle(p.muted).frame(width: 96, alignment: .leading)
                            if r.1.count <= 34 { Text(r.1).textSelection(.enabled).monospacedDigit().frame(maxWidth: .infinity, alignment: .leading) }
                            else { Spacer(minLength: 0) }
                        }
                        if r.1.count > 34 { Text(r.1).textSelection(.enabled).font(.system(size: 11, design: .monospaced)).foregroundStyle(p.secondary).fixedSize(horizontal: false, vertical: true) }
                    }
                    .font(.system(size: 12)).padding(.vertical, 5)
                    if i < rows.count - 1 { Hairline() }
                }
            }
        }
    }
}

/// Per-second energy with section boundaries.
struct EnergyChart: View {
    let values: [Double]
    let sections: [Section]
    let sampleRate: Double
    @Environment(\.palette) private var p
    var body: some View {
        GeometryReader { g in
            let n = max(values.count - 1, 1)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 6).fill(p.canvas)
                Path { path in
                    path.move(to: CGPoint(x: 0, y: g.size.height))
                    for (i, v) in values.enumerated() { path.addLine(to: CGPoint(x: g.size.width * Double(i) / Double(n), y: g.size.height * (1 - min(max(v, 0), 1)))) }
                    path.addLine(to: CGPoint(x: g.size.width, y: g.size.height))
                }.fill(LinearGradient(colors: [p.deckA.opacity(0.55), p.deckA.opacity(0.08)], startPoint: .top, endPoint: .bottom))
                ForEach(Array(sections.dropFirst().enumerated()), id: \.offset) { _, s in
                    let x = g.size.width * (Double(s.startFrame) / sampleRate) / Double(max(values.count, 1))
                    Rectangle().fill(p.hairline.opacity(0.8)).frame(width: 1).offset(x: x)
                }
            }
        }
    }
}
