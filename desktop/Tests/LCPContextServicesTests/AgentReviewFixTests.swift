import Foundation
import LCPContextCore
import XCTest
@testable import LCPContextServices

@MainActor
final class AgentReviewFixTests: XCTestCase {
    private var libraries: [SyncTestLibrary] = []
    private let password = "fictional amber orchard 42"
    private let newPassword = "fictional cobalt meadow 77"

    override func tearDown() async throws { for library in libraries { library.remove() } }

    private func sharingLibrary(_ server: SyncStubServer) async throws -> (SyncTestLibrary, AgentGrantCreated) {
        let library = try SyncTestLibrary()
        libraries.append(library)
        try library.populate()
        server.addInvite("fictional-invite")
        _ = try await library.account(server).register(inviteCode: "fictional-invite", username: "fictional-ada", password: password)
        try library.agent(server).acceptDisclosure()
        let grant = try await library.agent(server).createGrant(name: "Fictional agent", classIDs: [library.classID], startDate: nil,
                                                                password: password)
        let first = try await library.publishShares(server)
        XCTAssertEqual(first.first?.result, .published(seq: 1))
        return (library, grant)
    }

    /// H1: a password change gives this Mac a new device ID; it stays the publisher of its grants.
    func testPublishingContinuesAfterAPasswordChange() async throws {
        let server = SyncStubServer()
        let (library, grant) = try await sharingLibrary(server)
        let oldDevice = try XCTUnwrap(library.ledger.deviceID)
        try await library.account(server).changePassword(current: password, new: newPassword)
        XCTAssertNotEqual(library.ledger.deviceID, oldDevice)
        XCTAssertEqual(server.grant(grant.grantID)?.publisherDeviceID, library.ledger.deviceID)
        XCTAssertNil(server.grant(grant.grantID)?.token, "the server retired the agent token; the agent needs a rotated one")
        _ = try library.addLecture("fictional-three.m4a", words: ["zeta"])
        let outcome = try await library.publishShares(server)
        XCTAssertEqual(outcome.first?.result, .published(seq: 2))
        XCTAssertNil(library.ledger.agentGrant(grant.grantID)?.alert)
        XCTAssertEqual(server.grant(grant.grantID)?.publishedByDeviceID, library.ledger.deviceID)
        let views = try await library.agent(server).grants()
        XCTAssertEqual(views.first?.summary.status, .rotationRequired)
    }

    /// H1: an operator reset also keeps this library the publisher.
    func testPublishingContinuesAfterAReset() async throws {
        let server = SyncStubServer()
        let (library, grant) = try await sharingLibrary(server)
        server.addResetCode("fictional-reset", for: "fictional-ada")
        try await library.account(server).completeReset(code: "fictional-reset", recoverySecret: nil, newPassword: newPassword)
        XCTAssertEqual(server.grant(grant.grantID)?.publisherDeviceID, library.ledger.deviceID)
        _ = try library.addLecture("fictional-three.m4a", words: ["zeta"])
        let outcome = try await library.publishShares(server)
        XCTAssertEqual(outcome.first?.result, .published(seq: 2))
    }

    /// H1: a fresh sign-in changes the device ID; LCP says so instead of blaming another device,
    /// and rotating the grant (with the password) makes this Mac the publisher again.
    func testSignInThatChangesTheDeviceIsReportedAsThisMacAndRotateRebinds() async throws {
        let server = SyncStubServer()
        let (library, grant) = try await sharingLibrary(server)
        try await library.account(server).signOut()
        try await library.account(server).signIn(username: "fictional-ada", password: password)
        _ = try library.addLecture("fictional-three.m4a", words: ["zeta"])
        let stopped = try await library.publishShares(server)
        XCTAssertEqual(stopped.first?.result, .stopped(.deviceChanged))
        XCTAssertTrue(AgentShareAlert.deviceChanged.message.contains("This Mac"))
        XCTAssertFalse(AgentShareAlert.deviceChanged.message.contains("Another device"))

        let rotated = try await library.agent(server).rotate(grant.grantID, password: password)
        XCTAssertTrue(rotated.token.reveal.hasPrefix("lcpa_"))
        XCTAssertEqual(server.grant(grant.grantID)?.publisherDeviceID, library.ledger.deviceID)
        XCTAssertNil(library.ledger.agentGrant(grant.grantID)?.alert)
        let resumed = try await library.publishShares(server)
        XCTAssertEqual(resumed.first?.result, .published(seq: 2))
    }

