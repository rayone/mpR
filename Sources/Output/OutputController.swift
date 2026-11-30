import Darwin
import Foundation
import Observation

struct NetworkReceiver: Identifiable, Codable {
    let id: String
    let name: String
    let model: String?
    let host: String?
    let protocolLabel: String
    let available: Bool
    let volumeSupported: Bool
    enum CodingKeys: String, CodingKey {
        case id, name, model, host, available
        case protocolLabel = "protocol_label", volumeSupported = "volume_supported"
    }
}

/// Drives the `streamR` JSON-RPC 2.0 plugin (via an injected transport binding) and the processed-PCM feed.
/// Launch is explicit: opening a library or playing locally never starts network discovery.
@MainActor @Observable
final class OutputController {
    typealias RPCSender = (_ method: String, _ params: [String: Any]) -> Void
    typealias NotificationHandler = (_ method: String, _ params: [String: Any]) -> Void

    private(set) var receivers: [NetworkReceiver] = []
    private(set) var enabled = false
    private(set) var discovering = false
    private(set) var activeID: String?
    private(set) var activeName: String?
    private(set) var status = "Local output"
    private(set) var error: String?
    private(set) var streamURL: String?
    var localMuted = false
    /// True from choosing a receiver until "This Mac" or shutdown: the session attaches the PCM tap only then.
    private(set) var isRouting = false
    private(set) var isConnecting = false
    private(set) var streamSampleRate = 48000
    private(set) var streamBits = 24
    /// Receiver buffer lead (seconds) measured dynamically by `streamR` at stream start (`0` when unknown/local).
    private(set) var measuredLeadSeconds = 0.0
    /// Acoustic mic-calibrated end-to-end latency for the active receiver, if calibrated (takes precedence over auto lead).
    private(set) var calibratedLeadSeconds: Double?
    private(set) var calibrating = false
    /// Per-receiver fine audio-lead trim in ms (`-500...+500`) for post-network AVR DSP delay (Audyssey / Dirac / eARC).
    private(set) var leadTrimMs = 0
    var baseLeadSeconds: Double { calibratedLeadSeconds ?? measuredLeadSeconds }
    var effectiveLeadSeconds: Double {
        guard isRouting else { return 0 }
        return max(0, baseLeadSeconds + Double(leadTrimMs) / 1000.0)
    }
    var activeReceiver: NetworkReceiver? { activeID.flatMap { id in receivers.first { $0.id == id } } }
    /// The session applies these to the player. Set once, by `SessionModel`.
    var onMute: ((Bool) -> Void)?
    var onRouteEnded: (() -> Void)?
    var onStreamReady: (() -> Void)?
    var onLeadChanged: ((Double) -> Void)?
    var onClockFeedback: ((Int64, Double) -> Void)?
    /// Injected by the app to open a persistent `streamR` JSON-RPC 2.0 session via `PluginHost`.
    @ObservationIgnored var openTransport: ((@escaping NotificationHandler, @escaping () -> Void) async -> RPCSender?)?
    @ObservationIgnored var closeTransport: (() -> Void)?
    /// On-disk receiver cache (`netaudio-receivers.json`), loaded synchronously before `streamR` finishes booting.
    @ObservationIgnored var cacheURL: URL?
    private(set) var cachedSubnets: [String] = []

    private var lastState = "idle"
    private var mutedForThisCast = false
    /// Extra unicast ranges to scan, for receivers on another subnet or VLAN that multicast cannot reach.
    var scanRanges: String { didSet { UserDefaults.standard.set(scanRanges, forKey: Self.rangesKey) } }
    static let rangesKey = "networkScanRanges"
    static let leadTrimsKey = "networkReceiverLeadTrimMs"
    static let calibratedLeadsKey = "networkReceiverCalibratedLeads"
    static let maxLeadTrimMs = 3000
    static let leadTrimStepMs = 50
    private static let maxPending = 64
    private static let volumeInterval: TimeInterval = 0.12
    var remoteVolume = 0.5
    let feed = PCMFeed()

