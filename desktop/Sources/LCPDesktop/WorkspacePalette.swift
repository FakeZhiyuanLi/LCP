import AppKit
import SwiftUI
import LCPContextCore

/// A colour token in the four appearances: light, dark, and their Increase Contrast versions.
struct AdaptiveHex: Equatable {
    let light: Int
    let dark: Int
    let highContrastLight: Int
    let highContrastDark: Int

    init(light: Int, dark: Int, highContrastLight: Int? = nil, highContrastDark: Int? = nil) {
        self.light = light; self.dark = dark
        self.highContrastLight = highContrastLight ?? light
        self.highContrastDark = highContrastDark ?? dark
    }

    func hex(for appearance: NSAppearance.Name) -> Int {
        switch appearance {
        case .accessibilityHighContrastDarkAqua: highContrastDark
        case .accessibilityHighContrastAqua: highContrastLight
        case .darkAqua, .vibrantDark, .accessibilityHighContrastVibrantDark: dark
        default: light
        }
    }

    var color: Color { WorkspacePalette.adaptive(self) }
}

/// One class colour: a dark cover that carries white text (Home cards, the class page header),
/// and a dot or stripe colour that stands out on the surface and canvas in each appearance.
struct ClassPaletteEntry: Equatable {
    let cover: AdaptiveHex
    let dot: AdaptiveHex

    init(cover: Int, highContrastCover: Int, darkDot: Int, highContrastDarkDot: Int) {
        self.cover = AdaptiveHex(light: cover, dark: cover, highContrastLight: highContrastCover, highContrastDark: highContrastCover)
        self.dot = AdaptiveHex(light: cover, dark: darkDot, highContrastLight: highContrastCover, highContrastDark: highContrastDarkDot)
    }
}

enum WorkspacePalette {
    /// Cool neutrals that sit quietly under the cobalt accent (the earlier grays leaned green).
    static let canvasHex = (light: 0xF5F6F8, dark: 0x16181B)
    static let surfaceHex = (light: 0xFFFFFF, dark: 0x1F2226)
    static let canvas = adaptive(canvasHex.light, canvasHex.dark)
    static let surface = adaptive(surfaceHex.light, surfaceHex.dark)
    static let inkHex = (light: 0x1B1F24, dark: 0xE8EAED)
    static let ink = adaptive(inkHex.light, inkHex.dark)
    /// Increase Contrast darkens (light) or lightens (dark) muted text, lines, field edges and the accent.
    static let mutedHex = AdaptiveHex(light: 0x5A626C, dark: 0xA2A9B2, highContrastLight: 0x40464E, highContrastDark: 0xC9CED5)
    static let muted = adaptive(mutedHex)
    /// LCP's cobalt, from the website (site.css). The app's AccentColor asset (system controls)
    /// uses the same two values. Dark mode uses a lighter cobalt: 5.7:1 on the dark canvas, and
    /// a white system checkmark on it still reaches 3:1.
    static let accentHex = (light: 0x2F5FE3, dark: 0x6890F2)
    /// Increase Contrast uses a deeper cobalt in light mode (8.0:1 with white). Dark keeps its
    /// cobalt: a white system checkmark on anything lighter falls under 3:1.
    static let accentHexes = AdaptiveHex(light: accentHex.light, dark: accentHex.dark, highContrastLight: 0x1E46B8, highContrastDark: accentHex.dark)
    static let accent = adaptive(accentHexes)
    /// Text and glyphs on an accent fill: white on the light-mode cobalt (5.4:1), navy on the
    /// lighter dark-mode cobalt (6.0:1; white there would be 3.1:1).
    static let onAccentHex = (light: 0xFFFFFF, dark: 0x0D1424)
    static let onAccent = adaptive(onAccentHex.light, onAccentHex.dark)
    /// Card and divider lines: quiet normally, at least 3:1 with Increase Contrast.
    static let lineHex = AdaptiveHex(light: 0xD9DDE3, dark: 0x363B42, highContrastLight: 0x7F8790, highContrastDark: 0x7A828D)
    static let line = adaptive(lineHex)
    /// Text field edges: at least 3:1 against the surface and the canvas in every appearance.
    static let inputBorderHex = AdaptiveHex(light: 0x868D96, dark: 0x6E7681, highContrastLight: 0x5C636C, highContrastDark: 0x9AA2AD)
    static let inputBorder = adaptive(inputBorderHex)
    /// "Done when" boxes: a soft green with ink text (15:1 light, 11:1 dark) and a green glyph.
    static let successTintHex = (light: 0xE3F4E8, dark: 0x1B3324)
    static let successTint = adaptive(successTintHex.light, successTintHex.dark)
    static let successGlyphHex = (light: 0x1E7B34, dark: 0x5CC47A)
    static let successGlyph = adaptive(successGlyphHex.light, successGlyphHex.dark)
    /// Deadlines: warning text that reaches 4.5:1 on its tint (system orange doesn't in light mode).
    static let warningTextHex = (light: 0xA0490A, dark: 0xFF9F0A)
    static let warningText = adaptive(warningTextHex.light, warningTextHex.dark)
    static let warningTintHex = (light: 0xFFF1E0, dark: 0x3A2A16)
    static let warningTint = adaptive(warningTintHex.light, warningTintHex.dark)
    /// Numbers on a warning fill.
    static let onWarning = adaptive(0xFFFFFF, 0x1A1000)
    /// An accent-tinted surface (selected rows, icon chips, your own chat messages): a soft blue
    /// wash in light mode and a muted slate blue in dark mode, not a saturated navy block.
    static let tintSurfaceHex = (light: 0xE8EEFC, dark: 0x252C3A)
    static let tintSurface = adaptive(tintSurfaceHex.light, tintSurfaceHex.dark)

