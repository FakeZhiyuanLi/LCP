import SwiftUI
import XCTest
@testable import LCPDesktop

/// Build 126: disclosures toggle from their whole label row, with a button's accessibility.
@MainActor
final class RowToggleDisclosureTests: XCTestCase {
    func testTheRowToggleFlipsTheBinding() {
        var expanded = false
        let binding = Binding(get: { expanded }, set: { expanded = $0 })
        RowToggleDisclosureStyle.toggle(binding)
        XCTAssertTrue(expanded)
        RowToggleDisclosureStyle.toggle(binding)
        XCTAssertFalse(expanded)
    }

    func testVoiceOverHearsExpandedOrCollapsed() {
        XCTAssertEqual(RowToggleDisclosureStyle.accessibilityValue(expanded: true), "Expanded")
        XCTAssertEqual(RowToggleDisclosureStyle.accessibilityValue(expanded: false), "Collapsed")
    }

    /// Every disclosure in the app uses the shared style: it is set on each window's root, and no
    /// label keeps a toggle of its own that would toggle twice.
    func testEveryWindowUsesTheRowToggleStyle() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/LCPDesktop")
        let app = try String(contentsOf: sources.appendingPathComponent("LCPDesktopApp.swift"), encoding: .utf8)
        XCTAssertGreaterThanOrEqual(app.components(separatedBy: ".disclosureGroupStyle(.rowToggle)").count - 1, 3,
                                    "Main window, Settings and scoped workspace windows")
        let capture = try String(contentsOf: sources.appendingPathComponent("CaptureViews.swift"), encoding: .utf8)
        XCTAssertFalse(capture.contains(".onTapGesture { showsOptions.toggle() }"), "The style toggles the row; a second toggle would cancel it")
    }
}
