import AVFoundation
import CryptoKit
import SwiftUI
import XCTest
@testable import LCPClient
import LCPContextCore
@testable import LCPContextServices
@testable import LCPDesktop

/// Build 109 fixes from a real backlog run: recordings left on with no clear end, a Retry for
/// failed Transcribe Missing rows, Remove Recording for the old inbox, and accent checkboxes.
/// Fictional classes, synthetic audio and a fake ElevenLabs only.
@MainActor
final class LongRecordingTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }

    private func makeModel(sessionDetails: String?) throws -> (WorkspaceModel, ClassEnrollment) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-long-\(UUID())")
        roots.append(root)
        let model = WorkspaceModel(arguments: ["--profile-root", root.appendingPathComponent("Library").path])
        model.canvasSyncInterval = .manual
        model.captureConfiguration = CaptureConfiguration(stagingDirectory: root.appendingPathComponent("Lectures/Incoming"),
            catalogURL: root.appendingPathComponent("classes.json"), leaseURL: root.appendingPathComponent("Capture/capture.lock"),
            legacyBundleURLs: [])
        let course = ClassEnrollment(courseCode: "FICT 46", title: "Fictional Structures", sessionDetails: sessionDetails)
        model.mutate { $0.classes = [course] }
        return (model, course)
    }

    private func addRecording(_ model: WorkspaceModel, course: ClassEnrollment, in folder: URL? = nil,
                              name: String = "FICT-46_2026-11-19_1529.m4a", bytes: Data = Data("Fictional".utf8)) throws -> LectureRecording {
        let folder = folder ?? model.rootURL.appendingPathComponent("Recordings/\(course.id.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let audio = folder.appendingPathComponent(name)
        try bytes.write(to: audio)
        try Data("{}".utf8).write(to: audio.appendingPathExtension("ready.json"))
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let recording = LectureRecording(classID: course.id, filename: name, sizeBytes: UInt64(bytes.count), sha256: digest,
                                         capturedAt: Date(), status: LectureStatusFacts(finalizedLocally: "yes"), localAudioPath: audio.path)
        model.mutate { $0.recordings.append(recording) }
        return recording
    }

    private func noClearEnd(_ duration: TimeInterval) -> TrailingSilenceAnalysis {
        TrailingSilenceAnalysis(duration: duration, soundEnd: nil, backgroundDBFS: -40, thresholdDBFS: -30, soundLevelDBFS: -25)
    }

    // MARK: Long recordings with no clear end

    func testALongRecordingDefaultsToTheClassEndTime() throws {
        let (model, course) = try makeModel(sessionDetails: "TuTh 3:30–4:50 PM")
        let recording = try addRecording(model, course: course)
        model.transcriptionPlans[recording.id] = noClearEnd(33_540) // 9 h 19 min
        let offer = try XCTUnwrap(model.longRecordingOffer(recording.id))
        XCTAssertEqual(try XCTUnwrap(offer.classEnd), 90 * 60, "80-minute session plus 10 minutes")
        XCTAssertEqual(model.sendChoice(recording.id), .classEnd)
        XCTAssertEqual(try XCTUnwrap(model.sendLimit(recording.id)), 90 * 60)
        XCTAssertEqual(model.plannedSendDuration(recording.id), 90 * 60)
        let text = try XCTUnwrap(model.sendPlanText(recording.id))
        XCTAssertTrue(text.contains("9 h 19 min long"), text)
        XCTAssertTrue(text.contains("up to the class's end time"), text)
        XCTAssertTrue(text.contains("1 h 30 min"), text)

        // Twice the session length or less: an overrun, not a recorder left on. Nothing is offered.
        model.transcriptionPlans[recording.id] = noClearEnd(160 * 60)
        XCTAssertNil(model.longRecordingOffer(recording.id))
        XCTAssertNil(model.sendLimit(recording.id))
        model.transcriptionPlans[recording.id] = noClearEnd(161 * 60)
        XCTAssertNotNil(model.longRecordingOffer(recording.id))
    }

    func testWithoutAScheduleTheManualLimitApplies() throws {
        let (model, course) = try makeModel(sessionDetails: "Tue/Thu · 10:00 AM")
        let recording = try addRecording(model, course: course)
        model.transcriptionPlans[recording.id] = noClearEnd(3 * 3_600)
        XCTAssertNil(model.longRecordingOffer(recording.id), "Up to 3 hours is sent as is without a schedule")
        model.transcriptionPlans[recording.id] = noClearEnd(18_540) // 5 h 9 min
        let offer = try XCTUnwrap(model.longRecordingOffer(recording.id))
        XCTAssertNil(offer.classEnd)
        XCTAssertEqual(model.sendChoice(recording.id), .firstMinutes(LongRecordingOffer.defaultManualMinutes))
        XCTAssertEqual(model.sendLimit(recording.id), Double(LongRecordingOffer.defaultManualMinutes) * 60)

        model.setSendChoice(.firstMinutes(75), for: recording.id)
        XCTAssertEqual(model.sendLimit(recording.id), 75 * 60)
        XCTAssertTrue(try XCTUnwrap(model.sendPlanText(recording.id)).contains("sends the first 1 h 15 min"))
        model.setSendChoice(.all, for: recording.id)
        XCTAssertNil(model.sendLimit(recording.id))
        XCTAssertTrue(try XCTUnwrap(model.sendPlanText(recording.id)).contains("sends all of it"))
    }

    func testRecordingsWithAClearEndAreUnaffected() throws {
        let (model, course) = try makeModel(sessionDetails: nil)
        let recording = try addRecording(model, course: course)
        model.transcriptionPlans[recording.id] = TrailingSilenceAnalysis(duration: 30_000, soundEnd: 4_800, backgroundDBFS: -60,
                                                                         thresholdDBFS: -40, soundLevelDBFS: -25)
        XCTAssertNil(model.longRecordingOffer(recording.id))
        XCTAssertNil(model.sendLimit(recording.id))
    }

    func testTheRealTranscriptionPathSendsOnlyTheChosenPart() async throws {
        let (model, course) = try makeModel(sessionDetails: nil)
        let rate = 8_000.0
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-long-audio-\(UUID()).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeSteadyNoise(to: url, seconds: 1_200, sampleRate: rate)
        let recording = try addRecording(model, course: course, name: "FICT-46_2026-11-19_1529.caf", bytes: try Data(contentsOf: url))
        model.transcriptionPlans[recording.id] = noClearEnd(4 * 3_600) // pretend: a long recorder-left-on file
        model.setSendChoice(.firstMinutes(5), for: recording.id)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LongFixtureProtocol.self]
        model.makeTranscriptionClient = { _ in try ElevenLabsTranscriptionClient(apiKey: "fixture-key", configuration: configuration, retryDelay: .zero) }
        try await model.runLectureTranscriber(recording.id, .recording)
        let revision = try XCTUnwrap(model.state.transcriptRevisions.first { $0.recordingID == recording.id })
        XCTAssertEqual(try XCTUnwrap(revision.coveredDuration), 300, accuracy: 2)
        XCTAssertEqual(revision.coverageReason, TranscriptCoverageReason.sendLimit.rawValue)
        XCTAssertEqual(LectureCoverage.text(for: revision), "Transcribed the first 5 min; the rest was not sent.")
        let silent = TranscriptRevision(recordingID: recording.id, acceptedJobID: "x", content: revision.content, cues: [],
                                        coveredDuration: 4_920)
        XCTAssertEqual(LectureCoverage.text(for: silent), "Transcribed the first 1 h 22 min; the rest was silent.")
    }

    // MARK: Retry

    func testAFailedRowCanBeRetried() async throws {
        let (model, course) = try makeModel(sessionDetails: nil)
        let first = try addRecording(model, course: course, name: "a.m4a")
        let second = try addRecording(model, course: course, name: "b.m4a")
        var attempts: [UUID: Int] = [:]
        model.lectureTranscriber = { id, _ in
            attempts[id, default: 0] += 1
            if id == first.id && attempts[id] == 1 { throw ElevenLabsTranscriptionError.timedOut }
        }
        let run = TranscribeMissingRun(model: model, recordingIDs: [first.id, second.id])
        await run.start()
        XCTAssertEqual(run.items.map(\.status), [.failed(ElevenLabsTranscriptionError.timedOut.localizedDescription), .saved])
        XCTAssertTrue(run.canRetry(first.id))
        XCTAssertFalse(run.canRetry(second.id))
        await run.retry(first.id)
        XCTAssertEqual(run.items.map(\.status), [.saved, .saved])
        XCTAssertEqual(attempts[first.id], 2)
        XCTAssertEqual(attempts[second.id], 1, "Retry runs only the failed lecture")
        XCTAssertFalse(model.transcriptionFailures.contains(first.id))
    }

    // MARK: Remove Recording from the old inbox

    func testARecordingInTheInboxFolderCanBeRemoved() throws {
        let (model, course) = try makeModel(sessionDetails: nil)
        let inbox = model.captureConfiguration.stagingDirectory
        let clip = try addRecording(model, course: course, in: inbox, name: "FICT-46_2026-10-02_1100.m4a")
        XCTAssertEqual(model.recordingRemoval(clip.id), .allowed)
        let confirmation = model.recordingRemovalConfirmation(clip.id)
        let display = (inbox.path as NSString).abbreviatingWithTildeInPath
        XCTAssertTrue(confirmation.message.contains("in the old inbox folder \(display)"), confirmation.message)

        var trashed: [String] = []
        let trash = model.rootURL.deletingLastPathComponent().appendingPathComponent("Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        model.trashItem = { url in
            trashed.append(url.lastPathComponent)
            let target = trash.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }
        try model.removeRecording(clip.id)
        XCTAssertEqual(trashed, [clip.filename, clip.filename + ".ready.json"])
        XCTAssertTrue(try XCTUnwrap(model.state.recordings.first { $0.id == clip.id }).isRemovedByUser)
    }

    func testOtherLocationsAndTranscribedInboxRecordingsStayRefused() throws {
        let (model, course) = try makeModel(sessionDetails: nil)
        let elsewhere = model.rootURL.deletingLastPathComponent().appendingPathComponent("Elsewhere", isDirectory: true)
        let outside = try addRecording(model, course: course, in: elsewhere, name: "outside.m4a")
        guard case .refused(let reason) = model.recordingRemoval(outside.id) else { return XCTFail("Refused") }
        XCTAssertTrue(reason.contains("Recordings folder") && reason.contains("inbox"), reason)

        let inboxed = try addRecording(model, course: course, in: model.captureConfiguration.stagingDirectory, name: "inbox.m4a")
        model.state.transcriptRevisions.append(TranscriptRevision(recordingID: inboxed.id, acceptedJobID: "fictional",
            content: PayloadReference(sha256: String(repeating: "b", count: 64), byteCount: 1), cues: []))
        XCTAssertEqual(model.recordingRemoval(inboxed.id), .refused("It has a transcript, so it stays in the library."))
    }

    // MARK: Colors

    func testTranscribeMissingCheckboxesUseTheAccent() {
        XCTAssertEqual(RecordingColors.checkbox, WorkspacePalette.accent)
    }

    // MARK: Helpers

    private func writeSteadyNoise(to url: URL, seconds: Int, sampleRate: Double) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1,
                                       AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sampleRate))!
        buffer.frameLength = buffer.frameCapacity
        for _ in 0..<seconds {
            for index in 0..<Int(buffer.frameLength) { buffer.floatChannelData![0][index] = 0.1 * Float.random(in: -1...1) }
            try file.write(from: buffer)
        }
    }
}

private final class LongFixtureProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body = #"{"language_code":"en","words":[{"type":"word","text":"Fictional","start":1,"end":1.5,"speaker_id":"speaker_0"}]}"#
        let http = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
