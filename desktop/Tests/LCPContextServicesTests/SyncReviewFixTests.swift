import CryptoKit
import Foundation
import LCPContextCore
import XCTest
@testable import LCPContextServices

@MainActor
final class SyncReviewFixTests: XCTestCase {
    private var libraries: [SyncTestLibrary] = []
    private let password = "fictional amber orchard 42"

    override func tearDown() async throws { for library in libraries { library.remove() } }

    private func library(populate: Bool = true) throws -> SyncTestLibrary {
        let value = try SyncTestLibrary()
        libraries.append(value)
        if populate { try value.populate() }
        return value
    }

    private func register(_ library: SyncTestLibrary, _ server: SyncStubServer) async throws {
        server.addInvite("fictional-invite")
        _ = try await library.account(server).register(inviteCode: "fictional-invite", username: "fictional-ada", password: password)
    }

    /// M6: a revision the library's rules reject is set aside, not a failed restore.
    func testARevisionTheLibraryWouldRejectBecomesUnavailable() throws {
        let source = try library()
        var projection = SyncProjection(state: source.repository.state)
        let bad = try XCTUnwrap(projection.transcriptRevisions.firstIndex { $0.id == source.revisionIDs[1] })
        projection.transcriptRevisions[bad].duration = 0.25 // shorter than its cues: validate would refuse it
        var transcripts: [String: ParsedTranscript] = [:]
        for revision in source.repository.state.transcriptRevisions {
            transcripts[revision.content.sha256] = ParsedTranscript(try source.repository.payloadData(revision.content))
        }
        let (state, unavailable) = SyncRestoreService.rebuild(projection, transcripts: transcripts, currentOnly: false)
        XCTAssertEqual(unavailable.map(\.revisionID), [source.revisionIDs[1]])
        XCTAssertFalse(state.transcriptRevisions.contains { $0.id == source.revisionIDs[1] })
        XCTAssertNil(state.recordings.first { $0.id == source.recordingIDs[0] }?.currentTranscriptRevisionID)
        XCTAssertTrue(state.transcriptRevisions.allSatisfy(ContextRepository.transcriptRevisionIsValid))
    }

