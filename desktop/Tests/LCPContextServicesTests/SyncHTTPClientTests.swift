import CryptoKit
import Foundation
import XCTest
@testable import LCPContextServices

final class SyncHTTPClientTests: XCTestCase {
    private let userID = "0123456789abcdef0123456789abcdef"
    private let libraryID = "abcdefabcdefabcdefabcdefabcdefab"

    private func registerFictionalAccount(_ server: SyncStubServer, client: SyncHTTPClient,
                                          authKey: Data = Data(repeating: 1, count: 32)) async throws -> SyncAuthResponse {
        server.addInvite("fictional-invite")
        return try await client.register(SyncRegisterRequest(
            inviteCode: "fictional-invite", userID: userID, username: "fictional-ada", authKey: authKey,
            salt: Data(repeating: 2, count: 16), wrappedKey: Data(repeating: 3, count: 60),
            recoveryWrappedKey: Data(repeating: 4, count: 60), deviceName: "Fictional Mac"))
    }

    func testServerURLIsHTTPSOnlyAndUsesTheAPIPrefix() throws {
        XCTAssertEqual(try SyncServerURL("https://sync.example").apiBase.absoluteString, "https://sync.example/api/sync/v1")
        XCTAssertEqual(try SyncServerURL(" https://sync.example/ ").apiBase.absoluteString, "https://sync.example/api/sync/v1")
        XCTAssertEqual(try SyncServerURL("https://sync.example:8443/api/sync/v1/").apiBase.absoluteString,
                       "https://sync.example:8443/api/sync/v1")
        XCTAssertEqual(try SyncServerURL("https://sync.example").displayString, "https://sync.example")
        for invalid in ["http://sync.example", "sync.example", "https://user:secret@sync.example", "https://sync.example/?a=b",
                        "https://sync.example/#x", "ftp://sync.example", "", "https://"] {
            XCTAssertThrowsError(try SyncServerURL(invalid), invalid) { XCTAssertEqual($0 as? SyncError, .invalidServerURL) }
        }
    }

    func testAccountRoutes() async throws {
        let server = SyncStubServer()
        let client = server.client()
        let registered = try await registerFictionalAccount(server, client: client)
        XCTAssertTrue(registered.token.hasPrefix("lcps_"))
        XCTAssertEqual(registered.userID, userID)
        XCTAssertNotNil(registered.loginMarker)
        XCTAssertEqual(registered.serverEpoch, server.serverEpoch)

        let salt = try await client.prelogin(username: "fictional-ada")
        XCTAssertEqual(salt, Data(repeating: 2, count: 16))
        let login = try await client.login(SyncLoginRequest(username: "fictional-ada", authKey: Data(repeating: 1, count: 32),
                                                            deviceName: "Second Fictional Mac", loginMarker: registered.loginMarker))
        XCTAssertEqual(login.wrappedKey, Data(repeating: 3, count: 60))
        XCTAssertEqual(login.recoveryWrappedKey, Data(repeating: 4, count: 60))
        XCTAssertEqual(server.receivedLoginMarkers.last ?? nil, registered.loginMarker)

        let account = try await client.account(token: login.token)
        XCTAssertEqual(account.username, "fictional-ada")
        XCTAssertEqual(account.quotaBytes, 250 * 1_024 * 1_024)
        XCTAssertNil(account.deleteDueAt)

        let devices = try await client.devices(token: login.token)
        XCTAssertEqual(devices.count, 2)
        XCTAssertEqual(devices.filter(\.current).map(\.deviceID), [login.deviceID])
        try await client.revokeDevice(token: login.token, deviceID: registered.deviceID, authKey: Data(repeating: 1, count: 32))
        await assertServerError(try await client.account(token: registered.token), status: 401, code: "unauthorized")

        let changed = try await client.changePassword(token: login.token, SyncPasswordChangeRequest(
            currentAuthKey: Data(repeating: 1, count: 32), newSalt: Data(repeating: 5, count: 16),
            newAuthKey: Data(repeating: 6, count: 32), newWrappedKey: Data(repeating: 7, count: 60)))
        XCTAssertEqual(changed.wrappedKey, Data(repeating: 7, count: 60))
        XCTAssertEqual(changed.recoveryWrappedKey, Data(repeating: 4, count: 60))
        await assertServerError(try await client.account(token: login.token), status: 401, code: "unauthorized")

        try await client.logout(token: changed.token)
        await assertServerError(try await client.account(token: changed.token), status: 401, code: "unauthorized")

        server.addResetCode("fictional-reset-code", for: "fictional-ada")
        let reset = try await client.completeReset(SyncResetRequest(resetCode: "fictional-reset-code", newSalt: Data(repeating: 8, count: 16),
                                                                    newAuthKey: Data(repeating: 9, count: 32), newWrappedKey: nil))
        XCTAssertEqual(reset.userID, userID)
        XCTAssertEqual(reset.wrappedKey, Data(repeating: 7, count: 60), "omitting new_wrapped_key keeps the stored wrap")
        XCTAssertNotNil(reset.loginMarker)

        let due = try await client.deleteAccount(token: reset.token, authKey: Data(repeating: 9, count: 32), username: "fictional-ada")
        XCTAssertEqual(due, server.now + 7 * 86_400)
        await assertServerError(try await client.login(SyncLoginRequest(username: "fictional-ada", authKey: Data(repeating: 9, count: 32),
                                                                         deviceName: "Mac", loginMarker: nil)),
                                status: 403, code: "account_pending_deletion")
    }

