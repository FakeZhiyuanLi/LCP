import AVFoundation
import XCTest
@testable import LCPClient
import LCPContextCore
@testable import LCPDesktop

/// Every stop asks whether the recording goes to the right class, or was an accident,
/// before LCP publishes it. Nothing is saved or discarded without the user's decision.
@MainActor
final class CaptureConfirmationTests: XCTestCase {
    @MainActor private struct Harness {
        let root: URL
        let model: WorkspaceModel
        let configuration: CaptureConfiguration
        let logic: ClassEnrollment
        let poetry: ClassEnrollment
        var coordinator: CaptureCoordinator { model.capture! }
    }

    private var terminations = 0

    private func makeHarness(root existing: URL? = nil, initialize: Bool = true) throws -> Harness {
        let root = existing ?? FileManager.default.temporaryDirectory.appendingPathComponent("LCP-confirm-\(UUID())")
        if existing == nil { addTeardownBlock { try? FileManager.default.removeItem(at: root) } }
        let model = WorkspaceModel(arguments: ["--profile-root", root.appendingPathComponent("Library").path])
        model.canvasSyncInterval = .manual
        let configuration = CaptureConfiguration(stagingDirectory: root.appendingPathComponent("Incoming"),
            catalogURL: root.appendingPathComponent("classes.json"), leaseURL: root.appendingPathComponent("Capture/capture.lock"),
            legacyBundleURLs: [])
        model.captureConfiguration = configuration
        model.terminateApp = { [weak self] in self?.terminations += 1 }
        let logic: ClassEnrollment, poetry: ClassEnrollment
        if let existing = model.state.classes.first(where: { $0.courseCode == "FICT 101" }),
           let other = model.state.classes.first(where: { $0.courseCode == "FICT 202" }) {
            logic = existing; poetry = other
        } else {
            logic = ClassEnrollment(courseCode: "FICT 101", title: "Fictional Logic")
            poetry = ClassEnrollment(courseCode: "FICT 202", title: "Fictional Poetry")
            model.mutate { $0.classes = [logic, poetry] }
        }
        if initialize { model.initializeCapture { try Self.makeCoordinator(configuration) } }
        return Harness(root: root, model: model, configuration: configuration, logic: logic, poetry: poetry)
    }

    private static func makeCoordinator(_ configuration: CaptureConfiguration) throws -> CaptureCoordinator {
        let recorder = try AudioRecorder(ingestManager: IngestManager(stagingDirectory: configuration.stagingDirectory),
            dependencies: .init(hasMicrophoneUsageDescription: { true }, authorizationStatus: { .authorized },
                requestAccess: { true }, makeRecorder: { url, _ in
                    try Data("Fictional lecture audio".utf8).write(to: url)
                    return ConfirmationSyntheticRecorder()
                }))
        return CaptureCoordinator(engine: recorder, configuration: configuration, compatibilityCheck: {})
    }

    private func record(_ harness: Harness, for course: ClassEnrollment? = nil) async throws {
        let course = course ?? harness.logic
        harness.model.selection = .classDetail(course.id)
        try await harness.model.startLectureCapture(for: course.id, route: .classDefault)
    }

    // MARK: Stop paths

    func testEveryStopShowsTheConfirmationAndPublishesNothing() async throws {
        let harness = try makeHarness()
        try await record(harness)
        harness.model.stopCapture()
        let pending = try XCTUnwrap(harness.coordinator.pendingDecision)
        XCTAssertEqual(harness.model.captureConfirmation, pending)
        XCTAssertEqual(harness.coordinator.state, .awaitingDecision)
        XCTAssertTrue(harness.model.state.recordings.isEmpty, "Nothing is imported before the decision")
        XCTAssertFalse(FileManager.default.fileExists(atPath: RecordingManifest.readyURL(for: pending.audioURL).path))
        try harness.model.savePendingCapture()

        // A stop that reaches the coordinator directly (menu bar, notice bar, termination) asks too.
        try await record(harness)
        harness.coordinator.stop()
        XCTAssertEqual(harness.model.captureConfirmation, harness.coordinator.pendingDecision)
        XCTAssertNotNil(harness.model.captureConfirmation)
    }

    func testSaveIsTheDefaultActionAndImportsTheLecture() async throws {
        let harness = try makeHarness()
        try await record(harness)
        harness.model.stopCapture()
        let pending = try XCTUnwrap(harness.model.captureConfirmation)
        let content = CaptureConfirmationContent(pending: pending, classes: harness.model.state.classes)
        XCTAssertEqual(content.defaultAction, .save)
        XCTAssertEqual(content.cancelAction, .decideLater)
        XCTAssertEqual(content.saveTitle, "Save to FICT 101")

        try harness.model.savePendingCapture()
        XCTAssertNil(harness.model.captureConfirmation)
        XCTAssertNil(harness.coordinator.pendingDecision)
        XCTAssertEqual(harness.model.state.recordings.map(\.classID), [harness.logic.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: RecordingManifest.readyURL(for: pending.audioURL).path))
    }

