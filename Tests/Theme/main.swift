import SwiftUI
import AppKit
var failures = 0
func check(_ c: Bool, _ m: String) { if !c { print("  FAIL: \(m)"); failures += 1 } else { print("  ok: \(m)") } }
func hex(_ c: Color) -> UInt32 {
    let n = NSColor(c).usingColorSpace(.sRGB)!
    return UInt32((n.redComponent * 255).rounded()) << 16 | UInt32((n.greenComponent * 255).rounded()) << 8 | UInt32((n.blueComponent * 255).rounded())
}
// Source of truth: Tokyonight_night_theme.json (repo) and folke/tokyonight.nvim cdc07ac extras/lua/tokyonight_day.lua.
let night: [(String, Color, UInt32)] = [("panel=bg_dark", Palette.night.panel, 0x16161e), ("canvas=bg", Palette.night.canvas, 0x1a1b26),
    ("element=bg_highlight", Palette.night.element, 0x292e42), ("selection=bg_visual", Palette.night.selection, 0x283457), ("hairline=fg_gutter", Palette.night.hairline, 0x3b4261),
    ("foreground=fg", Palette.night.foreground, 0xc0caf5), ("secondary=fg_dark", Palette.night.secondary, 0xa9b1d6), ("muted=comment", Palette.night.muted, 0x565f89)]
let day: [(String, Color, UInt32)] = [("panel=bg_dark", Palette.day.panel, 0xd0d5e3), ("canvas=bg", Palette.day.canvas, 0xe1e2e7),
    ("element=bg_highlight", Palette.day.element, 0xc4c8da), ("selection=bg_visual", Palette.day.selection, 0xb7c1e3), ("hairline=fg_gutter", Palette.day.hairline, 0xa8aecb),
    ("foreground=fg", Palette.day.foreground, 0x3760bf), ("secondary=fg_dark", Palette.day.secondary, 0x6172b0), ("muted=comment", Palette.day.muted, 0x848cb5)]
for (n, c, h) in night { check(hex(c) == h, String(format: "Night %@ is #%06x (got #%06x)", n, h, hex(c))) }
for (n, c, h) in day { check(hex(c) == h, String(format: "Day %@ is #%06x (got #%06x)", n, h, hex(c))) }
// The spec's six semantic roles, exactly as in Auto-DJ-Specification.md.
let roles: [(String, Palette, [UInt32])] = [("Night", .night, [0x1a1b26, 0xc0caf5, 0x7aa2f7, 0x7dcfff, 0xe0af68, 0xbb9af7]), ("Day", .day, [0xe1e2e7, 0x3760bf, 0x2e7de9, 0x007197, 0x8c6c3e, 0x9854f1])]
for (n, p, h) in roles { check([hex(p.canvas), hex(p.foreground), hex(p.accent), hex(p.deckA), hex(p.deckB), hex(p.target)] == h, "\(n): spec roles canvas, foreground, accent, deck A, deck B, target match the spec table") }
// The full palette, not just the surface colours: every TokyoNight def the app draws with.
let fullNight: [(String, Color, UInt32)] = [("well=bg_dark1", Palette.night.well, 0x0c0e14), ("border", Palette.night.border, 0x15161e), ("borderActive=border_highlight", Palette.night.borderActive, 0x27a1b9),
    ("tertiary=dark5", Palette.night.tertiary, 0x737aa2), ("faint=dark3", Palette.night.faint, 0x545c7e), ("blue0", Palette.night.blue0, 0x3d59a1), ("blue1", Palette.night.blue1, 0x2ac3de),
    ("blue5", Palette.night.blue5, 0x89ddff), ("blue7", Palette.night.blue7, 0x394b70), ("teal", Palette.night.teal, 0x1abc9c), ("green1", Palette.night.green1, 0x73daca), ("orange", Palette.night.orange, 0xff9e64),
    ("purple", Palette.night.purple, 0x9d7cd8), ("magenta2", Palette.night.magenta2, 0xff007c), ("red1", Palette.night.red1, 0xdb4b4b)]
let fullDay: [(String, Color, UInt32)] = [("well=bg_dark1", Palette.day.well, 0xc1c9df), ("borderActive=border_highlight", Palette.day.borderActive, 0x4094a3), ("tertiary=dark5", Palette.day.tertiary, 0x68709a),
    ("faint=dark3", Palette.day.faint, 0x8990b3), ("blue0", Palette.day.blue0, 0x7890dd), ("blue1", Palette.day.blue1, 0x188092), ("blue5", Palette.day.blue5, 0x006a83), ("blue7", Palette.day.blue7, 0x92a6d5),
    ("teal", Palette.day.teal, 0x118c74), ("green1", Palette.day.green1, 0x387068), ("orange", Palette.day.orange, 0xb15c00), ("purple", Palette.day.purple, 0x7847bd), ("red1", Palette.day.red1, 0xc64343)]
for (n, c, h) in fullNight { check(hex(c) == h, String(format: "Night %@ is #%06x", n, h)) }
for (n, c, h) in fullDay { check(hex(c) == h, String(format: "Day %@ is #%06x", n, h)) }
// The heat ramp used by the waterfall comes only from that theme's palette colours.
func colours(_ p: Palette) -> Set<UInt32> {
    Set([p.well, p.panel, p.canvas, p.element, p.selection, p.border, p.borderActive, p.hairline,
         p.foreground, p.secondary, p.tertiary, p.muted, p.faint,
         p.blue, p.blue0, p.blue1, p.blue2, p.blue5, p.blue6, p.blue7,
         p.cyan, p.teal, p.green, p.green1, p.green2,
         p.magenta, p.magenta2, p.purple, p.orange, p.yellow, p.red, p.red1,
         p.accent, p.deckA, p.deckB, p.target, p.success, p.warning, p.error].map(hex))
}
for (n, p) in [("Night", Palette.night), ("Day", Palette.day)] {
    let ramp = p.rampHex
    let upper = ramp.suffix(ramp.count / 2)
    check(Set(ramp).isSubset(of: colours(p)), "\(n) waterfall ramp uses only palette colours")
    check(ramp.last == hex(p.red), "\(n) waterfall ramp ends in red")
    check(upper.contains(hex(p.orange)) && upper.contains(hex(p.yellow)), "\(n) waterfall ramp has orange and yellow in the upper half")
}
// On/off switches: green when on, neutral foreground when off (never red, which is reserved for destructive/stop), in both themes.
for (n, p) in [("Night", Palette.night), ("Day", Palette.day)] {
    check(hex(p.toggleColor(true)) == hex(p.green) && hex(p.toggleColor(false)) == hex(p.foreground) && hex(p.toggleColor(false)) != hex(p.red),
          "\(n) switches: on is green, off is neutral foreground")
}
print(failures == 0 ? "ALL PASS" : "\(failures) FAILED"); exit(failures == 0 ? 0 : 1)
