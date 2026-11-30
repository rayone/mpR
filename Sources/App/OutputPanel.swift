import AppKit
import SwiftUI

/// Cast / Stream panel powered by the optional `streamR` JSON-RPC 2.0 plugin.
/// Shows a first-use setup prompt if `streamR` is not installed yet; once installed, lists receivers cleanly.
struct OutputPanel: View {
    let session: SessionModel
    var library: LibraryStore? = nil
    @Environment(\.palette) private var p
    @State private var rangesDraft = ""
    @State private var showNetworkOptions = false
    @State private var copiedStreamURL = false

    private var streamActive: Bool { library.map { $0.plugins.isCapabilityActive("stream.control") } ?? true }
    private var streamActivity: PluginHost.Activity? { library?.plugins.activity[LibraryStore.streamPluginID] }

    var body: some View {
        @Bindable var output = session.output
        VStack(alignment: .leading, spacing: 12) {
            if !streamActive {
                installPromptCard
            } else {
                receiverList(output)
                if output.isRouting { activeControls(output) }
                if let error = output.error { errorBanner(error, output: output) }
                networkOptionsSection(output)
            }
        }
        .padding(16).frame(width: 400).foregroundStyle(p.foreground).font(.system(size: 12.5))
        .onAppear {
            rangesDraft = output.scanRanges
            if streamActive { session.openOutputs() }
            if output.receivers.isEmpty { showNetworkOptions = true }
        }
        .onChange(of: streamActive) { _, active in
            if active { session.openOutputs() }
        }
    }