    /// Class colours (build 122). Covers carry white text at 4.5:1 or more (7:1 with Increase
    /// Contrast); dots reach 3:1 on the surface and canvas (4.5:1 with Increase Contrast).
    /// Under simulated deuteranopia every pair stays at least 22 ΔE apart.
    static func classPalette(_ colour: ClassColor) -> ClassPaletteEntry {
        switch colour {
        case .cobalt: ClassPaletteEntry(cover: 0x3D50C9, highContrastCover: 0x394BBD, darkDot: 0x6283EA, highContrastDarkDot: 0x6283EA)
        case .peach: ClassPaletteEntry(cover: 0x934435, highContrastCover: 0x8D4133, darkDot: 0xE8946A, highContrastDarkDot: 0xE8946A)
        case .mint: ClassPaletteEntry(cover: 0x205A42, highContrastCover: 0x205A42, darkDot: 0x80F2C2, highContrastDarkDot: 0x80F2C2)
        case .plum: ClassPaletteEntry(cover: 0x422578, highContrastCover: 0x422578, darkDot: 0xB994EE, highContrastDarkDot: 0xB994EE)
        case .mustard: ClassPaletteEntry(cover: 0x946F16, highContrastCover: 0x705411, darkDot: 0xE2B23A, highContrastDarkDot: 0xE2B23A)
        case .ink: ClassPaletteEntry(cover: 0x111823, highContrastCover: 0x111823, darkDot: 0x7185A4, highContrastDarkDot: 0x778AA8)
        case .rose: ClassPaletteEntry(cover: 0xBC418B, highContrastCover: 0x93336C, darkDot: 0xCC829D, highContrastDarkDot: 0xCC829D)
        case .teal: ClassPaletteEntry(cover: 0x204B60, highContrastCover: 0x204B60, darkDot: 0x82E3F7, highContrastDarkDot: 0x82E3F7)
        }
    }

    static func classCover(_ colour: ClassColor) -> Color { adaptive(classPalette(colour).cover) }
    static func classDot(_ colour: ClassColor) -> Color { adaptive(classPalette(colour).dot) }

    private static func adaptive(_ light: Int, _ dark: Int) -> Color {
        adaptive(AdaptiveHex(light: light, dark: dark))
    }