    func testDataRoutes() async throws {
        let server = SyncStubServer()
        let client = server.client()
        let token = try await registerFictionalAccount(server, client: client).token
        let manifest = Data("fictional sealed manifest".utf8), payload = Data("fictional sealed payload".utf8)
        let manifestID = SyncBlobCipher.blobID(of: manifest), payloadID = SyncBlobCipher.blobID(of: payload)

        let missingBefore = try await client.missingBlobs(token: token, libraryID: libraryID, ids: [manifestID, payloadID])
        XCTAssertEqual(missingBefore, [manifestID, payloadID])
        let createdManifest = try await client.putBlob(token: token, libraryID: libraryID, blobID: manifestID, data: manifest)
        XCTAssertTrue(createdManifest)
        let createdPayload = try await client.putBlob(token: token, libraryID: libraryID, blobID: payloadID, data: payload)
        XCTAssertTrue(createdPayload)
        let repeated = try await client.putBlob(token: token, libraryID: libraryID, blobID: payloadID, data: payload)
        XCTAssertFalse(repeated)
        let headSize = try await client.headBlob(token: token, libraryID: libraryID, blobID: payloadID)
        XCTAssertEqual(headSize, payload.count)
        let headAbsent = try await client.headBlob(token: token, libraryID: libraryID, blobID: String(repeating: "0", count: 64))
        XCTAssertNil(headAbsent)
        let downloaded = try await client.getBlob(token: token, libraryID: libraryID, blobID: manifestID)
        XCTAssertEqual(downloaded, manifest)
        let missingAfter = try await client.missingBlobs(token: token, libraryID: libraryID, ids: [manifestID, payloadID])
        XCTAssertEqual(missingAfter, [])

        let posted = try await client.postGeneration(token: token, libraryID: libraryID, manifestBlobID: manifestID,
                                                     referencedBlobIDs: [manifestID, payloadID], baseSeq: 0)
        XCTAssertEqual(posted.seq, 1)
        XCTAssertEqual(posted.serverEpoch, server.serverEpoch)
        let second = try await client.postGeneration(token: token, libraryID: libraryID, manifestBlobID: manifestID,
                                                     referencedBlobIDs: [manifestID], baseSeq: 1)
        XCTAssertEqual(second.seq, 2)
        await assertServerError(try await client.postGeneration(token: token, libraryID: libraryID, manifestBlobID: manifestID,
                                                                referencedBlobIDs: [manifestID], baseSeq: 1),
                                status: 409, code: "stale_base_seq", latestSeq: 2)

        let list = try await client.generations(token: token, libraryID: libraryID, limit: 10)
        XCTAssertEqual(list.latestSeq, 2)
        XCTAssertEqual(list.generations.map(\.seq), [2, 1])
        XCTAssertEqual(list.generations.last?.manifestBlobID, manifestID)
        XCTAssertEqual(list.generations.last?.blobCount, 2)
        XCTAssertEqual(list.serverEpoch, server.serverEpoch)
        let older = try await client.generations(token: token, libraryID: libraryID, limit: 10, beforeSeq: 2)
        XCTAssertEqual(older.generations.map(\.seq), [1])

        let libraries = try await client.libraries(token: token)
        XCTAssertEqual(libraries.libraries.map(\.libraryID), [libraryID])
        XCTAssertEqual(libraries.libraries.first?.latestSeq, 2)
        XCTAssertEqual(libraries.libraries.first?.generationCount, 2)
        XCTAssertEqual(libraries.serverEpoch, server.serverEpoch)

        let authKey = Data(repeating: 1, count: 32)
        await assertServerError(try await client.expireGenerations(token: token, libraryID: libraryID, authKey: authKey, seqs: [2]),
                                status: 409, code: "latest_generation", latestSeq: 2)
        let expired = try await client.expireGenerations(token: token, libraryID: libraryID, authKey: authKey, seqs: [1])
        XCTAssertEqual(expired, [1])
        let expiredBefore = try await client.expireGenerations(token: token, libraryID: libraryID, authKey: authKey,
                                                               beforeSeq: 3, includeLatest: true)
        XCTAssertEqual(expiredBefore, [2])
        try await client.deleteLibrary(token: token, libraryID: libraryID, authKey: authKey)
        await assertServerError(try await client.generations(token: token, libraryID: libraryID), status: 404, code: "not_found")
    }

