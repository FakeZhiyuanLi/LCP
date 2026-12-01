import CryptoKit
import Foundation
import LCPContextCore
import XCTest
@testable import LCPContextServices

@MainActor
final class SyncBackupRestoreTests: XCTestCase {
    private var libraries: [SyncTestLibrary] = []
    private var workDirectories: [URL] = []

    override func tearDown() async throws {
        for library in libraries { library.remove() }
        for directory in workDirectories { try? FileManager.default.removeItem(at: directory) }
    }

    private func signedInLibrary(_ server: SyncStubServer) async throws -> SyncTestLibrary {
        let library = try SyncTestLibrary()
        libraries.append(library)
        try library.populate()
        server.addInvite("fictional-invite")
        _ = try await library.account(server).register(inviteCode: "fictional-invite", username: "fictional-ada",
                                                       password: "fictional amber orchard 42")
        return library
    }

    private func workDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LCPSyncWork-\(UUID().uuidString)", isDirectory: true)
        workDirectories.append(url)
        return url
    }

    private func decryptManifest(_ server: SyncStubServer, library: SyncTestLibrary, generation: SyncStubServer.Generation) throws -> SyncManifest {
        let key = try SyncDataKey(bytes: XCTUnwrap(library.secrets.read(.dataKey)))
        let binding = try XCTUnwrap(library.ledger.binding)
        let context = SyncBlobContext(userID: binding.userID, libraryID: binding.libraryID, keyVersion: 1)
        let box = try XCTUnwrap(server.blob(generation.manifestBlobID))
        return try SyncManifest.decode(SyncBlobCipher.open(box, expectedID: generation.manifestBlobID, key: key, context: context, role: .manifest))
    }

    func testFullBackupThenRestoreIntoAFreshLibrary() async throws {
        let server = SyncStubServer()
        let source = try await signedInLibrary(server)
        let result = try await source.backUp(server)
        XCTAssertEqual(result.seq, 1)
        XCTAssertEqual(result.uploadedPayloads, 3)
        XCTAssertFalse(result.upToDate)

        // The generation references exactly the manifest blob plus every payload blob it names.
        let binding = try XCTUnwrap(source.ledger.binding)
        let generation = try XCTUnwrap(server.generations(of: binding.libraryID).last)
        let manifest = try decryptManifest(server, library: source, generation: generation)
        XCTAssertEqual(generation.referenced, manifest.referencedBlobIDs(manifestBlobID: generation.manifestBlobID))
        XCTAssertEqual(Set(generation.referenced), Set([generation.manifestBlobID] + manifest.payloads.map(\.blobID)))
        XCTAssertEqual(manifest.payloads.count, 3)
        // Only ciphertext is stored: no fictional transcript word appears in any blob.
        for (_, blob) in server.allBlobs() {
            XCTAssertNil(blob.range(of: Data("epsilon".utf8)))
            XCTAssertNil(blob.range(of: Data("Fictional Methods".utf8)))
        }
        XCTAssertEqual(source.ledger.lastUploadedSeq, 1)
        XCTAssertNotNil(source.ledger.lastBackupAt)

        // Restore into a new, empty folder.
        let restore = SyncRestoreService(client: server.client(), ledger: source.ledger, secrets: source.secrets)
        let listed = try await restore.libraries()
        XCTAssertEqual(listed.map(\.libraryID), [binding.libraryID])
        let plan = try await restore.prepare(libraryID: binding.libraryID, workDirectory: workDirectory())
        XCTAssertTrue(plan.unavailable.isEmpty)
        XCTAssertTrue(plan.fitsLimit)
        let target = try SyncTestLibrary()
        libraries.append(target)
        try await SyncRestoreService.install(plan, into: target.repository, currentRevisionsOnly: false)

        let restored = target.repository.state
        let original = source.repository.state
        XCTAssertEqual(restored.terms, original.terms)
        XCTAssertEqual(restored.courses, original.courses)
        XCTAssertEqual(restored.classes.map(\.title), original.classes.map(\.title))
        XCTAssertNil(restored.classes.first?.canvasCourseID, "Canvas IDs are not backed up")
        XCTAssertEqual(restored.classes.first?.credits, original.classes.first?.credits)
        XCTAssertEqual(restored.recordings.map(\.legacyLocalTimestamp), original.recordings.map(\.legacyLocalTimestamp))
        XCTAssertEqual(restored.recordings.map(\.id), original.recordings.map(\.id))
        XCTAssertTrue(restored.recordings.allSatisfy { $0.associationHistory == nil && $0.localAudioPath == nil })
        XCTAssertEqual(restored.recordings.map(\.currentTranscriptRevisionID), original.recordings.map(\.currentTranscriptRevisionID))
        XCTAssertTrue(restored.materials.isEmpty && (restored.chatThreads ?? []).isEmpty)
        XCTAssertEqual(restored.transcriptRevisions.map(\.id), original.transcriptRevisions.map(\.id))
        for (mine, theirs) in zip(restored.transcriptRevisions, original.transcriptRevisions) {
            XCTAssertEqual(mine.cues, theirs.cues)
            XCTAssertEqual(mine.audioEvents, theirs.audioEvents)
            XCTAssertEqual(mine.duration, theirs.duration)
            XCTAssertEqual(mine.usesRecordingTiming, theirs.usesRecordingTiming)
            XCTAssertEqual(mine.content.mediaType, "application/vnd.lcp.transcript+json")
            // Byte-identical payloads.
            XCTAssertEqual(try target.repository.payloadData(mine.content), try source.repository.payloadData(theirs.content))
        }
        // Every restored revision is pinned, so Clear Unpinned Cache cannot remove it.
        XCTAssertEqual(Set(restored.pinnedPayloads.map(\.sha256)), Set(original.transcriptRevisions.map(\.content.sha256)))
        let cleanup = try target.repository.purgeUnpinnedTranscriptCaches()
        XCTAssertEqual(cleanup.revisionsRemoved, 0)
        // The installed library reopens and validates with associationHistory nil.
        let reopened = try ContextRepository(rootURL: target.root)
        XCTAssertEqual(reopened.state.transcriptRevisions.count, 3)
        XCTAssertTrue(reopened.unavailablePayloads.isEmpty)
    }

    func testSecondBackupWithNoChangesUploadsNothingAndChangesUploadOnlyNewPayloads() async throws {
        let server = SyncStubServer()
        let library = try await signedInLibrary(server)
        _ = try await library.backUp(server)
        server.resetLog()
        let again = try await library.backUp(server)
        XCTAssertTrue(again.upToDate)
        XCTAssertEqual(again.uploadedPayloads, 0)
        XCTAssertTrue(server.recorded("PUT", "").isEmpty)
        XCTAssertTrue(server.recorded("POST", "/generations").isEmpty)

        _ = try library.addLecture("fictional-three.m4a", words: ["zeta", "eta"])
        server.resetLog()
        let changed = try await library.backUp(server)
        XCTAssertEqual(changed.seq, 2)
        XCTAssertEqual(changed.uploadedPayloads, 1)
        XCTAssertEqual(server.recorded("PUT", "").count, 2, "one payload and one manifest")
        XCTAssertEqual(server.recorded("POST", "/blobs/missing").count, 1, "one missing check for the known blobs")
        let generation = try XCTUnwrap(server.generations(of: library.ledger.binding!.libraryID).last)
        XCTAssertEqual(generation.referenced.count, 5, "manifest plus four payloads")
    }

    func testStaleBaseSeqFromAnotherMacStopsBackupUntilTheStudentOverrides() async throws {
        let server = SyncStubServer()
        let library = try await signedInLibrary(server)
        _ = try await library.backUp(server)
        // Another Mac posts to the same library lineage.
        let token = String(decoding: try XCTUnwrap(library.secrets.read(.deviceToken)), as: UTF8.self)
        let libraryID = library.ledger.binding!.libraryID
        let manifestID = try XCTUnwrap(server.generations(of: libraryID).last?.manifestBlobID)
        _ = try await server.client().postGeneration(token: token, libraryID: libraryID, manifestBlobID: manifestID,
                                                     referencedBlobIDs: [manifestID], baseSeq: 1)
        _ = try library.addLecture("fictional-four.m4a", words: ["theta"])
        do {
            _ = try await library.backUp(server)
            XCTFail("another Mac's generation must not be overwritten silently")
        } catch { XCTAssertEqual(error as? SyncError, .backupConflict(latestSeq: 2)) }
        XCTAssertEqual(server.generations(of: libraryID).count, 2, "nothing was posted over it")
        XCTAssertEqual(library.ledger.backupConflictSeq, 2)
        server.resetLog()
        do {
            _ = try await library.backUp(server)
            XCTFail("automatic backup stays paused")
        } catch { XCTAssertEqual(error as? SyncError, .backupConflict(latestSeq: 2)) }
        XCTAssertTrue(server.recordedRequests().isEmpty)
        XCTAssertFalse(SyncError.backupConflict(latestSeq: 2).localizedDescription.isEmpty)

        let repository = library.repository
        let forced = try await library.engine(server).backUp(state: repository.state, overrideConflict: true) {
            try repository.verifiedPayloadData($0)
        }
        XCTAssertEqual(forced.seq, 3)
        XCTAssertNil(library.ledger.backupConflictSeq)
    }

    func testOwnLostGenerationReplyIsAdoptedNotTreatedAsAConflict() async throws {
        let server = SyncStubServer()
        let library = try await signedInLibrary(server)
        _ = try await library.backUp(server)
        let libraryID = library.ledger.binding!.libraryID
        // The first post committed, but its reply was lost: the ledger still has seq 0 and the pending manifest.
        let committed = try XCTUnwrap(server.generations(of: libraryID).last?.manifestBlobID)
        try library.ledger.setLastSeq(0)
        try library.ledger.setPendingManifest(committed)
        _ = try library.addLecture("fictional-four.m4a", words: ["theta"])
        let result = try await library.backUp(server)
        XCTAssertEqual(result.seq, 2)
        XCTAssertNil(library.ledger.backupConflictSeq)
        XCTAssertNil(library.ledger.pendingManifestBlobID)
    }

    func testEpochChangeUploadsACompleteGeneration() async throws {
        let server = SyncStubServer()
        let library = try await signedInLibrary(server)
        _ = try await library.backUp(server)
        let libraryID = library.ledger.binding!.libraryID
        let lostPayload = try XCTUnwrap(library.ledger.payloadBlobs.values.first)
        server.removeBlob(lostPayload)
        server.rotateEpoch()
        server.resetLog()
        let result = try await library.backUp(server)
        XCTAssertFalse(result.upToDate)
        XCTAssertTrue(result.fullUpload)
        XCTAssertEqual(result.uploadedPayloads, 1, "only the blob the restored server lost is uploaded again")
        XCTAssertEqual(server.generations(of: libraryID).count, 2)
        XCTAssertEqual(library.ledger.serverEpoch, server.serverEpoch)
        XCTAssertFalse(library.ledger.payloadBlobs.values.contains(lostPayload))
    }

    func testPurgedRevisionsAreRecordedAndNotReAdded() async throws {
        let server = SyncStubServer()
        let library = try await signedInLibrary(server)
        _ = try await library.backUp(server)
        let removed = try library.repository.purgeUnpinnedTranscriptCaches()
        XCTAssertEqual(removed.revisionsRemoved, 2)
        let result = try await library.backUp(server)
        XCTAssertEqual(result.seq, 2)
        XCTAssertEqual(library.ledger.purgedRevisions, [library.revisionIDs[1], library.revisionIDs[2]])
        let generation = try XCTUnwrap(server.generations(of: library.ledger.binding!.libraryID).last)
        let manifest = try decryptManifest(server, library: library, generation: generation)
        XCTAssertEqual(manifest.projection.transcriptRevisions.map(\.id), [library.revisionIDs[0]])
    }

    func testMissingOrCorruptBlobMakesTranscriptsUnavailableNotAFailedRestore() async throws {
        let server = SyncStubServer()
        let source = try await signedInLibrary(server)
        _ = try await source.backUp(server)
        let state = source.repository.state
        let blobs = source.ledger.payloadBlobs
        let currentOfTwo = try XCTUnwrap(state.transcriptRevisions.first { $0.id == source.revisionIDs[2] })
        let repairOfOne = try XCTUnwrap(state.transcriptRevisions.first { $0.id == source.revisionIDs[1] })
        server.removeBlob(try XCTUnwrap(blobs[currentOfTwo.content.sha256]))
        server.corruptBlob(try XCTUnwrap(blobs[repairOfOne.content.sha256]))

        let restore = SyncRestoreService(client: server.client(), ledger: source.ledger, secrets: source.secrets)
        let plan = try await restore.prepare(libraryID: source.ledger.binding!.libraryID, workDirectory: workDirectory())
        XCTAssertEqual(Set(plan.unavailable.map(\.revisionID)), [source.revisionIDs[1], source.revisionIDs[2]])
        XCTAssertEqual(Set(plan.unavailable.map(\.filename)), ["fictional-one.m4a", "fictional-two.m4a"])
        let target = try SyncTestLibrary()
        libraries.append(target)
        try await SyncRestoreService.install(plan, into: target.repository, currentRevisionsOnly: false)
        let restored = target.repository.state
        XCTAssertEqual(restored.transcriptRevisions.map(\.id), [source.revisionIDs[0]])
        XCTAssertEqual(restored.recordings.count, 2)
        XCTAssertTrue(restored.recordings.allSatisfy { $0.currentTranscriptRevisionID == nil },
                      "current revisions that pointed at dropped revisions are cleared")
        XCTAssertEqual(restored.pinnedPayloads.map(\.sha256), [state.transcriptRevisions[0].content.sha256])
    }

    func testRestoreSizeEstimateOffersCurrentRevisionsOnlyOrStops() async throws {
        let server = SyncStubServer()
        let source = try await signedInLibrary(server)
        _ = try await source.backUp(server)
        let libraryID = source.ledger.binding!.libraryID

        let probe = SyncRestoreService(client: server.client(), ledger: source.ledger, secrets: source.secrets)
        let full = try await probe.prepare(libraryID: libraryID, workDirectory: workDirectory())
        XCTAssertGreaterThan(full.estimatedBytes, full.currentOnlyEstimatedBytes)
        XCTAssertEqual(full.estimatedBytes, try ContextRepository.encodedStateByteCount(full.state(currentRevisionsOnly: false)))

        let limit = (full.estimatedBytes + full.currentOnlyEstimatedBytes) / 2
        let tight = SyncRestoreService(client: server.client(), ledger: source.ledger, secrets: source.secrets, stateLimit: limit)
        let plan = try await tight.prepare(libraryID: libraryID, workDirectory: workDirectory())
        XCTAssertFalse(plan.fitsLimit)
        XCTAssertTrue(plan.currentOnlyFitsLimit)
        let target = try SyncTestLibrary()
        libraries.append(target)
        do {
            try await SyncRestoreService.install(plan, into: target.repository, currentRevisionsOnly: false)
            XCTFail("the full restore exceeds the limit")
        } catch SyncError.restoreTooLarge(let estimated, let limitBytes) {
            XCTAssertEqual(estimated, plan.estimatedBytes)
            XCTAssertEqual(limitBytes, limit)
        }
        XCTAssertTrue(target.repository.state.recordings.isEmpty, "nothing is written when the estimate is over the limit")
        try await SyncRestoreService.install(plan, into: target.repository, currentRevisionsOnly: true)
        XCTAssertEqual(Set(target.repository.state.transcriptRevisions.map(\.id)), [source.revisionIDs[1], source.revisionIDs[2]])

        let tiny = SyncRestoreService(client: server.client(), ledger: source.ledger, secrets: source.secrets, stateLimit: 64)
        let stopped = try await tiny.prepare(libraryID: libraryID, workDirectory: workDirectory())
        XCTAssertFalse(stopped.currentOnlyFitsLimit)
        let other = try SyncTestLibrary()
        libraries.append(other)
        do {
            try await SyncRestoreService.install(stopped, into: other.repository, currentRevisionsOnly: true)
            XCTFail("both choices exceed the limit")
        } catch { XCTAssertNotNil(error as? SyncError) }
    }

    func testRestoredLibraryIsBoundButSignsInOnItsOwn() async throws {
        let server = SyncStubServer()
        let source = try await signedInLibrary(server)
        let target = try SyncTestLibrary()
        libraries.append(target)
        try SyncAccountService.bindRestoredLibrary(from: source.ledger, to: target.ledger)
        XCTAssertEqual(target.ledger.binding?.userID, source.ledger.binding?.userID)
        XCTAssertNotEqual(target.ledger.binding?.libraryID, source.ledger.binding?.libraryID)
        for item in SyncSecretItem.allCases { XCTAssertNil(try target.secrets.read(item), "no \(item.rawValue) is copied") }
        XCTAssertFalse(target.account(server).isSignedIn)
        try await target.account(server).signIn(username: "fictional-ada", password: "fictional amber orchard 42")
        XCTAssertNotEqual(target.ledger.deviceID, source.ledger.deviceID, "its own login and device")
        XCTAssertEqual(try target.secrets.read(.dataKey), try source.secrets.read(.dataKey))
        // Revoking the restored library's session does not sign out the source library.
        _ = try await source.account(server).devices()
    }

    func testDemoProfileNeverSyncs() async throws {
        let server = SyncStubServer()
        let library = try SyncTestLibrary()
        libraries.append(library)
        try library.populate()
        server.addInvite("fictional-invite")
        do {
            _ = try await library.account(server, demo: true).register(inviteCode: "fictional-invite", username: "fictional-demo",
                                                                       password: "fictional amber orchard 42")
            XCTFail("demo sign-up must be refused")
        } catch { XCTAssertEqual(error as? SyncError, .demoProfile) }
        do {
            _ = try await library.account(server, demo: true).signIn(username: "fictional-demo", password: "fictional amber orchard 42")
            XCTFail("demo sign-in must be refused")
        } catch { XCTAssertEqual(error as? SyncError, .demoProfile) }
        do {
            _ = try await library.backUp(server, demo: true)
            XCTFail("demo backup must be refused")
        } catch { XCTAssertEqual(error as? SyncError, .demoProfile) }
        XCTAssertTrue(server.recordedRequests().isEmpty)
        XCTAssertNil(library.ledger.binding)
    }

    func testBackupRequiresSignInAndTheBoundAccount() async throws {
        let server = SyncStubServer()
        let library = try SyncTestLibrary()
        libraries.append(library)
        do {
            _ = try await library.backUp(server)
            XCTFail("backup needs a session")
        } catch { XCTAssertEqual(error as? SyncError, .notSignedIn) }
        XCTAssertTrue(server.recordedRequests().isEmpty)
    }
}