    /// Tests and `--demo` previews set this to render Increase Contrast; nil follows the system.
    nonisolated(unsafe) static var highContrastOverride: Bool?

    /// The appearance's name, as one of the four the palette defines. Increase Contrast comes from
    /// the appearance when AppKit reports it, or from the system setting.
    static func paletteAppearance(_ appearance: NSAppearance) -> NSAppearance.Name {
        let match = appearance.bestMatch(from: [.accessibilityHighContrastDarkAqua, .accessibilityHighContrastAqua, .darkAqua, .aqua])
        let dark = match == .darkAqua || match == .accessibilityHighContrastDarkAqua
        let high = highContrastOverride
            ?? (match == .accessibilityHighContrastAqua || match == .accessibilityHighContrastDarkAqua
                || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
        switch (dark, high) {
        case (true, true): return .accessibilityHighContrastDarkAqua
        case (false, true): return .accessibilityHighContrastAqua
        case (true, false): return .darkAqua
        case (false, false): return .aqua
        }
    }

    static func adaptive(_ token: AdaptiveHex) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = token.hex(for: paletteAppearance(appearance))
            return NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                           green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }

    /// The sRGB value a palette colour resolves to in an appearance (for tests and the swatch sheet).
    static func resolvedHex(_ color: Color, in appearance: NSAppearance.Name) -> Int? {
        let high = appearance == .accessibilityHighContrastAqua || appearance == .accessibilityHighContrastDarkAqua
        let dark = appearance == .darkAqua || appearance == .accessibilityHighContrastDarkAqua
        guard let named = NSAppearance(named: dark ? .darkAqua : .aqua) else { return nil }
        let previous = highContrastOverride
        highContrastOverride = high
        defer { highContrastOverride = previous }
        var result: Int?
        named.performAsCurrentDrawingAppearance {
            guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return }
            result = Int((rgb.redComponent * 255).rounded()) << 16 | Int((rgb.greenComponent * 255).rounded()) << 8 | Int((rgb.blueComponent * 255).rounded())
        }
        return result
    }
}

/// Fine page edges on the right-hand side of a course cover.
struct CourseCoverLines: View {
    var body: some View {
        Canvas { context, size in
            let width = size.width, height = size.height
            for page in 0..<22 {
                let offset = CGFloat(page) * 5.2
                var line = Path()
                line.move(to: CGPoint(x: width * 0.15 + offset, y: height + 3))
                line.addCurve(to: CGPoint(x: width + 15, y: -14 + offset * 0.65),
                              control1: CGPoint(x: width * 0.28 + offset, y: height * 0.75),
                              control2: CGPoint(x: width * 0.70 - offset * 0.25, y: height * 0.05 + offset * 0.45))
                context.stroke(line, with: .color(Color.white.opacity(0.20)), lineWidth: 0.8)
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

/// LCP's filled accent button. The system's prominent button draws white text, which reads on
/// the light-mode cobalt (5.4:1) but not on the lighter dark-mode cobalt (3.1:1); this one draws
/// `onAccent` (white or navy) so the label stays at 4.5:1 or better in both appearances.
/// Record and destructive buttons stay red and keep the system style.
struct AccentProminentButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.controlSize) private var controlSize

    func makeBody(configuration: Configuration) -> some View {
        let (horizontal, vertical, radius): (CGFloat, CGFloat, CGFloat) = switch controlSize {
        case .mini, .small: (8, 3, 5)
        case .large, .extraLarge: (16, 8, 8)
        default: (12, 5, 6)
        }
        configuration.label
            .font(controlSize == .small || controlSize == .mini ? .callout.weight(.medium) : .body.weight(.medium))
            .foregroundStyle(WorkspacePalette.onAccent)
            .padding(.horizontal, horizontal)
            .padding(.vertical, vertical)
            .background(WorkspacePalette.accent.opacity(configuration.isPressed ? 0.8 : 1),
                        in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

extension ButtonStyle where Self == AccentProminentButtonStyle {
    static var accentProminent: AccentProminentButtonStyle { AccentProminentButtonStyle() }
}