    func testEveryServerErrorCodeHasAUserFacingMessage() async throws {
        let codes = ["invalid_request", "unauthorized", "invalid_credentials", "invalid_invite", "invites_disabled",
                     "username_taken", "user_id_taken", "invalid_reset_code", "account_pending_deletion", "credentials_changed",
                     "slow_down", "busy", "not_found", "invalid_id", "length_required", "body_too_large", "incomplete_body",
                     "digest_mismatch", "quota_exceeded", "server_storage_low", "duplicate_blob_ids", "manifest_not_referenced",
                     "missing_blobs", "stale_base_seq", "latest_generation", "method_not_allowed", "http_error", "internal_error",
                     "rate_limited", "grant_revoked", "too_many_grants", "unsupported_capability", "invalid_payload", "duplicate_ids",
                     "not_publisher", "outside_grant", "missing_payloads", "payload_size_mismatch", "index_quota_exceeded"]
        var messages = Set<String>()
        for code in codes {
            let message = SyncServerError(status: 400, code: code).errorDescription ?? ""
            XCTAssertFalse(message.isEmpty, code)
            XCTAssertFalse(message.contains("_"), "\(code) leaks its raw code: \(message)")
            messages.insert(message)
        }
        XCTAssertGreaterThan(messages.count, 30, "codes map to specific messages")
        XCTAssertFalse((SyncServerError(status: 418, code: "something_new").errorDescription ?? "").isEmpty)

        let server = SyncStubServer()
        let client = server.client()
        server.addInvite("fictional-invite")
        await assertServerError(try await client.register(SyncRegisterRequest(
            inviteCode: "wrong-invite", userID: userID, username: "fictional-ada", authKey: Data(repeating: 1, count: 32),
            salt: Data(repeating: 2, count: 16), wrappedKey: Data(repeating: 3, count: 60),
            recoveryWrappedKey: Data(repeating: 4, count: 60), deviceName: "Mac")), status: 403, code: "invalid_invite")
        server.inject("PUT", pathSuffix: String(repeating: "a", count: 64), status: 507, body: ["error": "quota_exceeded"])
        do {
            _ = try await client.putBlob(token: "lcps_fictional", libraryID: libraryID, blobID: String(repeating: "a", count: 64), data: Data())
            XCTFail("expected quota error")
        } catch {
            XCTAssertEqual((error as? SyncError)?.serverCode, "quota_exceeded")
            XCTAssertTrue(error.localizedDescription.contains("quota") || error.localizedDescription.contains("storage"))
        }
        server.inject("POST", pathSuffix: "/generations", status: 400, body: ["error": "missing_blobs", "missing": ["ab"]])
        do {
            _ = try await client.postGeneration(token: "t", libraryID: libraryID, manifestBlobID: "m", referencedBlobIDs: ["m"], baseSeq: 0)
            XCTFail("expected missing blobs")
        } catch SyncError.server(let failure) {
            XCTAssertEqual(failure.missing, ["ab"])
        }
    }

