import SwiftUI

/// First-use setup and live progress card for optional plugins.
/// Clicking outside on the dimmed backdrop closes the card while leaving any active install running in the background.
struct PluginSetupSheet: View {
    let library: LibraryStore
    let prompt: LibraryStore.PluginSetupPrompt
    @State private var chosen: Set<String>
    @Environment(\.palette) private var p

    init(library: LibraryStore, prompt: LibraryStore.PluginSetupPrompt) {
        self.library = library
        self.prompt = prompt
        _chosen = State(initialValue: prompt.defaultSelected)
    }

    private var manifests: [PluginManifest] {
        prompt.pluginIDs.compactMap { id in library.plugins.bundled.first { $0.id == id } }
    }

    private var trackedIDs: [String] { prompt.startedIDs.isEmpty ? prompt.pluginIDs : prompt.startedIDs }

    private var isInstalling: Bool {
        trackedIDs.contains {
            if case .installing? = library.plugins.activity[$0] { return true }
            return false
        }
    }

    private var hasStarted: Bool { !prompt.startedIDs.isEmpty || isInstalling }

    private var failedIDs: [String] {
        trackedIDs.filter {
            if case .failed? = library.plugins.activity[$0] { return true }
            return false
        }
    }

    private var totalSelectedBytes: Int64 {
        manifests.filter { chosen.contains($0.id) }.reduce(0) { $0 + $1.downloadBytes }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            if !prompt.benefits.isEmpty { benefitsList }
            pluginCards
            footer
        }
        .padding(24)
        .frame(width: 560)
        .background(p.canvas)
        .foregroundStyle(p.foreground)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: prompt.icon)
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(p.accent)
                .frame(width: 40, height: 40)
                .background(p.element, in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 4) {
                Text(prompt.headline).font(.system(size: 19, weight: .semibold))
                Text(prompt.subtitle)
                    .font(.system(size: 12.5))
                    .foregroundStyle(p.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var benefitsList: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(prompt.benefits, id: \.self) { benefit in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(p.success)
                        .padding(.top, 2)
                    Text(benefit).font(.system(size: 12)).foregroundStyle(p.foreground)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(p.element.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
    }

    private var pluginCards: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(manifests) { manifest in
                Card { pluginCardBody(manifest) }
            }
        }
    }

    @ViewBuilder
    private func pluginCardBody(_ manifest: PluginManifest) -> some View {
        let activity = library.plugins.activity[manifest.id]
        let active = library.plugins.isActive(manifest.id)
        VStack(alignment: .leading, spacing: 6) {
            if hasStarted {
                cardTitleRow(manifest, trailing: active ? "Installed" : sizeLabel(for: manifest), active: active)
            } else {
                ThemedToggle(isOn: binding(manifest.id)) {
                    cardTitleRow(manifest, trailing: sizeLabel(for: manifest), active: false)
                }
            }
            if let desc = manifest.description {
                Text(desc).font(.system(size: 11.5)).foregroundStyle(p.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("Licence: \(manifest.license.name)")
                .font(.system(size: 11)).foregroundStyle(p.muted)
                .fixedSize(horizontal: false, vertical: true)
            if hasStarted {
                cardStatus(activity: activity, active: active)
            } else if case .failed(let message)? = activity {
                failureBanner(message)
            }
        }
    }

    private func cardTitleRow(_ manifest: PluginManifest, trailing: String, active: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: manifest.icon ?? "puzzlepiece.extension")
                .foregroundStyle(p.accent)
            Text(manifest.uiTitle).font(.system(size: 13.5, weight: .semibold))
            if manifest.uiTitle != manifest.name {
                Text(manifest.name).font(.system(size: 11)).foregroundStyle(p.muted)
            }
            Spacer()
            if active { Image(systemName: "checkmark.circle.fill").foregroundStyle(p.success).font(.system(size: 12)) }
            Text(trailing)
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(active ? p.success : p.muted)
        }
    }

    @ViewBuilder
    private func cardStatus(activity: PluginHost.Activity?, active: Bool) -> some View {
        switch activity {
        case .installing(let stage, let fraction):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(stage).font(.system(size: 11.5)).foregroundStyle(p.secondary).lineLimit(1)
                    Spacer()
                    if let fraction {
                        Text("\(Int((fraction * 100).rounded()))%")
                            .font(.system(size: 11).monospacedDigit()).foregroundStyle(p.muted)
                    }
                }
                if let fraction { ProgressView(value: fraction) }
            }
            .padding(.top, 2)
        case .failed(let message):
            failureBanner(message)
        case nil where active:
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 12)).foregroundStyle(p.success)
                Text("Installed and ready").font(.system(size: 11.5)).foregroundStyle(p.success)
            }
        case nil:
            Text("Queued after analysis").font(.system(size: 11)).foregroundStyle(p.muted)
        }
    }

    private func failureBanner(_ message: String) -> some View {
        Text(message)
            .font(.system(size: 11))
            .foregroundStyle(p.error)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(p.error.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(isInstalling
                 ? "Click anywhere on the player to keep using mpR while this installs. It opens automatically when ready."
                 : "Everything runs offline after install. Weights already on this Mac are reused automatically. Manage plugins anytime in Settings (⌘,).")
                .font(.system(size: 11)).foregroundStyle(p.muted)
                .fixedSize(horizontal: false, vertical: true)
            footerButtons
        }
    }

    @ViewBuilder
    private var footerButtons: some View {
        HStack(spacing: 10) {
            if isInstalling {
                Spacer()
                Button("Cancel") { library.cancelPluginSetup(prompt) }.buttonStyle(.flat)
                Button("Continue in background") { library.dismissPluginSetupPrompt() }
                    .buttonStyle(.flatProminent)
                    .keyboardShortcut(.cancelAction)
            } else if hasStarted && !failedIDs.isEmpty {
                Spacer()
                Button("Close") { library.dismissPluginSetupPrompt() }
                    .buttonStyle(.flat)
                    .keyboardShortcut(.cancelAction)
                Button("Retry") { library.confirmPlugins(failedIDs, declined: [], prompt: prompt) }
                    .buttonStyle(.flatProminent)
                    .keyboardShortcut(.defaultAction)
            } else {
                if totalSelectedBytes > 0 {
                    Text("Up to \(ByteCountFormatter.string(fromByteCount: totalSelectedBytes, countStyle: .file))")
                        .font(.system(size: 11.5).monospacedDigit())
                        .foregroundStyle(p.secondary)
                }
                Spacer()
                Button("Not now") { library.declinePlugins(prompt.pluginIDs) }
                    .buttonStyle(.flat)
                    .keyboardShortcut(.cancelAction)
                Button(prompt.confirmLabel) {
                    let picked = prompt.pluginIDs.filter { chosen.contains($0) }
                    let skipped = prompt.pluginIDs.filter { !chosen.contains($0) }
                    library.confirmPlugins(picked, declined: skipped, prompt: prompt)
                }
                .buttonStyle(.flatProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(chosen.isEmpty)
            }
        }
    }

    private func binding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { chosen.contains(id) },
            set: { if $0 { chosen.insert(id) } else { chosen.remove(id) } }
        )
    }

    private func sizeLabel(for manifest: PluginManifest) -> String {
        manifest.downloadBytes > 0
            ? ByteCountFormatter.string(fromByteCount: manifest.downloadBytes, countStyle: .file)
            : "Python env only"
    }
}

extension View {
    /// Displays the active plugin setup popup using the app-wide modal popup standard (greyed-out window, click outside = close).
    func pluginSetupOverlay(library: LibraryStore, isEnabled: Bool = true) -> some View {
        modalPopup(isPresented: Binding(
            get: { isEnabled && library.pluginSetupPrompt != nil },
            set: { if !$0 { library.dismissPluginSetupPrompt() } }
        )) {
            if let prompt = library.pluginSetupPrompt {
                PluginSetupSheet(library: library, prompt: prompt)
            }
        }
    }
}