    /// M3: a publish whose reply (or ledger write) was lost is this library's own, not "elsewhere".
    func testLostPublishReplyIsAdopted() async throws {
        let server = SyncStubServer()
        let (library, grant) = try await sharingLibrary(server)
        var record = try XCTUnwrap(library.ledger.agentGrant(grant.grantID))
        record.lastSeq = 0
        try library.ledger.updateAgentGrant(record)
        _ = try library.addLecture("fictional-three.m4a", words: ["zeta"])
        let outcome = try await library.publishShares(server)
        XCTAssertEqual(outcome.first?.result, .published(seq: 2))
        XCTAssertNil(library.ledger.agentGrant(grant.grantID)?.alert)
    }

    /// H2: retired lectures are not shared at all.
    func testRetiredLecturesAreNotShared() async throws {
        let server = SyncStubServer()
        let (library, grant) = try await sharingLibrary(server)
        let retired = library.recordingIDs[1]
        try library.repository.update { state in
            let index = state.recordings.firstIndex { $0.id == retired }!
            state.recordings[index].retired = true
        }
        let share = AgentShareProjection(state: library.repository.state, classIDs: [library.classID], startDate: nil)
        XCTAssertFalse(share.recordings.contains { $0.id == retired })
        XCTAssertTrue(share.recordings.allSatisfy { !$0.retired })
        _ = try await library.publishShares(server)
        let recordings = try XCTUnwrap(server.grant(grant.grantID)?.lastGeneration?["recordings"] as? [[String: Any]])
        XCTAssertEqual(recordings.map { $0["id"] as? String }, [library.recordingIDs[0].uuidString])
        XCTAssertEqual((server.grant(grant.grantID)?.lastGeneration?["payloads"] as? [String])?.count, 1)
    }

    /// L2: limits count code points, as the server does.
    func testTextLimitsCountCodePoints() {
        let accented = String(repeating: "e\u{301}", count: 200) // 200 characters, 400 code points
        XCTAssertEqual(accented.count, 200)
        XCTAssertEqual(AgentShareProjection.limit(accented, 256).unicodeScalars.count, 256)
        XCTAssertEqual(AgentShareProjection.limit("short", 256), "short")
        XCTAssertEqual(AgentShareProjection.limit("👩‍💻👩‍💻", 3).unicodeScalars.count, 3)
    }

    /// L3: a grant this library cannot publish is revoked again and no token is shown.
    func testGrantIsRevokedIfThisLibraryCannotRecordIt() async throws {
        let server = SyncStubServer()
        let (library, _) = try await sharingLibrary(server)
        let realDevice = library.ledger.deviceID
        try library.ledger.setDeviceID("dddddddddddddddddddddddddddddddd")
        do {
            _ = try await library.agent(server).createGrant(name: "Mismatched", classIDs: [library.classID], startDate: nil, password: password)
            XCTFail("the publisher must be this library's device")
        } catch { XCTAssertEqual(error as? AgentAccessError, .notCreatedHere) }
        try library.ledger.setDeviceID(realDevice)
        let orphan = server.agentGrants.values.first { $0.name == "Mismatched" }
        XCTAssertNotNil(orphan?.revokedAt, "the server grant was revoked again")
        XCTAssertEqual(library.ledger.agentGrants.count, 1)
    }

    /// L11: a grant already gone from the server is forgotten locally on revoke.
    func testRevokeOfAGrantMissingOnTheServerForgetsItLocally() async throws {
        let server = SyncStubServer()
        let (library, grant) = try await sharingLibrary(server)
        server.lock.withLock { _ = server.agentGrants.removeValue(forKey: grant.grantID) }
        try await library.agent(server).revoke(grant.grantID)
        XCTAssertTrue(library.ledger.agentGrants.isEmpty)
    }

    /// L4: a large first share is paced after its first uploads.
    func testLargeFirstSharesArePaced() async throws {
        let server = SyncStubServer()
        let library = try SyncTestLibrary()
        libraries.append(library)
        try library.populate()
        for index in 0..<12 { _ = try library.addLecture("fictional-extra-\(index).m4a", words: ["word\(index)"]) }
        server.addInvite("fictional-invite")
        _ = try await library.account(server).register(inviteCode: "fictional-invite", username: "fictional-ada", password: password)
        try library.agent(server).acceptDisclosure()
        _ = try await library.agent(server).createGrant(name: "Fictional agent", classIDs: [library.classID], startDate: nil, password: password)
        let paced = PaceRecorder()
        let repository = library.repository
        let publisher = AgentSharePublisher(client: server.client(), ledger: library.ledger, secrets: library.secrets, isDemoProfile: false,
                                            pace: { await paced.record($0) })
        let outcome = try await publisher.publish(state: repository.state) { try repository.verifiedPayloadData($0) }
        XCTAssertEqual(outcome.first?.uploadedPayloads, 14)
        let counts = await paced.counts
        XCTAssertEqual(counts, Array(0..<14), "the pacing hook runs before every upload with the count so far")
    }
}

actor PaceRecorder {
    private(set) var counts: [Int] = []
    func record(_ count: Int) { counts.append(count) }
}
