import SwiftUI

/// Live Audio Unit master effect + Spotify Pedalboard VST3 plugin inspection.
struct PluginPanel: View {
    let session: SessionModel
    let library: LibraryStore
    @Environment(\.palette) private var p
    @State private var showApple = false
    @State private var inspectedName: String?
    @State private var inspectedParams: [(name: String, value: String)] = []
    @State private var inspecting = false
    @State private var pedalboardError: String?

    private var fx: EffectHost { session.plugins }
    private var vendor: [AudioUnitHost.Effect] { fx.effects.filter { !$0.isApple } }
    private var apple: [AudioUnitHost.Effect] { fx.effects.filter(\.isApple) }
    private var pedalboardActive: Bool { library.plugins.isCapabilityActive("effects.inspect") }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("PLUG-IN").font(.system(size: 13, weight: .bold)).tracking(1.5)
                Spacer()
                IconButton(system: "arrow.clockwise", size: 12, help: "Rescan plug-ins") { fx.scan() }
            }
            Text("Live Audio Unit effect on the whole mix, plus VST3 hosting and inspection via Spotify Pedalboard.")
                .font(.caption).foregroundStyle(p.secondary).fixedSize(horizontal: false, vertical: true)
            if let e = fx.info { activeEffectRow(e) }
            if let err = fx.error ?? pedalboardError {
                Text(err).font(.caption).foregroundStyle(p.error).fixedSize(horizontal: false, vertical: true)
            }
            effectsList
            if let name = inspectedName { inspectedCard(name) }
        }
        .padding(16).frame(width: 440)
        .task { if fx.effects.isEmpty { fx.scan() } }
    }

    private func activeEffectRow(_ e: AudioUnitHost.Effect) -> some View {
        HStack(spacing: 8) {
            Circle().fill(p.toggleColor(!fx.bypassed)).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(e.name).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                Text(fx.bypassed ? "Bypassed" : "Active").font(.system(size: 10.5)).foregroundStyle(p.secondary)
            }
            Spacer()
            IconButton(system: "slider.horizontal.3", size: 12, help: "Open the plug-in editor") { fx.showEditor() }
            IconButton(system: fx.bypassed ? "power.circle" : "power.circle.fill", size: 12, help: fx.bypassed ? "Enable the plug-in" : "Bypass the plug-in") { fx.setBypassed(!fx.bypassed) }
            IconButton(system: "xmark", size: 12, help: "Remove the plug-in") { fx.clear() }
        }
        .padding(10).background(p.element, in: RoundedRectangle(cornerRadius: 8))
    }

    private var effectsList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 5) {
                SectionLabel("Audio Units")
                if vendor.isEmpty { Text("No third-party Audio Unit effects found.").font(.caption).foregroundStyle(p.secondary) }
                ForEach(vendor) { e in effectRow(e) }
                if !apple.isEmpty {
                    Button { showApple.toggle() } label: {
                        Label(showApple ? "Hide Apple effects" : "Apple effects (\(apple.count))", systemImage: showApple ? "chevron.down" : "chevron.right")
                            .font(.system(size: 11.5))
                    }.buttonStyle(.plain).foregroundStyle(p.secondary).padding(.top, 4)
                    if showApple { ForEach(apple) { e in effectRow(e) } }
                }
                HStack {
                    SectionLabel(pedalboardActive ? "VST3 (Pedalboard)" : "VST3").padding(.top, 8)
                    Spacer()
                    if !pedalboardActive {
                        Button("Set up Pedalboard…") { library.promptPedalboard() }
                            .buttonStyle(.flatQuiet).font(.system(size: 11)).padding(.top, 8)
                    }
                }
                if fx.vst3.isEmpty { Text("No VST3 plug-ins found.").font(.caption).foregroundStyle(p.secondary) }
                ForEach(fx.vst3) { v in vstRow(v) }
            }
        }.frame(height: 260)
    }

    private func effectRow(_ e: AudioUnitHost.Effect) -> some View {
        let on = fx.info?.id == e.id
        return Button { fx.load(e) } label: {
            HStack(spacing: 8) {
                Image(systemName: "waveform.path").foregroundStyle(p.toggleColor(on)).frame(width: 16)
                Text(e.name).lineLimit(1).truncationMode(.middle)
                Spacer()
                if e.alsoVST3 { Text("also VST3").font(.system(size: 10)).foregroundStyle(p.muted) }
            }.font(.system(size: 12)).padding(.horizontal, 8).frame(height: 28)
                .background(on ? p.selection : p.element, in: RoundedRectangle(cornerRadius: 6))
        }.buttonStyle(.plain)
    }

    private func vstRow(_ v: AudioUnitHost.VST3) -> some View {
        let twin = v.twin.flatMap { id in fx.effects.first { $0.id == id } }
        return Button {
            if let twin {
                fx.load(twin)
            } else if pedalboardActive {
                inspectVST3(v)
            } else {
                library.promptPedalboard { inspectVST3(v) }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: twin != nil ? "puzzlepiece.extension" : "slider.horizontal.3")
                    .foregroundStyle(twin != nil || pedalboardActive ? p.accent : p.muted).frame(width: 16)
                Text(v.name).lineLimit(1)
                Spacer()
                Text(twin != nil ? "via Audio Unit" : (pedalboardActive ? "inspect via Pedalboard" : "via Pedalboard"))
                    .font(.system(size: 10)).foregroundStyle(twin == nil && !pedalboardActive ? p.accent : p.muted)
            }.font(.system(size: 12)).padding(.horizontal, 8).frame(height: 28)
                .background(p.element, in: RoundedRectangle(cornerRadius: 6))
        }.buttonStyle(.plain)
    }

    private func inspectedCard(_ name: String) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Pedalboard · \(name)").font(.system(size: 12, weight: .semibold))
                    Spacer()
                    if inspecting { ProgressView().controlSize(.small) }
                    IconButton(system: "xmark", size: 10, help: "Close") { inspectedName = nil; inspectedParams = [] }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(inspectedParams.prefix(12), id: \.name) { item in
                            HStack {
                                Text(item.name).font(.system(size: 11)).foregroundStyle(p.secondary).lineLimit(1)
                                Spacer()
                                Text(item.value).font(.system(size: 11, design: .monospaced)).foregroundStyle(p.muted)
                            }
                        }
                    }
                }.frame(maxHeight: 110)
            }
        }
    }

    private func inspectVST3(_ v: AudioUnitHost.VST3) {
        guard let plugin = library.plugins.plugin(providing: "effects.inspect") else { return }
        inspecting = true; pedalboardError = nil; inspectedName = v.name; inspectedParams = []
        let path = v.path
        Task {
            do {
                let res = try await library.plugins.run(plugin.id, "effects.inspect", params: ["path": path])
                let rawParams = res["parameters"] as? [[String: Any]] ?? []
                inspectedParams = rawParams.compactMap { item in
                    guard let name = item["name"] as? String else { return nil }
                    let val = item["string_value"] as? String ?? (item["raw_value"].map { "\($0)" } ?? "–")
                    return (name, val)
                }
            } catch {
                pedalboardError = error.localizedDescription
            }
            inspecting = false
        }
    }
}
