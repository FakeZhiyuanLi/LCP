import AVFoundation
import XCTest
@testable import LCPClient
import LCPContextCore
@testable import LCPDesktop

/// A very quiet recording shows a non-blocking hint while recording and one more warning line
/// in the save sheet. Levels are synthetic; no microphone is opened.
@MainActor
final class QuietRecordingWarningTests: XCTestCase {
    private func pending(duration: TimeInterval = 3_000, peak: Float? = -20, average: Float?) -> PendingCapture {
        let session = CaptureSession(id: UUID(), academicClassID: nil,
                                     destination: CaptureDestination(name: "FICT 101", courseCode: "FICT 101", driveFolderID: nil),
                                     startedAt: Date(timeIntervalSince1970: 1_800_000_000), timeZoneIdentifier: "UTC")
        return PendingCapture(session: session, filename: "a.m4a", sizeBytes: 1, sha256: String(repeating: "a", count: 64),
                              audioURL: URL(fileURLWithPath: "/tmp/a.m4a"), duration: duration, peakLevelDBFS: peak,
                              averageLevelDBFS: average, finalizedAt: .now)
    }

    func testTheSaveSheetWarnsAboutAVeryQuietRecording() {
        XCTAssertEqual(CaptureConfirmationContent(pending: pending(average: -44), classes: []).warnings,
                       ["Very quiet recording; transcripts may be less accurate."])
        XCTAssertEqual(CaptureConfirmationContent(pending: pending(average: -30), classes: []).warnings, [])
        XCTAssertEqual(CaptureConfirmationContent(pending: pending(average: nil), classes: []).warnings, [],
                       "Recordings without a measured level (older records) get no quiet warning")
        // Almost no sound already says more; don't add a second line.
        XCTAssertEqual(CaptureConfirmationContent(pending: pending(peak: -62, average: -70), classes: []).warnings,
                       ["Almost no sound was detected."])
    }

    func testTheHintWording() {
        XCTAssertEqual(QuietRecordingNotice.hint, "Very quiet — move the Mac closer to the speaker or choose another microphone")
        XCTAssertEqual(QuietRecordingNotice.saveWarning, "Very quiet recording; transcripts may be less accurate.")
    }

    func testAQuietRecordingShowsTheHintKeepsRecordingAndFlagsTheSaveSheet() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-quiet-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let model = WorkspaceModel(arguments: ["--profile-root", root.appendingPathComponent("Library").path])
        model.canvasSyncInterval = .manual
        let configuration = CaptureConfiguration(stagingDirectory: root.appendingPathComponent("Incoming"),
            catalogURL: root.appendingPathComponent("classes.json"), leaseURL: root.appendingPathComponent("Capture/capture.lock"),
            legacyBundleURLs: [])
        model.captureConfiguration = configuration
        let course = ClassEnrollment(courseCode: "FICT 101", title: "Fictional Logic")
        model.mutate { $0.classes = [course] }
        let recorder = QuietSyntheticRecorder()
        model.initializeCapture {
            let engine = try AudioRecorder(ingestManager: IngestManager(stagingDirectory: configuration.stagingDirectory),
                dependencies: .init(hasMicrophoneUsageDescription: { true }, authorizationStatus: { .authorized },
                    requestAccess: { true }, makeRecorder: { url, _ in
                        try Data("Fictional quiet lecture".utf8).write(to: url)
                        return recorder
                    }))
            return CaptureCoordinator(engine: engine, configuration: configuration, compatibilityCheck: {})
        }
        let capture = try XCTUnwrap(model.capture)
        XCTAssertFalse(model.showsQuietRecordingHint(capture), "Never while idle")
        var clock: TimeInterval = 0
        capture.levelClock = { clock }
        model.selection = .classDetail(course.id)
        try await model.startLectureCapture(for: course.id, route: .classDefault)

        for step in 0..<1_500 {
            clock = Double(step) / 10
            recorder.sample = CaptureLevels(averageDBFS: step % 5 < 3 ? -44 : -60, peakDBFS: -32)
            capture.refreshLevels()
        }
        XCTAssertTrue(model.showsQuietRecordingHint(capture))
        XCTAssertEqual(capture.state, .recording)

        model.stopCapture()
        XCTAssertFalse(model.showsQuietRecordingHint(capture))
        let pending = try XCTUnwrap(model.captureConfirmation)
        XCTAssertTrue(CaptureConfirmationContent(pending: pending, classes: model.state.classes).warnings
            .contains(QuietRecordingNotice.saveWarning))
        capture.trashItem = { try FileManager.default.removeItem(at: $0) }
        _ = try capture.discardPendingCapture()
    }
}

private final class QuietSyntheticRecorder: MeteredAudioRecording {
    weak var delegate: (any AVAudioRecorderDelegate)?
    var currentTime: TimeInterval = 150
    var sample: CaptureLevels?
    func sampleAudioLevels() -> CaptureLevels? { sample }
    func prepareToRecord() -> Bool { true }
    func record() -> Bool { true }
    func stop() {}
    func deleteRecording() -> Bool { true }
}
