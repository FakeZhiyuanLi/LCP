import AVFoundation
import XCTest
@testable import LCPClient

/// The "Very quiet" hint uses only the level-meter samples the recorder already takes
/// (one every 0.1 s). All levels here are synthetic; no microphone is opened.
final class QuietRecordingTests: XCTestCase {
    /// Speech-like meter readings: syllables at `speech` dBFS with pauses 15 dB lower.
    private func feed(_ detector: inout QuietRecordingDetector, speech: Float, from start: TimeInterval, seconds: TimeInterval) {
        var t = start
        while t < start + seconds - 1e-9 {
            let syllable = t.truncatingRemainder(dividingBy: 0.5) < 0.3
            detector.add(averageDBFS: syllable ? speech : speech - 15, at: t)
            t += 0.1
        }
    }

    func testANormalLectureNeverWarns() {
        var detector = QuietRecordingDetector()
        feed(&detector, speech: -26, from: 0, seconds: 600)
        XCTAssertFalse(detector.isQuiet)
        XCTAssertFalse(detector.recordingWasQuiet)
        XCTAssertEqual(try XCTUnwrap(detector.recordingAverageDBFS), -28, accuracy: 1.5)
    }

    func testAQuietLectureWarnsOnlyAfterASustainedStretch() {
        var detector = QuietRecordingDetector()
        // A distant lecturer, like the −42 dBFS lecture that transcribed poorly.
        feed(&detector, speech: -41, from: 0, seconds: 110)
        XCTAssertFalse(detector.isQuiet, "Not before two minutes of audio")
        feed(&detector, speech: -41, from: 110, seconds: 20)
        XCTAssertTrue(detector.isQuiet)
        feed(&detector, speech: -41, from: 130, seconds: 300)
        XCTAssertTrue(detector.recordingWasQuiet)
        XCTAssertLessThan(try XCTUnwrap(detector.recordingAverageDBFS), QuietRecordingDetector.quietDBFS)
    }

    func testABriefLullDoesNotWarnAndTheHintClearsWhenSpeechReturns() {
        var detector = QuietRecordingDetector()
        feed(&detector, speech: -26, from: 0, seconds: 300)
        // 40 s of near-quiet (a pause, students working) inside a normal lecture.
        feed(&detector, speech: -55, from: 300, seconds: 40)
        XCTAssertFalse(detector.isQuiet)
        // A long quiet stretch shows the hint …
        feed(&detector, speech: -48, from: 340, seconds: 180)
        XCTAssertTrue(detector.isQuiet)
        // … and it clears once the speaker is clearly audible again.
        feed(&detector, speech: -26, from: 520, seconds: 60)
        XCTAssertFalse(detector.isQuiet)
    }

    func testNoReadingsMeansNoVerdict() {
        var detector = QuietRecordingDetector()
        feed(&detector, speech: -45, from: 0, seconds: 60)
        XCTAssertFalse(detector.isQuiet)
        XCTAssertNil(detector.recordingAverageDBFS, "A recording under two minutes is not judged")
        XCTAssertFalse(detector.recordingWasQuiet)
    }

    func testPendingCaptureCarriesTheQuietFlagAndOlderRecordsStillDecode() throws {
        let session = CaptureSession(id: UUID(), academicClassID: nil,
                                     destination: CaptureDestination(name: "FICT 101", courseCode: "FICT 101", driveFolderID: nil),
                                     startedAt: Date(timeIntervalSince1970: 1_795_132_800), timeZoneIdentifier: "UTC")
        let quiet = PendingCapture(session: session, filename: "a.m4a", sizeBytes: 1, sha256: String(repeating: "0", count: 64),
                                   audioURL: URL(fileURLWithPath: "/tmp/a.m4a"), duration: 600, peakLevelDBFS: -20,
                                   averageLevelDBFS: -44, finalizedAt: Date(timeIntervalSince1970: 1_795_133_400))
        XCTAssertTrue(quiet.isVeryQuiet)
        let decoded = try JSONDecoder().decode(PendingCapture.self, from: JSONEncoder().encode(quiet))
        XCTAssertEqual(decoded, quiet)

        var older = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(quiet)) as? [String: Any])
        older.removeValue(forKey: "averageLevelDBFS")
        let legacy = try JSONDecoder().decode(PendingCapture.self, from: JSONSerialization.data(withJSONObject: older))
        XCTAssertNil(legacy.averageLevelDBFS)
        XCTAssertFalse(legacy.isVeryQuiet)
    }

    @MainActor
    func testCoordinatorShowsTheHintWithoutStoppingAndCarriesItIntoThePendingRecording() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-quiet-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = CaptureConfiguration(stagingDirectory: root.appendingPathComponent("capture"),
            catalogURL: root.appendingPathComponent("classes.json"), leaseURL: root.appendingPathComponent("Capture/capture.lock"),
            legacyBundleURLs: [])
        let manifest = try LectureClassManifest(generatedAt: Date(), rootFolderID: "synthetic",
                                                classes: [LectureClass(name: "FICT 101", driveFolderID: "folder")])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(manifest).write(to: configuration.catalogURL)
        let recording = QuietFakeRecording()
        let engine = try AudioRecorder(ingestManager: IngestManager(stagingDirectory: configuration.stagingDirectory), dependencies: .init(
            hasMicrophoneUsageDescription: { true }, authorizationStatus: { .authorized }, requestAccess: { true },
            makeRecorder: { url, _ in
                try Data("synthetic quiet audio".utf8).write(to: url)
                return recording
            }))
        let coordinator = CaptureCoordinator(engine: engine, configuration: configuration, compatibilityCheck: {})
        var clock: TimeInterval = 0
        coordinator.levelClock = { clock }
        coordinator.defersPublication = true
        try await coordinator.start(destinationID: "FICT 101")

        for step in 0..<1_500 {
            clock = Double(step) / 10
            recording.sample = CaptureLevels(averageDBFS: step % 5 < 3 ? -43 : -58, peakDBFS: -30)
            coordinator.refreshLevels()
        }
        XCTAssertTrue(coordinator.quietWarning)
        XCTAssertEqual(coordinator.state, .recording, "The hint never interrupts the recording")
        XCTAssertFalse(recording.stopped)

        coordinator.stop()
        XCTAssertFalse(coordinator.quietWarning)
        let pending = try XCTUnwrap(coordinator.pendingDecision)
        XCTAssertTrue(pending.isVeryQuiet)
        XCTAssertEqual(CaptureCoordinator.recoverablePendingCaptures(configuration: configuration).first?.isVeryQuiet, true)
        coordinator.trashItem = { try FileManager.default.removeItem(at: $0) }
        _ = try coordinator.discardPendingCapture()
    }
}

private final class QuietFakeRecording: MeteredAudioRecording {
    weak var delegate: (any AVAudioRecorderDelegate)?
    var currentTime: TimeInterval = 150
    var sample: CaptureLevels?
    var stopped = false
    func sampleAudioLevels() -> CaptureLevels? { sample }
    func prepareToRecord() -> Bool { true }
    func record() -> Bool { true }
    func stop() { stopped = true }
    func deleteRecording() -> Bool { true }
}
