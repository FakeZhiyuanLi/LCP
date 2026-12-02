import AppKit
import SwiftUI
import XCTest
@testable import LCPDesktop

final class LCPSidebarMarkTests: XCTestCase {
    func testColorSchemeSelectsMatchingMark() {
        XCTAssertEqual(LCPSidebarMark.resourceName(for: .light), "LCPMark-Light")
        XCTAssertEqual(LCPSidebarMark.resourceName(for: .dark), "LCPMark-Dark")
    }

    func testLoadsTheMarkForEachSchemeFromTheBundle() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCPSidebarMarkTests-\(UUID().uuidString).bundle")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try png(width: 3).write(to: root.appendingPathComponent("LCPMark-Light.png"))
        try png(width: 5).write(to: root.appendingPathComponent("LCPMark-Dark.png"))
        let bundle = try XCTUnwrap(Bundle(url: root))

        XCTAssertEqual(LCPSidebarMark.image(for: .light, in: bundle)?.representations.first?.pixelsWide, 3)
        XCTAssertEqual(LCPSidebarMark.image(for: .dark, in: bundle)?.representations.first?.pixelsWide, 5)
    }

    func testMissingMarkYieldsNil() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCPSidebarMarkTests-\(UUID().uuidString).bundle")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let bundle = try XCTUnwrap(Bundle(url: root))
        XCTAssertNil(LCPSidebarMark.image(for: .dark, in: bundle))
    }

    private func png(width: Int) throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: width,
                                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }
}
