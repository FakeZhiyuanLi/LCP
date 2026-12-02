import AVFoundation
import XCTest
@testable import LCPClient

/// LCP Desktop and the standalone recorder share the capture lease and the pending-records
/// folder beside it. Each offers only the pending recordings it created. Synthetic audio only;
/// no microphone is opened.
@MainActor
final class PendingOwnershipTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-owner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private var configuration: CaptureConfiguration {
        CaptureConfiguration(stagingDirectory: root.appendingPathComponent("Incoming"),
                             catalogURL: root.appendingPathComponent("classes.json"),
                             leaseURL: root.appendingPathComponent("Capture/capture.lock"), legacyBundleURLs: [])
    }

    private func writeCatalog(_ codes: [String]) throws {
        let manifest = try LectureClassManifest(generatedAt: Date(), rootFolderID: "synthetic",
                                                classes: codes.map { try LectureClass(name: $0, driveFolderID: "folder-\($0.filter(\.isLetter))") })
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(manifest).write(to: configuration.catalogURL, options: .atomic)
    }

    private func coordinator(owner: String) throws -> CaptureCoordinator {
        let engine = try AudioRecorder(ingestManager: IngestManager(stagingDirectory: configuration.stagingDirectory), dependencies: .init(
            hasMicrophoneUsageDescription: { true }, authorizationStatus: { .authorized }, requestAccess: { true },
            makeRecorder: { url, _ in
                try Data("synthetic closed audio \(UUID())".utf8).write(to: url)
                return OwnershipFakeRecording()
            }))
        let coordinator = CaptureCoordinator(engine: engine, configuration: configuration, compatibilityCheck: {})
        coordinator.pendingOwner = owner
        coordinator.defersPublication = true
        return coordinator
    }

    func testEachAppOffersOnlyTheRecordingsItCreated() async throws {
        try writeCatalog(["FICT 46"])
        let recorder = try coordinator(owner: CaptureCoordinator.recorderOwner)
        try await recorder.start(destinationID: "FICT 46")
        recorder.stop()
        let pending = try XCTUnwrap(recorder.pendingDecision)
        recorder.releaseLeaseAsIfTheProcessExited()

        XCTAssertEqual(CaptureCoordinator.recoverablePendingCaptures(configuration: configuration, owner: CaptureCoordinator.recorderOwner), [pending])
        XCTAssertEqual(CaptureCoordinator.recoverablePendingCaptures(configuration: configuration, owner: CaptureCoordinator.desktopOwner), [],
                       "LCP Desktop never offers the recorder's recording")
        let desktop = try coordinator(owner: CaptureCoordinator.desktopOwner)
        XCTAssertThrowsError(try desktop.resumePendingCapture(pending)) { XCTAssertEqual($0 as? CaptureError, .noPendingRecording) }

        // Builds of LCP Desktop before 111 accept only version-1 records: the recorder writes version 2.
        let record = configuration.pendingRecordsDirectory.appendingPathComponent(pending.id.uuidString + ".json")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: record)) as? [String: Any])
        XCTAssertEqual(json["version"] as? Int, 2)
        XCTAssertEqual(json["owner"] as? String, CaptureCoordinator.recorderOwner)

        let relaunched = try coordinator(owner: CaptureCoordinator.recorderOwner)
        try relaunched.resumePendingCapture(pending)
        try relaunched.savePendingCapture()
        XCTAssertTrue(FileManager.default.fileExists(atPath: RecordingManifest.readyURL(for: pending.audioURL).path))
    }

    func testDesktopRecordsStayVersionOneAndOlderRecordsWithoutAnOwnerAreDesktops() async throws {
        try writeCatalog(["FICT 46"])
        let desktop = try coordinator(owner: CaptureCoordinator.desktopOwner)
        try await desktop.start(destinationID: "FICT 46")
        desktop.stop()
        let pending = try XCTUnwrap(desktop.pendingDecision)
        desktop.releaseLeaseAsIfTheProcessExited()
        let record = configuration.pendingRecordsDirectory.appendingPathComponent(pending.id.uuidString + ".json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: record)) as? [String: Any])
        XCTAssertEqual(json["version"] as? Int, 1, "Older Desktop builds can still recover their own recordings")
        XCTAssertEqual(CaptureCoordinator.recoverablePendingCaptures(configuration: configuration, owner: CaptureCoordinator.recorderOwner), [])
        XCTAssertEqual(CaptureCoordinator.recoverablePendingCaptures(configuration: configuration, owner: CaptureCoordinator.desktopOwner), [pending])

        // A record written before owners existed (builds 102–110 of LCP Desktop).
        json.removeValue(forKey: "owner")
        try JSONSerialization.data(withJSONObject: json).write(to: record)
        XCTAssertEqual(CaptureCoordinator.recoverablePendingCaptures(configuration: configuration, owner: CaptureCoordinator.desktopOwner), [pending])
        XCTAssertEqual(CaptureCoordinator.recoverablePendingCaptures(configuration: configuration, owner: CaptureCoordinator.recorderOwner), [])
    }

    func testTheRecorderSavesToAnotherValidatedDestinationOrDiscardsToTheTrash() async throws {
        try writeCatalog(["FICT 46", "FICT 52"])
        let recorder = try coordinator(owner: CaptureCoordinator.recorderOwner)
        try await recorder.start(destinationID: "FICT 46")
        recorder.stop()
        let pending = try XCTUnwrap(recorder.pendingDecision)
        let summary = PendingCaptureSummary(pending: pending, destinations: recorder.destinations)
        XCTAssertEqual(summary.destination, "FICT 46")
        XCTAssertEqual(summary.otherDestinations.map(\.courseCode), ["FICT 52"])
        XCTAssertTrue(recorder.needsDecisionBeforeQuit)
        XCTAssertThrowsError(try recorder.savePendingCapture(toDestinationID: "FICT 99", academicClassID: nil)) {
            XCTAssertEqual($0 as? CaptureError, .invalidDestination)
        }
        try recorder.savePendingCapture(toDestinationID: "FICT 52", academicClassID: nil)
        let saved = try XCTUnwrap(recorder.lastFinalized)
        XCTAssertTrue(saved.filename.hasPrefix("FICT-52") || saved.filename.hasPrefix("FICT 52"), saved.filename)
        XCTAssertFalse(recorder.needsDecisionBeforeQuit)

        try await recorder.start(destinationID: "FICT 46")
        recorder.stop()
        var trashed: [URL] = []
        recorder.trashItem = { trashed.append($0); try FileManager.default.removeItem(at: $0) }
        _ = try recorder.discardPendingCapture()
        XCTAssertEqual(trashed.count, 1)
        XCTAssertEqual(CaptureCoordinator.recoverablePendingCaptures(configuration: configuration, owner: CaptureCoordinator.recorderOwner), [])
    }

    func testWarningsAreSharedByBothApps() {
        let session = CaptureSession(id: UUID(), academicClassID: nil,
                                     destination: CaptureDestination(name: "FICT 46", courseCode: "FICT 46", driveFolderID: "folder"),
                                     startedAt: Date(timeIntervalSince1970: 1_800_000_000), timeZoneIdentifier: "UTC")
        func pending(_ duration: TimeInterval, peak: Float?, average: Float? = nil) -> PendingCapture {
            PendingCapture(session: session, filename: "a.m4a", sizeBytes: 1, sha256: String(repeating: "a", count: 64),
                           audioURL: URL(fileURLWithPath: "/tmp/a.m4a"), duration: duration, peakLevelDBFS: peak,
                           averageLevelDBFS: average, finalizedAt: Date())
        }
        XCTAssertEqual(pending(59, peak: -10).warnings, ["This recording is shorter than a minute."])
        XCTAssertEqual(pending(600, peak: -62).warnings, ["Almost no sound was detected."])
        XCTAssertEqual(pending(600, peak: -20, average: -44).warnings, ["Very quiet recording; transcripts may be less accurate."])
        XCTAssertEqual(pending(600, peak: -10, average: -30).warnings, [])
        let summary = PendingCaptureSummary(pending: pending(4_000, peak: -10), destinations: [])
        XCTAssertEqual(summary.lengthLabel, "1:06:40")
        XCTAssertEqual(summary.startedAt, session.startedAt)
    }
}

private final class OwnershipFakeRecording: MeteredAudioRecording {
    weak var delegate: (any AVAudioRecorderDelegate)?
    var currentTime: TimeInterval = 600
    func sampleAudioLevels() -> CaptureLevels? { CaptureLevels(averageDBFS: -24, peakDBFS: -9) }
    func prepareToRecord() -> Bool { true }
    func record() -> Bool { true }
    func stop() {}
    func deleteRecording() -> Bool { true }
}
