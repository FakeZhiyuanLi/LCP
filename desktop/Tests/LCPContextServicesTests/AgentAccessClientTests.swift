import CryptoKit
import Foundation
import XCTest
@testable import LCPContextServices

final class AgentAccessClientTests: XCTestCase {
    private let authKey = Data(repeating: 1, count: 32)

    private func account(_ server: SyncStubServer, _ client: SyncHTTPClient) async throws -> SyncAuthResponse {
        server.addInvite("fictional-invite")
        return try await client.register(SyncRegisterRequest(
            inviteCode: "fictional-invite", userID: "0123456789abcdef0123456789abcdef", username: "fictional-ada", authKey: authKey,
            salt: Data(repeating: 2, count: 16), wrappedKey: Data(repeating: 3, count: 60),
            recoveryWrappedKey: Data(repeating: 4, count: 60), deviceName: "Fictional Mac"))
    }

    private func payload(_ words: [String]) -> Data {
        try! JSONSerialization.data(withJSONObject: [
            "schema_version": 1, "cues": words.enumerated().map { ["start": Double($0.offset), "end": Double($0.offset) + 0.5, "text": $0.element] },
        ], options: [.sortedKeys])
    }

    func testMCPAndAgentURLsSitBesideTheSyncAPI() throws {
        let server = try SyncServerURL("https://sync.example/lcp")
        XCTAssertEqual(server.mcpURL.absoluteString, "https://sync.example/lcp/api/agent/v1/mcp")
        XCTAssertEqual(server.agentURL("/grants").absoluteString, "https://sync.example/lcp/api/agent/v1/grants")
    }

    func testEveryGrantAndShareRoute() async throws {
        let server = SyncStubServer()
        let client = server.client()
        let device = try await account(server, client)
        let classID = UUID()
        let created = try await client.createAgentGrant(token: device.token, AgentGrantRequest(
            authKey: authKey, name: "Fictional agent", classIDs: [classID], startDate: "2026-09-24"))
        XCTAssertEqual(created.grantID.count, 32)
        XCTAssertTrue(created.token.reveal.hasPrefix("lcpa_"))
        XCTAssertEqual(created.classIDs, [classID])
        XCTAssertEqual(created.startDate, "2026-09-24")
        XCTAssertEqual(created.publisherDeviceID, device.deviceID)
        XCTAssertEqual(server.grant(created.grantID)?.classIDs, [classID.uuidString])

        // The token never prints itself.
        XCTAssertFalse(String(describing: created.token).contains(created.token.reveal))
        XCTAssertFalse(String(reflecting: created.token).contains(created.token.reveal))
        XCTAssertFalse(String(describing: created).contains(created.token.reveal))

        let listed = try await client.agentGrants(token: device.token)
        XCTAssertEqual(listed.map(\.grantID), [created.grantID])
        XCTAssertEqual(listed.first?.status, .active)
        XCTAssertEqual(listed.first?.classIDs, [classID])
        XCTAssertEqual(listed.first?.publisherDeviceID, device.deviceID)
        XCTAssertEqual(listed.first?.currentSeq, 0)

        let bytes = payload(["alpha"])
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let put = try await client.putSharePayload(token: device.token, grantID: created.grantID, sha256: digest, data: bytes)
        XCTAssertTrue(put)
        let recordingID = UUID(), revisionID = UUID()
        let generation = AgentShareGeneration(baseSeq: 0, classes: [
            .init(id: classID, courseCode: "FIC 101", title: "Fictional Seminar", term: nil, section: "A", instructor: "Dr. Example"),
        ], recordings: [
            .init(id: recordingID, classID: classID, filename: "fictional.m4a", capturedAt: "2026-10-01T17:00:00Z", timeZoneID: nil,
                  duration: 0.5, retired: false,
                  transcript: .init(revisionID: revisionID, sha256: digest, byteCount: bytes.count, acceptedJobID: "job-fictional")),
        ])
        XCTAssertEqual(generation.payloads, [digest])
        let published = try await client.postShareGeneration(token: device.token, grantID: created.grantID, generation)
        XCTAssertEqual(published.seq, 1)
        XCTAssertEqual(published.chargedBytes, bytes.count)

        server.addAudit(created.grantID, tool: "search_transcripts")
        let usage = try await client.agentGrantUsage(token: device.token, grantID: created.grantID, limit: 20)
        XCTAssertEqual(usage.calls.map(\.tool), ["search_transcripts"])
        XCTAssertEqual(usage.publications.first?.deviceID, device.deviceID)

        let rotated = try await client.rotateAgentGrant(token: device.token, grantID: created.grantID, authKey: authKey)
        XCTAssertNotEqual(rotated.token.reveal, created.token.reveal)
        let publisher = try await client.rebindAgentPublisher(token: device.token, grantID: created.grantID, authKey: authKey)
        XCTAssertEqual(publisher, device.deviceID)
        try await client.revokeAgentGrant(token: device.token, grantID: created.grantID)
        let afterRevoke = try await client.agentGrants(token: device.token)
        XCTAssertEqual(afterRevoke.first?.status, .revoked)
        await assertAgentError(try await client.rotateAgentGrant(token: device.token, grantID: created.grantID, authKey: self.authKey),
                               code: "grant_revoked")
    }

