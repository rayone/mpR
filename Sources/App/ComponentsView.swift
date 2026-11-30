import SwiftUI

/// Settings window (mpR ▸ Settings, ⌘,): unified management for every bundled JSON-RPC 2.0 plugin.
struct ComponentsView: View {
    let library: LibraryStore
    @Environment(\.palette) private var p

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("Plugins").font(.system(size: 20, weight: .semibold))
                    Spacer()
                    IconButton(system: "arrow.clockwise", size: 12, help: "Rescan installed plugins") {
                        library.plugins.refresh()
                    }
                }
                Text("mpR's library, playback engine and ID3 tagger are built in. Every plugin below is optional, speaks JSON-RPC 2.0, runs offline after install, and works standalone from the command line.")
                    .font(.system(size: 12.5)).foregroundStyle(p.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                builtInCard
                ForEach(orderedBundled) { manifest in
                    PluginSettingsCard(manifest: manifest, library: library)
                }
            }.padding(22)
        }
        .onAppear { library.plugins.refresh() }
        .frame(width: 600, height: 620)
        .background(p.canvas)
        .foregroundStyle(p.foreground)
    }

    private var orderedBundled: [PluginManifest] {
        let order = ["analyzer", "planr", "streamr", "pedalboard", "songbench"]
        return library.plugins.bundled.sorted { a, b in
            let ia = order.firstIndex(of: a.id) ?? 99
            let ib = order.firstIndex(of: b.id) ?? 99
            return ia != ib ? ia < ib : a.uiTitle < b.uiTitle
        }
    }

    private var builtInCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Image(systemName: "play.circle.fill").foregroundStyle(p.success)
                    Text("Core Library, Player & Native ID3 Tagger").font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Text("Built in").font(.system(size: 11.5, weight: .medium)).foregroundStyle(p.success)
                }
                Text("Zero-dependency native Swift audio playback, 3D Metal visualizer, SQLite library, and atomic ID3v2 tag & rating writer.")
                    .font(.system(size: 11.5)).foregroundStyle(p.muted)
            }
        }
    }
}

/// One uniform plugin row in Settings ⌘, showing capabilities, download size, licence, progress, update, and uninstall.
private struct PluginSettingsCard: View {
    let manifest: PluginManifest
    let library: LibraryStore
    @Environment(\.palette) private var p

    private var installed: PluginManifest? { library.plugins.installed[manifest.id] }
    private var isActive: Bool { library.plugins.isActive(manifest.id) }
    private var activity: PluginHost.Activity? { library.plugins.activity[manifest.id] }
    private var hasUpdate: Bool { library.plugins.hasUpdate(manifest.id) }

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                headerRow
                if let desc = manifest.description {
                    Text(desc).font(.system(size: 11.5)).foregroundStyle(p.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                metaRow
                actionRow
            }
        }
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            Image(systemName: manifest.icon ?? "puzzlepiece.extension").foregroundStyle(p.accent)
            Text(manifest.uiTitle).font(.system(size: 13.5, weight: .semibold))
            if manifest.uiTitle != manifest.name {
                Text(manifest.name).font(.system(size: 11)).foregroundStyle(p.muted)
            }
            Text("v\(installed?.version ?? manifest.version)")
                .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(p.muted)
            Spacer()
            statusBadge
        }
    }

    @ViewBuilder private var statusBadge: some View {
        if case .installing? = activity {
            Text("Installing").font(.system(size: 11.5, weight: .medium)).foregroundStyle(p.warning)
        } else if hasUpdate {
            Text("Update v\(manifest.version)").font(.system(size: 11.5, weight: .medium)).foregroundStyle(p.accent)
        } else if isActive {
            Text("Installed").font(.system(size: 11.5, weight: .medium)).foregroundStyle(p.success)
        } else if installed != nil {
            Text("Disabled").font(.system(size: 11.5, weight: .medium)).foregroundStyle(p.muted)
        } else {
            Text("Not installed").font(.system(size: 11.5, weight: .medium)).foregroundStyle(p.muted)
        }
    }

    private var metaRow: some View {
        VStack(alignment: .leading, spacing: 3) {
            let sizeText = manifest.downloadBytes > 0
                ? ByteCountFormatter.string(fromByteCount: manifest.downloadBytes, countStyle: .file) + " (reuses cached weights)"
                : "Python environment only (no model downloads)"
            Text("Capabilities: \(manifest.capabilities.joined(separator: ", ")) · Size: \(sizeText)")
                .font(.system(size: 11)).foregroundStyle(p.muted)
            Text("Licence: \(manifest.license.name)")
                .font(.system(size: 11)).foregroundStyle(p.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var actionRow: some View {
        if case .installing(let stage, let fraction)? = activity {
            if let fraction { ProgressView(value: fraction) } else { ProgressView().controlSize(.small) }
            HStack {
                Text(stage).font(.system(size: 11.5)).foregroundStyle(p.muted)
                Spacer()
                Button("Cancel") { library.plugins.cancelInstall(manifest.id) }.buttonStyle(.flat)
            }
        } else if installed != nil {
            HStack(spacing: 10) {
                ThemedToggle(isOn: Binding(
                    get: { isActive },
                    set: { library.plugins.setEnabled(manifest.id, $0) }
                )) { Text("Enabled").font(.system(size: 11.5)) }
                Spacer()
                if hasUpdate {
                    Button("Update to v\(manifest.version)") { library.installPlugin(manifest.id) }
                        .buttonStyle(.flatProminent)
                }
                Button("Uninstall") { library.plugins.uninstall(manifest.id) }.buttonStyle(.flat)
            }
        } else {
            HStack {
                Button("Accept licence & install") { library.installPlugin(manifest.id) }
                    .buttonStyle(.flatProminent)
                Spacer()
            }
        }
        if case .failed(let failure)? = activity {
            Text(failure).font(.system(size: 11.5)).foregroundStyle(p.error)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
