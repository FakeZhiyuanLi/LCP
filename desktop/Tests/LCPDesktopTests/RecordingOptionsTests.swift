import AVFoundation
import XCTest
@testable import LCPClient
import LCPContextCore
@testable import LCPDesktop

/// "More Recording Options…" opens a sheet over the current page. The sheet holds everything
/// the former Capture page held; the Capture page is gone.
@MainActor
final class RecordingOptionsTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }

    private func makeModel(capture: Bool = false) throws -> (WorkspaceModel, ClassEnrollment, ClassEnrollment) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-options-\(UUID())")
        roots.append(root)
        let model = WorkspaceModel(arguments: ["--profile-root", root.appendingPathComponent("Library").path])
        model.canvasSyncInterval = .manual
        let logic = ClassEnrollment(courseCode: "FICT 101", title: "Fictional Logic")
        let poetry = ClassEnrollment(courseCode: "FICT 202", title: "Fictional Poetry")
        model.mutate { $0.classes = [logic, poetry] }
        if capture {
            let configuration = CaptureConfiguration(stagingDirectory: root.appendingPathComponent("Incoming"),
                catalogURL: root.appendingPathComponent("classes.json"), leaseURL: root.appendingPathComponent("Capture/capture.lock"),
                legacyBundleURLs: [])
            model.captureConfiguration = configuration
            model.initializeCapture {
                let recorder = try AudioRecorder(ingestManager: IngestManager(stagingDirectory: configuration.stagingDirectory),
                    dependencies: .init(hasMicrophoneUsageDescription: { true }, authorizationStatus: { .authorized },
                        requestAccess: { true }, makeRecorder: { url, _ in
                            try Data("Fictional lecture".utf8).write(to: url)
                            return OptionsSyntheticRecorder()
                        }))
                return CaptureCoordinator(engine: recorder, configuration: configuration, compatibilityCheck: {})
            }
        }
        return (model, logic, poetry)
    }

    // MARK: Presenting

    func testMoreRecordingOptionsPresentsTheSheetAndKeepsThePage() throws {
        let (model, logic, poetry) = try makeModel()
        model.selection = .classDetail(poetry.id)
        model.selectedClassSection = .materials
        // The popover passes the class chosen there.
        model.showRecordingOptions(classID: logic.id)
        XCTAssertEqual(model.recordingOptions?.classID, logic.id)
        XCTAssertEqual(model.captureClassID, logic.id)
        XCTAssertEqual(model.selection, .classDetail(poetry.id), "The page behind the sheet doesn't change")
        XCTAssertEqual(model.selectedClassSection, .materials)
    }

    func testFormerCaptureEntryPointsOpenTheSheet() throws {
        let (model, logic, _) = try makeModel()
        XCTAssertEqual(WorkspaceViewMenuItem.allCases.map(\.title), ["Home", "Chat", "Planner", "Connections", "Recording Options…"])
        XCTAssertEqual(DesktopMenuBarView.recordingOptionsTitle, "Recording Options…")
        // View → Recording Options…, the menu bar extra and "View active capture" call this
        // without a class: the class on screen is the default.
        model.selection = .classDetail(logic.id)
        model.showRecordingOptions()
        XCTAssertEqual(model.recordingOptions?.classID, logic.id)
        XCTAssertEqual(model.selection, .classDetail(logic.id))
        model.closeRecordingOptions()
        model.selection = .home
        model.showRecordingOptions()
        XCTAssertNotNil(model.recordingOptions)
        XCTAssertEqual(model.selection, .home)
    }

    func testASavedCaptureRouteOpensHomeWithoutASheet() throws {
        let saved = try JSONDecoder().decode(SavedWorkspaceRoute.self, from: Data(#"{"capture":{}}"#.utf8))
        XCTAssertEqual(saved.route, .home)
        XCTAssertNil(saved.focus)

        let (seeded, _, _) = try makeModel()
        let context = seeded.rootURL.appendingPathComponent("window-context.json")
        try Data(#"{"capture":{}}"#.utf8).write(to: context)
        let reopened = WorkspaceModel(arguments: ["--profile-root", seeded.rootURL.path])
        XCTAssertEqual(reopened.selection, .home)
        XCTAssertNil(reopened.recordingOptions)
    }

    // MARK: Closing and starting

    func testDoneAndEscapeStartNothing() throws {
        let (model, logic, _) = try makeModel(capture: true)
        model.showRecordingOptions(classID: logic.id)
        model.closeRecordingOptions()
        XCTAssertNil(model.recordingOptions)
        XCTAssertNil(model.capture?.activeSession)
        XCTAssertNotEqual(model.capture?.state, .recording)
        XCTAssertTrue(model.state.recordings.isEmpty)
    }

    func testStartClosesTheSheetAndRecords() async throws {
        let (model, logic, _) = try makeModel(capture: true)
        let capture = try XCTUnwrap(model.capture)
        model.showRecordingOptions(classID: logic.id)
        // The sheet's Start Recording: the Capture page's controls, on this Mac, closing on success.
        ClassCaptureStatus(model: model, capture: capture, enrollment: logic, allowsDestinationSelection: true, destinationID: nil)
            .start(onStarted: { model.recordingOptionsStarted() })
        try await waitFor("recording") { capture.state == .recording }
        XCTAssertNil(model.recordingOptions)
        XCTAssertEqual(capture.activeSession?.academicClassID, logic.id)
        XCTAssertNil(capture.activeSession?.destination.driveFolderID)
    }

    func testStoppingFromTheSheetLeadsIntoTheConfirmation() async throws {
        let (model, logic, _) = try makeModel(capture: true)
        model.selection = .classDetail(logic.id)
        try await model.startLectureCapture(for: logic.id, route: .local)
        // Reopened while recording: the sheet shows the timer, meter and Stop and Finalize.
        model.showRecordingOptions()
        XCTAssertEqual(model.recordingOptions?.classID, logic.id)
        model.stopCapture()
        let pending = try XCTUnwrap(model.capture?.pendingDecision)
        // The options sheet closes first; the confirmation waits for it to finish closing.
        XCTAssertNil(model.recordingOptions)
        XCTAssertNil(model.captureConfirmation)
        model.recordingOptionsDismissed()
        XCTAssertEqual(model.captureConfirmation, pending)
        try model.savePendingCapture()
        XCTAssertEqual(model.state.recordings.map(\.classID), [logic.id])
    }

    // MARK: Controls

    func testTheSheetHoldsEveryControlOfTheFormerCapturePage() {
        let former = RecordingOptionsContent.formerCapturePageControls
        XCTAssertEqual(former.count, Set(former).count)
        for control in former {
            XCTAssertNotNil(RecordingOptionsContent.place(of: control), control)
        }
        XCTAssertEqual(RecordingOptionsContent.place(of: "Start Recording"), "Primary action")
        XCTAssertEqual(RecordingOptionsContent.place(of: "Test microphone"), "Microphone")
        XCTAssertEqual(RecordingOptionsContent.place(of: "Save Mapping"), "Destination")
    }

    private func waitFor(_ label: String, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        _ = try XCTUnwrap(condition() ? true : nil, label, file: file, line: line)
    }
}

private final class OptionsSyntheticRecorder: AudioRecording {
    weak var delegate: (any AVAudioRecorderDelegate)?
    var currentTime: TimeInterval { 1 }
    func prepareToRecord() -> Bool { true }
    func record() -> Bool { true }
    func stop() {}
    func deleteRecording() -> Bool { true }
}