    func testGenerationEncodesTheAgentDTOWithExplicitNulls() throws {
        let classID = UUID(), recordingID = UUID()
        let generation = AgentShareGeneration(baseSeq: 3, classes: [
            .init(id: classID, courseCode: "C", title: "T", term: nil, section: "", instructor: ""),
        ], recordings: [
            .init(id: recordingID, classID: classID, filename: "f.m4a", capturedAt: nil, timeZoneID: nil, duration: nil, retired: true, transcript: nil),
        ])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: try generation.encoded()) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["schema_version", "base_seq", "classes", "recordings", "payloads"])
        let recording = try XCTUnwrap((object["recordings"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(recording.keys), ["id", "classID", "filename", "capturedAt", "timeZoneID", "duration", "retired", "transcript"])
        XCTAssertTrue(recording["transcript"] is NSNull)
        XCTAssertTrue(recording["capturedAt"] is NSNull)
        XCTAssertEqual(recording["id"] as? String, recordingID.uuidString)
        let klass = try XCTUnwrap((object["classes"] as? [[String: Any]])?.first)
        XCTAssertTrue(klass["term"] is NSNull)
    }

    func testAgentErrorCodesHaveUserFacingMessages() async throws {
        for code in ["not_publisher", "stale_base_seq", "outside_grant", "token_expired", "token_revoked", "quota_exceeded",
                     "index_quota_exceeded", "too_many_grants", "grant_revoked", "missing_payloads", "payload_size_mismatch",
                     "payloads_mismatch", "unknown_class", "duplicate_ids", "unsupported_capability", "invalid_payload", "rate_limited",
                     "busy", "not_found", "invalid_credentials", "body_too_large", "server_storage_low", "digest_mismatch"] {
            let message = AgentAccessError.server(SyncServerError(status: 400, code: code)).errorDescription ?? ""
            XCTAssertFalse(message.isEmpty, code)
            XCTAssertFalse(message.contains("_"), "\(code): \(message)")
        }
        XCTAssertTrue(AgentAccessError.server(SyncServerError(status: 403, code: "not_publisher")).errorDescription!.contains("password"))
        XCTAssertTrue(AgentAccessError.server(SyncServerError(status: 409, code: "stale_base_seq")).errorDescription!.contains("another"))

        let server = SyncStubServer()
        let client = server.client()
        let device = try await account(server, client)
        await assertAgentError(try await client.createAgentGrant(token: device.token, AgentGrantRequest(
            authKey: Data(repeating: 9, count: 32), name: "x", classIDs: [UUID()], startDate: nil)), code: "invalid_credentials")
        await assertAgentError(try await client.revokeAgentGrant(token: device.token, grantID: String(repeating: "a", count: 32)), code: "not_found")
        for _ in 0..<20 {
            _ = try await client.createAgentGrant(token: device.token, AgentGrantRequest(authKey: authKey, name: "x", classIDs: [UUID()], startDate: nil))
        }
        await assertAgentError(try await client.createAgentGrant(token: device.token, AgentGrantRequest(
            authKey: authKey, name: "x", classIDs: [UUID()], startDate: nil)), code: "too_many_grants")
    }

    func testAgentRoutesBackOffOn429() async throws {
        let server = SyncStubServer()
        let sleeps = SleepRecorder()
        let client = server.client(sleeps: sleeps)
        let device = try await account(server, client)
        server.inject("GET", pathSuffix: "/api/agent/v1/grants", status: 429, headers: ["Retry-After": "5"], body: ["error": "rate_limited"])
        let grants = try await client.agentGrants(token: device.token)
        XCTAssertTrue(grants.isEmpty)
        let delays = await sleeps.delays
        XCTAssertEqual(delays, [5])
    }

    private func assertAgentError<T>(_ expression: @autoclosure () async throws -> T, code: String,
                                     file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await expression()
            XCTFail("expected \(code)", file: file, line: line)
        } catch AgentAccessError.server(let failure) {
            XCTAssertEqual(failure.code, code, file: file, line: line)
        } catch { XCTFail("unexpected \(error)", file: file, line: line) }
    }
}