    private var savedLeadTrims: [String: Int]
    private var savedCalibratedLeads: [String: Double]
    private var sender: RPCSender?
    private var startTask: Task<Void, Never>?
    private var discoverTimeoutTask: Task<Void, Never>?
    private var volumeTask: Task<Void, Never>?
    private var lastVolumeSentAt = Date.distantPast
    private var pendingVolume: Double?
    private var hasOpenedDiscovery = false
    private var buffer = Data()
    private var ready = false
    /// Commands waiting for `streamR`'s first "ready". Readable so tests can verify command ordering.
    private(set) var pending: [[String: Any]] = []
    private var feedPort = 0
    private var announcedFormat: (rate: Int, bits: Int)?

    init() {
        scanRanges = UserDefaults.standard.string(forKey: Self.rangesKey) ?? ""
        savedLeadTrims = UserDefaults.standard.dictionary(forKey: Self.leadTrimsKey) as? [String: Int] ?? [:]
        savedCalibratedLeads = UserDefaults.standard.dictionary(forKey: Self.calibratedLeadsKey) as? [String: Double] ?? [:]
    }

    func clearError() { error = nil }

    func enable() {
        guard sender == nil, startTask == nil else { return }
        guard let openTransport else {
            error = "streamR plugin is not installed"
            return
        }
        enabled = true
        error = nil
        status = "Starting streamR…"
        startTask = Task { [weak self] in
            guard let self else { return }
            let rpc = await openTransport(
                { [weak self] method, params in self?.handleNotification(method, params: params) },
                { [weak self] in self?.handleDisconnect() }
            )
            self.startTask = nil
            guard let rpc else {
                self.handleDisconnect(message: "streamR could not start")
                return
            }
            self.sender = rpc
            rpc("stream.start", [:])
        }
    }

    func discover() {
        error = nil
        enable()
        discovering = true
        armDiscoverTimeout()
        send(["cmd": "discover", "timeout": 8, "ranges": scanRanges])
    }

