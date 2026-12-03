import AppKit
import SwiftUI
import XCTest
import LCPContextCore
@testable import LCPDesktop

/// Build 122: the class palette and Increase Contrast values, in all four appearances.
final class ClassPaletteTests: XCTestCase {
    static let appearances: [NSAppearance.Name] = [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]

    static func luminance(_ hex: Int) -> Double {
        func channel(_ value: Int) -> Double {
            let c = Double(value) / 255
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel((hex >> 16) & 255) + 0.7152 * channel((hex >> 8) & 255) + 0.0722 * channel(hex & 255)
    }

    static func contrast(_ a: Int, _ b: Int) -> Double {
        let (l1, l2) = (luminance(a), luminance(b))
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    /// CIE L*a*b* of an sRGB colour, optionally after the Machado et al. (2009) deuteranopia matrix.
    static func lab(_ hex: Int, deuteranopia: Bool) -> (Double, Double, Double) {
        func linear(_ value: Int) -> Double {
            let c = Double(value) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        var (r, g, b) = (linear((hex >> 16) & 255), linear((hex >> 8) & 255), linear(hex & 255))
        if deuteranopia {
            (r, g, b) = (min(max(0.367322 * r + 0.860646 * g - 0.227968 * b, 0), 1),
                         min(max(0.280085 * r + 0.672501 * g + 0.047413 * b, 0), 1),
                         min(max(-0.011820 * r + 0.042940 * g + 0.968881 * b, 0), 1))
        }
        let x = (0.4124 * r + 0.3576 * g + 0.1805 * b) / 0.95047
        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let z = (0.0193 * r + 0.1192 * g + 0.9505 * b) / 1.08883
        func f(_ t: Double) -> Double { t > 0.008856 ? cbrt(t) : 7.787 * t + 16.0 / 116.0 }
        return (116 * f(y) - 16, 500 * (f(x) - f(y)), 200 * (f(y) - f(z)))
    }

    static func distance(_ a: Int, _ b: Int, deuteranopia: Bool) -> Double {
        let (p, q) = (lab(a, deuteranopia: deuteranopia), lab(b, deuteranopia: deuteranopia))
        return sqrt(pow(p.0 - q.0, 2) + pow(p.1 - q.1, 2) + pow(p.2 - q.2, 2))
    }

    private let surfaces: [NSAppearance.Name: [Int]] = [
        .aqua: [WorkspacePalette.surfaceHex.light, WorkspacePalette.canvasHex.light],
        .accessibilityHighContrastAqua: [WorkspacePalette.surfaceHex.light, WorkspacePalette.canvasHex.light],
        .darkAqua: [WorkspacePalette.surfaceHex.dark, WorkspacePalette.canvasHex.dark],
        .accessibilityHighContrastDarkAqua: [WorkspacePalette.surfaceHex.dark, WorkspacePalette.canvasHex.dark],
    ]

    func testCoversCarryWhiteTextAndDotsStandOutOnEverySurface() {
        XCTAssertGreaterThanOrEqual(ClassColor.allCases.count, 8)
        for colour in ClassColor.allCases {
            let entry = WorkspacePalette.classPalette(colour)
            XCTAssertGreaterThanOrEqual(Self.contrast(entry.cover.light, 0xFFFFFF), 4.5, "\(colour) cover with white text")
            XCTAssertGreaterThanOrEqual(Self.contrast(entry.cover.highContrastLight, 0xFFFFFF), 7, "\(colour) Increase Contrast cover")
            for appearance in Self.appearances {
                let dot = entry.dot.hex(for: appearance)
                let minimum = appearance.rawValue.contains("HighContrast") ? 4.5 : 3
                for surface in surfaces[appearance] ?? [] {
                    XCTAssertGreaterThanOrEqual(Self.contrast(dot, surface), minimum, "\(colour) dot in \(appearance.rawValue)")
                }
            }
        }
    }

    func testPaletteColoursStayApartUnderSimulatedDeuteranopia() {
        let colours = ClassColor.allCases.map(WorkspacePalette.classPalette)
        func minimum(_ hex: (ClassPaletteEntry) -> Int, deuteranopia: Bool) -> Double {
            var best = Double.infinity
            for i in colours.indices { for j in colours.indices where i < j {
                best = min(best, Self.distance(hex(colours[i]), hex(colours[j]), deuteranopia: deuteranopia))
            } }
            return best
        }
        XCTAssertGreaterThanOrEqual(minimum({ $0.cover.light }, deuteranopia: true), 20, "Covers and light dots")
        XCTAssertGreaterThanOrEqual(minimum({ $0.dot.dark }, deuteranopia: true), 20, "Dark dots")
        XCTAssertGreaterThanOrEqual(minimum({ $0.dot.highContrastDark }, deuteranopia: true), 20, "Increase Contrast dark dots")
        XCTAssertGreaterThanOrEqual(minimum({ $0.cover.highContrastLight }, deuteranopia: true), 12, "Increase Contrast covers")
        XCTAssertGreaterThanOrEqual(minimum({ $0.cover.light }, deuteranopia: false), 20)
        // Neighbours, which classes in one term get first, stay far apart.
        for (a, b) in zip(colours, colours.dropFirst()) {
            XCTAssertGreaterThanOrEqual(Self.distance(a.cover.light, b.cover.light, deuteranopia: true), 20)
        }
    }

    func testIncreaseContrastValuesInAllFourAppearances() {
        let tokens: [(String, AdaptiveHex)] = [("muted", WorkspacePalette.mutedHex), ("line", WorkspacePalette.lineHex),
                                               ("inputBorder", WorkspacePalette.inputBorderHex), ("accent", WorkspacePalette.accentHexes)]
        for (name, token) in tokens {
            XCTAssertNotEqual(token.highContrastLight, token.light, "\(name) has an Increase Contrast light value")
            for appearance in Self.appearances {
                let surfaces = surfaces[appearance] ?? []
                let value = token.hex(for: appearance)
                let high = appearance.rawValue.contains("HighContrast")
                let minimum: Double = switch name {
                case "line": high ? 3 : 1.2
                case "inputBorder": 3
                default: 4.5
                }
                for surface in surfaces {
                    XCTAssertGreaterThanOrEqual(Self.contrast(value, surface), minimum, "\(name) in \(appearance.rawValue)")
                }
                // The dynamic colour resolves to the same value.
                XCTAssertEqual(WorkspacePalette.resolvedHex(token.color, in: appearance), value, "\(name) in \(appearance.rawValue)")
            }
        }
        XCTAssertEqual(WorkspacePalette.resolvedHex(WorkspacePalette.muted, in: .accessibilityHighContrastDarkAqua), WorkspacePalette.mutedHex.highContrastDark)
        // Dark Increase Contrast keeps the dark accent: a white system checkmark on anything lighter
        // falls under 3:1.
        XCTAssertEqual(WorkspacePalette.accentHexes.highContrastDark, WorkspacePalette.accentHex.dark)
        XCTAssertGreaterThanOrEqual(Self.contrast(0xFFFFFF, WorkspacePalette.accentHexes.highContrastLight), 7)
    }

    func testTheAccentAssetHasIncreaseContrastAppearances() throws {
        let desktop = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let colorset = desktop.appendingPathComponent("Resources/Assets.xcassets/AccentColor.colorset/Contents.json")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: colorset)) as? [String: Any])
        let colors = try XCTUnwrap(json["colors"] as? [[String: Any]])
        func hex(dark: Bool, high: Bool) throws -> Int {
            let entry = try XCTUnwrap(colors.first { entry in
                let appearances = entry["appearances"] as? [[String: String]] ?? []
                return appearances.contains { $0["value"] == "dark" } == dark && appearances.contains { $0["value"] == "high" } == high
            })
            let components = try XCTUnwrap((entry["color"] as? [String: Any])?["components"] as? [String: String])
            func channel(_ key: String) throws -> Int { try XCTUnwrap(Int(try XCTUnwrap(components[key]).dropFirst(2), radix: 16)) }
            return try channel("red") << 16 | channel("green") << 8 | channel("blue")
        }
        XCTAssertEqual(try hex(dark: false, high: true), WorkspacePalette.accentHexes.highContrastLight)
        XCTAssertEqual(try hex(dark: true, high: true), WorkspacePalette.accentHexes.highContrastDark)
        XCTAssertEqual(try hex(dark: false, high: false), WorkspacePalette.accentHex.light)
        XCTAssertEqual(try hex(dark: true, high: false), WorkspacePalette.accentHex.dark)
    }

    func testClassBadgeSpeaksItsLabelAndTitleNotItsColour() {
        XCTAssertEqual(ClassBadge.accessibilityLabel(shortLabel: "FICT 101", title: "Fictional Logic"), "FICT 101, Fictional Logic")
        XCTAssertEqual(ClassBadge.accessibilityLabel(shortLabel: "Fictional Logic", title: "Fictional Logic"), "Fictional Logic")
        XCTAssertEqual(ClassBadge.accessibilityLabel(shortLabel: "FICT 101", title: nil), "FICT 101")
    }
}
