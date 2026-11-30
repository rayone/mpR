import SwiftUI

/// Context-aware, dynamically rotating two-line status readout for `NowPlayingBar`.
struct TransportStatus: Equatable, Sendable {
    enum Tone: Equatable, Sendable { case normal, live, warning, error }

    struct Snapshot: Sendable {
        var hasTransport: Bool = false
        var isPlaying: Bool = false
        var queueCount: Int = 0
        var queueIndex: Int? = nil
        var resumeIndex: Int = 0
        var resumeSeconds: Double = 0
        var pendingAuditionSeconds: Double? = nil
        var isMixing: Bool = false
        var nextTrackIndex: Int? = nil
        var nextStartsIn: Double? = nil
        var currentCamelot: String = ""
        var nextCamelot: String = ""
        var handoffTechnique: String? = nil
        var handoffSeconds: Double = 0
        var ending: EndingRule? = nil
        var error: String? = nil
        var underruns: Int = 0
        var localVolume: Float = 1
        var isRouting: Bool = false
        var isConnecting: Bool = false
        var calibrating: Bool = false
        var receiverName: String? = nil
        var effectiveLeadSeconds: Double = 0
        var effectName: String? = nil
        var effectBypassed: Bool = false
        var planning: Bool = false
        var describing: Bool = false
        var isAnalysing: Bool = false
        var analysisDone: Int = 0
        var analysisTotal: Int = 0
        var isIndexing: Bool = false
        var scanned: Int = 0
        var total: Int = 0
        var songBenchInstalling: Bool = false
        var songBenchCurrentName: String? = nil
        var pendingTagWrites: Int = 0
        var pendingTagWriteReason: String = ""
        var pendingEmbeddings: Int = 0
    }

    let line1: String
    let items: [String]
    let tone: Tone
    let secondaryTone: Tone
    let pinned: Bool
    var line2: String { items.first ?? "" }

    @MainActor
    static func make(session: SessionModel, library: LibraryStore) -> TransportStatus {
        let deck0 = session.deck(0)
        let deck1 = session.deck(1)
        let handoff = session.handoffIntoNext()
        return make(Snapshot(
            hasTransport: session.hasTransport,
            isPlaying: session.isPlaying,
            queueCount: session.queue.count,
            queueIndex: session.queueIndex,
            resumeIndex: session.resumeIndex,
            resumeSeconds: session.resumeSeconds,
            pendingAuditionSeconds: session.pendingAudition?.seconds,
            isMixing: deck1?.mixing == true,
            nextTrackIndex: deck1?.index,
            nextStartsIn: deck1?.startsIn,
            currentCamelot: deck0?.asset.camelot ?? "",
            nextCamelot: deck1?.asset.camelot ?? "",
            handoffTechnique: handoff?.technique,
            handoffSeconds: handoff?.seconds ?? 0,
            ending: session.ending,
            error: session.error ?? session.output.error ?? session.plugins.error,
            underruns: session.underruns,
            localVolume: session.localVolume,
            isRouting: session.output.isRouting,
            isConnecting: session.output.isConnecting,
            calibrating: session.output.calibrating,
            receiverName: session.output.activeName,
            effectiveLeadSeconds: session.output.effectiveLeadSeconds,
            effectName: session.plugins.info?.name,
            effectBypassed: session.plugins.bypassed,
            planning: session.planning,
            describing: session.describing,
            isAnalysing: library.isAnalysing,
            analysisDone: library.analysisDone,
            analysisTotal: library.analysisTotal,
            isIndexing: library.isIndexing,
            scanned: library.scanned,
            total: library.total,
            songBenchInstalling: library.songBenchInstalling,
            songBenchCurrentName: library.songBenchCurrentName,
            pendingTagWrites: library.pendingTagWrites,
            pendingTagWriteReason: library.pendingTagWriteReason,
            pendingEmbeddings: library.soundSearchAvailable ? library.pendingEmbeddings : 0
        ))
    }

    static func make(_ s: Snapshot) -> TransportStatus {
        let (line1, tone) = primaryLine(s)
        let secondary = secondaryState(s)
        return TransportStatus(line1: line1, items: secondary.items, tone: tone,
                               secondaryTone: secondary.tone, pinned: secondary.pinned)
    }

