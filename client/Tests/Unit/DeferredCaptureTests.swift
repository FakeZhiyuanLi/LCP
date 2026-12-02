import AVFoundation
import XCTest
@testable import LCPClient

/// Opt-in deferred publication: stopping closes the audio, but no ready marker is
/// written and the capture lease stays held until the host saves or discards it.
final class DeferredCaptureTests: XCTestCase {
    // MARK: Default path

    @MainActor
    func testDefaultStopStillPublishesImmediately() async throws {
        let fixture = try makeFixture()
        try await fixture.coordinator.start(destinationID: "ICS 46")
        fixture.coordinator.stop()
        let finalized = try XCTUnwrap(fixture.coordinator.lastFinalized)
        XCTAssertTrue(FileManager.default.fileExists(atPath: finalized.readyURL.path))
        XCTAssertNil(fixture.coordinator.pendingDecision)
        XCTAssertEqual(fixture.coordinator.state, .idle)
        XCTAssertNil(fixture.coordinator.activeSession)
        XCTAssertEqual(try pendingRecords(fixture), [])
    }

    // MARK: Deferred stop

    @MainActor
    func testDeferredStopWritesNoMarkerAndHoldsTheLease() async throws {
        let fixture = try makeFixture()
        fixture.coordinator.defersPublication = true
        let classID = UUID()
        try await fixture.coordinator.start(destinationID: "ICS 46", academicClassID: classID)
        fixture.coordinator.stop()

        let pending = try XCTUnwrap(fixture.coordinator.pendingDecision)
        XCTAssertEqual(fixture.coordinator.state, .awaitingDecision)
        XCTAssertNil(fixture.coordinator.lastFinalized)
        XCTAssertEqual(pending.session.academicClassID, classID)
        XCTAssertEqual(pending.session.destination.courseCode, "ICS 46")
        XCTAssertEqual(pending.sizeBytes, UInt64(Data("synthetic closed audio".utf8).count))
        XCTAssertEqual(pending.sha256.count, 64)
        XCTAssertEqual(pending.duration, 4)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.audioURL.path))
        XCTAssertEqual(try markers(in: fixture.configuration.stagingDirectory), [])
        XCTAssertEqual(try pendingRecords(fixture).count, 1)

        let peer = try makeFixture(root: fixture.root, folder: "peer")
        await assertThrows(.captureInUse) { try await peer.coordinator.start(destinationID: "ICS 46") }
        await assertThrows(.captureInUse) { try await fixture.coordinator.start(destinationID: "ICS 46") }
    }

    @MainActor
    func testSaveWritesExactlyOneValidMarkerAndReleasesTheLease() async throws {
        let fixture = try makeFixture()
        fixture.coordinator.defersPublication = true
        try await fixture.coordinator.start(destinationID: "ICS 46")
        fixture.coordinator.stop()
        let pending = try XCTUnwrap(fixture.coordinator.pendingDecision)

        try fixture.coordinator.savePendingCapture()
        let finalized = try XCTUnwrap(fixture.coordinator.lastFinalized)
        XCTAssertEqual(finalized.id, pending.id)
        XCTAssertEqual(finalized.audioURL, pending.audioURL)
        XCTAssertEqual(try markers(in: fixture.configuration.stagingDirectory), [finalized.readyURL.lastPathComponent])
        let marker = try JSONDecoder().decode(RecordingManifest.self, from: Data(contentsOf: finalized.readyURL))
        XCTAssertEqual(marker, RecordingManifest(version: 1, filename: pending.filename, sizeBytes: pending.sizeBytes, sha256: pending.sha256))
        XCTAssertNil(fixture.coordinator.pendingDecision)
        XCTAssertNil(fixture.coordinator.activeSession)
        XCTAssertEqual(fixture.coordinator.state, .idle)
        XCTAssertEqual(try pendingRecords(fixture), [])

        let peer = try makeFixture(root: fixture.root, folder: "peer")
        try await peer.coordinator.start(destinationID: "ICS 46")
        peer.coordinator.stop()
    }

    // MARK: Save to another class

    @MainActor
    func testSaveToAnotherSyncedClassMovesTheFileAndMarksOnlyTheNewDestination() async throws {
        let fixture = try makeFixture(codes: ["ICS 46", "ICS 51"])
        fixture.coordinator.defersPublication = true
        try await fixture.coordinator.start(destinationID: "ICS 46", academicClassID: UUID())
        fixture.coordinator.stop()
        let pending = try XCTUnwrap(fixture.coordinator.pendingDecision)
        let otherClass = UUID()

        try fixture.coordinator.savePendingCapture(toDestinationID: "ICS 51", academicClassID: otherClass, expectedDriveFolderID: "folder")
        let finalized = try XCTUnwrap(fixture.coordinator.lastFinalized)
        XCTAssertEqual(finalized.session.academicClassID, otherClass)
        XCTAssertEqual(finalized.session.destination.courseCode, "ICS 51")
        XCTAssertEqual(finalized.session.startedAt, pending.session.startedAt)
        XCTAssertTrue(finalized.filename.hasPrefix("ICS 51_"), finalized.filename)
        XCTAssertEqual(finalized.sha256, pending.sha256)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.audioURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: finalized.audioURL.path))
        XCTAssertEqual(try markers(in: fixture.configuration.stagingDirectory), [finalized.readyURL.lastPathComponent])
        XCTAssertEqual(try pendingRecords(fixture), [])
        XCTAssertEqual(fixture.coordinator.state, .idle)
    }

    @MainActor
    func testSaveToAnotherLocalClassMovesIntoThatClassFolder() async throws {
        let fixture = try makeFixture()
        fixture.coordinator.defersPublication = true
        let recordings = fixture.root.appendingPathComponent("Library/Recordings")
        try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
        try await fixture.coordinator.startLocal(academicClassID: UUID(), className: "Logic", recordingsDirectory: recordings)
        fixture.coordinator.stop()
        let pending = try XCTUnwrap(fixture.coordinator.pendingDecision)
        let poetry = UUID()

        try fixture.coordinator.savePendingCaptureLocally(academicClassID: poetry, className: "Poetry", recordingsDirectory: recordings)
        let finalized = try XCTUnwrap(fixture.coordinator.lastFinalized)
        XCTAssertEqual(finalized.audioURL.deletingLastPathComponent().lastPathComponent, poetry.uuidString)
        XCTAssertTrue(finalized.filename.hasPrefix("Poetry_"), finalized.filename)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.audioURL.path))
        XCTAssertEqual(try markers(in: pending.audioURL.deletingLastPathComponent()), [])
        XCTAssertEqual(try markers(in: finalized.audioURL.deletingLastPathComponent()), [finalized.readyURL.lastPathComponent])
    }

    @MainActor
    func testRefusedDestinationKeepsTheRecordingPending() async throws {
        let fixture = try makeFixture(codes: ["ICS 46", "ICS 51"])
        fixture.coordinator.defersPublication = true
        try await fixture.coordinator.start(destinationID: "ICS 46")
        fixture.coordinator.stop()
        let pending = try XCTUnwrap(fixture.coordinator.pendingDecision)

        XCTAssertThrowsError(try fixture.coordinator.savePendingCapture(toDestinationID: "Unknown", academicClassID: UUID())) {
            XCTAssertEqual($0 as? CaptureError, .invalidDestination)
        }
        XCTAssertThrowsError(try fixture.coordinator.savePendingCapture(toDestinationID: "ICS 51", academicClassID: UUID(), expectedDriveFolderID: "changed")) {
            XCTAssertEqual($0 as? CaptureError, .destinationChanged)
        }
        // A catalog older than 24 hours cannot authorize the synced inbox.
        try writeCatalog(fixture, codes: ["ICS 46", "ICS 51"], generatedAt: fixture.now.addingTimeInterval(-86_401))
        XCTAssertThrowsError(try fixture.coordinator.savePendingCapture(toDestinationID: "ICS 51", academicClassID: UUID()))

        XCTAssertEqual(fixture.coordinator.pendingDecision, pending)
        XCTAssertEqual(fixture.coordinator.state, .awaitingDecision)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.audioURL.path))
        XCTAssertEqual(try markers(in: fixture.configuration.stagingDirectory), [])
        XCTAssertEqual(try pendingRecords(fixture).count, 1)
        let peer = try makeFixture(root: fixture.root, folder: "peer")
        await assertThrows(.captureInUse) { try await peer.coordinator.start(destinationID: "ICS 46") }
    }

    // MARK: Discard

    @MainActor
    func testDiscardMovesTheAudioToTheTrashAndWritesNoMarker() async throws {
        let fixture = try makeFixture()
        fixture.coordinator.defersPublication = true
        let trash = fixture.root.appendingPathComponent("Trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        var trashed: [URL] = []
        fixture.coordinator.trashItem = { url in
            trashed.append(url)
            try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
        }
        try await fixture.coordinator.start(destinationID: "ICS 46")
        fixture.coordinator.stop()
        let pending = try XCTUnwrap(fixture.coordinator.pendingDecision)

        let filename = try fixture.coordinator.discardPendingCapture()
        XCTAssertEqual(filename, pending.filename)
        XCTAssertEqual(trashed, [pending.audioURL])
        XCTAssertTrue(FileManager.default.fileExists(atPath: trash.appendingPathComponent(pending.filename).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.audioURL.path))
        XCTAssertEqual(try markers(in: fixture.configuration.stagingDirectory), [])
        XCTAssertEqual(try markers(in: trash), [])
        XCTAssertNil(fixture.coordinator.pendingDecision)
        XCTAssertNil(fixture.coordinator.lastFinalized)
        XCTAssertEqual(fixture.coordinator.state, .idle)
        XCTAssertEqual(try pendingRecords(fixture), [])

        let peer = try makeFixture(root: fixture.root, folder: "peer")
        try await peer.coordinator.start(destinationID: "ICS 46")
        peer.coordinator.stop()
    }

    @MainActor
    func testFailedTrashKeepsTheRecordingPending() async throws {
        let fixture = try makeFixture()
        fixture.coordinator.defersPublication = true
        fixture.coordinator.trashItem = { _ in throw CocoaError(.fileWriteNoPermission) }
        try await fixture.coordinator.start(destinationID: "ICS 46")
        fixture.coordinator.stop()
        let pending = try XCTUnwrap(fixture.coordinator.pendingDecision)
        XCTAssertThrowsError(try fixture.coordinator.discardPendingCapture())
        XCTAssertEqual(fixture.coordinator.pendingDecision, pending)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.audioURL.path))
    }

    // MARK: Levels

    @MainActor
    func testPendingRecordingKeepsTheLoudestMeasuredLevel() async throws {
        let fixture = try makeFixture()
        fixture.coordinator.defersPublication = true
        try await fixture.coordinator.start(destinationID: "ICS 46")
        fixture.recording.sample = CaptureLevels(averageDBFS: -30, peakDBFS: -12)
        for _ in 0..<50 where fixture.coordinator.levels != fixture.recording.sample { try await Task.sleep(for: .milliseconds(20)) }
        fixture.recording.sample = CaptureLevels(averageDBFS: -60, peakDBFS: -55)
        for _ in 0..<50 where fixture.coordinator.levels != fixture.recording.sample { try await Task.sleep(for: .milliseconds(20)) }
        fixture.coordinator.stop()
        XCTAssertEqual(fixture.coordinator.pendingDecision?.peakLevelDBFS, -12)
    }

    // MARK: Recovery

    @MainActor
    func testPendingRecordingSurvivesAProcessExitAndIsRecoveredOnce() async throws {
        let fixture = try makeFixture()
        fixture.coordinator.defersPublication = true
        try await fixture.coordinator.start(destinationID: "ICS 46")
        fixture.coordinator.stop()
        let pending = try XCTUnwrap(fixture.coordinator.pendingDecision)
        // Neither an unrecorded file (the standalone recorder or a crash) nor a record whose
        // audio no longer matches is claimed.
        try Data("half written".utf8).write(to: fixture.configuration.stagingDirectory.appendingPathComponent("ICS-46_2026-01-01_0900.m4a"))
        fixture.coordinator.releaseLeaseAsIfTheProcessExited()

        let recovered = CaptureCoordinator.recoverablePendingCaptures(configuration: fixture.configuration)
        XCTAssertEqual(recovered, [pending])

        let relaunched = try makeFixture(root: fixture.root, folder: "capture", writeCatalog: false)
        relaunched.coordinator.defersPublication = true
        try relaunched.coordinator.resumePendingCapture(pending)
        XCTAssertEqual(relaunched.coordinator.pendingDecision, pending)
        XCTAssertEqual(relaunched.coordinator.state, .awaitingDecision)
        let peer = try makeFixture(root: fixture.root, folder: "peer", writeCatalog: false)
        await assertThrows(.captureInUse) { try await peer.coordinator.start(destinationID: "ICS 46") }

        try relaunched.coordinator.savePendingCapture()
        XCTAssertEqual(try markers(in: fixture.configuration.stagingDirectory), [pending.filename + ".ready.json"])
        XCTAssertEqual(CaptureCoordinator.recoverablePendingCaptures(configuration: fixture.configuration), [])
    }

    @MainActor
    func testRecoveryIgnoresRecordsWhoseAudioChanged() async throws {
        let fixture = try makeFixture()
        fixture.coordinator.defersPublication = true
        try await fixture.coordinator.start(destinationID: "ICS 46")
        fixture.coordinator.stop()
        let pending = try XCTUnwrap(fixture.coordinator.pendingDecision)
        fixture.coordinator.releaseLeaseAsIfTheProcessExited()
        try Data("different and longer audio bytes".utf8).write(to: pending.audioURL)
        XCTAssertEqual(CaptureCoordinator.recoverablePendingCaptures(configuration: fixture.configuration), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.audioURL.path), "Recovery never deletes audio")
    }

    // MARK: Helpers

    @MainActor
    private func makeFixture(root: URL? = nil, folder: String = "capture", codes: [String] = ["ICS 46"],
                             writeCatalog shouldWrite: Bool = true) throws -> DeferredFixture {
        let root = try root ?? temporaryRoot()
        let fixture = try DeferredFixture(root: root, folder: folder)
        if shouldWrite { try writeCatalog(fixture, codes: codes, generatedAt: fixture.now) }
        return fixture
    }

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-deferred-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    @MainActor
    private func writeCatalog(_ fixture: DeferredFixture, codes: [String], generatedAt: Date) throws {
        let entries = try codes.map { try LectureClass(name: $0, driveFolderID: "folder") }
        let manifest = try LectureClassManifest(generatedAt: generatedAt, rootFolderID: "synthetic", classes: entries)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(manifest).write(to: fixture.configuration.catalogURL, options: .atomic)
    }

    private func markers(in directory: URL) throws -> [String] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".ready.json") }.sorted()
    }

    @MainActor
    private func pendingRecords(_ fixture: DeferredFixture) throws -> [String] {
        let directory = fixture.configuration.pendingRecordsDirectory
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".json") }.sorted()
    }

    @MainActor
    private func assertThrows(_ expected: CaptureError, operation: () async throws -> Void) async {
        do { try await operation(); XCTFail("Expected \(expected)") }
        catch { XCTAssertEqual(error as? CaptureError, expected) }
    }
}