    func testEscapeKeepsTheRecordingPendingAndTheBannerReopensIt() async throws {
        let harness = try makeHarness()
        try await record(harness)
        harness.model.stopCapture()
        let pending = try XCTUnwrap(harness.model.captureConfirmation)

        harness.model.deferCaptureConfirmation()
        XCTAssertNil(harness.model.captureConfirmation)
        XCTAssertEqual(harness.coordinator.pendingDecision, pending)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.audioURL.path))
        XCTAssertEqual(harness.model.pendingCaptureBanner, "1 recording to confirm")

        harness.model.reviewPendingCaptures()
        XCTAssertEqual(harness.model.captureConfirmation, pending)
    }

    func testDiscardNeedsASecondConfirmationAndMovesTheAudioToTheTrash() async throws {
        let harness = try makeHarness()
        let trash = harness.root.appendingPathComponent("Trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        harness.coordinator.trashItem = { try FileManager.default.moveItem(at: $0, to: trash.appendingPathComponent($0.lastPathComponent)) }
        try await record(harness)
        harness.model.stopCapture()
        let pending = try XCTUnwrap(harness.model.captureConfirmation)

        harness.model.confirmDiscardPendingCapture()
        XCTAssertEqual(harness.coordinator.pendingDecision, pending, "Discard without its second confirmation does nothing")
        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.audioURL.path))

        harness.model.requestDiscardPendingCapture()
        XCTAssertTrue(harness.model.captureDiscardConfirmationShown)
        harness.model.confirmDiscardPendingCapture()
        XCTAssertNil(harness.coordinator.pendingDecision)
        XCTAssertNil(harness.model.captureConfirmation)
        XCTAssertFalse(harness.model.captureDiscardConfirmationShown)
        XCTAssertTrue(FileManager.default.fileExists(atPath: trash.appendingPathComponent(pending.filename).path))
        XCTAssertEqual(harness.model.notice, "Moved to Trash: \(pending.filename)")
        XCTAssertTrue(harness.model.state.recordings.isEmpty)
    }

    func testSaveToAnotherClassMovesTheRecordingThere() async throws {
        let harness = try makeHarness()
        try await record(harness)
        harness.model.stopCapture()
        let pending = try XCTUnwrap(harness.model.captureConfirmation)

        try harness.model.savePendingCapture(toClass: harness.poetry.id)
        XCTAssertNil(harness.model.captureConfirmation)
        let recording = try XCTUnwrap(harness.model.state.recordings.first)
        XCTAssertEqual(recording.classID, harness.poetry.id)
        XCTAssertTrue(recording.localAudioPath?.contains(harness.poetry.id.uuidString) == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.audioURL.path))
    }

    // MARK: Warnings

    func testShortAndQuietRecordingsAreFlagged() {
        let session = CaptureSession(id: UUID(), academicClassID: nil,
                                     destination: CaptureDestination(name: "FICT 101", courseCode: "FICT 101", driveFolderID: nil),
                                     startedAt: Date(timeIntervalSince1970: 1_800_000_000), timeZoneIdentifier: "UTC")
        func pending(_ duration: TimeInterval, peak: Float?) -> PendingCapture {
            PendingCapture(session: session, filename: "a.m4a", sizeBytes: 1, sha256: String(repeating: "a", count: 64),
                           audioURL: URL(fileURLWithPath: "/tmp/a.m4a"), duration: duration, peakLevelDBFS: peak, finalizedAt: .now)
        }
        XCTAssertEqual(CaptureConfirmationContent(pending: pending(59, peak: -10), classes: []).warnings,
                       ["This recording is shorter than a minute."])
        XCTAssertEqual(CaptureConfirmationContent(pending: pending(60, peak: -10), classes: []).warnings, [])
        XCTAssertEqual(CaptureConfirmationContent(pending: pending(600, peak: -62), classes: []).warnings,
                       ["Almost no sound was detected."])
        XCTAssertEqual(CaptureConfirmationContent(pending: pending(600, peak: nil), classes: []).warnings, [])
        let content = CaptureConfirmationContent(pending: pending(754, peak: -10), classes: [])
        XCTAssertEqual(content.destination, "On this Mac")
        XCTAssertEqual(content.durationLabel, "12:34")
        let synced = PendingCapture(session: CaptureSession(id: UUID(), academicClassID: nil,
            destination: CaptureDestination(name: "Fictional Inbox", courseCode: "FICT 101", driveFolderID: "folder"),
            startedAt: .now, timeZoneIdentifier: "UTC"), filename: "b.m4a", sizeBytes: 1, sha256: "", audioURL: URL(fileURLWithPath: "/tmp/b.m4a"),
            duration: 4_000, peakLevelDBFS: nil, finalizedAt: .now)
        XCTAssertEqual(CaptureConfirmationContent(pending: synced, classes: []).destination, "Fictional Inbox (synced inbox)")
        XCTAssertEqual(CaptureConfirmationContent(pending: synced, classes: []).durationLabel, "1:06:40")
    }

    // MARK: Guards

    func testRecordIsDisabledAndUpdatesWaitWhileADecisionIsPending() async throws {
        let harness = try makeHarness()
        XCTAssertFalse(harness.model.holdsCaptureLease)
        try await record(harness)
        harness.model.stopCapture()
        for course in [harness.logic, harness.poetry] {
            let control = ClassRecordControl(model: harness.model, enrollment: course)
            XCTAssertEqual(control.phase, .awaitingDecision)
            XCTAssertFalse(control.canRecord)
            XCTAssertEqual(control.issue, "Confirm the last recording first")
        }
        XCTAssertTrue(harness.model.holdsCaptureLease, "The update guard treats a pending decision as busy")
        do {
            try await harness.model.startLectureCapture(for: harness.poetry.id, route: .classDefault)
            XCTFail("A new recording started before the last one was confirmed")
        } catch {}
        try harness.model.savePendingCapture()
        XCTAssertFalse(harness.model.holdsCaptureLease)
        XCTAssertTrue(ClassRecordControl(model: harness.model, enrollment: harness.poetry).canRecord)
    }

    // MARK: Recovery and quitting

    func testPendingRecordingsAreRecoveredAndOfferedAtLaunch() async throws {
        let first = try makeHarness()
        try await record(first)
        first.model.stopCapture()
        let pending = try XCTUnwrap(first.model.captureConfirmation)
        first.coordinator.releaseLeaseAsIfTheProcessExited()

        let relaunched = try makeHarness(root: first.root, initialize: false)
        relaunched.model.recoverPendingCaptures { try Self.makeCoordinator(relaunched.configuration) }
        XCTAssertEqual(relaunched.model.captureConfirmation, pending)
        XCTAssertEqual(relaunched.model.capture?.pendingDecision, pending)
        try relaunched.model.savePendingCapture()
        XCTAssertEqual(relaunched.model.state.recordings.map(\.id), [pending.id])
        XCTAssertEqual(CaptureCoordinator.recoverablePendingCaptures(configuration: relaunched.configuration), [])
    }

    func testQuittingWhileRecordingStopsAndAsksBeforeQuitting() async throws {
        let harness = try makeHarness()
        XCTAssertFalse(harness.model.interceptQuitForPendingRecording(), "Nothing to confirm: quit proceeds")
        try await record(harness)
        XCTAssertTrue(harness.model.interceptQuitForPendingRecording())
        XCTAssertNotNil(harness.model.captureConfirmation)
        XCTAssertTrue(harness.model.quitAfterCaptureDecision)
        XCTAssertEqual(terminations, 0)
        try harness.model.savePendingCapture()
        XCTAssertEqual(terminations, 1, "Quit continues once the user has decided")
    }

    func testQuittingWithAPendingDecisionAsksAndCanLeaveItForLater() async throws {
        let harness = try makeHarness()
        try await record(harness)
        harness.model.stopCapture()
        let pending = try XCTUnwrap(harness.model.captureConfirmation)
        harness.model.deferCaptureConfirmation()

        XCTAssertTrue(harness.model.interceptQuitForPendingRecording())
        XCTAssertEqual(harness.model.captureConfirmation, pending)
        XCTAssertEqual(terminations, 0)
        harness.model.quitAndDecideLater()
        XCTAssertEqual(terminations, 1)
        XCTAssertFalse(harness.model.interceptQuitForPendingRecording(), "The user chose to quit; the second request proceeds")
        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.audioURL.path))
        XCTAssertEqual(CaptureCoordinator.recoverablePendingCaptures(configuration: harness.configuration), [pending])
    }
}

private final class ConfirmationSyntheticRecorder: AudioRecording {
    weak var delegate: (any AVAudioRecorderDelegate)?
    var currentTime: TimeInterval { 1 }
    func prepareToRecord() -> Bool { true }
    func record() -> Bool { true }
    func stop() {}
    func deleteRecording() -> Bool { true }
}
