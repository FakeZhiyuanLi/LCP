import AppKit
import SwiftUI
import XCTest
@testable import LCPDesktop

/// Build 114: the website's cobalt as the app accent (with readable contrast in both
/// appearances), and the Paper/Navy app icon.
final class BrandTests: XCTestCase {
    private var desktop: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    // MARK: Contrast (WCAG 2 relative luminance)

    static func luminance(_ rgb: Int) -> Double {
        func channel(_ value: Int) -> Double {
            let c = Double(value) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel((rgb >> 16) & 255) + 0.7152 * channel((rgb >> 8) & 255) + 0.0722 * channel(rgb & 255)
    }

    static func contrast(_ a: Int, _ b: Int) -> Double {
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    func testTheAccentIsTheWebsitesCobalt() {
        XCTAssertEqual(WorkspacePalette.accentHex.light, 0x2F5FE3)
        // A lighter cobalt for dark mode, chosen so a white system checkmark still reads on it.
        XCTAssertEqual(WorkspacePalette.accentHex.dark, 0x6890F2)
    }

    func testAccentContrastInBothAppearances() {
        let palette = WorkspacePalette.self
        for (appearance, accent, backgrounds) in [
            ("light", palette.accentHex.light, [palette.canvasHex.light, palette.surfaceHex.light]),
            ("dark", palette.accentHex.dark, [palette.canvasHex.dark, palette.surfaceHex.dark]),
        ] {
            for background in backgrounds {
                XCTAssertGreaterThanOrEqual(Self.contrast(accent, background), 4.5,
                                            "\(appearance): accent text and links on \(String(background, radix: 16))")
            }
        }
        // Controls and icons on the accent-tinted surface: at least 3:1.
        XCTAssertGreaterThanOrEqual(Self.contrast(palette.accentHex.light, palette.tintSurfaceHex.light), 3)
        XCTAssertGreaterThanOrEqual(Self.contrast(palette.accentHex.dark, palette.tintSurfaceHex.dark), 3)
        // Checkmarks: LCP's own checkbox draws onAccent; system checkboxes draw white.
        XCTAssertGreaterThanOrEqual(Self.contrast(palette.onAccentHex.light, palette.accentHex.light), 3)
        XCTAssertGreaterThanOrEqual(Self.contrast(palette.onAccentHex.dark, palette.accentHex.dark), 3)
        XCTAssertGreaterThanOrEqual(Self.contrast(0xFFFFFF, palette.accentHex.dark), 3, "White system checkmarks in dark mode")
        // Text on filled accent buttons: at least 4.5:1.
        XCTAssertGreaterThanOrEqual(Self.contrast(palette.onAccentHex.light, palette.accentHex.light), 4.5)
        XCTAssertGreaterThanOrEqual(Self.contrast(palette.onAccentHex.dark, palette.accentHex.dark), 4.5)
        // Record stays red.
        XCTAssertEqual(RecordingColors.startRecording, Color.red)
        XCTAssertEqual(RecordingColors.checkbox, WorkspacePalette.accent)
    }

    /// Chat and page text stays comfortable to read: body text at 7:1 or better on every surface,
    /// including the tinted one your own chat messages use.
    func testBodyTextIsComfortableOnEverySurface() {
        let palette = WorkspacePalette.self
        for (ink, backgrounds) in [
            (palette.inkHex.light, [palette.canvasHex.light, palette.surfaceHex.light, palette.tintSurfaceHex.light]),
            (palette.inkHex.dark, [palette.canvasHex.dark, palette.surfaceHex.dark, palette.tintSurfaceHex.dark]),
        ] {
            for background in backgrounds {
                XCTAssertGreaterThanOrEqual(Self.contrast(ink, background), 7, String(background, radix: 16))
            }
        }
        // The dark tint is a quiet slate, not a saturated navy block: low chroma.
        let tint = palette.tintSurfaceHex.dark
        let channels = [(tint >> 16) & 255, (tint >> 8) & 255, tint & 255]
        XCTAssertLessThanOrEqual(channels.max()! - channels.min()!, 24)
    }

    func testNoTealIsLeftInThePalette() {
        let teal: Set<Int> = [0x10695D, 0x85DCC4, 0xE0EEE6, 0x293F38, 0x0F2E28]
        for value in [WorkspacePalette.accentHex.light, WorkspacePalette.accentHex.dark, WorkspacePalette.onAccentHex.light,
                      WorkspacePalette.onAccentHex.dark, WorkspacePalette.tintSurfaceHex.light, WorkspacePalette.tintSurfaceHex.dark] {
            XCTAssertFalse(teal.contains(value), String(value, radix: 16))
        }
    }

    /// The system's filled button draws white text, 3.1:1 on the dark-mode cobalt. Every filled
    /// accent button uses LCP's style (onAccent text); only red Record and destructive buttons
    /// keep the system's filled style.
    func testFilledAccentButtonsUseLCPsStyle() throws {
        let sources = desktop.appendingPathComponent("Sources/LCPDesktop")
        var offenders: [String] = []
        for name in try FileManager.default.contentsOfDirectory(atPath: sources.path) where name.hasSuffix(".swift") {
            let lines = try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() where line.contains(".buttonStyle(.borderedProminent)") {
                let nearby = lines[max(0, index - 2)...min(lines.count - 1, index + 2)].joined(separator: "\n")
                if !(nearby.contains(".tint(.red)") || nearby.contains("RecordingColors.startRecording")) {
                    offenders.append("\(name):\(index + 1)")
                }
            }
        }
        // A default-action button is also filled with the accent by the system unless styled.
        for name in try FileManager.default.contentsOfDirectory(atPath: sources.path) where name.hasSuffix(".swift") {
            let lines = try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() where line.contains("keyboardShortcut(.defaultAction)") {
                let nearby = lines[max(0, index - 3)...min(lines.count - 1, index + 3)].joined(separator: "\n")
                if !(nearby.contains(".accentProminent") || nearby.contains(".tint(.red)")) { offenders.append("\(name):\(index + 1) (default action)") }
            }
        }
        XCTAssertEqual(offenders, [], "Use .buttonStyle(.accentProminent)")
    }

    // MARK: Icon

    func testTheIconDocumentHasBothAppearancesAndOnlyExistingAssets() throws {
        let document = desktop.appendingPathComponent("Resources/LCP.icon")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: document.appendingPathComponent("icon.json"))) as? [String: Any])
        let fills = try XCTUnwrap(json["fill-specializations"] as? [[String: Any]])
        XCTAssertTrue(fills.contains { $0["appearance"] == nil && ($0["value"] as? [String: Any])?["linear-gradient"] != nil }, "Paper gradient")
        XCTAssertTrue(fills.contains { $0["appearance"] as? String == "dark" && ($0["value"] as? [String: Any])?["linear-gradient"] != nil }, "Navy gradient")
        let groups = try XCTUnwrap(json["groups"] as? [[String: Any]])
        var names: Set<String> = []
        for group in groups {
            XCTAssertEqual((group["translucency"] as? [String: Any])?["enabled"] as? Bool, false)
            XCTAssertEqual((group["shadow"] as? [String: Any])?["kind"] as? String, "neutral")
            for layer in try XCTUnwrap(group["layers"] as? [[String: Any]]) {
                let specializations = try XCTUnwrap(layer["image-name-specializations"] as? [[String: Any]], "\(layer["name"] ?? "")")
                XCTAssertTrue(specializations.contains { $0["appearance"] == nil })
                XCTAssertTrue(specializations.contains { $0["appearance"] as? String == "dark" })
                for entry in specializations { names.insert(try XCTUnwrap(entry["value"] as? String)) }
            }
        }
        XCTAssertGreaterThanOrEqual(names.count, 5, "Pages, edges and the dark-only dot, for both appearances")
        for name in names {
            XCTAssertTrue(FileManager.default.fileExists(atPath: document.appendingPathComponent("Assets/\(name)").path), name)
        }
        let assets = try FileManager.default.contentsOfDirectory(atPath: document.appendingPathComponent("Assets").path)
        XCTAssertEqual(Set(assets.filter { !$0.hasPrefix(".") }), names, "No unreferenced assets")
    }

    func testTheClassicIconHasEverySize() throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-icns-\(UUID())")
        defer { try? FileManager.default.removeItem(at: scratch) }
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let iconset = scratch.appendingPathComponent("LCP.iconset")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
        process.arguments = ["--convert", "iconset", "--output", iconset.path, desktop.appendingPathComponent("Resources/LCP.icns").path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        for size in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let file = iconset.appendingPathComponent("icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png")
                let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: file)), file.lastPathComponent)
                XCTAssertEqual(image.pixelsWide, size * scale)
                XCTAssertEqual(image.pixelsHigh, size * scale)
            }
        }
        // The Paper tile: near-white at the top of the tile, cobalt pages in the middle.
        let large = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: iconset.appendingPathComponent("icon_512x512@2x.png"))))
        let top = try XCTUnwrap(large.colorAt(x: 512, y: 140)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(top.redComponent, 0.9)
        let page = try XCTUnwrap(large.colorAt(x: 340, y: 512)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(page.blueComponent, page.redComponent + 0.3, "Cobalt pages")
    }
}
