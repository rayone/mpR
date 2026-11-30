import SwiftUI

/// Every TokyoNight colour the app uses, for SwiftUI and Metal. Night values are copied from
/// Tokyonight_night_theme.json `defs`; Day values from folke/tokyonight.nvim cdc07ac
/// extras/lua/tokyonight_day.lua. The theme is not a user setting: it follows the system appearance.
struct Palette {
    // Surfaces, deepest first.
    let well: Color         // bg_dark1: visualizer wells, deepest inset
    let panel: Color        // bg_dark = bg_sidebar = bg_statusline = bg_popup
    let canvas: Color       // bg
    let element: Color      // bg_highlight: fields, buttons, hover
    let selection: Color    // bg_visual
    let border: Color       // border
    let borderActive: Color // border_highlight
    let hairline: Color     // fg_gutter
    // Text.
    let foreground: Color   // fg
    let secondary: Color    // fg_dark
    let tertiary: Color     // dark5
    let muted: Color        // comment
    let faint: Color        // dark3
    // Hues.
    let blue, blue0, blue1, blue2, blue5, blue6, blue7: Color
    let cyan, teal, green, green1, green2: Color
    let magenta, magenta2, purple, orange, yellow, red, red1: Color
    // Spec roles (Auto-DJ-Specification.md table).
    let accent: Color       // selection accent
    let deckA, deckB, target: Color
    // Semantic.
    let success, warning, error: Color
    // Metal.
    let isDark: Bool
    let canvasHex: UInt32
    let rampHex: [UInt32]   // 8 stops, low to high spectral level; the top stop is the peak

    static func c(_ v: UInt32) -> Color {
        Color(red: Double(v >> 16 & 255) / 255, green: Double(v >> 8 & 255) / 255, blue: Double(v & 255) / 255)
    }

    /// Selected-row text. Day's blue foreground is too light on bg_visual, so it uses a deeper tone from the same family.
    var selectionText: Color { isDark ? foreground : Self.c(0x24345c) }

    /// The one on/off rule for every switch in the app: green when active/engaged, neutral foreground when inactive.
    /// Red is reserved strictly for delete, disable, close, stop, and destructive actions.
    func toggleColor(_ on: Bool) -> Color { on ? green : foreground }

    static let night = Palette(
        well: c(0x0c0e14), panel: c(0x16161e), canvas: c(0x1a1b26), element: c(0x292e42), selection: c(0x283457),
        border: c(0x15161e), borderActive: c(0x27a1b9), hairline: c(0x3b4261),
        foreground: c(0xc0caf5), secondary: c(0xa9b1d6), tertiary: c(0x737aa2), muted: c(0x565f89), faint: c(0x545c7e),
        blue: c(0x7aa2f7), blue0: c(0x3d59a1), blue1: c(0x2ac3de), blue2: c(0x0db9d7), blue5: c(0x89ddff), blue6: c(0xb4f9f8), blue7: c(0x394b70),
        cyan: c(0x7dcfff), teal: c(0x1abc9c), green: c(0x9ece6a), green1: c(0x73daca), green2: c(0x41a6b5),
        magenta: c(0xbb9af7), magenta2: c(0xff007c), purple: c(0x9d7cd8), orange: c(0xff9e64), yellow: c(0xe0af68), red: c(0xf7768e), red1: c(0xdb4b4b),
        accent: c(0x7aa2f7), deckA: c(0x7dcfff), deckB: c(0xe0af68), target: c(0xbb9af7),
        success: c(0x9ece6a), warning: c(0xe0af68), error: c(0xf7768e),
        isDark: true, canvasHex: 0x1a1b26, rampHex: [0x16161e, 0x394b70, 0x7aa2f7, 0x7dcfff, 0x9ece6a, 0xe0af68, 0xff9e64, 0xf7768e])

    static let day = Palette(
        well: c(0xc1c9df), panel: c(0xd0d5e3), canvas: c(0xe1e2e7), element: c(0xc4c8da), selection: c(0xb7c1e3),
        border: c(0xb4b5b9), borderActive: c(0x4094a3), hairline: c(0xa8aecb),
        foreground: c(0x3760bf), secondary: c(0x6172b0), tertiary: c(0x68709a), muted: c(0x848cb5), faint: c(0x8990b3),
        blue: c(0x2e7de9), blue0: c(0x7890dd), blue1: c(0x188092), blue2: c(0x07879d), blue5: c(0x006a83), blue6: c(0x2e5857), blue7: c(0x92a6d5),
        cyan: c(0x007197), teal: c(0x118c74), green: c(0x587539), green1: c(0x387068), green2: c(0x38919f),
        magenta: c(0x9854f1), magenta2: c(0xd20065), purple: c(0x7847bd), orange: c(0xb15c00), yellow: c(0x8c6c3e), red: c(0xf52a65), red1: c(0xc64343),
        accent: c(0x2e7de9), deckA: c(0x007197), deckB: c(0x8c6c3e), target: c(0x9854f1),
        success: c(0x587539), warning: c(0x8c6c3e), error: c(0xf52a65),
        isDark: false, canvasHex: 0xe1e2e7, rampHex: [0xd0d5e3, 0x92a6d5, 0x2e7de9, 0x007197, 0x587539, 0x8c6c3e, 0xb15c00, 0xf52a65])

    static func resolve(_ s: ColorScheme) -> Palette { s == .dark ? night : day }
}

private struct PaletteKey: EnvironmentKey { static let defaultValue = Palette.night }
private struct ForcedSchemeKey: EnvironmentKey { static let defaultValue: ColorScheme? = nil }
extension EnvironmentValues {
    var palette: Palette { get { self[PaletteKey.self] } set { self[PaletteKey.self] = newValue } }
}

/// Injects the palette for the system's current appearance. A live appearance change re-resolves it on the next update.
/// `force` exists only for offscreen screenshots and tests; the app never passes it.
struct Themed: ViewModifier {
    var force: ColorScheme?
    @Environment(\.colorScheme) private var system
    func body(content: Content) -> some View {
        let p = Palette.resolve(force ?? system)
        content.environment(\.palette, p).foregroundStyle(p.foreground).tint(p.accent)
            .background(p.canvas).containerBackground(p.canvas, for: .window)
    }
}
extension View { func themed(force: ColorScheme? = nil) -> some View { modifier(Themed(force: force)) } }
