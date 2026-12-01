import Foundation
import LCPContextCore
import XCTest
@testable import LCPContextServices

@MainActor
final class SyncAccountTests: XCTestCase {
    private var libraries: [SyncTestLibrary] = []
    private let password = "fictional amber orchard 42"

    override func tearDown() async throws { for library in libraries { library.remove() } }

    private func library() throws -> SyncTestLibrary {
        let value = try SyncTestLibrary()
        libraries.append(value)
        return value
    }

    func testSignUpStoresSecretsBindsTheLibraryAndNeverStoresThePassword() async throws {
        let server = SyncStubServer()
        server.addInvite("fictional-invite")
        let mac = try library()
        let account = mac.account(server)
        let recovery = try await account.register(inviteCode: "fictional-invite", username: " Fictional-Ada ", password: password)
        XCTAssertEqual(recovery.displayString.split(separator: "-").count, 8)
        XCTAssertTrue(account.isSignedIn)
        let binding = try XCTUnwrap(mac.ledger.binding)
        XCTAssertEqual(binding.username, "fictional-ada")
        XCTAssertEqual(binding.serverURL, server.serverURL.displayString)
        XCTAssertNotNil(mac.ledger.deviceID)
        XCTAssertEqual(mac.ledger.serverEpoch, server.serverEpoch)
        XCTAssertEqual(try mac.secrets.read(.dataKey)?.count, 32)
        XCTAssertNotNil(try mac.secrets.read(.loginMarker))
        for item in SyncSecretItem.allCases {
            XCTAssertNil(try mac.secrets.read(item).flatMap { $0.range(of: Data(password.utf8)) })
        }
        // The server holds wraps the password and the recovery secret both open.
        let user = try XCTUnwrap(server.users[binding.userID])
        let keys = try SyncKeySchedule.derive(password: password, salt: user.salt, parameters: .testing)
        XCTAssertEqual(user.authKey, keys.authKey)
        let fromPassword = try SyncKeyWrap.unwrap(user.wrappedKey, with: keys.keyEncryptionKey, kind: .password, userID: binding.userID)
        let fromRecovery = try SyncKeyWrap.unwrap(user.recoveryWrappedKey, with: recovery.wrappingKey, kind: .recovery, userID: binding.userID)
        XCTAssertEqual(fromPassword, fromRecovery)
        XCTAssertEqual(fromPassword.bytes, try mac.secrets.read(.dataKey))
    }

    func testSignUpValidatesBeforeContactingTheServer() async throws {
        let server = SyncStubServer()
        let account = try library().account(server)
        do {
            _ = try await account.register(inviteCode: "fictional-invite", username: "fictional-ada", password: "short")
            XCTFail("weak password")
        } catch { XCTAssertTrue(error is SyncPasswordPolicy.Violation) }
        do {
            _ = try await account.register(inviteCode: "fictional-invite", username: "x", password: password)
            XCTFail("invalid username")
        } catch { XCTAssertTrue(error is SyncUsername.Invalid) }
        XCTAssertTrue(server.recordedRequests().isEmpty)
    }

    func testSignInOnASecondMacSendsTheLoginMarkerAndUnwrapsTheDataKey() async throws {
        let server = SyncStubServer()
        server.addInvite("fictional-invite")
        let first = try library()
        _ = try await first.account(server).register(inviteCode: "fictional-invite", username: "fictional-ada", password: password)
        let second = try library()
        do {
            try await second.account(server).signIn(username: "fictional-ada", password: password + "x")
            XCTFail("wrong password")
        } catch { XCTAssertEqual((error as? SyncError)?.serverCode, "invalid_credentials") }
        try await second.account(server).signIn(username: "fictional-ada", password: password)
        XCTAssertEqual(try second.secrets.read(.dataKey), try first.secrets.read(.dataKey))
        XCTAssertEqual(second.ledger.binding?.userID, first.ledger.binding?.userID)
        XCTAssertNotEqual(second.ledger.binding?.libraryID, first.ledger.binding?.libraryID)
        let marker = try XCTUnwrap(second.secrets.read(.loginMarker))

        // Signing out keeps the marker and the binding; signing in again sends the marker.
        try await second.account(server).signOut()
        XCTAssertNil(try second.secrets.read(.deviceToken))
        XCTAssertNil(try second.secrets.read(.dataKey))
        XCTAssertNotNil(second.ledger.binding)
        try await second.account(server).signIn(username: "fictional-ada", password: password)
        XCTAssertEqual(server.receivedLoginMarkers.last ?? nil, String(decoding: marker, as: UTF8.self))
    }