    private static func primaryLine(_ s: Snapshot) -> (String, Tone) {
        if let error = s.error, !error.isEmpty { return (error, .error) }
        if s.calibrating { return ("Calibrating \(s.receiverName ?? "receiver")…", .warning) }
        if s.isConnecting { return ("Connecting to \(s.receiverName ?? "receiver")…", .warning) }
        if s.hasTransport && s.isPlaying && s.isMixing {
            if let nextIdx = s.nextTrackIndex { return ("Mixing → Track \(nextIdx + 1) of \(s.queueCount)", .live) }
            return ("Mixing…", .live)
        }
        if s.hasTransport {
            let tone: Tone = s.isPlaying ? .live : .normal
            if let idx = s.queueIndex { return ("\(s.isPlaying ? "Playing" : "Paused") · Track \(idx + 1) of \(s.queueCount)", tone) }
            return (s.isPlaying ? "Audition · Playing" : "Audition · Paused", tone)
        }
        if let sec = s.pendingAuditionSeconds { return (sec > 0 ? "Paused at \(formatTime(sec))" : "Audition ready", .normal) }
        if s.queueCount == 0 { return ("Queue empty", .normal) }
        if s.resumeSeconds > 0, s.resumeIndex < s.queueCount { return ("Paused · Track \(s.resumeIndex + 1) of \(s.queueCount)", .normal) }
        return ("Ready · \(s.queueCount) queued", .normal)
    }

    private static func secondaryState(_ s: Snapshot) -> (items: [String], tone: Tone, pinned: Bool) {
        if s.underruns > 0 { return (["\(s.underruns) audio underrun\(s.underruns == 1 ? "" : "s")"], .warning, true) }
        if !s.isRouting && s.localVolume == 0 && s.hasTransport { return (["Local speakers muted"], .warning, true) }
        if s.calibrating { return (["Listening for test chirp…"], .warning, true) }
        if let urgent = liveHandoffLine(s) { return ([urgent], .normal, true) }
        if !s.hasTransport && s.pendingTagWrites > 0 {
            let base = "\(s.pendingTagWrites) tag write\(s.pendingTagWrites == 1 ? "" : "s") waiting"
            let msg = s.pendingTagWriteReason.isEmpty ? base : "\(base) (\(s.pendingTagWriteReason))"
            return ([msg], .warning, true)
        }
        let items = rotatingItems(s)
        return (items.isEmpty ? [fallbackLine(s)] : items, .normal, false)
    }

    private static func liveHandoffLine(_ s: Snapshot) -> String? {
        guard s.hasTransport && s.isPlaying else { return nil }
        let name = techniqueLabel(s.handoffTechnique ?? "segue")
        let keys = keyPair(from: s.currentCamelot, to: s.nextCamelot)
        if s.isMixing { return keys.isEmpty ? name : "\(name) · \(keys)" }
        if let startsIn = s.nextStartsIn, startsIn > 0 && startsIn <= 15 {
            let head = "\(name) in \(Int(ceil(startsIn))) s"
            return keys.isEmpty ? head : "\(head) · \(keys)"
        }
        return nil
    }

    private static func rotatingItems(_ s: Snapshot) -> [String] {
        var items: [String] = []
        if let preview = upcomingHandoffPreview(s) { items.append(preview) }
        if let deadline = deadlineLine(s.ending) { items.append(deadline) }
        if s.isRouting {
            let lead = s.effectiveLeadSeconds >= 0.005 ? " · \(Int((s.effectiveLeadSeconds * 1000).rounded())) ms" : ""
            items.append("Casting · \(s.receiverName ?? "Receiver")\(lead)")
        } else if s.localVolume == 0 {
            items.append("Local speakers muted")
        }
        if let fx = s.effectName { items.append(s.effectBypassed ? "FX bypassed · \(fx)" : "FX · \(fx)") }
        appendWorkerItems(s, into: &items)
        return items
    }

