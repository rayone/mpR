import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
var failures = 0
func check(_ ok: Bool, _ message: String, line: Int = #line) {
    if ok { print("  ok: \(message)") } else { print("  FAIL (line \(line)): \(message)"); failures += 1 }
}

/// What the sidecar prints when its state changes, as `streamR` emits it.
func status(_ state: String, receiver: String? = "heos:1", detail: String = "", volume: Double? = nil) -> Data {
    let id = receiver.map { "\"\($0)\"" } ?? "null"
    let vol = volume.map { String($0) } ?? "null"
    let line = #"{"event": "status", "component": "netaudio", "level": "info", "state": "\#(state)", "receiver_id": \#(id), "receiver_name": "Living Room AVR", "detail": "\#(detail)", "volume": \#(vol)}"# + "\n"
    return Data(line.utf8)
}
let receiver1 = try! JSONDecoder().decode(NetworkReceiver.self, from: Data(
    #"{"id":"heos:1","name":"Living Room AVR","model":null,"host":"192.0.2.21","protocol_label":"HEOS","available":true,"volume_supported":true}"#.utf8))

MainActor.assumeIsolated {
    // Without the bundled runtime no sidecar starts, so only the app's own decisions are tested.
    let output = OutputController()
    var mutes: [Bool] = [], ended = 0
    output.onMute = { mutes.append($0) }
    output.onRouteEnded = { ended += 1 }

    // Idle status lines from a discovery pass change nothing.
    output.ingest(status("idle", receiver: nil))
    check(mutes.isEmpty && !output.isRouting && !output.localMuted, "an idle status with no cast mutes nothing")

    // Choosing a receiver does not silence this Mac: it keeps playing until the receiver accepts the stream.
    output.select(receiver1, title: "Song")
    check(output.isRouting && !output.localMuted && mutes.isEmpty, "choosing a receiver leaves this Mac audible")
    output.ingest(status("connecting"))
    check(mutes.isEmpty && !output.localMuted, "while the receiver is connecting this Mac stays audible")

    // The receiver accepts: now, and only now, this Mac is muted.
    output.ingest(status("streaming", detail: "Streaming to Living Room AVR"))
    check(mutes == [true] && output.localMuted, "when the receiver reports streaming, this Mac is muted")
    output.ingest(status("streaming", detail: "Streaming to Living Room AVR"))
    check(mutes == [true], "a repeated streaming status does not mute twice")

    // The listener turns the speakers back on; a reconnect does not override that choice.
    output.localMuted = false
    output.ingest(status("reconnecting"))
    output.ingest(status("streaming"))
    check(mutes == [true] && !output.localMuted, "a reconnect does not mute this Mac again after the listener un-muted it")

    // The stream ends from the receiver's side: the speakers come back and the route is released.
    output.ingest(status("stopped", receiver: nil))
    check(ended == 1 && !output.isRouting && output.activeID == nil, "when the stream stops, the route is released and the tap is told to go")

    // A failed connection leaves this Mac audible and releases the route.
    output.select(receiver1, title: "Song")
    output.ingest(status("connecting"))
    output.ingest(status("error", detail: "Could not stream to Living Room AVR"))
    check(ended == 2 && !output.isRouting && mutes == [true], "a failed connection never muted this Mac and releases the route")

    // Choosing "This Mac" releases a live cast; the late "stopped" from the sidecar must not release anything twice.
    output.select(receiver1, title: "Song")
    output.ingest(status("connecting")); output.ingest(status("streaming"))
    check(mutes == [true, true], "a second cast mutes again on its own streaming report")
    output.stopCasting()
    output.ingest(status("stopped", receiver: nil))
    check(ended == 2 && !output.isRouting, "choosing This Mac releases the cast once, and the late stopped status does nothing more")

    // The feed format is announced before the receiver is chosen. Commands wait in `pending` because no sidecar
    // runs in this test, so their order is what would be sent.
    let before = output.pending.count
    output.select(receiver1, title: "Song", rate: 44100)
    let sent = output.pending.dropFirst(before).compactMap { $0["cmd"] as? String }
    check(sent == ["feed_format", "play_file", "select"], "feed_format is sent before the receiver is chosen (\(sent))")
    let formats = output.pending.dropFirst(before).first { $0["cmd"] as? String == "feed_format" }
    check(formats?["sample_rate"] as? Int == 44100 && formats?["bits"] as? Int == 24,
          "the announced sample rate and bit depth match the 24-bit player output")
    let beforeNoRate = output.pending.count
    output.select(receiver1, title: "Song")
    check(output.pending.dropFirst(beforeNoRate).compactMap { $0["cmd"] as? String } == ["play_file", "select"],
          "with nothing playing, no format is announced yet (it follows when playback starts)")

    // Re-configuring with the same rate and bits skips redundant feed_format; changing either re-announces.
    let cfgOut = OutputController()
    cfgOut.openTransport = { _, _ in { _, _ in } }
    cfgOut.select(receiver1, title: "Song", rate: 44100, bits: 24)
    let beforeSame = cfgOut.pending.count
    cfgOut.configure(rate: 44100, title: "Next Track", bits: 24)
    let sentSame = cfgOut.pending.dropFirst(beforeSame).compactMap { $0["cmd"] as? String }
    check(sentSame == ["set_title"], "configure with unchanged rate/bits sends only set_title (\(sentSame))")
    let beforeChanged = cfgOut.pending.count
    cfgOut.configure(rate: 48000, title: "Track 3", bits: 24)
    let sentChanged = cfgOut.pending.dropFirst(beforeChanged).compactMap { $0["cmd"] as? String }
    check(sentChanged == ["feed_format", "set_title"], "configure with changed rate announces feed_format first (\(sentChanged))")
    cfgOut.terminateNow()

    // Discovery spinner clears on discover_done.
    output.discover()
    check(output.discovering, "discover sets discovering = true")
    output.ingest(Data("{\"event\": \"discover_done\"}\n".utf8))
    check(!output.discovering, "discover_done clears discovering spinner")

    // Volume syncs from status updates and rapid slider changes are coalesced.
    output.ingest(status("streaming", detail: "Streaming to Living Room AVR", volume: 0.72))
    check(abs(output.remoteVolume - 0.72) < 0.001, "status notification syncs receiver volume (\(output.remoteVolume))")
    let beforeVol = output.pending.count
    output.setVolume(0.20); output.setVolume(0.45); output.setVolume(0.65)
    let sentVol = output.pending.dropFirst(beforeVol).filter { ($0["cmd"] as? String) == "set_volume" }
    check(sentVol.count == 1, "rapid volume drags coalesce into one immediate send while throttling (\(sentVol.count))")

    // Selecting a receiver clears previous error and marks connecting state.
    output.ingest(Data("{\"event\": \"error\", \"message\": \"old failure\"}\n".utf8))
    check(output.error == "old failure", "error event sets output.error")
    output.select(receiver1, title: "Song")
    check(output.error == nil && output.isConnecting && output.activeID == receiver1.id,
          "select clears previous error and sets active connecting state")

    // Stale idle status from discovery does not clear active connecting receiver.
    output.ingest(status("idle", receiver: nil, detail: "Scanning…"))
    check(output.isRouting && output.isConnecting && output.activeID == receiver1.id,
          "stale idle discovery status while connecting preserves active receiver")

    // Cache loading populates receivers synchronously before streamR starts.
    let cacheTmp = FileManager.default.temporaryDirectory.appendingPathComponent("mpr-cast-cache-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: cacheTmp) }
    let cacheJSON = #"{"receivers":[{"id":"heos:1","name":"Living Room AVR","model":"AVR-1","host":"192.0.2.21","protocol_label":"HEOS","available":true,"volume_supported":true}],"subnets":["192.0.2.0/24"]}"#
    try! Data(cacheJSON.utf8).write(to: cacheTmp)
    let cachedOut = OutputController()
    cachedOut.cacheURL = cacheTmp
    cachedOut.loadCachedReceivers()
    check(cachedOut.receivers.count == 1 && cachedOut.receivers[0].name == "Living Room AVR" && cachedOut.cachedSubnets == ["192.0.2.0/24"],
          "loadCachedReceivers populates cached receivers and subnets immediately")

    // onStreamReady fires once per transition into streaming while routing, and not while connecting or stopped.
    var readyCount = 0
    let readyOut = OutputController()
    readyOut.onStreamReady = { readyCount += 1 }
    readyOut.select(receiver1, title: "Song")
    readyOut.ingest(status("connecting"))
    check(readyCount == 0, "onStreamReady does not fire while connecting")
    readyOut.ingest(status("streaming", detail: "Streaming to Living Room AVR"))
    readyOut.ingest(status("streaming", detail: "Streaming to Living Room AVR"))
    check(readyCount == 1, "onStreamReady fires once when receiver enters streaming (\(readyCount))")
    readyOut.stopCasting()
    readyOut.select(receiver1, title: "Song 2")
    readyOut.ingest(status("streaming", detail: "Streaming to Living Room AVR"))
    check(readyCount == 2, "onStreamReady fires again on a subsequent cast (\(readyCount))")

    // Measured stream lead comes dynamically from streamR per receiver (never hardcoded), plus optional per-receiver ms DSP trim.
    do {
        let prevTrims = UserDefaults.standard.dictionary(forKey: OutputController.leadTrimsKey)
        let prevCals = UserDefaults.standard.dictionary(forKey: OutputController.calibratedLeadsKey)
        defer {
            if let prevTrims { UserDefaults.standard.set(prevTrims, forKey: OutputController.leadTrimsKey) }
            else { UserDefaults.standard.removeObject(forKey: OutputController.leadTrimsKey) }
            if let prevCals { UserDefaults.standard.set(prevCals, forKey: OutputController.calibratedLeadsKey) }
            else { UserDefaults.standard.removeObject(forKey: OutputController.calibratedLeadsKey) }
        }
        let avr1 = try! JSONDecoder().decode(NetworkReceiver.self, from: Data(
            #"{"id":"heos:avr1-test","name":"AVR-1","model":"AVR-1","host":"192.0.2.21","protocol_label":"HEOS","available":true,"volume_supported":true}"#.utf8))
        let avr2 = try! JSONDecoder().decode(NetworkReceiver.self, from: Data(
            #"{"id":"heos:avr2-test","name":"AVR-2","model":"AVR-2","host":"192.0.2.22","protocol_label":"HEOS","available":true,"volume_supported":true}"#.utf8))
        var liveLeads: [Double] = []
        let leadOut = OutputController()
        leadOut.onLeadChanged = { liveLeads.append($0) }
        leadOut.select(avr1, title: "Track")
        leadOut.clearCalibration()
        leadOut.resetLeadTrim()
        check(leadOut.effectiveLeadSeconds == 0, "before streamR measures receiver buffer, no hardcoded lead is assumed")
        leadOut.ingest(Data(#"{"event":"status","state":"streaming","receiver_id":"heos:avr1-test","receiver_name":"AVR-1","lead_seconds":1.68}"#.utf8 + Data([10])))
        check(abs(leadOut.measuredLeadSeconds - 1.68) < 0.001 && abs(leadOut.effectiveLeadSeconds - 1.68) < 0.001,
              "AVR-1 adopts its own dynamically measured stream lead (1.68 s)")
        leadOut.adjustLeadTrim(byMs: 50)
        check(abs(leadOut.effectiveLeadSeconds - 1.73) < 0.001 && abs((liveLeads.last ?? 0) - 1.73) < 0.001,
              "+50 ms DSP trim updates effectiveLeadSeconds live to 1.73 s")
        leadOut.adjustLeadTrim(byMs: 800)
        check(leadOut.leadTrimMs == 850 && abs(leadOut.effectiveLeadSeconds - 2.53) < 0.001,
              "lead trim allows offsets above 500 ms (e.g. +850 ms for AVR-1)")
        leadOut.adjustLeadTrim(byMs: -800)
        leadOut.select(avr2, title: "Track")
        leadOut.clearCalibration()
        leadOut.resetLeadTrim()
        leadOut.ingest(Data(#"{"event":"status","state":"streaming","receiver_id":"heos:avr2-test","receiver_name":"AVR-2","lead_seconds":1.32}"#.utf8 + Data([10])))
        check(abs(leadOut.effectiveLeadSeconds - 1.32) < 0.001,
              "AVR-2 adopts its own distinct measured stream lead (1.32 s) without inheriting AVR-1's trim")
        let leadOutReloaded = OutputController()
        leadOutReloaded.select(avr1, title: "Track")
        check(leadOutReloaded.leadTrimMs == 50, "per-receiver DSP trim persists independently per receiver ID")

        // Acoustic calibration precedence + persistence + clock telemetry forwarding.
        var clockEvents: [(Int64, Double)] = []
        leadOut.onClockFeedback = { buf, sr in clockEvents.append((buf, sr)) }
        leadOut.applyCalibratedLead(1.684)
        check(abs(leadOut.effectiveLeadSeconds - 1.684) < 0.001 && leadOut.leadTrimMs == 0,
              "acoustic calibrated lead overrides auto lead and resets trim")
        leadOut.ingest(Data(#"{"event":"clock","acked_frames":96000,"buffer_frames":2400,"sample_rate":48000}"#.utf8 + Data([10])))
        check(clockEvents.count == 1 && clockEvents[0].0 == 2400 && clockEvents[0].1 == 48000,
              "stream.clock telemetry forwards buffer_frames and sample_rate for drift lock")
    }

    // AcousticCalibrator FFT cross-correlation accuracy (< 2 ms error in room noise) and pure-noise rejection.
    let sr = 48_000.0
    let chirp = AcousticCalibrator.generateChirp(sampleRate: sr)
    let trueLag = 1.683
    let lagSamples = Int((trueLag * sr).rounded())
    var rec = [Float](repeating: 0, count: Int(3.5 * sr))
    var rng: UInt64 = 0x5EED_CAFE
    for i in rec.indices {
        rng = rng &* 6364136223846793005 &+ 1442695040888963407
        rec[i] = (Float(Int32(truncatingIfNeeded: rng >> 32)) / Float(Int32.max)) * 0.015
    }
    let noiseOnly = AcousticCalibrator.measureLag(recording: rec, template: chirp, sampleRate: sr)
    check(noiseOnly == nil, "AcousticCalibrator rejects pure background noise without false lock")
    for i in chirp.indices { rec[lagSamples + i] += chirp[i] * 0.45 }
    let match = AcousticCalibrator.measureLag(recording: rec, template: chirp, sampleRate: sr)
    check(match != nil && abs(match!.lagSeconds - trueLag) < 0.002 && match!.snr > 10,
          "AcousticCalibrator locks onto delayed chirp in noise within 2 ms (got \(String(format: "%.4f", match?.lagSeconds ?? -1)) s, SNR \(String(format: "%.1f", match?.snr ?? 0)))")

    print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
}
