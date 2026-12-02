import Foundation
import XCTest
@testable import LCPContextServices

/// ElevenLabs answers a transcription upload only once the transcript is ready, so a long lecture
/// can go quiet for minutes. A fake URLProtocol plays each scripted outcome; no network is used.
final class ElevenLabsRetryTests: XCTestCase {
    private var audio: URL!

    override func setUpWithError() throws {
        audio = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-retry-\(UUID()).m4a")
        try Data(repeating: 7, count: 4_096).write(to: audio)
        RetryFixtureProtocol.reset()
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: audio) }

    private func client() throws -> ElevenLabsTranscriptionClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RetryFixtureProtocol.self]
        return try ElevenLabsTranscriptionClient(apiKey: "fixture-key", configuration: configuration, retryDelay: .zero)
    }

    func testTheUploadWaitsLongEnoughForALongLecture() async throws {
        XCTAssertEqual(ElevenLabsTranscriptionClient.transcriptionIdleTimeout, 600)
        // A 2-hour lecture at 96 kbps is about 86 MB: about 6 minutes to upload at 2 Mbps, plus processing.
        XCTAssertEqual(ElevenLabsTranscriptionClient.transcriptionResourceTimeout, 10_800)
        RetryFixtureProtocol.script = [.success]
        _ = try await client().upload(audioURL: audio, expectedSize: nil, expectedSHA256: nil)
        XCTAssertEqual(RetryFixtureProtocol.requestTimeouts, [600])
    }

    func testATimeoutIsRetriedOnce() async throws {
        RetryFixtureProtocol.script = [.fail(.timedOut), .success]
        let body = try await client().upload(audioURL: audio, expectedSize: nil, expectedSHA256: nil)
        XCTAssertFalse(body.isEmpty)
        XCTAssertEqual(RetryFixtureProtocol.requests, 2)
    }

    func testADroppedConnectionIsRetriedOnce() async throws {
        RetryFixtureProtocol.script = [.fail(.networkConnectionLost), .success]
        _ = try await client().upload(audioURL: audio, expectedSize: nil, expectedSHA256: nil)
        XCTAssertEqual(RetryFixtureProtocol.requests, 2)
    }

    func testTwoTimeoutsSayElevenLabsTookTooLong() async throws {
        RetryFixtureProtocol.script = [.fail(.timedOut), .fail(.timedOut), .success]
        do {
            _ = try await client().upload(audioURL: audio, expectedSize: nil, expectedSHA256: nil)
            XCTFail("Expected a timeout")
        } catch let error as ElevenLabsTranscriptionError {
            XCTAssertEqual(error, .timedOut)
            XCTAssertTrue(error.localizedDescription.hasPrefix("ElevenLabs took too long to answer"))
        }
        XCTAssertEqual(RetryFixtureProtocol.requests, 2, "Retried once, not in a loop")
    }

    func testNoNetworkIsReportedAsSuchAndNotRetried() async throws {
        RetryFixtureProtocol.script = [.fail(.notConnectedToInternet), .success]
        do {
            _ = try await client().upload(audioURL: audio, expectedSize: nil, expectedSHA256: nil)
            XCTFail("Expected a network error")
        } catch let error as ElevenLabsTranscriptionError {
            XCTAssertEqual(error, .network(URLError.notConnectedToInternet.rawValue))
            XCTAssertTrue(error.localizedDescription.contains("could not reach ElevenLabs"))
            XCTAssertFalse(error.localizedDescription.contains("too long"))
        }
        XCTAssertEqual(RetryFixtureProtocol.requests, 1)
    }

    func testAnHTTPErrorIsNeverRetried() async throws {
        for status in [400, 401, 422, 429] {
            RetryFixtureProtocol.reset()
            RetryFixtureProtocol.script = [.status(status), .success]
            do {
                _ = try await client().upload(audioURL: audio, expectedSize: nil, expectedSHA256: nil)
                XCTFail("Expected HTTP \(status)")
            } catch let error as ElevenLabsTranscriptionError {
                XCTAssertEqual(error, .http(status))
            }
            XCTAssertEqual(RetryFixtureProtocol.requests, 1, "HTTP \(status)")
        }
    }
}

private final class RetryFixtureProtocol: URLProtocol {
    enum Outcome { case success, status(Int), fail(URLError.Code) }
    nonisolated(unsafe) static var script: [Outcome] = []
    nonisolated(unsafe) static var requests = 0
    nonisolated(unsafe) static var requestTimeouts: [TimeInterval] = []

    static func reset() { script = []; requests = 0; requestTimeouts = [] }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests += 1
        Self.requestTimeouts.append(request.timeoutInterval)
        let outcome = Self.script.isEmpty ? .success : Self.script.removeFirst()
        switch outcome {
        case .fail(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case .status(let status):
            respond(status, body: #"{"detail":"fictional"}"#)
        case .success:
            respond(200, body: #"{"language_code":"en","words":[{"type":"word","text":"Fictional","start":0,"end":1}]}"#)
        }
    }

    private func respond(_ status: Int, body: String) {
        let http = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
