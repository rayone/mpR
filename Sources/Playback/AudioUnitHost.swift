import Foundation
import AVFoundation
import AudioToolbox

/// Finds the effect plug-ins that can run live in the player. AVAudioEngine hosts Audio Units, not VST3, so a VST3 is
/// usable only through the Audio Unit twin that most plug-ins install beside it (same name, `.component` instead of
/// `.vst3`). A VST3 with no twin is listed as not hostable.
enum AudioUnitHost {
    struct Effect: Identifiable, Hashable, Sendable {
        let name: String
        let manufacturer: String
        let type: UInt32, subtype: UInt32, maker: UInt32
        /// A VST3 with the same name is installed too.
        var alsoVST3 = false
        var id: String { "\(type)-\(subtype)-\(maker)" }
        var isApple: Bool { manufacturer.lowercased().hasPrefix("apple") }
        var description: AudioComponentDescription {
            AudioComponentDescription(componentType: type, componentSubType: subtype, componentManufacturer: maker, componentFlags: 0, componentFlagsMask: 0)
        }
    }

    struct VST3: Identifiable, Hashable, Sendable {
        let name: String
        let path: String
        /// The id of the Audio Unit twin that will run it, or nil when none is installed.
        let twin: String?
        var id: String { name }
    }

    static let vst3Folders = ["/Library/Audio/Plug-Ins/VST3", NSHomeDirectory() + "/Library/Audio/Plug-Ins/VST3"]

    /// Letters and digits only, lower case: "Valhalla Supermassive" and "ValhallaSupermassive" are the same name.
    static func key(_ s: String) -> String { String(s.lowercased().filter { $0.isLetter || $0.isNumber }) }

    /// Index of the name that is the Audio Unit twin of `vst3`: the same name, or an Audio Unit name that ends with it
    /// ("Valhalla DSP, LLC: ValhallaSupermassive"). Nil when none matches.
    static func twin(ofVST3 vst3: String, among names: [String]) -> Int? {
        let k = key(vst3)
        guard !k.isEmpty else { return nil }
        return names.firstIndex { key($0) == k } ?? names.firstIndex { key($0).hasSuffix(k) }
    }

    static func installedEffects() -> [Effect] {
        var d = AudioComponentDescription()
        d.componentType = kAudioUnitType_Effect
        let comps = AVAudioUnitComponentManager.shared().components(matching: d)
        let vst = vst3Names()
        var out = comps.map { c in
            Effect(name: c.name, manufacturer: c.manufacturerName,
                   type: c.audioComponentDescription.componentType, subtype: c.audioComponentDescription.componentSubType,
                   maker: c.audioComponentDescription.componentManufacturer,
                   alsoVST3: twin(ofVST3: c.name.split(separator: ":").last.map(String.init) ?? c.name, among: vst) != nil)
        }
        out.sort { ($0.isApple ? 1 : 0, $0.name.lowercased()) < ($1.isApple ? 1 : 0, $1.name.lowercased()) }
        return out
    }

    static func vst3Bundles() -> [(name: String, path: String)] {
        var found: [String: String] = [:]
        for folder in vst3Folders {
            for f in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] where f.lowercased().hasSuffix(".vst3") {
                let name = (f as NSString).deletingPathExtension
                if found[name] == nil { found[name] = (folder as NSString).appendingPathComponent(f) }
            }
        }
        return found.keys.sorted().map { ($0, found[$0]!) }
    }

    static func vst3Names() -> [String] { vst3Bundles().map(\.name) }

    /// Every installed VST3, with its bundle path and the Audio Unit that would run it.
    static func vst3Plugins(effects: [Effect]) -> [VST3] {
        let names = effects.map(\.name)
        return vst3Bundles().map { v in
            VST3(name: v.name, path: v.path,
                 twin: twin(ofVST3: v.name, among: names.map { $0.split(separator: ":").last.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? $0 }).map { effects[$0].id })
        }
    }
}
