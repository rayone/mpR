import SwiftUI

/// Set Designer (`planR` / `DJ <LLM>` window):
/// 1. Top shows previous unique sets saved when clicking **Play set** (click to load, inline rename, red `×` to delete).
/// 2. Clear mode banner shows whether the AI is drawing from **Queue + Library** or **Library only**.
/// 3. Prompt box with tap-to-build smart chips (for slow or non-technical typers) + **1 single generate button** (`Build my set`).
/// 4. Built set below: click red `×` on any song to make the AI replace it and keep the target length, click **Build another mix**
///    for a fresh variation, or click **Play set** to start playback and save the set to history.
struct SetDesignerView: View {
    let session: SessionModel
    let library: LibraryStore
    var onDone: () -> Void = {}
    @Environment(\.palette) private var p
    @State private var status = ""
    @State private var genreVocab: [TagVocabulary.Entry] = []
    @State private var moodVocab: [TagVocabulary.Entry] = []
    @State private var poolSummary = PromptComposer.PoolSummary()
    @State private var promptDraft = PromptComposer.Draft()
    @State private var customised = Set<UUID>()
    @State private var rowPlayChoice: Int? = nil
    @State private var showTrace = false
    @State private var showRawPrompt = false
    @State private var showPromptBuilder = true
    @State private var refineCuesOpen = false

