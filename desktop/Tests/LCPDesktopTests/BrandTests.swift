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

    // MARK: Icon (build 119: stacked pages with a bookmark)

    /// The icon's flat colours: tile, back sheet, front sheet (light / dark) and the peach ribbon.
    static let icon = (tile: (light: 0xF6F8FF, dark: 0x13203F), back: (light: 0xA9BEF4, dark: 0x3A4B78),
                       front: (light: 0x2F5FE3, dark: 0x4B7CF3), ribbon: 0xFFBFA3)

    /// The pixel's sRGB bytes, read by drawing the image into an 8-bit sRGB context (NSColor's
    /// conversion of bitmap colours isn't exact enough to compare hex values).
    private func srgbPixel(_ image: NSBitmapImageRep, _ x: Int, _ y: Int) throws -> [Int] {
        let cgImage = try XCTUnwrap(image.cgImage)
        let context = try XCTUnwrap(CGContext(data: nil, width: cgImage.width, height: cgImage.height, bitsPerComponent: 8,
                                              bytesPerRow: cgImage.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        let bytes = try XCTUnwrap(context.data).bindMemory(to: UInt8.self, capacity: cgImage.width * cgImage.height * 4)
        let offset = (y * cgImage.width + x) * 4 // the context's rows run top-down in memory
        return (0..<3).map { Int(bytes[offset + $0]) }
    }

    private func assertColor(_ image: NSBitmapImageRep, _ x: Int, _ y: Int, _ hex: Int, _ label: String,
                             file: StaticString = #filePath, line: UInt = #line) throws {
        let actual = try srgbPixel(image, x, y)
        let expected = [(hex >> 16) & 255, (hex >> 8) & 255, hex & 255]
        XCTAssertTrue(zip(actual, expected).allSatisfy { abs($0 - $1) <= 3 },
                      "\(label) at (\(x), \(y)): \(actual) vs \(expected)", file: file, line: line)
    }

    func testTheIconDocumentHasBothAppearancesAndOnlyExistingAssets() throws {
        let document = desktop.appendingPathComponent("Resources/LCP.icon")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: document.appendingPathComponent("icon.json"))) as? [String: Any])
        let fills = try XCTUnwrap(json["fill-specializations"] as? [[String: Any]])
        XCTAssertTrue(fills.contains { $0["appearance"] == nil && ($0["value"] as? [String: Any])?["solid"] != nil }, "Flat light tile")
        XCTAssertTrue(fills.contains { $0["appearance"] as? String == "dark" && ($0["value"] as? [String: Any])?["solid"] != nil }, "Flat dark tile")
        let groups = try XCTUnwrap(json["groups"] as? [[String: Any]])
        var names: Set<String> = []
        var layerNames: [String] = []
        for group in groups {
            XCTAssertEqual((group["translucency"] as? [String: Any])?["enabled"] as? Bool, false)
            XCTAssertEqual((group["shadow"] as? [String: Any])?["kind"] as? String, "neutral")
            for layer in try XCTUnwrap(group["layers"] as? [[String: Any]]) {
                layerNames.append(try XCTUnwrap(layer["name"] as? String))
                let specializations = try XCTUnwrap(layer["image-name-specializations"] as? [[String: Any]], "\(layer["name"] ?? "")")
                XCTAssertTrue(specializations.contains { $0["appearance"] == nil })
                XCTAssertTrue(specializations.contains { $0["appearance"] as? String == "dark" })
                for entry in specializations { names.insert(try XCTUnwrap(entry["value"] as? String)) }
            }
        }
        XCTAssertEqual(layerNames, ["ribbon", "front", "back"], "Top to bottom: ribbon, front sheet, back sheet")
        XCTAssertEqual(names, ["ribbon.png", "front-light.png", "front-dark.png", "back-light.png", "back-dark.png"])
        for name in names {
            XCTAssertTrue(FileManager.default.fileExists(atPath: document.appendingPathComponent("Assets/\(name)").path), name)
        }
        let assets = try FileManager.default.contentsOfDirectory(atPath: document.appendingPathComponent("Assets").path)
        XCTAssertEqual(Set(assets.filter { !$0.hasPrefix(".") }), names, "No unreferenced assets")
    }

    func testTheClassicIconHasEverySizeAndTheExactColours() throws {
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
        // On the macOS grid an icon unit u (0–100) sits at 100 + 8.24 u pixels of 1024.
        func px(_ u: Double) -> Int { Int((100 + 8.24 * u).rounded()) }
        let large = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: iconset.appendingPathComponent("icon_512x512@2x.png"))))
        try assertColor(large, px(10), px(50), Self.icon.tile.light, "Tile")
        try assertColor(large, px(30), px(70), Self.icon.front.light, "Front sheet")
        try assertColor(large, px(73), px(45), Self.icon.back.light, "Back sheet")
        try assertColor(large, px(52), px(35), Self.icon.ribbon, "Ribbon")

        // The sidebar's dark mark: the same design on the navy tile.
        let mark = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: desktop.appendingPathComponent("Resources/LCPMark-Dark.png"))))
        func mpx(_ u: Double) -> Int { Int((Double(mark.pixelsWide) * (100 + 8.24 * u) / 1024).rounded()) }
        try assertColor(mark, mpx(10), mpx(50), Self.icon.tile.dark, "Dark tile")
        try assertColor(mark, mpx(30), mpx(70), Self.icon.front.dark, "Dark front sheet")
        try assertColor(mark, mpx(73), mpx(45), Self.icon.back.dark, "Dark back sheet")
    }
}
