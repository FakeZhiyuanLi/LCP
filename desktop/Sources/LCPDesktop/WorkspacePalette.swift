import AppKit
import SwiftUI

enum WorkspacePalette {
    /// Cool neutrals that sit quietly under the cobalt accent (the earlier grays leaned green).
    static let canvasHex = (light: 0xF5F6F8, dark: 0x16181B)
    static let surfaceHex = (light: 0xFFFFFF, dark: 0x1F2226)
    static let canvas = adaptive(canvasHex.light, canvasHex.dark)
    static let surface = adaptive(surfaceHex.light, surfaceHex.dark)
    static let inkHex = (light: 0x1B1F24, dark: 0xE8EAED)
    static let ink = adaptive(inkHex.light, inkHex.dark)
    static let muted = adaptive(0x5A626C, 0xA2A9B2)
    /// LCP's cobalt, from the website (site.css). The app's AccentColor asset (system controls)
    /// uses the same two values. Dark mode uses a lighter cobalt: 5.7:1 on the dark canvas, and
    /// a white system checkmark on it still reaches 3:1.
    static let accentHex = (light: 0x2F5FE3, dark: 0x6890F2)
    static let accent = adaptive(accentHex.light, accentHex.dark)
    /// Text and glyphs on an accent fill: white on the light-mode cobalt (5.4:1), navy on the
    /// lighter dark-mode cobalt (6.0:1; white there would be 3.1:1).
    static let onAccentHex = (light: 0xFFFFFF, dark: 0x0D1424)
    static let onAccent = adaptive(onAccentHex.light, onAccentHex.dark)
    static let line = adaptive(0xD9DDE3, 0x363B42)
    /// Text field edges: at least 3:1 against the surface and the canvas in both appearances.
    static let inputBorderHex = (light: 0x868D96, dark: 0x6E7681)
    static let inputBorder = adaptive(inputBorderHex.light, inputBorderHex.dark)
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

    private static let covers = [
        Color(red: 0.23, green: 0.26, blue: 0.40),
        Color(red: 0.10, green: 0.29, blue: 0.26),
        Color(red: 0.23, green: 0.28, blue: 0.35),
        Color(red: 0.35, green: 0.24, blue: 0.21)
    ]

    static func cover(for courseCode: String) -> Color {
        let sum = courseCode.utf8.reduce(0) { $0 &+ Int($1) }
        return Self.covers[sum % Self.covers.count]
    }

    private static func adaptive(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                           green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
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