    private func refreshVocabulary() {
        let scoped = library.assets(in: session.selectedLibrary).filter(\.isAvailable)
        let queueAssets = session.usesQueuePrimaryPool ? (session.designerQueueSnapshot ?? session.queue).map(\.asset) : []
        poolSummary = PromptComposer.summarise(primaryQueue: queueAssets, libraryAssets: scoped)
        let combined = queueAssets + scoped
        genreVocab = TagVocabulary.genres(tagSets: combined.map { $0.tech?.tags ?? [:] })
        moodVocab = TagVocabulary.moods(vibes: combined.compactMap { $0.current?.vibe })
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                topBar
                metadataCard
                describeCard
                if let e = session.error, session.diagnostics?.infeasible == nil {
                    Text(e).foregroundStyle(p.error).font(.system(size: 12.5))
                }
                if let plan = session.plan { planCard(plan) }
                if let d = session.diagnostics { diagnosticsCard(d) }
                fineTuneDisclosure
            }
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task {
            refreshVocabulary()
            promptDraft = PromptComposer.Draft.parse(from: session.describeText, summary: poolSummary)
        }
        .onChange(of: session.describeText) { _, newText in
            let parsed = PromptComposer.Draft.parse(from: newText, summary: poolSummary)
            if parsed != promptDraft { promptDraft = parsed }
        }
        .onChange(of: poolSummary) { _, newSummary in
            let parsed = PromptComposer.Draft.parse(from: session.describeText, summary: newSummary)
            if parsed != promptDraft { promptDraft = parsed }
        }
        .onChange(of: library.assets.count) { _, _ in refreshVocabulary() }
        .onChange(of: session.selectedLibrary) { _, _ in refreshVocabulary() }
        .onChange(of: session.usesQueuePrimaryPool) { _, _ in refreshVocabulary() }
        .onChange(of: session.primaryQueuePoolCount) { _, _ in refreshVocabulary() }
    }

    // MARK: Top Row — Expanded Saved Sets Dropdown + Pool (Queue > [Selected Library])

    private var topBar: some View {
        HStack(spacing: 12) {
            SavedSetsMenu(session: session, library: library, showsTitle: true, placement: .belowLeading)
            Spacer(minLength: 12)
            poolBar
        }
    }

    private var poolBar: some View {
        @Bindable var s = session
        let selectedName = s.selectedLibrary.flatMap { library.library($0)?.name } ?? "All libraries"
        let libCount = library.assets(in: s.selectedLibrary).filter(\.isAvailable).count
        let hasQueue = session.hasDesignerQueueItems
        let usingQueue = session.usesQueuePrimaryPool
        let qCount = session.primaryQueuePoolCount
        return HStack(spacing: 6) {
            SectionLabel("Pool").fixedSize()
            if hasQueue {
                Button { s.ignoreDesignerQueue.toggle() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: usingQueue ? "list.bullet" : "slash.circle")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(usingQueue ? "Queue (\(qCount))" : "Queue (\(qCount) off)")
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(usingQueue ? p.green : p.muted)
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(usingQueue ? p.green.opacity(0.14) : p.element, in: RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help(usingQueue
                      ? "Primary pool: your \(qCount) queued tracks are used first. Click to ignore queue and use only \(selectedName)."
                      : "Queue is ignored for this draft. Click to use your \(qCount) queued tracks as primary pool again.")

                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(usingQueue ? p.secondary : p.muted.opacity(0.5))
            }
            MenuButton(label: "\(selectedName) (\(libCount))", icon: "books.vertical") {
                let allCount = library.assets.filter(\.isAvailable).count
                MenuItem(title: "All libraries (\(allCount))", checked: s.selectedLibrary == nil) { s.selectedLibrary = nil }
                if !library.libraries.isEmpty { MenuDivider() }
                ForEach(library.libraries) { l in
                    let count = library.assets(in: l.id).filter(\.isAvailable).count
                    MenuItem(title: "\(l.name) (\(count))", checked: s.selectedLibrary == l.id) { s.selectedLibrary = l.id }
                }
            }
            .help(usingQueue
                  ? "Secondary pool: tracks from \(selectedName) fill any remaining time after your \(qCount) queued tracks"
                  : "Primary pool: tracks are chosen from \(selectedName)")
        }
    }

    // MARK: Prompt + Dynamic Pool-Driven Builder + 1 Generate Button

    private var describeCard: some View {
        @Bindable var s = session
        return Card {
            VStack(alignment: .leading, spacing: 10) {
                describeHeader
                promptEditor($s.describeText)
                if showPromptBuilder {
                    PromptQuickBuilder(text: $s.describeText, draft: $promptDraft, summary: poolSummary)
                }
                generateActionRow
                if let e = session.interpreterError {
                    Text(e).font(.system(size: 12)).foregroundStyle(p.error).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(session.draftNotes, id: \.self) {
                    Text($0).font(.system(size: 12)).foregroundStyle(p.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if showTrace, let trace = session.lastTrace { traceInspector(trace) }
            }
        }
    }

    private var describeHeader: some View {
        HStack(spacing: 8) {
            SectionLabel("Describe your set")
            Button { withAnimation(.easeOut(duration: 0.15)) { showPromptBuilder.toggle() } } label: {
                Label(showPromptBuilder ? "Hide word helpers" : "Show word helpers",
                      systemImage: "hand.tap")
                    .font(.system(size: 10.5, weight: .medium))
            }
            .buttonStyle(.flatQuiet)
            .help("Tap ready-made time, style, mood and vocal buttons instead of typing")
            Spacer()
            if session.lastTrace != nil {
                Button { showTrace.toggle() } label: {
                    Label(showTrace ? "Hide prompt & reply" : "Prompt & reply",
                          systemImage: showTrace ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .buttonStyle(.flatQuiet)
                .help("Inspect the exact system prompt, user message and raw JSON reply from the local LLM")
            }
            if !session.interpreterModel.isEmpty {
                Text(session.interpreterModel).font(.system(size: 10.5, weight: .medium)).foregroundStyle(p.muted)
            }
        }
    }

    private func promptEditor(_ text: Binding<String>) -> some View {
        ZStack(alignment: .topLeading) {
            if text.wrappedValue.isEmpty {
                Text("Type what you feel like hearing — or just click the buttons below to build your request with zero typing.")
                    .font(.system(size: 13))
                    .foregroundStyle(p.muted)
                    .padding(.leading, 5)
                    .padding(.top, 2)
                    .allowsHitTesting(false)
            }
            TextEditor(text: text)
                .font(.system(size: 13.5))
                .scrollContentBackground(.hidden)
            if !text.wrappedValue.isEmpty {
                HStack {
                    Spacer()
                    Button {
                        promptDraft = PromptComposer.Draft()
                        text.wrappedValue = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 13)).foregroundStyle(p.muted)
                    }
                    .buttonStyle(.plain)
                    .help("Clear prompt")
                }
                .padding(4)
            }
        }
        .frame(height: 58)
        .padding(8)
        .background(p.element, in: RoundedRectangle(cornerRadius: 8))
    }

    private var generateActionRow: some View {
        let isBusy = session.describing || session.planning
        let hasBuiltSamePrompt = session.plan != nil && !session.hasUnappliedDescription
        return HStack(spacing: 12) {
            if isBusy {
                if session.describing {
                    IconButton(system: "xmark.circle", size: 13, help: "Cancel reading the prompt") { session.cancelDescribe() }
                }
                ProgressView().controlSize(.small)
                Text(session.describing ? "Step 1/2: Reading your request…" : "Step 2/2: Choosing tracks & transitions…")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(p.secondary)
            } else if hasBuiltSamePrompt {
                Button { session.generateSet(library: library, vary: true) } label: {
                    Label("Build my set again", systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(.flatProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .help("Pick a different mix of songs for this same request")

                Text("Want a tweak? Click × on any song below to swap it out, or edit your prompt above.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(p.muted)
                    .lineLimit(1)
            } else {
                Button { session.generateSet(library: library, vary: false) } label: {
                    Label("Build my set", systemImage: "wand.and.stars")
                }
                .buttonStyle(.flatProminent)
                .keyboardShortcut(.return, modifiers: .command)

                statusHintText
            }
            Spacer()
        }
    }

    @ViewBuilder private var statusHintText: some View {
        if case .installing(let stage, _)? = library.plugins.activity(forCapability: "dj.interpret") {
            ProgressView().controlSize(.small)
            Text("Installing \(library.plugins.activeSetBuilderPluginName): \(stage)…")
                .font(.system(size: 11.5)).foregroundStyle(p.secondary)
        } else if !library.plugins.isCapabilityActive("dj.interpret") && !session.describeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Text("First use will ask to download \(library.plugins.activeSetBuilderPluginName) for offline AI parsing.")
                .font(.system(size: 11.5)).foregroundStyle(p.muted)
        } else {
            let selectedName = session.selectedLibrary.flatMap { library.library($0)?.name } ?? "All libraries"
            Text(session.usesQueuePrimaryPool
                 ? "Uses your \(session.primaryQueuePoolCount) queued songs first, then fills from \(selectedName)."
                 : "Analyzes your prompt and builds a beat-matched set from \(selectedName).")
                .font(.system(size: 11.5)).foregroundStyle(p.muted).lineLimit(1)
        }
    }

    // MARK: Built Set & Refinement (delete song to replace, Build again, Play set -> saves unique set)

    private func planCard(_ plan: MixPlan) -> some View {
        let R = Double(max(plan.outputRateHz, 1))
        let achieved = session.diagnostics?.achievedSeconds ?? session.total
        let hasTail = achieved > 0 && session.total - achieved > 5
        let setCount = hasTail ? plan.entries.filter { Double($0.outputFrames[0]) / R < achieved - 0.5 }.count : plan.entries.count
        let tailCount = plan.entries.count - setCount
        let setDuration = hasTail ? achieved : session.total
        let curveSeries = session.achievedCurve().map { series in
            hasTail ? Array(series.prefix(max(Int(achieved.rounded()), 2))) : series
        }
        return Card {
            VStack(alignment: .leading, spacing: 12) {
                planHeader(plan: plan, setDuration: setDuration, setCount: setCount, tailCount: tailCount, hasTail: hasTail)
                if let note = session.refinementNote {
                    HStack(spacing: 8) {
                        Image(systemName: "sparkles").font(.system(size: 11)).foregroundStyle(p.accent)
                        Text(note).font(.system(size: 11.5)).foregroundStyle(p.secondary)
                        if !session.excludedDraftRevisions.isEmpty {
                            Button("Restore \(session.excludedDraftRevisions.count) removed") {
                                session.restoreExcludedDraftTracks(library: library)
                            }
                            .buttonStyle(.flatQuiet)
                            .font(.system(size: 11))
                        }
                        Spacer()
                    }
                }
                CurveView(stages: session.spec.stages(totalSeconds: max(setDuration, 1)), achieved: curveSeries).frame(height: 110)
                VStack(spacing: 0) {
                    ForEach(Array(plan.entries.enumerated()), id: \.offset) { i, e in
                        if hasTail && i == setCount { tailDivider(count: tailCount) }
                        planRow(i, e, plan)
                        if i < plan.entries.count - 1 { Hairline() }
                    }
                }
                if !status.isEmpty { Text(status).font(.system(size: 12)).foregroundStyle(p.secondary) }
            }
        }
    }

    private func planHeader(plan: MixPlan, setDuration: Double, setCount: Int, tailCount: Int, hasTail: Bool) -> some View {
        HStack(spacing: 10) {
            SectionLabel(hasTail
                ? "Your set · \(formatTime(setDuration)) · \(setCount) songs (+\(tailCount) queued after)"
                : "Your set · \(formatTime(setDuration)) · \(plan.entries.count) songs")
            Spacer()
            Button { session.generateSet(library: library, vary: true) } label: {
                Label("Try another mix", systemImage: "arrow.triangle.2.circlepath")
            }
            .buttonStyle(.flat)
            .disabled(session.planning || session.describing)
            .help("Build a different song selection for the same request")

            playSetButton
            MenuButton(label: "Export", icon: "square.and.arrow.up") {
                ForEach(Exporter.Mode.allCases) { m in MenuItem(title: m.rawValue) { runExport(m) } }
            }
        }
    }

    private var playSetButton: some View {
        Button {
            session.commitAndPlaySet(library: library)
            onDone()
        } label: { Label("Play set", systemImage: "play.fill") }
        .buttonStyle(.flatProminent)
        .help("Load this set into the queue, start playing, save it to Saved sets, and close")
    }

    private func planRow(_ i: Int, _ e: MixPlan.Entry, _ plan: MixPlan) -> some View {
        let R = Double(plan.outputRateHz)
        let t = i > 0 ? (plan.transitions.first { $0.to == e.id }?.technique ?? "cleanHandoff") : "start"
        let a = session.asset(for: e, in: plan), m = a?.current
        let meta = TrackMeta.read(a?.tech?.tags ?? [:])
        let rowChoice = Binding(get: { rowPlayChoice == i }, set: { rowPlayChoice = $0 ? i : nil })
        return HStack(spacing: 10) {
            Text(formatTime(Double(e.outputFrames[0]) / R)).font(.system(size: 12).monospacedDigit()).foregroundStyle(p.muted).frame(width: 46, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                Text(session.name(for: e, in: plan)).lineLimit(1).truncationMode(.middle)
                if !meta.byline.isEmpty { Text(meta.byline).font(.system(size: 10.5)).foregroundStyle(p.muted).lineLimit(1).truncationMode(.tail) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            GenreChip(meta: meta)
            if let a, a.hasPlanningAnalysis {
                ValueChip(text: m?.bpm.map { String(format: "%.0f", $0) } ?? "—", color: p.tempoColor(m?.bpm))
                ValueChip(text: a.camelot.isEmpty ? "—" : a.camelot, color: p.keyColor(a.camelot))
                EnergyBar(value: library.calibratedEnergy(m?.energy))
            } else { ValueChip(text: "not analysed", color: p.orange) }
            Text(formatTime(Double(e.outputFrames[1] - e.outputFrames[0]) / R)).font(.system(size: 11.5).monospacedDigit()).foregroundStyle(p.secondary).frame(width: 40, alignment: .trailing)
            ValueChip(text: techniqueLabel(t), color: t == "start" ? p.success : p.magenta).frame(width: 100, alignment: .trailing)
            IconButton(system: "play.fill", size: 11, help: session.hasTransport ? "Queue from here or replace" : "Save set & play from this song") {
                if session.hasTransport {
                    rowPlayChoice = i
                } else {
                    session.commitAndPlaySet(library: library, startingAt: i)
                    onDone()
                }
            }.anchoredPanel(isPresented: rowChoice, placement: .belowTrailing) {
                VStack(alignment: .leading, spacing: 2) {
                    MenuItem(title: "Queue from here after current", icon: "text.append") {
                        if session.commitQueueAfter(library: library, startingAt: i) { onDone() }
                    }
                    MenuItem(title: "Replace & play from here", icon: "play.fill") {
                        session.commitAndPlaySet(library: library, startingAt: i)
                        onDone()
                    }
                }.padding(6).frame(minWidth: 230)
            }
            Button {
                session.removePlannedEntry(at: i, library: library)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(p.red)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .disabled(session.planning)
            .help("Remove this song — AI will pick another matching song to make up the time")
        }.font(.system(size: 12.5)).frame(height: 34)
    }

    private func tailDivider(count: Int) -> some View {
        HStack(spacing: 8) {
            Text("QUEUED AFTER SET · \(count) TRACK\(count == 1 ? "" : "S") FROM YOUR QUEUE THAT DID NOT MATCH")
                .font(.system(size: 10.5, weight: .bold)).tracking(0.6).foregroundStyle(p.warning)
            Spacer()
            if !session.hasTransport {
                Button("Drop these & rebuild from library") { session.rebuildFromLibraryOnly(library: library) }
                    .buttonStyle(.flatQuiet).font(.system(size: 11))
            }
        }
        .padding(.vertical, 8).padding(.horizontal, 8)
        .background(p.warning.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
    }

    // MARK: Collapsible Advanced Cues & Mix Settings

    private var fineTuneDisclosure: some View {
        @Bindable var s = session
        let lib = s.selectedLibrary.flatMap { library.library($0)?.name } ?? "All libraries"
        let len = s.spec.lengthMinutes.map { "\(Int($0)) min" } ?? (s.queue.isEmpty ? "30 min default" : "queue length")
        let trans = [("Subtle", SessionBrief.TransitionStyle.subtle), ("Club", .club), ("Whole songs", .wholeSongs)].first { $0.1 == s.spec.transitions }?.0 ?? "Subtle"
        return Card {
            DisclosureGroup(isExpanded: $refineCuesOpen) {
                VStack(alignment: .leading, spacing: 14) {
                    partsEditor
                    Hairline()
                    mixOptionsEditor
                    HStack {
                        Button {
                            if s.spec.lengthMinutes == nil && s.queue.isEmpty { s.spec.lengthMinutes = 30 }
                            session.autoDJ(library: library)
                        } label: { Label("Rebuild with edited cues", systemImage: "slider.horizontal.3") }
                        .buttonStyle(.flatProminent)
                        .disabled(session.planning)
                        Spacer()
                    }
                }.padding(.top, 10)
            } label: {
                HStack(spacing: 8) {
                    SectionLabel("Advanced cues & mix settings")
                    let metricSummary = s.spec.metricFilters.isEmpty ? "" : " · " + s.spec.metricFilters.map(\.label).joined(separator: ", ")
                    Text("\(s.spec.summary) · \(len) · \(lib) · \(trans)\(s.spec.vocal == .none ? "" : " · \(s.spec.vocal.label)")\(s.spec.avoid.isEmpty ? "" : " · avoiding \(s.spec.avoid.count)")\(metricSummary)")
                        .font(.system(size: 11.5)).foregroundStyle(p.muted).lineLimit(1).truncationMode(.tail)
                    Spacer()
                }
            }
        }
    }

    private var partsEditor: some View {
        @Bindable var s = session
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                SectionLabel("The cues, in order")
                Spacer()
                MenuButton(label: "Start from a shape", icon: "chart.xyaxis.line") {
                    ForEach(SetSpec.templates, id: \.name) { t in
                        MenuItem(title: t.name) { s.spec.parts = SetSpec.template(t.name); s.spec.resolveEnergies() }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                TagField(icon: "music.note", prompt: "Sound for the whole set (optional): type, then Tab", tags: $s.spec.styles, vocabulary: genreVocab)
                TagField(icon: "face.smiling", prompt: "Mood for the whole set (optional): type, then Tab", tags: $s.spec.moods, vocabulary: moodVocab, allowFree: false)
            }
            ForEach(Array($s.spec.parts.enumerated()), id: \.element.id) { i, $part in
                cueRow(i, $part)
                if i < s.spec.parts.count - 1 { Hairline() }
            }
            Button {
                if s.spec.parts.count < SetSpec.maxParts {
                    s.spec.parts.append(.init(shape: .hold)); s.spec.resolveEnergies()
                }
            } label: { Label("Add a cue", systemImage: "plus") }
            .buttonStyle(.flat).disabled(s.spec.parts.count >= SetSpec.maxParts)
        }
    }

    private func cueRow(_ i: Int, _ part: Binding<SetSpec.Part>) -> some View {
        let shares = session.spec.shares()
        let share = i < shares.count ? shares[i] : 0
        let role = i == 0 ? "Open with" : (i == session.spec.parts.count - 1 ? "Finish with" : "Move into")
        return HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(i + 1)").font(.system(size: 12, weight: .semibold).monospacedDigit()).foregroundStyle(p.muted)
                Text(role).font(.system(size: 9.5, weight: .medium)).foregroundStyle(p.muted).fixedSize()
            }.frame(width: 64, alignment: .leading).padding(.top, 5)
            VStack(alignment: .leading, spacing: 6) {
                TagField(icon: "music.note", prompt: "What should this part sound like?", tags: part.styles, vocabulary: genreVocab)
                let own = customised.contains(part.wrappedValue.id) || !part.wrappedValue.moods.isEmpty
                if own {
                    TagField(icon: "face.smiling", prompt: "Mood for this part (optional)", tags: part.moods, vocabulary: moodVocab, allowFree: false)
                } else {
                    Button { customised.insert(part.wrappedValue.id) } label: { Label("Add a mood", systemImage: "plus") }
                        .buttonStyle(.flatQuiet)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 8) {
                SegmentedControl(options: SetSpec.EnergyShape.allCases.map { ($0, $0.label) },
                                 selection: Binding(get: { part.wrappedValue.shape ?? .hold },
                                                    set: { part.wrappedValue.shape = $0; session.spec.resolveEnergies() }))
                    .frame(width: 300)
                HStack(spacing: 6) {
                    Text("Length").font(.system(size: 11)).foregroundStyle(p.muted).fixedSize()
                    ThemedSlider(value: Binding(get: { (min(max(part.wrappedValue.weight, 0.25), 3) - 0.25) / 2.75 },
                                                set: { part.wrappedValue.weight = 0.25 + $0 * 2.75 })).frame(width: 140)
                    Text(cueLength(share)).font(.system(size: 11.5).monospacedDigit()).foregroundStyle(p.secondary).frame(width: 52, alignment: .trailing)
                }
            }
            IconButton(system: "xmark", size: 11, help: "Remove this cue") {
                if session.spec.parts.count > 1 { session.spec.parts.removeAll { $0.id == part.wrappedValue.id }; session.spec.resolveEnergies() }
            }.disabled(session.spec.parts.count <= 1).padding(.top, 5)
        }
    }

    private var mixOptionsEditor: some View {
        @Bindable var s = session
        let lib = s.selectedLibrary.flatMap { library.library($0)?.name } ?? "All libraries"
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                HStack(spacing: 6) {
                    Text("Length").font(.system(size: 11, weight: .semibold)).foregroundStyle(p.secondary).fixedSize()
                    ThemedField(text: Binding(get: { s.spec.lengthMinutes.map { String(Int($0)) } ?? "" },
                                              set: { let d = $0.filter(\.isNumber); s.spec.lengthMinutes = d.isEmpty ? nil : Double(d) }),
                                prompt: s.queue.isEmpty ? "30" : "queue").frame(width: 64)
                    Text("min").font(.system(size: 11)).foregroundStyle(p.secondary)
                }
                MenuButton(label: lib, icon: "books.vertical") {
                    MenuItem(title: "All libraries", checked: s.selectedLibrary == nil) { s.selectedLibrary = nil }
                    ForEach(library.libraries) { l in MenuItem(title: l.name, checked: s.selectedLibrary == l.id) { s.selectedLibrary = l.id } }
                }
                HStack(spacing: 4) {
                    ForEach([("Subtle", SessionBrief.TransitionStyle.subtle), ("Club", .club), ("Whole songs", .wholeSongs)], id: \.0) { n, v in
                        ToggleChip(label: n, on: s.spec.transitions == v) { s.spec.transitions = v }
                    }
                }
                MenuButton(label: s.spec.vocal.label, icon: "mic") {
                    ForEach(SessionBrief.VocalPolicy.allCases, id: \.self) { policy in
                        MenuItem(title: policy.label, checked: s.spec.vocal == policy) { s.spec.vocal = policy }
                    }
                }
                Spacer()
            }
            TagField(icon: "nosign", prompt: "Genres to avoid: type to add", tags: $s.spec.avoid, vocabulary: genreVocab)
            if !s.spec.metricFilters.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(s.spec.metricFilters) { filter in
                        HStack(spacing: 4) {
                            Text(filter.label).font(.system(size: 11, weight: .medium))
                            Button { s.spec.metricFilters.removeAll { $0.id == filter.id } } label: {
                                Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                            }.buttonStyle(.plain)
                        }
                        .padding(.horizontal, 8).frame(height: 22)
                        .background(p.teal.opacity(0.18), in: Capsule())
                        .foregroundStyle(p.teal)
                    }
                }
            }
        }
    }

    private func cueLength(_ share: Double) -> String {
        if let secs = session.lengthSeconds { return formatTime(secs * share) }
        return String(format: "%.0f%%", share * 100)
    }

    // MARK: Metadata, Diagnostics & LLM Trace

    @ViewBuilder private var metadataCard: some View {
        let scoped = library.assets(in: session.selectedLibrary).filter(\.isAvailable)
        let missing = scoped.filter { !$0.hasPlanningAnalysis }
        if library.isAnalysing || !missing.isEmpty {
            Card {
                HStack(spacing: 12) {
                    Circle().fill(library.isAnalysing ? p.magenta : p.orange).frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 3) {
                        if library.isAnalysing {
                            Text("Analysing \(library.analysisDone) of \(library.analysisTotal)…").font(.system(size: 12.5, weight: .medium))
                            Text(library.analysisCurrentName ?? "").font(.system(size: 11)).foregroundStyle(p.secondary).lineLimit(1)
                        } else {
                            Text("\(missing.count) of \(scoped.count) recordings have no current analysis").font(.system(size: 12.5, weight: .medium))
                            Text("Without it the planner cannot match tempo, key or energy for them, or find their cue points.").font(.system(size: 11)).foregroundStyle(p.secondary)
                        }
                    }
                    Spacer()
                    if library.isAnalysing { IconButton(system: "stop.fill", size: 12, help: "Stop analysing") { library.cancelAnalysis() } }
                    else { Button { library.analyzeRequested(ids: Set(missing.map(\.id))) } label: { Label("\(missing.count)", systemImage: "waveform.badge.magnifyingglass") }.buttonStyle(.flatProminent) }
                }
            }
        }
    }

    private func diagnosticsCard(_ d: PlanDiagnostics) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 6) {
                SectionLabel("How this mix was chosen")
                Text(String(format: "%@ planned of %@ requested · Mean energy error %.2f.", formatTime(d.achievedSeconds), formatTime(d.requestedSeconds), d.meanEnergyError)).font(.system(size: 12))
                ForEach(d.unmet, id: \.self) { Text("• " + $0).font(.system(size: 11.5)).foregroundStyle(p.warning).fixedSize(horizontal: false, vertical: true) }
                ForEach(d.notes, id: \.self) { Text($0).font(.system(size: 11.5)).foregroundStyle(p.secondary).fixedSize(horizontal: false, vertical: true) }
                if let i = d.infeasible { Text(i).font(.system(size: 12.5)).foregroundStyle(p.error).fixedSize(horizontal: false, vertical: true) }
                ForEach(d.alternatives, id: \.self) { Text("Option: " + $0).font(.system(size: 11.5)).foregroundStyle(p.secondary) }
            }
        }
    }

    private func traceInspector(_ trace: InterpreterWorker.Trace) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("LLM EXCHANGE").font(.system(size: 10, weight: .bold)).tracking(0.8).foregroundStyle(p.muted)
                Spacer()
                Button(showRawPrompt ? "Show split system/user" : "Show full chat prompt") { showRawPrompt.toggle() }
                    .buttonStyle(.flatQuiet).font(.system(size: 10.5))
            }
            if showRawPrompt {
                traceBlock(title: "Full chat-templated prompt sent to model", body: trace.prompt)
            } else {
                traceBlock(title: "System prompt", body: trace.system)
                traceBlock(title: "User message", body: trace.user)
            }
            traceBlock(title: "Raw reply returned by model", body: Self.prettyJSON(trace.reply))
        }
        .padding(10)
        .background(p.well, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(p.hairline, lineWidth: 1))
    }

    private func traceBlock(title: String, body: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(p.secondary)
            ScrollView {
                Text(body).font(.system(size: 11, design: .monospaced)).foregroundStyle(p.foreground)
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 140).padding(6)
            .background(p.element, in: RoundedRectangle(cornerRadius: 6))
        }
    }

    private static func prettyJSON(_ raw: String) -> String {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let str = String(data: pretty, encoding: .utf8) else { return raw }
        return str
    }

    private func runExport(_ mode: Exporter.Mode) {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true; panel.prompt = "Export Here"
        if panel.runModal() == .OK, let url = panel.url {
            status = "Exporting…"
            Task { status = await session.exportAsync(library: library, mode: mode, to: url) }
        }
    }
}

