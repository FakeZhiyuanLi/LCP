import CryptoKit
import Foundation
import Security
import XCTest
@testable import LCPContextServices

final class SyncLedgerTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("LCPSyncLedger-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    func testLedgerLivesInTheLibraryRootAndPersists() throws {
        let server = try SyncServerURL("https://sync.example")
        do {
            let ledger = try SyncLedger(libraryRoot: root)
            XCTAssertNil(ledger.binding)
            let binding = try ledger.bind(server: server, userID: "0123456789abcdef0123456789abcdef", username: "fictional-ada")
            XCTAssertEqual(binding.libraryID.count, 32)
            try ledger.setDeviceID("dddddddddddddddddddddddddddddddd")
            try ledger.recordBackup(seq: 3, serverEpoch: "epoch-1", manifestDigest: String(repeating: "a", count: 64),
                                    payloadBlobs: ["d1": "b1", "d2": "b2"], revisions: [UUID(), UUID()], at: Date(timeIntervalSince1970: 1_000))
            try ledger.addPurged([UUID(uuidString: "00000000-0000-0000-0000-000000000001")!])
            try ledger.setStatus("Backed up.")
        }
        let file = root.appendingPathComponent("sync.sqlite")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)

        let reopened = try SyncLedger(libraryRoot: root)
        XCTAssertEqual(reopened.binding?.serverURL, "https://sync.example")
        XCTAssertEqual(reopened.binding?.userID, "0123456789abcdef0123456789abcdef")
        XCTAssertEqual(reopened.binding?.username, "fictional-ada")
        XCTAssertEqual(reopened.deviceID, "dddddddddddddddddddddddddddddddd")
        XCTAssertEqual(reopened.lastUploadedSeq, 3)
        XCTAssertEqual(reopened.serverEpoch, "epoch-1")
        XCTAssertEqual(reopened.lastManifestDigest, String(repeating: "a", count: 64))
        XCTAssertEqual(reopened.payloadBlobs, ["d1": "b1", "d2": "b2"])
        XCTAssertEqual(reopened.backedUpRevisions.count, 2)
        XCTAssertEqual(reopened.purgedRevisions, [UUID(uuidString: "00000000-0000-0000-0000-000000000001")!])
        XCTAssertEqual(reopened.lastBackupAt, Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(reopened.lastStatus, "Backed up.")

        try reopened.forgetPayloadBlobs(["b1"])
        XCTAssertEqual(reopened.payloadBlobs, ["d2": "b2"])
    }

    func testLibraryIsBoundToOneServerAndAccount() throws {
        let ledger = try SyncLedger(libraryRoot: root)
        let server = try SyncServerURL("https://sync.example")
        let first = try ledger.bind(server: server, userID: "0123456789abcdef0123456789abcdef", username: "fictional-ada")
        // The same account (again, or after signing out) keeps its library ID.
        XCTAssertEqual(try ledger.bind(server: try SyncServerURL("https://SYNC.example/"), userID: "0123456789abcdef0123456789abcdef",
                                       username: "fictional-ada"), first)
        XCTAssertThrowsError(try ledger.bind(server: server, userID: "fedcba9876543210fedcba9876543210", username: "fictional-grace")) {
            XCTAssertEqual($0 as? SyncError, .differentAccount(username: "fictional-ada", server: "https://sync.example"))
        }
        XCTAssertThrowsError(try ledger.bind(server: try SyncServerURL("https://other-sync.example"),
                                             userID: "0123456789abcdef0123456789abcdef", username: "fictional-ada"))
        XCTAssertNoThrow(try ledger.requireBinding(server: server, userID: "0123456789abcdef0123456789abcdef"))
        XCTAssertThrowsError(try ledger.requireBinding(server: server, userID: "fedcba9876543210fedcba9876543210"))

        // Account deletion clears the binding and all server state.
        try ledger.recordBackup(seq: 1, serverEpoch: "e", manifestDigest: "m", payloadBlobs: ["d": "b"], revisions: [], at: Date())
        try ledger.clearBinding()
        XCTAssertNil(ledger.binding)
        XCTAssertEqual(ledger.lastUploadedSeq, 0)
        XCTAssertTrue(ledger.payloadBlobs.isEmpty)
        let rebound = try ledger.bind(server: server, userID: "fedcba9876543210fedcba9876543210", username: "fictional-grace")
        XCTAssertNotEqual(rebound.libraryID, first.libraryID)
    }

    func testEpochChangeResetsTheServerStateButKeepsTheBinding() throws {
        let ledger = try SyncLedger(libraryRoot: root)
        _ = try ledger.bind(server: try SyncServerURL("https://sync.example"), userID: "0123456789abcdef0123456789abcdef", username: "fictional-ada")
        try ledger.recordBackup(seq: 4, serverEpoch: "epoch-1", manifestDigest: "m", payloadBlobs: ["d": "b"], revisions: [], at: Date())
        try ledger.resetUploadState(epoch: "epoch-2")
        XCTAssertEqual(ledger.serverEpoch, "epoch-2")
        XCTAssertNil(ledger.lastManifestDigest)
        XCTAssertNotNil(ledger.binding)
        XCTAssertEqual(ledger.lastUploadedSeq, 4, "base_seq stays; a 409 refreshes it")
    }

    func testKeychainItemsArePerLibraryThisDeviceOnlyAndNotSynchronizable() throws {
        let store = KeychainSyncSecretStore(libraryRoot: root)
        let path = root.resolvingSymlinksInPath().standardizedFileURL.path
        let digest = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(store.service, "org.lcp.Desktop.sync." + digest)
        XCTAssertNotEqual(KeychainSyncSecretStore(libraryRoot: root.appendingPathComponent("other")).service, store.service)
        let attributes = store.newItemAttributes(.dataKey, value: Data([1]))
        XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        XCTAssertEqual(attributes[kSecAttrSynchronizable as String] as? Bool, false)
        XCTAssertEqual(attributes[kSecAttrService as String] as? String, store.service)
        XCTAssertEqual(Set(SyncSecretItem.allCases.map(\.rawValue)), ["device token", "data key", "login marker"])
    }

    func testInMemorySecretStoreRoundTrips() throws {
        let store = InMemorySyncSecretStore()
        XCTAssertNil(try store.read(.deviceToken))
        try store.write(Data("lcps_fictional".utf8), .deviceToken)
        XCTAssertEqual(try store.read(.deviceToken), Data("lcps_fictional".utf8))
        try store.remove(.deviceToken)
        XCTAssertNil(try store.read(.deviceToken))
    }
}
