import AppKit
import SwiftUI
import XCTest
import LCPClient
import LCPContextCore
@testable import LCPDesktop

/// Build 128 fix: the toolbar's Record control opens its popover on the first click, with capture
/// set up lazily by that click and never at launch. Fictional, temporary capture folders only.
@MainActor
final class ToolbarRecordFirstClickTests: XCTestCase {
    private var roots: [URL] = []
    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }

    private func model() -> WorkspaceModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-record-\(UUID())")
        roots.append(root)
        let model = WorkspaceModel(arguments: ["--profile-root", root.appendingPathComponent("Library").path])
        model.canvasSyncInterval = .manual
        let synthetic = root.appendingPathComponent("Synthetic Lectures", isDirectory: true)
        model.captureConfiguration = CaptureConfiguration(stagingDirectory: synthetic.appendingPathComponent("Incoming", isDirectory: true),
                                                          catalogURL: synthetic.appendingPathComponent("classes.json"),
                                                          leaseURL: synthetic.appendingPathComponent("capture.lock"), legacyBundleURLs: [])
        return model
    }

    private func nextTurn() async { await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } } }

    func testLaunchDoesNotSetUpCapture() {
        let model = model()
        XCTAssertNil(model.capture, "Opening LCP never sets up the recorder")
        XCTAssertFalse(model.captureIsRecording)
    }

    func testTheFirstClickOpensThePopoverAndTheSecondClosesIt() async {
        let model = model()
        var shows = false
        let binding = Binding(get: { shows }, set: { shows = $0 })
        ToolbarRecordAction.activate(model, showsPopover: binding)
        XCTAssertNotNil(model.capture, "Set up by the first click")
        await nextTurn()
        XCTAssertTrue(shows, "Presented after the label settles, on the first click")
        ToolbarRecordAction.activate(model, showsPopover: binding)
        XCTAssertFalse(shows, "A second click closes it")
        ToolbarRecordAction.activate(model, showsPopover: binding)
        XCTAssertTrue(shows)
    }

    func testAPendingDecisionIsActivatedInsteadOfThePopover() async {
        let model = model()
        model.initializeCapture()
        model.previewToolbarPhase = .pendingDecision
        var shows = false
        ToolbarRecordAction.activate(model, showsPopover: Binding(get: { shows }, set: { shows = $0 }))
        await nextTurn()
        XCTAssertFalse(shows, "The decision, not the popover")
        XCTAssertEqual(ToolbarRecordAction.help(ToolbarRecordState(model: model)), "A stopped recording is waiting for you to save or discard it.")
    }

    /// The control is one button whose identity doesn't depend on capture, so the popover keeps its anchor.
    func testTheButtonDoesNotSwapViewsWhenCaptureIsSetUp() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/LCPDesktop/WorkspacePages.swift"), encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "struct ToolbarRecordButton: View {"))
        let body = String(source[start.upperBound...].prefix(1200))
        XCTAssertFalse(body.contains("if let capture = model.capture {\n                ToolbarRecordLabel"))
        XCTAssertTrue(body.contains("ToolbarRecordAction.activate(model, showsPopover: $showsPopover)"))
        XCTAssertEqual(body.components(separatedBy: "Button {").count - 1, 1, "One button")
    }
}