    func testBacksOffOn429HonouringRetryAfterAndOn503() async throws {
        let server = SyncStubServer()
        let sleeps = SleepRecorder()
        let client = server.client(sleeps: sleeps)
        let token = try await registerFictionalAccount(server, client: client).token
        server.inject("GET", pathSuffix: "/account", status: 429, headers: ["Retry-After": "7"], body: ["error": "slow_down"])
        server.inject("GET", pathSuffix: "/account", status: 503, body: ["error": "busy"])
        server.inject("GET", pathSuffix: "/account", status: 503, headers: ["Retry-After": "3"], body: ["error": "busy"])
        let account = try await client.account(token: token)
        XCTAssertEqual(account.userID, userID)
        let delays = await sleeps.delays
        XCTAssertEqual(delays, [7, 2, 3])
        XCTAssertEqual(server.recorded("GET", "/account").count, 4)

        // Retry-After is capped, and the client gives up with the mapped error after its attempts.
        for _ in 0..<4 { server.inject("GET", pathSuffix: "/account", status: 429, headers: ["Retry-After": "86400"], body: ["error": "busy"]) }
        await assertServerError(try await client.account(token: token), status: 429, code: "busy")
        let capped = await sleeps.delays.dropFirst(3)
        XCTAssertEqual(Array(capped), [60, 60, 60])
    }

    func testRedirectsAreRefused() async throws {
        let server = SyncStubServer()
        let other = SyncStubServer()
        let client = server.client()
        server.inject("GET", pathSuffix: "/account", status: 302,
                      redirectTo: URL(string: "https://\(other.host)/api/sync/v1/account")!)
        do {
            _ = try await client.account(token: "lcps_fictional")
            XCTFail("a redirect must be refused")
        } catch { XCTAssertEqual(error as? SyncError, .redirectRefused) }
        XCTAssertTrue(other.recordedRequests().isEmpty)
        server.inject("GET", pathSuffix: "/account", status: 307, headers: ["Location": "https://\(other.host)/"])
        do {
            _ = try await client.account(token: "lcps_fictional")
            XCTFail("a 3xx response must be refused")
        } catch { XCTAssertEqual(error as? SyncError, .redirectRefused) }
    }

    func testResponsesAreBounded() async throws {
        let server = SyncStubServer()
        let client = server.client()
        server.inject("GET", pathSuffix: "/account", status: 200, headers: ["Content-Type": "application/json"],
                      rawBody: Data(repeating: 0x20, count: 2 * 1_024 * 1_024))
        do {
            _ = try await client.account(token: "lcps_fictional")
            XCTFail("an oversized response must be refused")
        } catch { XCTAssertEqual(error as? SyncError, .responseTooLarge) }
        server.inject("GET", pathSuffix: "/account", status: 200, rawBody: Data("not json".utf8))
        do {
            _ = try await client.account(token: "lcps_fictional")
            XCTFail("invalid JSON must be refused")
        } catch { XCTAssertEqual(error as? SyncError, .invalidResponse) }
    }

    private func assertServerError<T>(_ expression: @autoclosure () async throws -> T, status: Int, code: String,
                                      latestSeq: Int? = nil, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await expression()
            XCTFail("expected \(code)", file: file, line: line)
        } catch SyncError.server(let failure) {
            XCTAssertEqual(failure.status, status, file: file, line: line)
            XCTAssertEqual(failure.code, code, file: file, line: line)
            if let latestSeq { XCTAssertEqual(failure.latestSeq, latestSeq, file: file, line: line) }
        } catch { XCTFail("unexpected \(error)", file: file, line: line) }
    }
}
