import Foundation
import LCPContextCore
import XCTest
@testable import LCPContextServices

extension SyncTestLibrary {
    func agent(_ server: SyncStubServer) -> AgentAccessService {
        AgentAccessService(account: account(server), ledger: ledger, isDemoProfile: false)
    }

    func publishShares(_ server: SyncStubServer, only grantID: String? = nil) async throws -> [AgentPublishOutcome] {
        let repository = repository
        let publisher = AgentSharePublisher(client: server.client(), ledger: ledger, secrets: secrets, isDemoProfile: false)
        return try await publisher.publish(state: repository.state, unavailablePayloads: Set(repository.unavailablePayloads.map(\.sha256)),
                                           only: grantID) { try repository.verifiedPayloadData($0) }
    }
}

@MainActor
final class AgentAccessFlowTests: XCTestCase {
    private var libraries: [SyncTestLibrary] = []
    private let password = "fictional amber orchard 42"

    override func tearDown() async throws { for library in libraries { library.remove() } }

    private func signedIn(_ server: SyncStubServer, register: Bool = true) async throws -> SyncTestLibrary {
        let library = try SyncTestLibrary()
        libraries.append(library)
        try library.populate()
        if register {
            server.addInvite("fictional-invite")
            _ = try await library.account(server).register(inviteCode: "fictional-invite", username: "fictional-ada", password: password)
        } else {
            try await library.account(server).signIn(username: "fictional-ada", password: password)
        }
        return library
    }

    private func grantWithDisclosure(_ library: SyncTestLibrary, _ server: SyncStubServer, start: String? = nil) async throws -> AgentGrantCreated {
        try library.agent(server).acceptDisclosure()
        return try await library.agent(server).createGrant(name: "Fictional agent", classIDs: [library.classID], startDate: start, password: password)
    }

    func testDisclosureIsRequiredBeforeTheFirstShare() async throws {
        let server = SyncStubServer()
        let library = try await signedIn(server)
        server.resetLog()
        do {
            _ = try await library.agent(server).createGrant(name: "Fictional agent", classIDs: [library.classID], startDate: nil, password: password)
            XCTFail("a grant needs the disclosure first")
        } catch { XCTAssertEqual(error as? AgentAccessError, .disclosureRequired) }
        XCTAssertTrue(server.recordedRequests().isEmpty, "nothing reaches the server before consent")
        XCTAssertFalse(library.agent(server).disclosureAccepted)
        try library.agent(server).acceptDisclosure()
        XCTAssertTrue(library.agent(server).disclosureAccepted)
        XCTAssertNotNil(library.ledger.agentDisclosureAcceptedAt)
    }

    func testTokenIsShownOnceAndNeverWrittenToDiskOrTheLedger() async throws {
        let server = SyncStubServer()
        let library = try await signedIn(server)
        let created = try await grantWithDisclosure(library, server)
        let rotated = try await library.agent(server).rotate(created.grantID, password: password)
        let details = library.agent(server).connectionDetails(for: rotated.token)
        XCTAssertEqual(details.mcpURL.absoluteString, "https://\(server.host)/api/agent/v1/mcp")
        XCTAssertEqual(details.authorizationHeader, "Authorization: Bearer " + rotated.token.reveal)

        XCTAssertEqual(library.ledger.agentGrants.map(\.grantID), [created.grantID])
        for token in [created.token.reveal, rotated.token.reveal] {
            let needle = Data(token.utf8)
            for case let file as URL in FileManager.default.enumerator(at: library.root, includingPropertiesForKeys: nil)! {
                if let data = try? Data(contentsOf: file) { XCTAssertNil(data.range(of: needle), "token found in \(file.lastPathComponent)") }
            }
            for item in SyncSecretItem.allCases { XCTAssertNil(try library.secrets.read(item)?.range(of: needle)) }
            let views = try await library.agent(server).grants()
            XCTAssertFalse(String(describing: views).contains(token))
            XCTAssertFalse(String(describing: created).contains(token))
        }
    }

