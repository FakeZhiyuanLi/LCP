import AVFoundation
import CryptoKit
import LCPContextCore
import Foundation
import XCTest
@testable import LCPContextServices

final class ElevenLabsTranscriptionClientTests: XCTestCase {
    override func setUp() {
        super.setUp()
        ElevenLabsFixtureProtocol.response = [:]
        ElevenLabsFixtureProtocol.apiKey = nil
        ElevenLabsFixtureProtocol.didReceiveRequest = false
        ElevenLabsFixtureProtocol.lastRequest = nil
        ElevenLabsFixtureProtocol.statusCode = 200
    }

    func testConnectionCheckOnlyReadsAccountAndRejectsAnInvalidKey() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ElevenLabsFixtureProtocol.self]
        let client = try ElevenLabsTranscriptionClient(apiKey: "fixture-key", configuration: configuration)
        try await client.checkConnection()
        let request = try XCTUnwrap(ElevenLabsFixtureProtocol.lastRequest)
        XCTAssertEqual(request.url?.absoluteString, "https://api.elevenlabs.io/v1/user")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "xi-api-key"), "fixture-key")
        XCTAssertNil(request.httpBody)
        XCTAssertNil(request.httpBodyStream)

        ElevenLabsFixtureProtocol.statusCode = 401
        ElevenLabsFixtureProtocol.response = ["detail": ["status": "missing_permissions", "message": "Missing user_read permission."]]
        let restricted = try await client.checkConnection()
        XCTAssertEqual(restricted, .accountReadRestricted)
        ElevenLabsFixtureProtocol.response = ["detail": ["status": "invalid_api_key", "message": "Invalid key."]]
        do {
            try await client.checkConnection()
            XCTFail("A rejected account check must fail")
        } catch let error as ElevenLabsTranscriptionError {
            XCTAssertEqual(error, .http(401))
        }
    }

    func testTranscribeSkipsSpacingAndReadsAudioEvents() async throws {
        let audio = Data("fictional-audio".utf8)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let audioURL = directory.appendingPathComponent("lecture.m4a")
        try audio.write(to: audioURL)

        ElevenLabsFixtureProtocol.response = [
            "language_code": "en",
            "audio_duration_secs": 2.5,
            "words": [
                ["type": "word", "start": 0.0, "end": 0.4, "text": "Hello", "speaker_id": "speaker_0"],
                ["type": "spacing", "start": 0.4, "end": 0.5, "text": " "],
                ["type": "word", "start": 0.5, "end": 1.0, "text": "world", "speaker_id": "speaker_0"]
            ],
            "audio_events": [["type": "audio_event", "start": 1.1, "end": 1.4, "text": "door closes"]]
        ]
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ElevenLabsFixtureProtocol.self]
        let client = try ElevenLabsTranscriptionClient(apiKey: "fixture-key", configuration: configuration)

        let result = try await client.transcribe(audioURL: audioURL,
                                                 expectedSize: UInt64(audio.count),
                                                 expectedSHA256: SHA256.hash(data: audio).map { String(format: "%02x", $0) }.joined())

        XCTAssertEqual(result.languageCode, "en")
        // Build 112: words are grouped into sentence-level sections; the words are kept too.
        XCTAssertEqual(result.cues.map(\.text), ["Hello world"])
        XCTAssertEqual(result.cues.map(\.speaker), ["speaker_0"])
        XCTAssertEqual(result.words.map(\.text), ["Hello", "world"])
        XCTAssertEqual(result.audioEvents.map(\.text), ["door closes"])
        XCTAssertEqual(result.duration, 2.5)
        XCTAssertEqual(ElevenLabsFixtureProtocol.apiKey, "fixture-key")
    }

    func testIncompleteWordTimingKeepsEverySpokenWordAndDoesNotInventWordTimes() throws {
        let full = String(repeating: "例 Final answer. ", count: 6_000) + "Ending."
        let badTokens: [Any] = [NSNull(), true, -1, 0.2, 30.0]
        for end in badTokens {
            let data = try JSONSerialization.data(withJSONObject: ["text": full, "words": [
                ["type": "word", "text": "Final", "start": 0.2, "end": end],
                ["type": "word", "text": "answer", "start": 1, "end": 2]
            ]])
            let result = try ElevenLabsTranscriptionClient.parse(data, sourceDuration: 10)
            XCTAssertTrue(result.usesRecordingTiming)
            XCTAssertEqual(result.cues.map(\.text).joined(), full)
            XCTAssertTrue(result.cues.allSatisfy { $0.start == 0 && $0.end == 10 && $0.text.utf8.count <= 65_536 })
        }
    }

    func testAnnotationsAndUntimedPunctuationDoNotInvalidateWordTiming() throws {
        let json = #"{"words":[{"type":"word","start":0,"end":1,"text":"Hello"},{"type":"word","start":1,"end":1,"text":"!"},{"type":"audio_event","text":"noise","start":null,"end":null}],"audio_events":[{"start":1,"end":2,"text":"bell"}]}"#
        let result = try ElevenLabsTranscriptionClient.parse(Data(json.utf8), sourceDuration: 3)
        XCTAssertFalse(result.usesRecordingTiming)
        XCTAssertEqual(result.cues, [TranscriptCue(start: 0, end: 1, text: "Hello!")])
        XCTAssertEqual(result.audioEvents.map(\.text), ["bell"])
        for json in [#"{"words":[{"type":"audio_event","text":"music"}],"text":"(music)"}"#,
                     #"{"text":" ","words":[]}"#, #"{ "transcription_id":"only-an-id" }"#] {
            XCTAssertThrowsError(try ElevenLabsTranscriptionClient.parse(Data(json.utf8), sourceDuration: 3))
        }
    }

    func testGetExistingTranscriptOnlyRequestsTheSpecifiedID() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ElevenLabsFixtureProtocol.self]
        let client = try ElevenLabsTranscriptionClient(apiKey: "fixture", configuration: configuration)
        for invalid in ["", "../user", "a/b", "a?key=other"] {
            do { _ = try await client.retrieveTranscript(id: invalid); XCTFail("Expected invalid ID") }
            catch let error as ElevenLabsTranscriptionError { XCTAssertEqual(error, .invalidTranscriptID) }
        }
        XCTAssertFalse(ElevenLabsFixtureProtocol.didReceiveRequest)
        _ = try await client.retrieveTranscript(id: "fixture-id")
        let request = try XCTUnwrap(ElevenLabsFixtureProtocol.lastRequest)
        XCTAssertEqual(request.url?.absoluteString, "https://api.elevenlabs.io/v1/speech-to-text/transcripts/fixture-id")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
    }

    @MainActor func testPaidResponseSurvivesFailedParsingAndRecoveryCommitsOneCitableRevision() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try ContextRepository(rootURL: root)
        let course = ClassEnrollment(courseCode: "CS 1", title: "Fictional")
        let audio = root.appendingPathComponent("fiction.wav")
        do {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
            let file = try AVAudioFile(forWriting: audio, settings: format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
            buffer.frameLength = 16_000
            memset(try XCTUnwrap(buffer.floatChannelData)[0], 0, 16_000 * MemoryLayout<Float>.size)
            try file.write(from: buffer)
        }
        let bytes = try Data(contentsOf: audio)
        let recording = LectureRecording(classID: course.id, filename: audio.lastPathComponent,
            sizeBytes: UInt64(bytes.count), sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
            localAudioPath: audio.path)
        try repository.update { $0.classes = [course]; $0.recordings = [recording] }
        let work = LocalLectureTranscription(library: root, recording: recording)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ElevenLabsFixtureProtocol.self]
        let client = try ElevenLabsTranscriptionClient(apiKey: "fixture", configuration: configuration)
        let noProvider: () async throws -> ElevenLabsTranscriptionClient = {
            XCTFail("Recovery must not upload audio or need a key")
            throw ElevenLabsTranscriptionError.invalidAPIKey
        }
        ElevenLabsFixtureProtocol.response = ["unexpected": "fictional"]
        do { _ = try await work.prepare(source: .recording) { client }; XCTFail("Expected malformed reply") }
        catch let error as ElevenLabsTranscriptionError { XCTAssertEqual(error, .malformedTranscript) }
        XCTAssertTrue(work.hasSavedResponse)
        XCTAssertEqual(ElevenLabsFixtureProtocol.lastRequest?.httpMethod, "POST")
        do { _ = try await work.prepare(source: .recording, client: noProvider); XCTFail("Malformed saved reply") }
        catch let error as ElevenLabsTranscriptionError { XCTAssertEqual(error, .malformedTranscript) }
        let json = root.appendingPathComponent("existing.json")
        try Data(#"{"text":"Fictional","words":[{"type":"word","text":"Fictional","start":0,"end":0.8,"speaker_id":"speaker_0"}]}"#.utf8).write(to: json)
        let recovered = try await work.prepare(source: .jsonFile(json), client: noProvider)
        try work.save(recovered, in: repository)
        try work.save(recovered, in: repository)
        XCTAssertEqual(repository.state.transcriptRevisions.count, 1)
        let retrieval = RetrievalService(repository: repository)
        let hits = try retrieval.search(ContextQuery(classIDs: [course.id], text: "Fictional"))
        let citation = try XCTUnwrap(hits.results.first?.citation)
        XCTAssertTrue(try retrieval.resolve(citation).text.contains("speaker_0: Fictional"))
        work.finish(recovered)
        XCTAssertFalse(work.hasSavedResponse)
    }

    func testInvalidAudioIdentityIsRejectedBeforeUpload() async throws {
        let audioURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("fictional-audio".utf8).write(to: audioURL)
        defer { try? FileManager.default.removeItem(at: audioURL) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ElevenLabsFixtureProtocol.self]
        let client = try ElevenLabsTranscriptionClient(apiKey: "fixture-key", configuration: configuration)

        do {
            _ = try await client.transcribe(audioURL: audioURL, expectedSize: 1, expectedSHA256: "0")
            XCTFail("A changed recording identity must be rejected before upload")
        } catch let error as ElevenLabsTranscriptionError {
            XCTAssertEqual(error, .invalidAudio)
        }
        XCTAssertFalse(ElevenLabsFixtureProtocol.didReceiveRequest)
    }
}

private final class ElevenLabsFixtureProtocol: URLProtocol {
    static var response: [String: Any] = [:]
    static var apiKey: String?
    static var didReceiveRequest = false
    static var lastRequest: URLRequest?
    static var statusCode = 200

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.didReceiveRequest = true
        Self.lastRequest = request
        Self.apiKey = request.value(forHTTPHeaderField: "xi-api-key")
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.statusCode, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let body = (try? JSONSerialization.data(withJSONObject: Self.response)) ?? Data()
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