    private func armDiscoverTimeout() {
        discoverTimeoutTask?.cancel()
        discoverTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(18))
            guard !Task.isCancelled, let self, self.discovering else { return }
            self.discovering = false
        }
    }

    private func finishDiscovery() {
        discoverTimeoutTask?.cancel()
        discoverTimeoutTask = nil
        discovering = false
    }

    /// Opening the Cast panel shows any cached receivers immediately, starts `streamR` (once), and scans on first open.
    func open() {
        loadCachedReceivers()
        enable()
        if !hasOpenedDiscovery {
            hasOpenedDiscovery = true
            discover()
        }
    }

    /// Reads cached receivers and subnets from `cacheURL` so the Cast panel is populated on its first frame.
    func loadCachedReceivers() {
        guard let cacheURL, let data = try? Data(contentsOf: cacheURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let subs = obj["subnets"] as? [String] { cachedSubnets = subs }
        if receivers.isEmpty, let list = obj["receivers"],
           let raw = try? JSONSerialization.data(withJSONObject: list),
           let decoded = try? JSONDecoder().decode([NetworkReceiver].self, from: raw) {
            receivers = decoded
        }
    }

    /// Local IPv4 /24 subnet (e.g. `192.168.1.0/24`) for displaying search scope when nothing is cached yet.
    static func localSubnetHint() -> String? {
        var ptr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ptr) == 0, let first = ptr else { return nil }
        defer { freeifaddrs(first) }
        var fallback: String?
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let node = cur {
            defer { cur = node.pointee.ifa_next }
            let flags = Int32(node.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
                  let addr = node.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            let sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var copy = sin
            guard inet_ntop(AF_INET, &copy, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            let parts = String(cString: buf).split(separator: ".")
            guard parts.count == 4 else { continue }
            let subnet = "\(parts[0]).\(parts[1]).\(parts[2]).0/24"
            let name = String(cString: node.pointee.ifa_name)
            if name.hasPrefix("en") { return subnet }
            if fallback == nil { fallback = subnet }
        }
        return fallback
    }

    func setScanRanges(_ ranges: String) {
        scanRanges = ranges.trimmingCharacters(in: .whitespacesAndNewlines)
        discover()
    }

    /// Back to this Mac's speakers. `streamR` keeps running so choosing a receiver again is quick.
    func stopCasting() {
        error = nil
        guard isRouting else { return }
        send(["cmd": "stop"])
        isRouting = false; isConnecting = false; activeID = nil; activeName = nil
        measuredLeadSeconds = 0; calibratedLeadSeconds = nil; leadTrimMs = 0; mutedForThisCast = false; lastState = "idle"
        status = "Playing on this Mac"
    }

    /// Ends `streamR` at once (app quit), so it never outlives mpR holding its ports.
    func terminateNow() {
        startTask?.cancel(); startTask = nil
        discoverTimeoutTask?.cancel(); discoverTimeoutTask = nil
        volumeTask?.cancel(); volumeTask = nil
        sender = nil
        closeTransport?()
        enabled = false; ready = false; discovering = false; isConnecting = false
        measuredLeadSeconds = 0; calibratedLeadSeconds = nil
        feed.stop(); feedPort = 0; announcedFormat = nil
    }

    /// MusicStudio's order: announce feed format before selecting a receiver so its first request gets the right rate.
    func select(_ receiver: NetworkReceiver, title: String, rate: Int? = nil, bits: Int = 24) {
        enable()
        error = nil
        streamBits = bits
        if let rate {
            streamSampleRate = rate
            announcedFormat = (rate, bits)
            send(["cmd": "feed_format", "sample_rate": rate, "channels": 2, "bits": bits])
        }
        send(["cmd": "play_file", "path": NSNull(), "title": title])
        send(["cmd": "select", "id": receiver.id, "title": title])
        activeID = receiver.id; activeName = receiver.name
        measuredLeadSeconds = 0
        calibratedLeadSeconds = savedCalibratedLeads[receiver.id]
        leadTrimMs = savedLeadTrims[receiver.id] ?? 0
        isRouting = true; isConnecting = true; mutedForThisCast = false; lastState = "connecting"
        status = "Connecting to \(receiver.name)…"
    }

    func adjustLeadTrim(byMs delta: Int) {
        setLeadTrimMs(leadTrimMs + delta)
    }

    func resetLeadTrim() {
        setLeadTrimMs(0)
    }

    func applyCalibratedLead(_ seconds: Double, for receiverID: String? = nil) {
        let clamped = min(max(0.05, seconds), 6.0)
        calibratedLeadSeconds = clamped
        leadTrimMs = 0
        if let id = receiverID ?? activeID {
            savedCalibratedLeads[id] = clamped
            UserDefaults.standard.set(savedCalibratedLeads, forKey: Self.calibratedLeadsKey)
            savedLeadTrims[id] = 0
            UserDefaults.standard.set(savedLeadTrims, forKey: Self.leadTrimsKey)
        }
        if isRouting, !isConnecting { onLeadChanged?(effectiveLeadSeconds) }
    }

    func clearCalibration() {
        calibratedLeadSeconds = nil
        if let activeID {
            savedCalibratedLeads.removeValue(forKey: activeID)
            UserDefaults.standard.set(savedCalibratedLeads, forKey: Self.calibratedLeadsKey)
        }
        if isRouting, !isConnecting { onLeadChanged?(effectiveLeadSeconds) }
    }

    /// Plays a brief chirp through the active receiver and listens with the Mac mic to measure true room-to-DAC latency.
    func calibrateSync() async -> Bool {
        guard isRouting, !isConnecting, !calibrating, let recvID = activeID else { return false }
        calibrating = true
        error = nil
        defer { calibrating = false }
        let feed = self.feed
        let sr = Double(streamSampleRate)
        do {
            let match = try await AcousticCalibrator.calibrate(sampleRate: sr) { pcm in feed.write(pcm) }
            guard activeID == recvID, isRouting else { return false }
            applyCalibratedLead(match.lagSeconds, for: recvID)
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    private func setLeadTrimMs(_ value: Int) {
        let clamped = min(max(-Self.maxLeadTrimMs, value), Self.maxLeadTrimMs)
        guard clamped != leadTrimMs else { return }
        leadTrimMs = clamped
        if let activeID {
            savedLeadTrims[activeID] = clamped
            UserDefaults.standard.set(savedLeadTrims, forKey: Self.leadTrimsKey)
        }
        if isRouting, !isConnecting { onLeadChanged?(effectiveLeadSeconds) }
    }

    func configure(rate: Int, title: String, bits: Int = 24) {
        guard enabled else { return }
        streamSampleRate = rate
        streamBits = bits
        if announcedFormat?.rate != rate || announcedFormat?.bits != bits {
            announcedFormat = (rate, bits)
            send(["cmd": "feed_format", "sample_rate": rate, "channels": 2, "bits": bits])
        }
        send(["cmd": "set_title", "title": title])
    }

    func setTitle(_ title: String) {
        guard enabled, isRouting else { return }
        send(["cmd": "set_title", "title": title])
    }

    func transport(_ action: String) { guard enabled else { return }; send(["cmd": "transport", "action": action]) }
    func seek(_ seconds: Double) { guard enabled else { return }; send(["cmd": "seek", "position": seconds]) }

    func setVolume(_ value: Double) {
        let clamped = min(max(value, 0), 1)
        remoteVolume = clamped
        pendingVolume = clamped
        guard volumeTask == nil else { return }
        let elapsed = Date().timeIntervalSince(lastVolumeSentAt)
        if elapsed >= Self.volumeInterval {
            flushPendingVolume()
        } else {
            let wait = Self.volumeInterval - elapsed
            volumeTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled, let self else { return }
                self.volumeTask = nil
                self.flushPendingVolume()
            }
        }
    }

    private func flushPendingVolume() {
        guard let level = pendingVolume else { return }
        pendingVolume = nil
        lastVolumeSentAt = Date()
        send(["cmd": "set_volume", "level": level])
    }

    func shutdown() {
        startTask?.cancel(); startTask = nil
        discoverTimeoutTask?.cancel(); discoverTimeoutTask = nil
        volumeTask?.cancel(); volumeTask = nil
        pendingVolume = nil
        if let sender { sender("shutdown", [:]) }
        closeTransport?()
        sender = nil
        enabled = false; ready = false; discovering = false; isConnecting = false
        pending.removeAll(); feed.stop(); feedPort = 0; announcedFormat = nil; localMuted = false; isRouting = false
        measuredLeadSeconds = 0; leadTrimMs = 0
        activeID = nil; activeName = nil; streamURL = nil; status = "Local output"; lastState = "idle"
    }

    private func send(_ payload: [String: Any]) {
        guard ready, let sender else {
            if pending.count < Self.maxPending { pending.append(payload) }
            return
        }
        guard let cmd = payload["cmd"] as? String else { return }
        var params = payload
        params.removeValue(forKey: "cmd")
        let method = cmd == "shutdown" ? "shutdown" : "stream.\(cmd)"
        sender(method, params)
    }

    /// Handles JSON-RPC 2.0 notifications pushed by `streamR` (`stream.ready`, `stream.receivers`, `stream.status`, `stream.error`).
    func handleNotification(_ method: String, params: [String: Any]) {
        let event = method.hasPrefix("stream.") ? String(method.dropFirst("stream.".count)) : method
        handleEvent(event, payload: params)
    }

    /// Legacy NDJSON test helper so existing unit tests can feed sidecar event lines directly.
    func ingest(_ data: Data) {
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 10) {
            let line = Data(buffer[..<newline]); buffer.removeSubrange(...newline)
            guard let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let event = o["event"] as? String else { continue }
            handleEvent(event, payload: o)
        }
    }

    private func handleEvent(_ event: String, payload o: [String: Any]) {
        switch event {
        case "ready":
            ready = true
            if let port = o["feed_port"] as? Int, port != feedPort { feedPort = port; feed.connect(port: port) }
            if let port = o["stream_port"] as? Int { streamURL = "http://\(ProcessInfo.processInfo.hostName):\(port)/stream.wav" }
            let todo = pending; pending.removeAll()
            for message in todo { send(message) }
        case "receivers":
            if let list = o["receivers"], let data = try? JSONSerialization.data(withJSONObject: list),
               let receivers = try? JSONDecoder().decode([NetworkReceiver].self, from: data) { self.receivers = receivers }
        case "discover_done":
            finishDiscovery()
        case "status":
            let state = o["state"] as? String
            let recvID = o["receiver_id"] as? String
            if isRouting && isConnecting && state == "idle" && recvID == nil { break }
            activeID = recvID; activeName = o["receiver_name"] as? String
            if let recvID {
                calibratedLeadSeconds = savedCalibratedLeads[recvID]
                leadTrimMs = savedLeadTrims[recvID] ?? 0
            }
            var leadUpdated = false
            if let lead = o["lead_seconds"] as? Double, lead > 0, abs(lead - measuredLeadSeconds) > 0.0005 {
                measuredLeadSeconds = lead
                if calibratedLeadSeconds == nil { leadUpdated = true }
            }
            status = o["detail"] as? String ?? state ?? ""
            if let vol = o["volume"] as? Double, volumeTask == nil, pendingVolume == nil {
                remoteVolume = min(max(vol, 0), 1)
            }
            let prevState = lastState
            if let state { apply(state: state) }
            if leadUpdated, isRouting, !isConnecting, prevState == "streaming" {
                onLeadChanged?(effectiveLeadSeconds)
            }
        case "clock":
            if isRouting, !isConnecting,
               let buf = o["buffer_frames"] as? Int,
               let sr = o["sample_rate"] as? Int, sr > 0 {
                onClockFeedback?(Int64(buf), Double(sr))
            }
        case "error":
            error = o["message"] as? String
            finishDiscovery()
        default:
            break
        }
    }

    private func handleDisconnect(message: String? = nil) {
        let wasRouting = isRouting
        feed.stop(); feedPort = 0; announcedFormat = nil; enabled = false; ready = false; sender = nil
        pending.removeAll()
        isRouting = false; isConnecting = false; localMuted = false; mutedForThisCast = false; lastState = "idle"
        measuredLeadSeconds = 0; leadTrimMs = 0
        activeID = nil; activeName = nil; streamURL = nil
        status = message ?? "Output service stopped"; finishDiscovery()
        if let message { error = message }
        if wasRouting {
            onMute?(false)
            onRouteEnded?()
        }
    }

    /// Acts on a change of `streamR`'s state: mute this Mac when the receiver accepts the stream, and restore speakers on error/end.
    func apply(state: String) {
        isConnecting = (state == "connecting" || state == "reconnecting")
        let before = lastState
        guard state != before else { return }
        lastState = state
        switch state {
        case "streaming":
            if isRouting, !mutedForThisCast { mutedForThisCast = true; localMuted = true; onMute?(true) }
            if isRouting { onStreamReady?() }
        case "error":
            if isRouting { endRouting() }
        case "idle", "stopped":
            if isRouting, ["connecting", "streaming", "reconnecting", "paused"].contains(before) { endRouting() }
        default: break
        }
    }

    private func endRouting() {
        isRouting = false; isConnecting = false; activeID = nil; activeName = nil
        measuredLeadSeconds = 0; calibratedLeadSeconds = nil; leadTrimMs = 0
        mutedForThisCast = false; localMuted = false; lastState = "idle"
        onRouteEnded?()
    }
}