    func testPublishesOnlyGrantsThisLibraryCreated() async throws {
        let server = SyncStubServer()
        let mine = try await signedIn(server)
        let theirs = try await signedIn(server, register: false)
        let local = try await grantWithDisclosure(mine, server)
        try theirs.ledger.acceptAgentDisclosure()
        let foreign = try await theirs.agent(server).createGrant(name: "Other library's agent", classIDs: [mine.classID], startDate: nil, password: password)
        let outcomes = try await mine.publishShares(server)
        XCTAssertEqual(outcomes.map(\.grantID), [local.grantID])
        XCTAssertEqual(outcomes.first?.result, .published(seq: 1))
        XCTAssertEqual(server.grant(foreign.grantID)?.latestSeq, 0, "a grant this library did not create is never published to")
        XCTAssertEqual(server.grant(foreign.grantID)?.payloadPuts, 0)
        let views = try await mine.agent(server).grants()
        XCTAssertEqual(views.first { $0.id == local.grantID }?.createdHere, true)
        XCTAssertEqual(views.first { $0.id == foreign.grantID }?.createdHere, false)
    }

    func testPublishUploadsPayloadsThenOneGenerationAndAnUnchangedShareUploadsNothing() async throws {
        let server = SyncStubServer()
        let library = try await signedIn(server)
        let grant = try await grantWithDisclosure(library, server)
        let first = try await library.publishShares(server)
        XCTAssertEqual(first.first?.uploadedPayloads, 2, "the current transcripts of both lectures")
        let shared = try XCTUnwrap(server.grant(grant.grantID)?.lastGeneration)
        XCTAssertEqual((shared["recordings"] as? [Any])?.count, 2)
        XCTAssertEqual((shared["payloads"] as? [String])?.count, 2)
        let puts = server.recordedRequests().filter { $0.method == "PUT" }
        let post = try XCTUnwrap(server.recordedRequests().lastIndex { $0.path.hasSuffix("/generations") })
        XCTAssertTrue(puts.allSatisfy { put in server.recordedRequests().firstIndex(of: put)! < post }, "payloads before the generation")

        server.resetLog()
        let again = try await library.publishShares(server)
        XCTAssertEqual(again.first?.result, .upToDate)
        XCTAssertEqual(server.recordedRequests().map(\.method), ["GET"], "only the grant listing")

        _ = try library.addLecture("fictional-three.m4a", words: ["zeta"])
        server.resetLog()
        let changed = try await library.publishShares(server)
        XCTAssertEqual(changed.first?.result, .published(seq: 2))
        XCTAssertEqual(changed.first?.uploadedPayloads, 1)
        XCTAssertEqual(server.recordedRequests().filter { $0.method == "PUT" }.count, 1)
    }

    func testShareFromAnotherDeviceStopsAndAlertsInsteadOfOverwriting() async throws {
        let server = SyncStubServer()
        let library = try await signedIn(server)
        let grant = try await grantWithDisclosure(library, server)
        _ = try await library.publishShares(server)
        server.setGrant(grant.grantID) { $0.latestSeq += 1; $0.publishedByDeviceID = "ffffffffffffffffffffffffffffffff" }
        _ = try library.addLecture("fictional-three.m4a", words: ["zeta"])
        server.resetLog()
        let outcome = try await library.publishShares(server)
        XCTAssertEqual(outcome.first?.result, .stopped(.publishedElsewhere))
        XCTAssertTrue(server.recorded("POST", "/generations").isEmpty)
        XCTAssertEqual(library.ledger.agentGrant(grant.grantID)?.alert, .publishedElsewhere)
        XCTAssertEqual(server.grant(grant.grantID)?.latestSeq, 2)
    }

    func testStaleBaseSeqStopsAndAlerts() async throws {
        let server = SyncStubServer()
        let library = try await signedIn(server)
        let grant = try await grantWithDisclosure(library, server)
        server.inject("POST", pathSuffix: "/generations", status: 409, body: ["error": "stale_base_seq", "latest_seq": 4])
        let outcome = try await library.publishShares(server)
        XCTAssertEqual(outcome.first?.result, .stopped(.staleBase))
        XCTAssertEqual(server.recorded("POST", "/generations").count, 1, "no retry over another device's share")
        XCTAssertEqual(library.ledger.agentGrant(grant.grantID)?.alert, .staleBase)
        let stillStopped = try await library.publishShares(server)
        XCTAssertEqual(stillStopped.first?.result, .stopped(.staleBase))
    }