    func testALibraryRefusesToBackUpToADifferentAccount() async throws {
        let server = SyncStubServer()
        server.addInvite("invite-one")
        server.addInvite("invite-two")
        let mac = try library()
        _ = try await mac.account(server).register(inviteCode: "invite-one", username: "fictional-ada", password: password)
        let other = try library()
        _ = try await other.account(server).register(inviteCode: "invite-two", username: "fictional-grace", password: password)
        try await mac.account(server).signOut()
        let tokensBefore = server.tokens.count
        do {
            try await mac.account(server).signIn(username: "fictional-grace", password: password)
            XCTFail("a library bound to another account must refuse")
        } catch {
            XCTAssertEqual(error as? SyncError, .differentAccount(username: "fictional-ada", server: server.serverURL.displayString))
        }
        XCTAssertNil(try mac.secrets.read(.deviceToken))
        XCTAssertEqual(server.tokens.count, tokensBefore, "the refused session is logged out again")
        do {
            _ = try await mac.account(server).register(inviteCode: "invite-three", username: "fictional-new", password: password)
            XCTFail("a bound library cannot sign up for a new account")
        } catch { XCTAssertNotNil(error as? SyncError) }
    }

    func testChangePasswordRewrapsTheDataKey() async throws {
        let server = SyncStubServer()
        server.addInvite("fictional-invite")
        let mac = try library()
        _ = try await mac.account(server).register(inviteCode: "fictional-invite", username: "fictional-ada", password: password)
        let dataKey = try mac.secrets.read(.dataKey)
        do {
            try await mac.account(server).changePassword(current: "fictional wrong password", new: "fictional cobalt meadow 77")
            XCTFail("wrong current password")
        } catch { XCTAssertEqual((error as? SyncError)?.serverCode, "invalid_credentials") }
        try await mac.account(server).changePassword(current: password, new: "fictional cobalt meadow 77")
        XCTAssertEqual(try mac.secrets.read(.dataKey), dataKey)
        let fresh = try library()
        try await fresh.account(server).signIn(username: "fictional-ada", password: "fictional cobalt meadow 77")
        XCTAssertEqual(try fresh.secrets.read(.dataKey), dataKey)
        _ = try await mac.account(server).accountInfo()
    }

    func testOperatorResetWithTheRecoverySecret() async throws {
        let server = SyncStubServer()
        server.addInvite("fictional-invite")
        let mac = try library()
        let recovery = try await mac.account(server).register(inviteCode: "fictional-invite", username: "fictional-ada", password: password)
        let dataKey = try mac.secrets.read(.dataKey)
        let newMac = try library()
        server.addResetCode("fictional-reset", for: "fictional-ada")
        // A typo in the recovery secret fails before the reset code is consumed.
        var typo = Array(recovery.displayString)
        typo[0] = typo[0] == "A" ? "B" : "A"
        do {
            try await newMac.account(server).completeReset(code: "fictional-reset", recoverySecret: String(typo), newPassword: "fictional cobalt meadow 77")
            XCTFail("typo")
        } catch { XCTAssertEqual(error as? SyncRecoverySecretError, .checksumMismatch) }
        XCTAssertNotNil(server.resetCodes["fictional-reset"])
        try await newMac.account(server).completeReset(code: "fictional-reset", recoverySecret: recovery.displayString.lowercased(),
                                                       newPassword: "fictional cobalt meadow 77")
        XCTAssertEqual(try newMac.secrets.read(.dataKey), dataKey)
        // The new password now opens the account on another Mac.
        let third = try library()
        try await third.account(server).signIn(username: "fictional-ada", password: "fictional cobalt meadow 77")
        XCTAssertEqual(try third.secrets.read(.dataKey), dataKey)
    }