    /// M6: the timing flag survives backup and restore exactly as a real ElevenLabs save stores it.
    func testElevenLabsTimingFlagRoundTripsThroughBackupAndRestore() async throws {
        let server = SyncStubServer()
        let source = try library(populate: false)
        try await register(source, server)
        let timedResponse = Data(#"{"language_code":"en","audio_duration_secs":4,"words":[{"text":"Fictional","start":0.1,"end":0.6,"type":"word"},{"text":" ","start":0.6,"end":0.7,"type":"spacing"},{"text":"lecture","start":0.7,"end":1.2,"type":"word"}]}"#.utf8)
        let untimedResponse = Data(#"{"language_code":"en","audio_duration_secs":4,"text":"Fictional untimed lecture text."}"#.utf8)
        let course = ClassEnrollment(title: "Fictional Timing")
        var recordings: [LectureRecording] = []
        for index in 0..<2 {
            recordings.append(LectureRecording(classID: course.id, filename: "fictional-timing-\(index).m4a", sizeBytes: 10,
                                               sha256: String(repeating: "\(index + 5)", count: 64)))
        }
        try source.repository.update { $0.classes = [course]; $0.recordings = recordings }
        for (recording, response) in zip(recordings, [timedResponse, untimedResponse]) {
            let transcript = try ElevenLabsTranscriptionClient.parse(response, sourceDuration: 4)
            let prepared = LocalLectureTranscription.Prepared(transcript: transcript, responseHash: String(repeating: "f", count: 64), pendingHash: nil)
            try LocalLectureTranscription(library: source.root, recording: recording).save(prepared, in: source.repository)
        }
        let saved = source.repository.state.transcriptRevisions
        XCTAssertEqual(Set(saved.map(\.usesRecordingTiming)), [false, true])
        for revision in saved {
            let payload = try JSONSerialization.jsonObject(with: source.repository.payloadData(revision.content)) as? [String: Any]
            XCTAssertEqual(payload?["uses_recording_timing"] as? Bool, revision.usesRecordingTiming)
        }
        _ = try await source.backUp(server)
        let restore = SyncRestoreService(client: server.client(), ledger: source.ledger, secrets: source.secrets)
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("LCPSyncWork-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        let plan = try await restore.prepare(libraryID: source.ledger.binding!.libraryID, workDirectory: work)
        let target = try library(populate: false)
        try await SyncRestoreService.install(plan, into: target.repository, currentRevisionsOnly: false)
        for revision in saved {
            XCTAssertEqual(target.repository.state.transcriptRevisions.first { $0.id == revision.id }?.usesRecordingTiming,
                           revision.usesRecordingTiming)
        }
        // A feed payload has no key; its revision has nil, and so does the restored one.
        XCTAssertNil(ParsedTranscript(Data(#"{"cues":[{"start":0,"end":1,"text":"x"}]}"#.utf8))?.usesRecordingTiming)
    }

    /// L6: a rebuilt state installs only into a new, empty library.
    func testRebuiltStateNeverReplacesAnExistingLibrary() async throws {
        let existing = try library()
        let before = existing.repository.state
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("LCPSyncWork-\(UUID().uuidString)")
        do {
            try await existing.repository.restoreRebuiltStateInBackground(ContextState(), payloadsFrom: work,
                                                                         expectedRevision: existing.repository.state.revision)
            XCTFail("a library with content must be refused")
        } catch { XCTAssertNotNil(error as? ContextRepositoryError) }
        XCTAssertEqual(existing.repository.state, before)
    }

    /// L12: decrypted transcripts never stay behind when preparation fails.
    func testFailedPreparationRemovesTheWorkDirectory() async throws {
        let server = SyncStubServer()
        let source = try library()
        try await register(source, server)
        _ = try await source.backUp(server)
        let libraryID = source.ledger.binding!.libraryID
        let manifest = try XCTUnwrap(server.generations(of: libraryID).last?.manifestBlobID)
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("LCPSyncWork-\(UUID().uuidString)")
        // The first two payloads are decrypted and written, then the third keeps failing.
        let last = source.repository.state.transcriptRevisions[2].content.sha256
        let lastBlob = try XCTUnwrap(source.ledger.payloadBlobs[last])
        for _ in 0..<4 { server.inject("GET", pathSuffix: "/blobs/" + lastBlob, status: 503, body: ["error": "busy"]) }
        let restore = SyncRestoreService(client: server.client(), ledger: source.ledger, secrets: source.secrets)
        do {
            _ = try await restore.prepare(libraryID: libraryID, workDirectory: work)
            XCTFail("a busy server fails preparation")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: work.path))

        try FileManager.default.createDirectory(at: work.appendingPathComponent("payloads"), withIntermediateDirectories: true)
        try Data("fictional leftover".utf8).write(to: work.appendingPathComponent("payloads/leftover.blob"))
        server.corruptBlob(manifest)
        do {
            _ = try await restore.prepare(libraryID: libraryID, workDirectory: work)
            XCTFail("a damaged manifest fails preparation")
        } catch { XCTAssertEqual(error as? SyncRestoreError, .damagedManifest) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: work.path))
    }

    /// L10: nothing is registered until the student confirms saving the recovery secret.
    func testSignUpRegistersOnlyAfterTheRecoverySecretIsConfirmed() async throws {
        let server = SyncStubServer()
        server.addInvite("fictional-invite")
        let mac = try library(populate: false)
        let pending = try await mac.account(server).prepareRegistration(inviteCode: "fictional-invite", username: "fictional-ada",
                                                                         password: password)
        XCTAssertEqual(pending.recoverySecret.displayString.split(separator: "-").count, 8)
        XCTAssertTrue(server.recordedRequests().isEmpty, "preparing contacts no server")
        XCTAssertNil(mac.ledger.binding)
        XCTAssertNil(try mac.secrets.read(.dataKey))
        try await mac.account(server).completeRegistration(pending)
        XCTAssertTrue(mac.account(server).isSignedIn)
        let user = try XCTUnwrap(server.users.values.first)
        XCTAssertEqual(try SyncKeyWrap.unwrap(user.recoveryWrappedKey, with: pending.recoverySecret.wrappingKey,
                                              kind: .recovery, userID: user.userID).bytes, try mac.secrets.read(.dataKey))
    }

    /// L4: nginx's 429 has no JSON body and no Retry-After; it is still rate limiting.
    func testBodilessRateLimitIsReportedAsRateLimited() async throws {
        let server = SyncStubServer()
        let sleeps = SleepRecorder()
        let client = server.client(sleeps: sleeps)
        for _ in 0..<4 { server.inject("GET", pathSuffix: "/account", status: 429, rawBody: Data("<html>429</html>".utf8)) }
        do {
            _ = try await client.account(token: "lcps_fictional")
            XCTFail("rate limited")
        } catch {
            XCTAssertEqual((error as? SyncError)?.serverCode, "rate_limited")
            XCTAssertFalse(error.localizedDescription.contains("HTTP"))
        }
        let delays = await sleeps.delays
        XCTAssertEqual(delays, [1, 2, 4])
    }
}
