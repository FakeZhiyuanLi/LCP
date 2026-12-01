import AppKit
import Foundation
import XCTest
import LCPContextCore
@testable import LCPContextServices
@testable import LCPDesktop

@MainActor
final class SyncSettingsTests: XCTestCase {
    func testDemoProfileNeverSyncs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCPSyncDemo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = WorkspaceModel(arguments: ["--profile-root", root.path, "--demo"])
        let sync = try XCTUnwrap(model.sync)
        XCTAssertTrue(sync.isDemoProfile)
        sync.serverText = "https://sync.example"
        sync.signIn(username: "fictional-demo", password: "fictional amber orchard 42", recoverySecret: nil)
        let deadline = Date().addingTimeInterval(2)
        while sync.activity != nil, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(sync.errorMessage, SyncError.demoProfile.errorDescription)
        await sync.runBackup(manual: true)
        XCTAssertFalse(sync.isSignedIn)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(SyncLedger.filename).path))
    }

    func testOpeningALibraryDoesNotCreateASyncLedgerOrSignIn() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCPSyncIdle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = WorkspaceModel(arguments: ["--profile-root", root.path])
        let sync = try XCTUnwrap(model.sync)
        XCTAssertFalse(sync.isDemoProfile)
        XCTAssertFalse(sync.isSignedIn)
        XCTAssertNil(sync.binding)
        XCTAssertEqual(sync.serverText, "", "the server address starts empty")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(SyncLedger.filename).path))
        XCTAssertTrue(model.syncBackupAllowed)
    }

    func testAgentAccessNeedsSyncSignInAndCreatesNothingWhileSignedOut() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCPAgentIdle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = WorkspaceModel(arguments: ["--profile-root", root.path])
        let sync = try XCTUnwrap(model.sync)
        sync.serverText = "https://sync.example"
        let agent = sync.agentAccess
        XCTAssertFalse(agent.disclosureAccepted)
        XCTAssertThrowsError(try sync.makeAgentServices()) { XCTAssertEqual($0 as? SyncError, .notSignedIn) }
        agent.acceptDisclosure()
        XCTAssertFalse(agent.disclosureAccepted)
        await agent.publishAll(manual: true)
        XCTAssertNotNil(agent.errorMessage)
        XCTAssertNil(agent.tokenToShow)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(SyncLedger.filename).path))
    }

    func testSecretsAreCopiedConcealedAndClearedOnlyIfUnchanged() {
        let board = NSPasteboard(name: NSPasteboard.Name("LCPSyncTest-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        SensitivePasteboard.copy("lcpa_fictional", to: board, clearAfter: 3_600)
        XCTAssertEqual(board.string(forType: .string), "lcpa_fictional")
        XCTAssertNotNil(board.data(forType: SensitivePasteboard.concealedType))
        XCTAssertNotNil(board.data(forType: SensitivePasteboard.transientType))
        SensitivePasteboard.clearIfUnchanged(board, since: board.changeCount)
        XCTAssertNil(board.string(forType: .string))

        SensitivePasteboard.copy("lcpa_fictional", to: board, clearAfter: 3_600)
        let copied = board.changeCount
        board.clearContents()
        board.setString("something the student copied later", forType: .string)
        SensitivePasteboard.clearIfUnchanged(board, since: copied)
        XCTAssertEqual(board.string(forType: .string), "something the student copied later")
    }
}
