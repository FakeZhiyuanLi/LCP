import XCTest
import LCPContextServices
@testable import LCPDesktop

@MainActor
final class ElevenLabsConnectionTests: XCTestCase {
    func testExistingKeyReplacementRecheckAndDisconnect() async throws {
        let service = "org.lcp.tests.elevenlabs.\(UUID().uuidString)"
        let connection = ElevenLabsCredentials(service: service) { key in
            guard key == "fixture-scribe-key" else { throw ElevenLabsTranscriptionError.http(401) }
            return .accountVerified
        }
        addTeardownBlock { try await connection.removeAsync() }
        await connection.refreshStatus()
        XCTAssertEqual(connection.status, .disconnected)
        try await connection.checkAndSave("fixture-scribe-key")
        let verified = connection.status
        guard case .verified = verified else { return XCTFail("Expected a checked key") }

        // A new app session can discover an existing key without a provider request.
        let reopened = ElevenLabsCredentials(service: service) { _ in
            throw ElevenLabsTranscriptionError.http(403)
        }
        await reopened.refreshStatus()
        XCTAssertEqual(reopened.status, .saved)
        do {
            try await reopened.checkSavedKey()
            XCTFail("The provider rejected the stored key")
        } catch let error as ElevenLabsTranscriptionError {
            XCTAssertEqual(error, .http(403))
        }
        XCTAssertEqual(reopened.status, .checkFailed)

        do {
            try await connection.checkAndSave("invalid-replacement")
            XCTFail("The provider rejected the replacement")
        } catch let error as ElevenLabsTranscriptionError {
            XCTAssertEqual(error, .http(401))
        }
        let keyForTranscription = try await connection.apiKeyAsync()
        XCTAssertEqual(keyForTranscription, "fixture-scribe-key")
        XCTAssertEqual(connection.status, verified)
        try await connection.checkSavedKey()
        let restricted = ElevenLabsCredentials(service: service) { _ in .accountReadRestricted }
        try await restricted.checkAndSave("fixture-restricted-key")
        XCTAssertEqual(restricted.status, .accountReadRestricted)
        await restricted.refreshStatus()
        XCTAssertEqual(restricted.status, .accountReadRestricted)
        let restrictedKey = try await restricted.apiKeyAsync()
        XCTAssertEqual(restrictedKey, "fixture-restricted-key")
        try await connection.removeAsync()
        await reopened.refreshStatus()
        XCTAssertEqual(reopened.status, .disconnected)
    }
}