/// Pool-driven structured prompt assistant: every button represents a real musical element in the active pool and
/// clicking any combination of buttons in any order composes a clean, grammatical DJ prompt.
private struct PromptQuickBuilder: View {
    @Binding var text: String
    @Binding var draft: PromptComposer.Draft
    let summary: PromptComposer.PoolSummary
    @Environment(\.palette) private var p

    private func apply(_ update: (inout PromptComposer.Draft) -> Void) {
        update(&draft)
        text = draft.compose()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if !summary.ideas.isEmpty {
                chipRow(label: "1-click sets", items: summary.ideas.map { idea in
                    (title: idea.label, active: draft == idea.draft && text == idea.prompt, tint: p.accent, action: {
                        draft = idea.draft
                        text = idea.prompt
                    })
                })
            }
            chipRow(label: "Length / end", items: summary.timingOptions.map { opt in
                (title: opt.label, active: draft.timing == opt, tint: p.accent, action: {
                    apply { $0.timing = ($0.timing == opt) ? nil : opt }
                })
            })
            if !summary.styles.isEmpty {
                styleRow
            }
            moodAndArcRow
            vocalMixAndAvoidRow
            if !summary.metricChips.isEmpty {
                qualityAndFeelRow
            }
        }
        .padding(10)
        .background(p.well.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
    }

