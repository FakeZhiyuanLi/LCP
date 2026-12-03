import AVFoundation
import SwiftUI
import XCTest
@testable import LCPClient
import LCPContextCore
@testable import LCPContextServices
@testable import LCPDesktop

/// The Lectures tab: readable rows, Remove Recording, Transcribe Missing and auto-transcribe.
@MainActor
final class LectureLibraryTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }

    private func makeModel(root existing: URL? = nil) throws -> (WorkspaceModel, ClassEnrollment) {
        let root = existing ?? FileManager.default.temporaryDirectory.appendingPathComponent("LCP-lectures-\(UUID())")
        if existing == nil { roots.append(root) }
        let model = WorkspaceModel(arguments: ["--profile-root", root.appendingPathComponent("Library").path])
        model.canvasSyncInterval = .manual
        if let course = model.state.classes.first { return (model, course) }
        let course = ClassEnrollment(courseCode: "FICT 101", title: "Fictional Logic")
        model.mutate { $0.classes = [course] }
        return (model, course)
    }

    /// A local recording with a real (tiny) audio file and ready marker in this library.
    private func addLocalRecording(_ model: WorkspaceModel, course: ClassEnrollment, capturedAt: Date = Date(),
                                   name: String = "FICT-101_2026-11-19_1539_\(UUID().uuidString).m4a") throws -> LectureRecording {
        let folder = model.rootURL.appendingPathComponent("Recordings/\(course.id.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let audio = folder.appendingPathComponent(name)
        try Data("Fictional lecture audio \(name)".utf8).write(to: audio)
        try Data("{}".utf8).write(to: audio.appendingPathExtension("ready.json"))
        let recording = LectureRecording(classID: course.id, filename: name, sizeBytes: 30, sha256: String(repeating: "a", count: 64),
                                         capturedAt: capturedAt, timeZoneID: "America/Los_Angeles",
                                         status: LectureStatusFacts(finalizedLocally: "yes"), localAudioPath: audio.path)
        model.mutate { $0.recordings.append(recording) }
        return recording
    }

    // MARK: Rows

    func testRowsUseAHumanNameDurationAndPlainTranscriptStatus() throws {
        let (model, course) = try makeModel()
        let capturedAt = ISO8601DateFormatter().date(from: "2026-11-19T23:39:00Z")! // 3:39 PM in Los Angeles
        let recording = try addLocalRecording(model, course: course, capturedAt: capturedAt)
        model.lectureDurations[recording.id] = 4_200

        let row = model.lectureRow(recording)
        XCTAssertEqual(row.title, "Thu, Nov 19 · 3:39 PM")
        XCTAssertEqual(row.details, ["1 h 10 min", "No transcript"])
        XCTAssertEqual(row.tooltip, recording.filename)
        XCTAssertFalse(row.details.joined().localizedCaseInsensitiveContains("unknown"))

        XCTAssertEqual(LectureRowPresentation.durationText(300), "5 min")
        XCTAssertEqual(LectureRowPresentation.durationText(3_600), "1 h")
        XCTAssertEqual(LectureRowPresentation.durationText(40), "Under 1 min")

        // A feed lecture with nothing known: only the name, no "unknown".
        var feed = LectureRecording(classID: course.id, filename: "ICS 46_2026-12-02_0111_F1601296.m4a", sizeBytes: 1,
                                    sha256: String(repeating: "b", count: 64), legacyLocalTimestamp: "2026-12-02_0111")
        feed.status = LectureStatusFacts()
        let feedRow = model.lectureRow(feed)
        XCTAssertEqual(feedRow.title, "Wed, Dec 2 · 1:11 AM")
        XCTAssertEqual(feedRow.details, [])

        model.markTranscriptionStarted(recording.id)
        XCTAssertEqual(model.lectureRow(recording).details, ["1 h 10 min", "Transcribing…"])
        model.markTranscriptionFinished(recording.id, failed: true)
        XCTAssertEqual(model.lectureRow(recording).details, ["1 h 10 min", "Transcription failed"])
    }

    func testFeedLineOnlyWhileAFeedGenerationIsInUse() throws {
        let (model, course) = try makeModel()
        _ = try addLocalRecording(model, course: course)
        XCTAssertNil(model.lectureFeedLine)
        let generation = FeedGeneration(id: "fictional", producer: "Fictional", environment: "test",
                                        exportedAt: Date(timeIntervalSince1970: 1_800_000_000), importedAt: Date(timeIntervalSince1970: 1_800_000_100), indexSHA256: String(repeating: "0", count: 64))
        model.mutate { $0.feedGeneration = generation }
        XCTAssertNil(model.lectureFeedLine, "Every lecture is local: the retired feed isn't in use")
        model.mutate { $0.recordings.append(LectureRecording(classID: course.id, filename: "feed.m4a", sizeBytes: 1, sha256: String(repeating: "c", count: 64))) }
        let line = try XCTUnwrap(model.lectureFeedLine)
        XCTAssertTrue(line.hasPrefix("Feed imported "))
        XCTAssertFalse(line.localizedCaseInsensitiveContains("unknown"))
    }

    // MARK: Remove Recording

    func testRemoveRecordingMovesAudioAndMarkerToTheTrashAndRemovesTheLecture() throws {
        let (model, course) = try makeModel()
        let recording = try addLocalRecording(model, course: course)
        let trash = model.rootURL.deletingLastPathComponent().appendingPathComponent("Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        var trashed: [String] = []
        model.trashItem = { url in
            trashed.append(url.lastPathComponent)
            let destination = trash.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: destination)
            return destination
        }
        XCTAssertEqual(model.recordingRemoval(recording.id), .allowed)
        let confirmation = model.recordingRemovalConfirmation(recording.id)
        XCTAssertTrue(confirmation.title.contains("FICT 101"))
        XCTAssertTrue(confirmation.message.contains("Trash"))
        XCTAssertTrue(confirmation.message.contains(recording.filename))
        let revision = model.state.revision

        try model.removeRecording(recording.id)
        // The lecture leaves the class; the library keeps the retired record's identity, hidden.
        XCTAssertFalse(model.classLectures(classID: course.id, includingUnassigned: true).contains { $0.id == recording.id })
        let kept = try XCTUnwrap(model.state.recordings.first { $0.id == recording.id })
        XCTAssertTrue(kept.isRemovedByUser)
        XCTAssertNil(kept.localAudioPath)
        XCTAssertEqual(model.classCoverStats(for: course.id).last, "0 lectures")
        XCTAssertEqual(model.state.revision, revision + 1, "One atomic edit")
        XCTAssertEqual(Set(trashed), [recording.filename, recording.filename + ".ready.json"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(recording.localAudioPath)))
    }

    func testRemoveRecordingRefusals() throws {
        let (model, course) = try makeModel()
        let cited = try addLocalRecording(model, course: course)
        // In-memory only: the repository would reject these fictional references.
        model.state.pinnedCitations.append(SourceCitation(classID: course.id, sourceKind: "transcript", sourceID: cited.id,
                                                          revisionID: UUID(), payloadSHA256: String(repeating: "d", count: 64), label: "Fictional"))
        if case .refused(let reason) = model.recordingRemoval(cited.id) { XCTAssertTrue(reason.contains("cited")) } else { XCTFail("Cited") }

        let transcribed = try addLocalRecording(model, course: course)
        model.state.transcriptRevisions.append(TranscriptRevision(recordingID: transcribed.id, acceptedJobID: "fictional",
            content: PayloadReference(sha256: String(repeating: "e", count: 64), byteCount: 1, mediaType: "application/json"), cues: []))
        if case .refused(let reason) = model.recordingRemoval(transcribed.id) { XCTAssertTrue(reason.contains("transcript")) } else { XCTFail("Transcribed") }

        let elsewhere = try addLocalRecording(model, course: course)
        model.state.recordings[model.state.recordings.firstIndex { $0.id == elsewhere.id }!].localAudioPath = "/Volumes/Elsewhere/lecture.m4a"
        if case .refused(let reason) = model.recordingRemoval(elsewhere.id) { XCTAssertTrue(reason.contains("Recordings")) } else { XCTFail("Not local") }
    }

    func testAFailedTrashMoveChangesNothing() throws {
        let (model, course) = try makeModel()
        let recording = try addLocalRecording(model, course: course)
        model.trashItem = { _ in throw CocoaError(.fileWriteNoPermission) }
        let revision = model.state.revision
        XCTAssertThrowsError(try model.removeRecording(recording.id))
        XCTAssertTrue(model.state.recordings.contains { $0.id == recording.id })
        XCTAssertEqual(model.state.revision, revision)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(recording.localAudioPath)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(recording.localAudioPath) + ".ready.json"))

        // The marker fails after the audio moved: the audio comes back.
        let trash = model.rootURL.deletingLastPathComponent().appendingPathComponent("Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        model.trashItem = { url in
            guard url.pathExtension != "json" else { throw CocoaError(.fileWriteNoPermission) }
            let destination = trash.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: destination)
            return destination
        }
        XCTAssertThrowsError(try model.removeRecording(recording.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(recording.localAudioPath)))
        XCTAssertTrue(model.state.recordings.contains { $0.id == recording.id })
    }

    // MARK: Transcribe Missing

    func testTranscribeMissingOffersRunsInOrderStopsAndReportsEachResult() async throws {
        let (model, course) = try makeModel()
        let first = try addLocalRecording(model, course: course, capturedAt: Date(timeIntervalSince1970: 1_800_000_000))
        let second = try addLocalRecording(model, course: course, capturedAt: Date(timeIntervalSince1970: 1_800_100_000))
        let third = try addLocalRecording(model, course: course, capturedAt: Date(timeIntervalSince1970: 1_800_200_000))
        let done = try addLocalRecording(model, course: course)
        model.state.recordings[model.state.recordings.firstIndex { $0.id == done.id }!].currentTranscriptRevisionID = UUID()
        XCTAssertEqual(Set(model.lecturesMissingTranscripts(classID: course.id).map(\.id)), [first.id, second.id, third.id])

        var calls: [UUID] = []
        model.lectureTranscriber = { id, _ in
            calls.append(id)
            if id == second.id { throw ElevenLabsTranscriptionError.network(-1009) }
        }
        let run = TranscribeMissingRun(model: model, recordingIDs: [third.id, second.id, first.id])
        XCTAssertTrue(run.items.allSatisfy { $0.status == .waiting })
        await run.start()
        XCTAssertEqual(calls, [third.id, second.id, first.id], "One at a time, in the listed order")
        XCTAssertEqual(run.items[0].status, .saved)
        XCTAssertEqual(run.items[2].status, .saved, "A failure doesn't stop the rest")
        if case .failed(let message) = run.items[1].status { XCTAssertFalse(message.isEmpty) } else { XCTFail("Failed item") }

        // Stop: the item in flight is lost, the rest don't run.
        calls = []
        var release: CheckedContinuation<Void, Never>?
        model.lectureTranscriber = { id, _ in
            calls.append(id)
            await withCheckedContinuation { release = $0 }
            try Task.checkCancellation()
        }
        let stopped = TranscribeMissingRun(model: model, recordingIDs: [first.id, second.id])
        let task = Task { await stopped.start() }
        while release == nil { try await Task.sleep(for: .milliseconds(10)) }
        stopped.stop()
        release?.resume()
        await task.value
        XCTAssertEqual(calls, [first.id])
        XCTAssertEqual(stopped.items.map(\.status), [.stopped, .stopped])
    }

    func testRecordingsBeingRecordedOrAwaitingADecisionAreNotOffered() throws {
        let (model, course) = try makeModel()
        let recording = try addLocalRecording(model, course: course)
        model.previewCaptureOwnerIDs = [recording.id]
        XCTAssertTrue(model.lecturesMissingTranscripts(classID: course.id).isEmpty)
        if case .refused = model.recordingRemoval(recording.id) {} else { XCTFail("Removal refused while the capture owns it") }
    }

    // MARK: Auto-transcribe

    func testAutoTranscribeIsRememberedPerLibraryAndRespectsItsConditions() async throws {
        let (model, course) = try makeModel()
        XCTAssertFalse(model.autoTranscribeAfterSave)
        model.autoTranscribeAfterSave = true
        let (reopened, _) = try makeModel(root: model.rootURL.deletingLastPathComponent())
        XCTAssertTrue(reopened.autoTranscribeAfterSave)
        let (other, _) = try makeModel()
        XCTAssertFalse(other.autoTranscribeAfterSave)

        let session = CaptureSession(id: UUID(), academicClassID: course.id,
                                     destination: CaptureDestination(name: "FICT 101", courseCode: "FICT 101", driveFolderID: nil),
                                     startedAt: .now, timeZoneIdentifier: "UTC")
        let normal = PendingCapture(session: session, filename: "a.m4a", sizeBytes: 1, sha256: String(repeating: "f", count: 64),
                                    audioURL: URL(fileURLWithPath: "/tmp/a.m4a"), duration: 3_000, peakLevelDBFS: -8, finalizedAt: .now)
        let short = PendingCapture(session: session, filename: "b.m4a", sizeBytes: 1, sha256: String(repeating: "f", count: 64),
                                   audioURL: URL(fileURLWithPath: "/tmp/b.m4a"), duration: 20, peakLevelDBFS: -8, finalizedAt: .now)
        model.elevenLabsConnected = false
        if case .disabled(let reason) = model.autoTranscribeAvailability(for: normal) { XCTAssertTrue(reason.contains("ElevenLabs")) } else { XCTFail("Disabled") }
        model.elevenLabsConnected = true
        XCTAssertEqual(model.autoTranscribeAvailability(for: normal), .available)
        if case .ignored(let note) = model.autoTranscribeAvailability(for: short) { XCTAssertFalse(note.isEmpty) } else { XCTFail("Ignored") }
    }

    func testSavingARecordingStartsTranscriptionWhenTurnedOn() async throws {
        let (model, course) = try makeModel()
        let root = roots[0]
        let configuration = CaptureConfiguration(stagingDirectory: root.appendingPathComponent("Incoming"),
            catalogURL: root.appendingPathComponent("classes.json"), leaseURL: root.appendingPathComponent("Capture/capture.lock"),
            legacyBundleURLs: [])
        model.captureConfiguration = configuration
        model.initializeCapture {
            let recorder = try AudioRecorder(ingestManager: IngestManager(stagingDirectory: configuration.stagingDirectory),
                dependencies: .init(hasMicrophoneUsageDescription: { true }, authorizationStatus: { .authorized },
                    requestAccess: { true }, makeRecorder: { url, _ in
                        try Data("Fictional lecture".utf8).write(to: url)
                        return LectureSyntheticRecorder()
                    }))
            return CaptureCoordinator(engine: recorder, configuration: configuration, compatibilityCheck: {})
        }
        var transcribed: [UUID] = []
        model.lectureTranscriber = { id, _ in transcribed.append(id) }
        model.elevenLabsConnected = true
        model.autoTranscribeAfterSave = true

        model.selection = .classDetail(course.id)
        try await model.startLectureCapture(for: course.id, route: .local)
        model.stopCapture()
        let pending = try XCTUnwrap(model.capture?.pendingDecision)
        // The synthetic recorder reports 1 s, which is flagged as short: no automatic transcription.
        XCTAssertNotEqual(model.autoTranscribeAvailability(for: pending), .available)
        try model.savePendingCapture()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(transcribed.isEmpty)

        // A recording that isn't flagged is transcribed after saving.
        try await model.startLectureCapture(for: course.id, route: .local)
        model.stopCapture()
        let second = try XCTUnwrap(model.capture?.pendingDecision)
        model.autoTranscribeOverride = .available
        try model.savePendingCapture()
        for _ in 0..<50 where transcribed.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(transcribed, [second.id])
    }

    // MARK: Colors

    func testRecordControlsAreRedAndTheMeterUsesTheAccent() {
        XCTAssertEqual(RecordingColors.startRecording, Color.red)
        XCTAssertEqual(RecordingColors.levelMeter, WorkspacePalette.accent)
    }
}

private final class LectureSyntheticRecorder: AudioRecording {
    weak var delegate: (any AVAudioRecorderDelegate)?
    var currentTime: TimeInterval { 1 }
    func prepareToRecord() -> Bool { true }
    func record() -> Bool { true }
    func stop() {}
    func deleteRecording() -> Bool { true }
}