@MainActor
private final class DeferredFixture {
    let root: URL
    let configuration: CaptureConfiguration
    let now = Date(timeIntervalSince1970: 1_795_132_800)
    let recording = DeferredFakeRecording()
    lazy var engine: AudioRecorder = {
        try! AudioRecorder(ingestManager: IngestManager(stagingDirectory: configuration.stagingDirectory), dependencies: .init(
            hasMicrophoneUsageDescription: { true }, authorizationStatus: { .authorized }, requestAccess: { true },
            makeRecorder: { url, _ in
                self.recording.output = url
                try Data("synthetic closed audio".utf8).write(to: url)
                return self.recording
            }))
    }()
    lazy var coordinator = CaptureCoordinator(engine: engine, configuration: configuration, compatibilityCheck: {}, now: { self.now })

    init(root: URL, folder: String) throws {
        self.root = root
        configuration = CaptureConfiguration(stagingDirectory: root.appendingPathComponent(folder),
            catalogURL: root.appendingPathComponent("classes.json"), leaseURL: root.appendingPathComponent("Capture/capture.lock"), legacyBundleURLs: [])
    }
}

private final class DeferredFakeRecording: MeteredAudioRecording {
    weak var delegate: (any AVAudioRecorderDelegate)?
    var currentTime: TimeInterval = 4
    var output: URL?
    var sample: CaptureLevels?
    func sampleAudioLevels() -> CaptureLevels? { sample }
    func prepareToRecord() -> Bool { true }
    func record() -> Bool { true }
    func stop() {}
    func deleteRecording() -> Bool { true }
}