    private var styleRow: some View {
        var items: [(title: String, active: Bool, tint: Color, action: () -> Void)] = summary.styles.map { st in
            let orderIndex = draft.styles.firstIndex(of: st.name)
            let prefix = (orderIndex != nil && draft.styles.count > 1 && draft.styleFlow == .journey) ? "\(orderIndex! + 1). " : ""
            return (
                title: "\(prefix)\(st.name) · \(st.trackCount)",
                active: orderIndex != nil,
                tint: p.accent,
                action: { apply { $0.toggleStyle(st.name) } }
            )
        }
        if draft.styles.count >= 2 {
            let nextFlow: PromptComposer.StyleFlow = draft.styleFlow == .journey ? .blend : .journey
            items.append((
                title: draft.styleFlow == .journey ? "Order: into →" : "Order: & blend",
                active: true,
                tint: p.green,
                action: { apply { $0.styleFlow = nextFlow } }
            ))
        }
        return chipRow(label: "Pool styles", items: items)
    }

    private var moodAndArcRow: some View {
        let moodItems = summary.moods.map { entry in
            (
                title: entry.name,
                active: draft.moods.contains(entry.name),
                tint: p.accent,
                action: { apply { $0.toggleMood(entry.name) } }
            )
        }
        let arcItems = PromptComposer.EnergyArc.allCases.map { arc in
            (
                title: arc.label,
                active: draft.arc == arc,
                tint: p.magenta,
                action: { apply { $0.arc = ($0.arc == arc) ? nil : arc } }
            )
        }
        return chipRow(label: "Mood & arc", items: moodItems + arcItems)
    }