    private static func appendWorkerItems(_ s: Snapshot, into items: inout [String]) {
        if s.planning { items.append("Planning set…") }
        if s.describing { items.append("Reading request…") }
        if s.isAnalysing { items.append("Analysing \(s.analysisDone)/\(s.analysisTotal)") }
        if s.isIndexing { items.append("Indexing \(s.scanned)/\(s.total)") }
        if s.songBenchInstalling { items.append("Downloading SongBench…") }
        if let name = s.songBenchCurrentName { items.append("SongBench · \(name)") }
        if s.pendingTagWrites > 0 { items.append("\(s.pendingTagWrites) tag write\(s.pendingTagWrites == 1 ? "" : "s") waiting") }
        if s.pendingEmbeddings > 0 && !s.isAnalysing { items.append("\(s.pendingEmbeddings) awaiting sound index") }
    }

    private static func upcomingHandoffPreview(_ s: Snapshot) -> String? {
        guard s.hasTransport else { return nil }
        let name = techniqueLabel(s.handoffTechnique ?? "segue")
        let keys = keyPair(from: s.currentCamelot, to: s.nextCamelot)
        if let startsIn = s.nextStartsIn, startsIn > 15 && startsIn <= 60 {
            let head = "\(name) in \(Int(ceil(startsIn))) s"
            return keys.isEmpty ? head : "\(head) · \(keys)"
        }
        if s.handoffSeconds > 0 {
            let head = "Next: \(name) (\(Int(s.handoffSeconds.rounded())) s)"
            return keys.isEmpty ? head : "\(head) · \(keys)"
        }
        return nil
    }

    private static func deadlineLine(_ rule: EndingRule?) -> String? {
        guard let rule else { return nil }
        let target: (date: Date, tzID: String)? = switch rule {
        case .duration: nil
        case .deadline(let instant, let tzID): (instant, tzID)
        case .earliest(_, let instant, let tzID): (instant, tzID)
        }
        guard let target else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm"
        formatter.timeZone = TimeZone(identifier: target.tzID) ?? .current
        return "Ends \(formatter.string(from: target.date))"
    }

    private static func keyPair(from: String, to: String) -> String {
        guard !from.isEmpty && !to.isEmpty else { return "" }
        return from == to ? from : "\(from) → \(to)"
    }

    private static func fallbackLine(_ s: Snapshot) -> String {
        if s.hasTransport && s.queueIndex == nil && s.queueCount > 0 { return "\(s.queueCount) queued after" }
        if !s.hasTransport && s.resumeSeconds > 0 && s.resumeIndex < s.queueCount {
            return "At \(formatTime(s.resumeSeconds)) · Space resumes"
        }
        if !s.hasTransport && s.queueCount > 0 {
            let start = s.resumeIndex < s.queueCount ? s.resumeIndex : 0
            return "Space plays track \(start + 1)"
        }
        return s.queueCount == 0 ? "Add recordings or press ⌘?" : "This Mac"
    }
}

/// Isolated two-line status widget for `NowPlayingBar` with smooth 4 s rotation across active context items.
struct NowPlayingStatusView: View {
    private struct RotationKey: Equatable { let pinned: Bool; let count: Int }

    let session: SessionModel
    let library: LibraryStore
    @State private var tick = 0
    @Environment(\.palette) private var p

    var body: some View {
        let st = TransportStatus.make(session: session, library: library)
        let idx = (st.pinned || st.items.count <= 1) ? 0 : (tick % st.items.count)
        let shownLine2 = st.items[idx]
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                if st.tone != .normal { Circle().fill(dotColor(st.tone)).frame(width: 7, height: 7) }
                Text(st.line1).font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(textColor(st.tone, fallback: p.foreground)).lineLimit(1)
            }
            Text(shownLine2).font(.system(size: 10.5))
                .foregroundStyle(textColor(st.secondaryTone, fallback: p.secondary)).lineLimit(1)
        }
        .frame(width: 196, alignment: .leading)
        .help(([st.line1] + st.items).joined(separator: "\n"))
        .task(id: RotationKey(pinned: st.pinned, count: st.items.count)) {
            tick = 0
            guard !st.pinned, st.items.count > 1 else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                if !Task.isCancelled { tick += 1 }
            }
        }
    }

    private func dotColor(_ tone: TransportStatus.Tone) -> Color {
        switch tone {
        case .live, .error: p.red
        case .warning: p.warning
        case .normal: p.muted
        }
    }

    private func textColor(_ tone: TransportStatus.Tone, fallback: Color) -> Color {
        switch tone {
        case .error: p.error
        case .warning: p.warning
        case .live, .normal: fallback
        }
    }
}
