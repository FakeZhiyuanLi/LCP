import AVFoundation
import XCTest
import LCPContextCore
@testable import LCPContextServices

/// Recorders left running into the next class have no clear end of sound. LCP then offers to send
/// only up to the class's end time (or a chosen number of minutes). All audio here is synthetic.
final class SendLimitTests: XCTestCase {
    // MARK: Schedule parsing (ClassEnrollment.sessionDetails is free text)

    func testSessionLengthFromCommonMeetingFormats() {
        func minutes(_ text: String?) -> Double? { ClassSessionSchedule.sessionLength(in: text).map { $0 / 60 } }
        XCTAssertEqual(minutes("TuTh 3:30–4:50 PM"), 80)
        XCTAssertEqual(minutes("TuTh  2:00- 3:20p"), 80)
        XCTAssertEqual(minutes("MWF 10:00-10:50a"), 50)
        XCTAssertEqual(minutes("Mon/Wed 11:00 AM - 12:20 PM"), 80)
        XCTAssertEqual(minutes("MW 11:30am to 12:50pm"), 80)
        XCTAssertEqual(minutes("Fri 9-9:50"), 50)
        XCTAssertEqual(minutes("Tu 7:00 – 9:50 PM · ICS 46 lab"), 170)
        // Lecture and discussion: the longest meeting is the class session.
        XCTAssertEqual(minutes("Lecture TuTh 3:30-4:50p; Dis F 9:00-9:50a"), 80)
    }

    func testNoParseableSessionLength() {
        for text in [nil, "", "Tue/Thu · 10:00 AM", "Mon/Wed 09:00", "Lecture Tuesday/Thursday; Friday discussion",
                     "Room 4:30", "1-2", "TuTh 3:30–3:30 PM", "MTWTF 8:00 AM - 6:00 PM"] {
            XCTAssertNil(ClassSessionSchedule.sessionLength(in: text), text ?? "nil")
        }
    }

    // MARK: Sending only the first part

    @MainActor
    func testASendLimitUploadsACutCopyAndRecordsCoverage() async throws {
        for (name, gain, normalized) in [("steady", Float(1), false), ("quiet", Float(0.03), true)] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-limit-\(UUID())")
            defer { try? FileManager.default.removeItem(at: directory) }
            let library = directory.appendingPathComponent("Library", isDirectory: true)
            let repository = try ContextRepository(rootURL: library)
            let recordings = library.appendingPathComponent("Recordings", isDirectory: true)
            try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
            // Speech all the way through: no clear end of sound.
            let audio = try SyntheticAudio.write(to: recordings.appendingPathComponent("long.caf"), [(1_500, .speech)],
                                                 gain: gain, sampleRate: 8_000)
            XCTAssertFalse(try TrailingSilenceDetector.analyze(url: audio).foundEnd)
            let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: audio.path)[.size] as? NSNumber).uint64Value
            let digest = try SyntheticAudio.sha256(audio)
            let course = ClassEnrollment(courseCode: "FICT 46", title: "Fictional Structures", sessionDetails: "TuTh 3:30–4:50 PM")
            let recording = LectureRecording(classID: course.id, filename: "long.caf", sizeBytes: size, sha256: digest,
                                             capturedAt: Date(), localAudioPath: audio.path)
            try repository.update { $0.classes = [course]; $0.recordings = [recording] }

            LimitFixtureProtocol.uploadedBytes = 0
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [LimitFixtureProtocol.self]
            let work = LocalLectureTranscription(library: library, recording: recording)
            let prepared = try await work.prepare(source: .recording, sendLimit: 600) {
                try ElevenLabsTranscriptionClient(apiKey: "fixture-key", configuration: configuration)
            }
            XCTAssertEqual(try XCTUnwrap(prepared.coveredDuration), 600, accuracy: 2, name)
            XCTAssertEqual(prepared.coverageReason, .sendLimit, name)
            XCTAssertEqual(prepared.volumeNormalized, normalized, name)
            XCTAssertLessThan(LimitFixtureProtocol.uploadedBytes, Int(size) / 2, "\(name): only the first part is uploaded")
            try work.save(prepared, in: repository)
            let revision = try XCTUnwrap(repository.state.transcriptRevisions.first)
            XCTAssertEqual(try XCTUnwrap(revision.coveredDuration), 600, accuracy: 2)
            XCTAssertEqual(revision.coverageReason, TranscriptCoverageReason.sendLimit.rawValue)
            XCTAssertEqual(revision.volumeNormalized, normalized)
            XCTAssertEqual(try SyntheticAudio.sha256(audio), digest, "\(name): the original never changes")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: recordings.path), ["long.caf"])
        }
    }

    @MainActor
    func testTrailingSilenceTrimsStillRecordTheirReason() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-limit-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = directory.appendingPathComponent("Library", isDirectory: true)
        let repository = try ContextRepository(rootURL: library)
        let audio = try SyntheticAudio.write(to: directory.appendingPathComponent("a.caf"), [(300, .speech), (900, .silence)])
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: audio.path)[.size] as? NSNumber).uint64Value
        let recording = LectureRecording(classID: nil, filename: "a.caf", sizeBytes: size, sha256: try SyntheticAudio.sha256(audio),
                                         capturedAt: Date(), localAudioPath: audio.path)
        try repository.update { $0.recordings = [recording] }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LimitFixtureProtocol.self]
        // A limit beyond the trim point changes nothing: the silence trim is shorter.
        let prepared = try await LocalLectureTranscription(library: library, recording: recording).prepare(source: .recording, sendLimit: 1_000) {
            try ElevenLabsTranscriptionClient(apiKey: "fixture-key", configuration: configuration)
        }
        XCTAssertEqual(try XCTUnwrap(prepared.coveredDuration), 420, accuracy: 4)
        XCTAssertEqual(prepared.coverageReason, .trailingSilence)
    }
}

private final class LimitFixtureProtocol: URLProtocol {
    nonisolated(unsafe) static var uploadedBytes = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            var total = 0
            while stream.hasBytesAvailable { let read = stream.read(&buffer, maxLength: buffer.count); if read <= 0 { break }; total += read }
            stream.close()
            Self.uploadedBytes = total
        }
        let body = #"{"language_code":"en","words":[{"type":"word","text":"Fictional","start":1,"end":1.5,"speaker_id":"speaker_0"}]}"#
        let http = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
