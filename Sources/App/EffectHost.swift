import AVFoundation
import Observation

/// The one live effect on the whole mix: which Audio Units and VST3s are installed, the loaded unit, its bypass
/// state and its editor window. It does not know about the player; `route` is called whenever the unit changes,
/// and the session forwards it to whichever player is running.
@MainActor @Observable
final class EffectHost {
    /// Audio Unit effects found on this Mac, and the installed VST3s with the Audio Unit that would run each.
    private(set) var effects: [AudioUnitHost.Effect] = []
    private(set) var vst3: [AudioUnitHost.VST3] = []
    private(set) var unit: AVAudioUnit?
    private(set) var info: AudioUnitHost.Effect?
    private(set) var bypassed = false
    private(set) var error: String?

    @ObservationIgnored private let editor = AudioUnitEditorWindow()
    /// Receives the unit to insert, or nil to remove it.
    @ObservationIgnored var route: (AVAudioUnit?) -> Void = { _ in }

    func scan() {
        let found = AudioUnitHost.installedEffects()
        effects = found; vst3 = AudioUnitHost.vst3Plugins(effects: found)
    }

    /// Loads the plug-in and puts it on the master, live: it is heard from the next buffer, playback is not restarted,
    /// and the visualizer and any cast receiver get the processed sound. With nothing playing it is kept for the next start.
    func load(_ e: AudioUnitHost.Effect) {
        error = nil
        AVAudioUnit.instantiate(with: e.description, options: []) { [weak self] unit, failure in
            Task { @MainActor in
                guard let self else { return }
                guard let unit else { self.error = "\(e.name) could not be loaded" + (failure.map { ": \($0.localizedDescription)" } ?? ""); return }
                self.editor.close()
                self.route(unit)
                self.unit = unit; self.info = e; self.bypassed = false
            }
        }
    }

    func clear() {
        editor.close()
        route(nil)
        unit = nil; info = nil; bypassed = false; error = nil
    }

    /// Dry or wet without touching the graph: audio keeps flowing and the position keeps advancing.
    func setBypassed(_ value: Bool) {
        guard let u = unit else { return }
        u.auAudioUnit.shouldBypassEffect = value
        bypassed = value
    }

    func showEditor() {
        guard let u = unit, let e = info else { return }
        editor.show(for: u, title: e.name)
    }
}