    private var installPromptCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "airplayaudio").foregroundStyle(p.accent)
                    Text("streamR plugin required").font(.system(size: 13, weight: .semibold))
                }
                Text("Install the optional streamR plugin to discover AirPlay, DLNA, HEOS and Google Cast receivers on your network. No model weights are needed.")
                    .font(.system(size: 11.5)).foregroundStyle(p.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if case .installing(let stage, let fraction)? = streamActivity {
                    if let fraction { ProgressView(value: fraction) } else { ProgressView().controlSize(.small) }
                    HStack {
                        Text(stage).font(.system(size: 11)).foregroundStyle(p.muted)
                        Spacer()
                        Button("Cancel") { library?.plugins.cancelInstall(LibraryStore.streamPluginID) }.buttonStyle(.flat)
                    }
                } else {
                    Button("Set up streamR…") {
                        library?.promptStreamR { session.openOutputs() }
                    }.buttonStyle(.flatProminent)
                }
                if case .failed(let message)? = streamActivity {
                    Text(message).font(.system(size: 11)).foregroundStyle(p.error)
                }
            }
        }
    }

    private func receiverList(_ output: OutputController) -> some View {
        VStack(spacing: 6) {
            row(name: "This Mac", detail: "Local speakers", icon: "laptopcomputer",
                active: !output.isRouting, connecting: false) { session.stopCasting() }
            if !output.receivers.isEmpty {
                Hairline()
                ScrollView {
                    VStack(spacing: 5) {
                        ForEach(output.receivers) { r in
                            let isActive = output.isRouting && output.activeID == r.id
                            row(name: r.name, detail: "\(r.protocolLabel) · \(r.host ?? "")", icon: "hifispeaker",
                                active: isActive, connecting: isActive && output.isConnecting,
                                enabled: r.available) { session.cast(to: r) }
                        }
                    }
                }
                .frame(maxHeight: 240).fixedSize(horizontal: false, vertical: true)
            } else {
                let subnet = OutputController.localSubnetHint() ?? "local subnet"
                let scope = output.scanRanges.isEmpty ? subnet : "\(subnet) + \(output.scanRanges)"
                Text(output.discovering ? "Searching \(scope)…" : "No receivers found on \(scope). Enter a subnet or IP below to search.")
                    .font(.caption).foregroundStyle(p.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 2)
            }
        }
    }

    private func activeControls(_ output: OutputController) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                ThemedToggle(isOn: Binding(get: { output.localMuted }, set: { session.setLocalMuted($0) })) {
                    Text("Mute this Mac while casting")
                }
                if output.activeReceiver?.volumeSupported ?? true {
                    HStack(spacing: 8) {
                        Image(systemName: "speaker.wave.2").font(.caption).foregroundStyle(p.secondary)
                        Text("Volume").font(.caption).foregroundStyle(p.secondary)
                        ThemedSlider(value: Binding(get: { output.remoteVolume }, set: { output.setVolume($0) }))
                        Text("\(Int((output.remoteVolume * 100).rounded()))%")
                            .font(.caption.monospacedDigit()).foregroundStyle(p.secondary).frame(width: 34, alignment: .trailing)
                    }
                }
                Text("Stream: \(output.streamBits)-bit · \(output.streamSampleRate / 1000) kHz lossless PCM")
                    .font(.caption2).foregroundStyle(p.muted)
                if !output.isConnecting {
                    leadTrimRow(output)
                }
            }
        }
    }

    private func leadTrimRow(_ output: OutputController) -> some View {
        HStack(spacing: 6) {
            if let cal = output.calibratedLeadSeconds {
                Image(systemName: "checkmark.seal.fill").font(.system(size: 10)).foregroundStyle(p.success)
                Text(String(format: "%.2f s calibrated", cal))
                    .font(.caption2.monospacedDigit()).foregroundStyle(p.secondary)
            } else if output.measuredLeadSeconds > 0 {
                Text(String(format: "%.2f s auto lead", output.measuredLeadSeconds))
                    .font(.caption2.monospacedDigit()).foregroundStyle(p.muted)
            }
            if output.leadTrimMs != 0 {
                let sign = output.leadTrimMs > 0 ? "+" : ""
                Button("\(sign)\(output.leadTrimMs) ms") { output.resetLeadTrim() }
                    .buttonStyle(.plain)
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(p.accent)
                    .help("Click to reset fine trim to 0 ms")
            }
            Spacer()
            if output.calibrating {
                ProgressView().controlSize(.mini)
                Text("Listening…").font(.caption2).foregroundStyle(p.secondary)
            } else {
                Button("Calibrate") { session.calibrateOutputSync() }
                    .buttonStyle(.plain)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(p.accent)
                    .help("Play a brief test chirp and listen with this Mac's mic to measure exact receiver + DSP latency")
                IconButton(system: "minus", size: 10, help: "Send audio \(OutputController.leadTrimStepMs) ms less ahead") {
                    output.adjustLeadTrim(byMs: -OutputController.leadTrimStepMs)
                }.disabled(output.leadTrimMs <= -OutputController.maxLeadTrimMs)
                IconButton(system: "plus", size: 10, help: "Send audio \(OutputController.leadTrimStepMs) ms further ahead") {
                    output.adjustLeadTrim(byMs: OutputController.leadTrimStepMs)
                }.disabled(output.leadTrimMs >= OutputController.maxLeadTrimMs)
            }
        }
    }

    private func errorBanner(_ error: String, output: OutputController) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(p.error).padding(.top, 1)
            Text(error).font(.caption).foregroundStyle(p.error).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            IconButton(system: "xmark", size: 10, help: "Dismiss") { output.clearError() }
        }
        .padding(10)
        .background(p.error.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(p.error.opacity(0.35), lineWidth: 1))
    }

    private func networkOptionsSection(_ output: OutputController) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button { showNetworkOptions.toggle() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: showNetworkOptions ? "chevron.down" : "chevron.right").font(.system(size: 10, weight: .semibold))
                        Text("Network & stream URL").font(.caption.weight(.medium))
                        if !output.scanRanges.isEmpty {
                            Text("· \(output.scanRanges)").font(.caption2).foregroundStyle(p.muted).lineLimit(1)
                        }
                        Spacer()
                    }.foregroundStyle(p.secondary).contentShape(Rectangle())
                }.buttonStyle(.plain)
                if output.discovering { ProgressView().controlSize(.mini) }
                IconButton(system: "arrow.clockwise", size: 11, help: output.discovering ? "Scanning…" : "Rescan receivers") {
                    output.discover()
                }.disabled(output.discovering)
            }
            if showNetworkOptions {
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        let subnetHint = OutputController.localSubnetHint().map { "Local subnet: \($0) · " } ?? ""
                        Text("\(subnetHint)Extra subnets or IPs to search")
                            .font(.caption2).foregroundStyle(p.muted)
                        HStack(spacing: 6) {
                            ThemedField(text: $rangesDraft, prompt: OutputController.localSubnetHint() ?? "e.g. 192.168.1.0/24, 192.168.1.20")
                                .onSubmit { output.setScanRanges(rangesDraft) }
                            IconButton(system: "magnifyingglass", size: 12, help: "Search these subnets/IPs") { output.setScanRanges(rangesDraft) }
                                .disabled(output.discovering)
                        }
                    }
                    if let url = output.streamURL {
                        HStack(spacing: 6) {
                            Text(url).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(p.secondary).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 4)
                            IconButton(system: copiedStreamURL ? "checkmark" : "doc.on.doc", size: 11, help: "Copy stream URL") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(url, forType: .string)
                                copiedStreamURL = true
                                Task {
                                    try? await Task.sleep(for: .seconds(1.5))
                                    copiedStreamURL = false
                                }
                            }
                        }
                    }
                }.padding(.top, 2)
            }
        }
    }

    private func row(name: String, detail: String, icon: String, active: Bool, connecting: Bool, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Group {
                    if connecting { ProgressView().controlSize(.mini) }
                    else { Image(systemName: active ? "checkmark.circle.fill" : icon).foregroundStyle(active ? p.success : p.secondary) }
                }.frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).fontWeight(.semibold).lineLimit(1)
                    Text(detail).font(.caption).foregroundStyle(p.secondary).lineLimit(1)
                }
                Spacer()
            }
            .padding(.horizontal, 12).padding(.vertical, 10).contentShape(Rectangle())
            .background(active ? p.selection : p.element, in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.plain).disabled(!enabled).opacity(enabled ? 1 : 0.45)
    }
}