    func testNotPublisherOffersTakingOverWithThePassword() async throws {
        let server = SyncStubServer()
        let library = try await signedIn(server)
        let grant = try await grantWithDisclosure(library, server)
        _ = try await library.publishShares(server)
        server.setGrant(grant.grantID) {
            $0.publisherDeviceID = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
            $0.latestSeq += 1
            $0.publishedByDeviceID = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
        }
        let blocked = try await library.publishShares(server)
        XCTAssertEqual(blocked.first?.result, .stopped(.notPublisher))
        XCTAssertTrue(AgentShareAlert.notPublisher.message.contains("password"))
        do {
            try await library.agent(server).takeOverPublishing(grant.grantID, password: "fictional wrong password")
            XCTFail("taking over needs the password")
        } catch { XCTAssertEqual((error as? AgentAccessError).flatMap { if case .server(let f) = $0 { f.code } else { nil } }, "invalid_credentials") }
        XCTAssertEqual(library.ledger.agentGrant(grant.grantID)?.alert, .notPublisher)

        try await library.agent(server).takeOverPublishing(grant.grantID, password: password)
        XCTAssertEqual(server.grant(grant.grantID)?.publisherDeviceID, library.ledger.deviceID)
        XCTAssertNil(library.ledger.agentGrant(grant.grantID)?.alert)
        let resumed = try await library.publishShares(server)
        XCTAssertEqual(resumed.first?.result, .published(seq: 3))

        // A 403 during the publish itself also stops with the same offer.
        server.setGrant(grant.grantID) { $0.publisherDeviceID = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee" }
        server.inject("GET", pathSuffix: "/api/agent/v1/grants", status: 200, headers: ["Content-Type": "application/json"],
                      rawBody: try JSONSerialization.data(withJSONObject: ["grants": []]))
        _ = try library.addLecture("fictional-four.m4a", words: ["eta"])
        let missing = try await library.publishShares(server)
        XCTAssertEqual(missing.first?.result, .unavailable("missing"))
    }

    func testStartDateIsAppliedAndAcceptedByTheServer() async throws {
        let server = SyncStubServer()
        let library = try await signedIn(server)
        // The first lecture was captured in September 2026; the second has no capture time.
        let grant = try await grantWithDisclosure(library, server, start: "2026-09-01")
        let outcome = try await library.publishShares(server)
        XCTAssertEqual(outcome.first?.result, .published(seq: 1))
        let shared = try XCTUnwrap(server.grant(grant.grantID)?.lastGeneration)
        let recordings = try XCTUnwrap(shared["recordings"] as? [[String: Any]])
        XCTAssertEqual(recordings.map { $0["id"] as? String }, [library.recordingIDs[0].uuidString])
    }

    func testMissingPayloadsAreUploadedAgainOnce() async throws {
        let server = SyncStubServer()
        let library = try await signedIn(server)
        let grant = try await grantWithDisclosure(library, server)
        _ = try await library.publishShares(server)
        server.setGrant(grant.grantID) { $0.linked = [:] }
        _ = try library.addLecture("fictional-three.m4a", words: ["zeta"])
        let outcome = try await library.publishShares(server)
        XCTAssertEqual(outcome.first?.result, .published(seq: 2))
        XCTAssertEqual(server.grant(grant.grantID)?.linked.count, 3)
    }

    func testRevokeStopsPublishingAndUsageShowsRecentCalls() async throws {
        let server = SyncStubServer()
        let library = try await signedIn(server)
        let grant = try await grantWithDisclosure(library, server)
        _ = try await library.publishShares(server)
        server.addAudit(grant.grantID, tool: "list_classes")
        server.addAudit(grant.grantID, tool: "get_transcript", outcome: "denied")
        let usage = try await library.agent(server).usage(grant.grantID)
        XCTAssertEqual(usage.calls.map(\.tool), ["get_transcript", "list_classes"])
        let views = try await library.agent(server).grants()
        let view = try XCTUnwrap(views.first)
        XCTAssertNotNil(view.summary.lastUsedAt)
        XCTAssertEqual(view.summary.publishedByDeviceID, library.ledger.deviceID)
        XCTAssertFalse(view.expiresSoon(now: Date(timeIntervalSince1970: TimeInterval(server.now))))
        XCTAssertTrue(view.expiresSoon(now: view.expiresAt.addingTimeInterval(-13 * 86_400)))

        try await library.agent(server).revoke(grant.grantID)
        XCTAssertTrue(library.ledger.agentGrants.isEmpty)
        server.resetLog()
        let outcomes = try await library.publishShares(server)
        XCTAssertTrue(outcomes.isEmpty)
        XCTAssertTrue(server.recordedRequests().isEmpty)
    }

    func testAccountDeletionForgetsLocalGrants() async throws {
        let server = SyncStubServer()
        let library = try await signedIn(server)
        _ = try await grantWithDisclosure(library, server)
        _ = try await library.account(server).deleteAccount(username: "fictional-ada", password: password)
        XCTAssertTrue(library.ledger.agentGrants.isEmpty)
    }
}
