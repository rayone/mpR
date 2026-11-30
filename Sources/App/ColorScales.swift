import SwiftUI

/// One meaning per colour, used wherever a track appears: queue rows, decks, library and plan.
/// Every value comes from the palette, so Day and Night each keep their own readable tones.
extension Palette {
    /// One colour per queue position, used for that track everywhere: deck badge and waveform, queue row,
    /// handoff lines and set-timeline marks. Neighbours always differ. A single file (no position) is deck A's colour.
    func trackColor(_ index: Int?) -> Color {
        guard let index else { return deckA }
        let hues = [cyan, yellow, magenta, green, orange, blue, teal, red, purple, green1, blue1, magenta2]
        return hues[((index % hues.count) + hues.count) % hues.count]
    }

    /// planR button: green while it is playing its own set, red while something else plays, orange while nothing plays.
    func setBuilderColor(_ state: SessionModel.SetBuilderState) -> Color {
        switch state {
        case .playingSet: green
        case .playingOther: red
        case .idle: orange
        }
    }

    /// A stable colour per genre name, so "Trance" looks the same in the queue and in the planR set list. Derived from the
    /// letters, not `hashValue` (which changes every launch).
    func genreColor(_ name: String) -> Color {
        let hues = [blue, teal, green, yellow, orange, magenta, purple, cyan, red, blue1, green1, magenta2]
        let key = name.lowercased().unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return hues[key % hues.count]
    }

    func color(_ s: TrackState) -> Color {
        switch s {
        case .onAir: deckA
        case .mixingIn: magenta
        case .next: deckB
        case .queued: blue
        case .played: muted
        case .ready: green
        }
    }

    /// Energy (0...1) on the waterfall's heat scale, blue to red, so a hot track looks hot everywhere.
    func energyColor(_ v: Double) -> Color {
        let stops = Array(rampHex.dropFirst(2))
        let t = min(max(v, 0), 1) * Double(stops.count - 1)
        let i = min(Int(t), stops.count - 2)
        return Self.mix(stops[i], stops[i + 1], t - Double(i))
    }

    /// A 1–10 score: red is poor, green is good.
    func scoreColor(_ score: Double) -> Color {
        switch score {
        case ..<4: return red
        case ..<6: return orange
        case ..<7.5: return yellow
        default: return green
        }
    }

    /// Tempo bands: slow teal, mid green and yellow, fast orange and red.
    func tempoColor(_ bpm: Double?) -> Color {
        guard let bpm else { return muted }
        switch bpm {
        case ..<90: return teal
        case ..<110: return green
        case ..<124: return yellow
        case ..<135: return orange
        default: return red
        }
    }

    /// Camelot number as a hue around the wheel, so compatible neighbours get neighbouring hues.
    func keyColor(_ camelot: String?) -> Color {
        guard let c = camelot, let n = Int(c.dropLast()), (1...12).contains(n) else { return muted }
        return [red, orange, yellow, green, green1, teal, cyan, blue1, blue, purple, magenta, magenta2][n - 1]
    }

    static func mix(_ a: UInt32, _ b: UInt32, _ t: Double) -> Color {
        func ch(_ v: UInt32, _ s: UInt32) -> Double { Double(v >> s & 255) / 255 }
        return Color(red: ch(a, 16) + (ch(b, 16) - ch(a, 16)) * t,
                     green: ch(a, 8) + (ch(b, 8) - ch(a, 8)) * t,
                     blue: ch(a, 0) + (ch(b, 0) - ch(a, 0)) * t)
    }
}

/// A small tinted value tag: BPM, key, technique.
struct ValueChip: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text).font(.system(size: 10.5, weight: .semibold).monospacedDigit()).foregroundStyle(color)
            .padding(.horizontal, 7).frame(height: 18).background(color.opacity(0.16), in: Capsule())
    }
}

/// Shows the genres the planner sees for a recording (`meta.genreLabel`: ID3 Genre plus leading style comment, up to two).
/// A file with neither shows a muted chip.
struct GenreChip: View {
    let meta: TrackMeta
    @Environment(\.palette) private var p
    var body: some View {
        if meta.genres.isEmpty {
            ValueChip(text: "no genre tag", color: p.muted)
                .help("This file has no ID3 genre tag and no style in its comment, so \(AppNames.setBuilder) can only rank it by measured mood.")
        } else if meta.genreTag.isEmpty {
            ValueChip(text: meta.genreLabel, color: p.genreColor(meta.genres[0].lowercased()))
                .help("No ID3 genre tag. Styles read from its comment: \(meta.genres.joined(separator: ", "))")
        } else {
            let tip = meta.genres.count > 1
                ? "ID3 genre tag: \(meta.genreTag) · All styles seen by planner: \(meta.genres.joined(separator: ", "))"
                : "ID3 genre tag: \(meta.genreTag)"
            ValueChip(text: meta.genreLabel, color: p.genreColor(meta.genreTag.lowercased()))
                .help(tip)
        }
    }
}

/// Energy as a short bar in its heat colour.
struct EnergyBar: View {
    let value: Double?
    @Environment(\.palette) private var p
    var body: some View {
        ZStack(alignment: .leading) {
            Capsule().fill(p.element)
            if let v = value { Capsule().fill(p.energyColor(v)).frame(width: 36 * min(max(v, 0.06), 1)) }
        }.frame(width: 36, height: 5)
    }
}

func techniqueLabel(_ t: String) -> String {
    switch t {
    case "cleanHandoff": "Clean handoff"
    case "segue": "Segue"
    case "phraseBlend": "Phrase blend"
    case "bassExchange": "Bass swap"
    case "cut": "Cut"
    case "start": "Start"
    default: t
    }
}