    private var vocalMixAndAvoidRow: some View {
        let vocalItems = summary.vocalOptions.map { item in
            (
                title: "\(item.option.label) · \(item.count)",
                active: draft.vocal == item.option,
                tint: p.accent,
                action: { apply { $0.vocal = ($0.vocal == item.option) ? nil : item.option } }
            )
        }
        let transItems = PromptComposer.TransitionOption.allCases.map { tr in
            (
                title: tr.label,
                active: draft.transition == tr,
                tint: p.accent,
                action: { apply { $0.transition = ($0.transition == tr) ? nil : tr } }
            )
        }
        let avoidPool = summary.avoidCandidates.filter { !draft.styles.contains($0) }.prefix(3)
        let avoidItems = avoidPool.map { g in
            (
                title: "no \(g)",
                active: draft.avoid.contains(g),
                tint: p.red,
                action: { apply { $0.toggleAvoid(g) } }
            )
        }
        return chipRow(label: "Vocals & mix", items: vocalItems + transItems + avoidItems)
    }

    private var qualityAndFeelRow: some View {
        let items = summary.metricChips.map { chip in
            (
                title: "\(chip.filter.label) · \(chip.count)",
                active: draft.metrics.contains(chip.filter),
                tint: p.teal,
                action: { apply { $0.toggleMetric(chip.filter) } }
            )
        }
        return chipRow(label: "Quality & feel", items: items)
    }