    func testResetWithoutRecoverySecretNeedsTheLocalDataKey() async throws {
        let server = SyncStubServer()
        server.addInvite("fictional-invite")
        let mac = try library()
        _ = try await mac.account(server).register(inviteCode: "fictional-invite", username: "fictional-ada", password: password)
        let elsewhere = try library()
        server.addResetCode("fictional-reset", for: "fictional-ada")
        do {
            try await elsewhere.account(server).completeReset(code: "fictional-reset", recoverySecret: nil, newPassword: "fictional cobalt meadow 77")
            XCTFail("no key on this Mac")
        } catch { XCTAssertEqual(error as? SyncError, .missingRecoveryKey) }
        XCTAssertNotNil(server.resetCodes["fictional-reset"], "the code is not consumed")
        try await mac.account(server).completeReset(code: "fictional-reset", recoverySecret: nil, newPassword: "fictional cobalt meadow 77")
        let third = try library()
        try await third.account(server).signIn(username: "fictional-ada", password: "fictional cobalt meadow 77")
        XCTAssertEqual(try third.secrets.read(.dataKey), try mac.secrets.read(.dataKey))
    }

    func testDevicesAndRevocationNeedThePassword() async throws {
        let server = SyncStubServer()
        server.addInvite("fictional-invite")
        let mac = try library()
        _ = try await mac.account(server).register(inviteCode: "fictional-invite", username: "fictional-ada", password: password)
        let other = try library()
        try await other.account(server).signIn(username: "fictional-ada", password: password)
        let devices = try await mac.account(server).devices()
        XCTAssertEqual(devices.count, 2)
        let remote = try XCTUnwrap(devices.first { !$0.current })
        do {
            try await mac.account(server).revokeDevice(remote.deviceID, password: "fictional wrong password")
            XCTFail("wrong password")
        } catch { XCTAssertEqual((error as? SyncError)?.serverCode, "invalid_credentials") }
        try await mac.account(server).revokeDevice(remote.deviceID, password: password)
        let remaining = try await mac.account(server).devices()
        XCTAssertEqual(remaining.map(\.deviceID), [mac.ledger.deviceID])
    }

    func testDeleteAccountNeedsPasswordAndUsernameThenClearsTheLibrarysBinding() async throws {
        let server = SyncStubServer()
        server.addInvite("fictional-invite")
        let mac = try library()
        _ = try await mac.account(server).register(inviteCode: "fictional-invite", username: "fictional-ada", password: password)
        do {
            _ = try await mac.account(server).deleteAccount(username: "fictional-grace", password: password)
            XCTFail("wrong username")
        } catch { XCTAssertNotNil(error as? SyncError) }
        let due = try await mac.account(server).deleteAccount(username: "fictional-ada", password: password)
        XCTAssertEqual(due, Date(timeIntervalSince1970: TimeInterval(server.now + 7 * 86_400)))
        XCTAssertNil(mac.ledger.binding)
        XCTAssertNil(try mac.secrets.read(.deviceToken))
        XCTAssertNil(try mac.secrets.read(.dataKey))
    }

    func testRevokedSessionSignsOutLocally() async throws {
        let server = SyncStubServer()
        server.addInvite("fictional-invite")
        let mac = try library()
        try mac.populate()
        _ = try await mac.account(server).register(inviteCode: "fictional-invite", username: "fictional-ada", password: password)
        server.tokens.removeAll()
        do {
            _ = try await mac.backUp(server)
            XCTFail("revoked token")
        } catch { XCTAssertEqual((error as? SyncError)?.serverCode, "unauthorized") }
        XCTAssertNil(try mac.secrets.read(.deviceToken), "an unauthorized token is forgotten")
        XCTAssertNotNil(try mac.secrets.read(.dataKey), "the data key stays; only the password or recovery secret could restore it")
        XCTAssertFalse(mac.account(server).isSignedIn)
        try await mac.account(server).signIn(username: "fictional-ada", password: password)
        _ = try await mac.backUp(server)
    }
}
