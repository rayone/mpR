import Foundation

/// Which recording's embedded cover the queue panel draws behind the waterfall.
///
/// While music plays, the cover follows the song on air, as it always has. When nothing is playing (stopped or paused), it follows
/// the recording selected in the Library, so clicking a row shows its picture without playing it. With no selection it falls back to
/// the deck that is loaded, so a paused set keeps its cover.
enum CoverChoice {
    static func asset(isPlaying: Bool, onAir: Asset?, selected: Asset?) -> Asset? {
        if isPlaying, let onAir { return onAir }
        return selected ?? onAir
    }

    /// What identifies the picture to load: the audio and the file's date, which moves when its tags (and so its cover) are rewritten.
    static func loadKey(_ asset: Asset?) -> String {
        guard let asset else { return "none" }
        return "\(asset.audioRevision)|\(asset.modified.timeIntervalSinceReferenceDate)"
    }

    /// The selected recording to show: the first selected row in the order the Library displays them. With several rows selected there
    /// is no single "current" one, so the topmost wins, and it does not jump about as the selection grows downwards.
    static func firstSelected(in displayed: [Asset], selection: Set<Asset.ID>) -> Asset.ID? {
        displayed.first { selection.contains($0.id) }?.id
    }
}