    private func chipRow(label: String, items: [(title: String, active: Bool, tint: Color, action: () -> Void)]) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(p.muted)
                .frame(width: 78, alignment: .leading)
                .padding(.top, 4)
            FlowLayout(spacing: 5) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    Button(action: item.action) {
                        Text(item.title)
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 9)
                            .frame(height: 22)
                            .background(item.active ? item.tint.opacity(0.20) : p.element, in: Capsule())
                            .overlay(Capsule().stroke(item.active ? item.tint.opacity(0.6) : .clear, lineWidth: 1))
                            .foregroundStyle(item.active ? item.tint : p.foreground)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

/// Target energy (dashed, labelled) against achieved energy (solid foreground, labelled).
struct CurveView: View {
    let stages: [Stage]
    let achieved: [Double]?
    @Environment(\.palette) private var p
    var body: some View {
        GeometryReader { g in
            let total = max(stages.last?.endSeconds ?? 1, 1)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 8).fill(p.canvas)
                ForEach(1..<4) { i in Rectangle().fill(p.hairline.opacity(0.25)).frame(height: 1).offset(y: g.size.height * Double(i) / 4) }
                Path { path in
                    let curve = TargetCurve(stages: stages, totalSeconds: total)
                    for i in 0...240 {
                        let pt = CGPoint(x: g.size.width * Double(i) / 240, y: g.size.height * (1 - curve.energy(at: total * Double(i) / 240)))
                        i == 0 ? path.move(to: pt) : path.addLine(to: pt)
                    }
                }.stroke(p.target, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                if let a = achieved.map(EnergyProfile.smoothed), a.count > 1 {
                    Path { path in
                        for (i, v) in a.enumerated() {
                            let pt = CGPoint(x: g.size.width * Double(i) / Double(a.count - 1), y: g.size.height * (1 - v))
                            i == 0 ? path.move(to: pt) : path.addLine(to: pt)
                        }
                    }.stroke(p.foreground, lineWidth: 2)
                }
                HStack(spacing: 14) {
                    Label("target", systemImage: "minus").foregroundStyle(p.target)
                    if achieved != nil { Label("achieved", systemImage: "minus").foregroundStyle(p.foreground) }
                }.font(.system(size: 10.5, weight: .medium)).padding(8)
            }
        }
    }
}
