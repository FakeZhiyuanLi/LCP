import CryptoKit
import Foundation

/// Sign-up, sign-in, sign-out, password change, operator reset, devices and account deletion.
/// The password is used only to derive keys and is never stored.
public final class SyncAccountService: @unchecked Sendable {
    public let client: SyncHTTPClient
    private let ledger: SyncLedger
    private let secrets: SyncSecretStore
    private let isDemoProfile: Bool
    private let kdf: Argon2id.Parameters
    private let deviceName: String

    public init(client: SyncHTTPClient, ledger: SyncLedger, secrets: SyncSecretStore, isDemoProfile: Bool,
                kdf: Argon2id.Parameters = .sync, deviceName: String) {
        self.client = client; self.ledger = ledger; self.secrets = secrets; self.isDemoProfile = isDemoProfile
        self.kdf = kdf
        let trimmed = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.deviceName = trimmed.isEmpty ? "Mac" : String(trimmed.prefix(100))
    }

    public var isSignedIn: Bool { ((try? secrets.read(.deviceToken)) ?? nil) != nil && ((try? secrets.read(.dataKey)) ?? nil) != nil }

    // MARK: Sign-up and sign-in

    /// Prepares sign-up on this Mac only: keys, wraps and the recovery secret, probed but not sent.
    /// The UI shows the recovery secret, and `completeRegistration` creates the account only after
    /// the student confirms saving it, so the server never holds a wrap for a secret nobody kept.
    public func prepareRegistration(inviteCode: String, username: String, password: String) async throws -> SyncPendingRegistration {
        try refuseDemo()
        let username = try SyncUsername.normalize(username)
        try SyncPasswordPolicy.validate(password)
        let invite = inviteCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !invite.isEmpty, invite.utf8.count <= 64 else { throw SyncError.server(SyncServerError(status: 403, code: "invalid_invite")) }
        // A new account has a new user ID, so a library bound to any account cannot sign up again.
        if let current = ledger.binding { throw SyncError.differentAccount(username: current.username, server: current.serverURL) }
        let salt = SyncKeySchedule.randomBytes(SyncKeySchedule.saltByteCount)
        let userID = SyncKeySchedule.randomHexID()
        let dataKey = SyncDataKey.generate()
        let recovery = SyncRecoverySecret.generate()
        let keys = try await derive(password, salt: salt)
        let wrap = try SyncKeyWrap.wrap(dataKey, with: keys.keyEncryptionKey, kind: .password, userID: userID)
        let recoveryWrap = try SyncKeyWrap.wrap(dataKey, with: recovery.wrappingKey, kind: .recovery, userID: userID)
        // Probe exactly what is about to be uploaded, including the recovery secret as displayed.
        let shown = try SyncRecoverySecret(parsing: recovery.displayString)
        try SyncProbe.verify(original: dataKey, unwrapped: try SyncKeyWrap.unwrap(wrap, with: keys.keyEncryptionKey, kind: .password, userID: userID),
                             userID: userID)
        try SyncProbe.verify(original: dataKey, unwrapped: try SyncKeyWrap.unwrap(recoveryWrap, with: shown.wrappingKey, kind: .recovery, userID: userID),
                             userID: userID)
        return SyncPendingRegistration(recoverySecret: recovery, request: SyncRegisterRequest(
            inviteCode: invite, userID: userID, username: username, authKey: keys.authKey, salt: salt,
            wrappedKey: wrap, recoveryWrappedKey: recoveryWrap, deviceName: deviceName), dataKey: dataKey)
    }

    /// Creates the prepared account. Call only after the student confirmed saving the recovery secret.
    public func completeRegistration(_ pending: SyncPendingRegistration) async throws {
        try refuseDemo()
        if let current = ledger.binding { throw SyncError.differentAccount(username: current.username, server: current.serverURL) }
        let response = try await client.register(pending.request)
        guard response.userID == pending.request.userID else { throw SyncError.invalidResponse }
        try install(response, dataKey: pending.dataKey, username: pending.request.username)
    }

    /// Prepares and completes sign-up in one step, for callers that have already shown and
    /// confirmed the secret (and for tests).
    public func register(inviteCode: String, username: String, password: String) async throws -> SyncRecoverySecret {
        let pending = try await prepareRegistration(inviteCode: inviteCode, username: username, password: password)
        try await completeRegistration(pending)
        return pending.recoverySecret
    }

    /// Signs in with the password. If the stored password wrap no longer opens (an operator reset
    /// that did not finish), the recovery secret can open the recovery wrap and repair it.
    public func signIn(username: String, password: String, recoverySecret: String? = nil) async throws {
        try refuseDemo()
        let username = try SyncUsername.normalize(username)
        let recovery = try recoverySecret.map { try SyncRecoverySecret(parsing: $0) }
        let salt = try await client.prelogin(username: username)
        let keys = try await derive(password, salt: salt)
        let response = try await client.login(SyncLoginRequest(username: username, authKey: keys.authKey,
                                                               deviceName: deviceName, loginMarker: storedMarker()))
        do {
            if let current = ledger.binding, current.serverURL != client.server.displayString || current.userID != response.userID {
                throw SyncError.differentAccount(username: current.username, server: current.serverURL)
            }
            guard let wrap = response.wrappedKey else { throw SyncError.invalidResponse }
            var dataKey: SyncDataKey
            do {
                dataKey = try SyncKeyWrap.unwrap(wrap, with: keys.keyEncryptionKey, kind: .password, userID: response.userID)
            } catch {
                guard let recovery, let recoveryWrap = response.recoveryWrappedKey else { throw SyncAccountError.passwordWrapOutOfDate }
                dataKey = try SyncKeyWrap.unwrap(recoveryWrap, with: recovery.wrappingKey, kind: .recovery, userID: response.userID)
                try install(response, dataKey: dataKey, username: username)
                let token = try await saveNewPasswordWrap(token: response.token, dataKey: dataKey, userID: response.userID,
                                                          currentAuthKey: keys.authKey, salt: salt, keys: keys)
                await AgentPublisherRebind.rebindLocalGrants(client: client, ledger: ledger, token: token, authKey: keys.authKey)
                return
            }
            try install(response, dataKey: dataKey, username: username)
        } catch {
            try? await client.logout(token: response.token)
            throw error
        }
    }

    public func signOut() async throws {
        if let session = try? currentSession() {
            do { try await client.logout(token: session.token) }
            catch SyncError.server(let failure) where failure.status == 401 {}
            catch SyncError.network {}
        }
        try secrets.remove(.deviceToken)
        try secrets.remove(.dataKey)
    }

    // MARK: Password, reset and deletion

    public func changePassword(current: String, new: String) async throws {
        try refuseDemo()
        try SyncPasswordPolicy.validate(new)
        let session = try currentSession()
        let currentKeys = try await derive(current, salt: try await client.prelogin(username: session.binding.username))
        let newSalt = SyncKeySchedule.randomBytes(SyncKeySchedule.saltByteCount)
        let newKeys = try await derive(new, salt: newSalt)
        let token = try await saveNewPasswordWrap(token: session.token, dataKey: session.dataKey, userID: session.binding.userID,
                                                  currentAuthKey: currentKeys.authKey, salt: newSalt, keys: newKeys)
        // The server gave this Mac a new device ID and retired every agent token; this library stays
        // the publisher of the grants it created. Agents still need rotated tokens.
        await AgentPublisherRebind.rebindLocalGrants(client: client, ledger: ledger, token: token, authKey: newKeys.authKey)
    }

    /// Completes an operator reset. With the recovery secret, the data key comes from the recovery
    /// wrap; without it, this library must already hold the data key of the bound account.
    public func completeReset(code: String, recoverySecret: String?, newPassword: String) async throws {
        try refuseDemo()
        try SyncPasswordPolicy.validate(newPassword)
        let trimmedSecret = recoverySecret?.trimmingCharacters(in: .whitespacesAndNewlines)
        let recovery = try trimmedSecret.flatMap { $0.isEmpty ? nil : try SyncRecoverySecret(parsing: $0) }
        let localKey = try secrets.read(.dataKey).map { try SyncDataKey(bytes: $0) }
        if recovery == nil, localKey == nil || ledger.binding == nil { throw SyncError.missingRecoveryKey }
        let resetCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !resetCode.isEmpty, resetCode.utf8.count <= 64 else { throw SyncError.server(SyncServerError(status: 403, code: "invalid_reset_code")) }
        let newSalt = SyncKeySchedule.randomBytes(SyncKeySchedule.saltByteCount)
        let keys = try await derive(newPassword, salt: newSalt)
        let response = try await client.completeReset(SyncResetRequest(resetCode: resetCode, newSalt: newSalt,
                                                                       newAuthKey: keys.authKey, newWrappedKey: nil))
        let dataKey: SyncDataKey
        if let recovery {
            guard let recoveryWrap = response.recoveryWrappedKey else { throw SyncError.invalidResponse }
            dataKey = try SyncKeyWrap.unwrap(recoveryWrap, with: recovery.wrappingKey, kind: .recovery, userID: response.userID)
        } else {
            guard let localKey, ledger.binding?.userID == response.userID else { throw SyncError.missingRecoveryKey }
            dataKey = localKey
        }
        var username = ledger.binding?.userID == response.userID ? ledger.binding?.username : nil
        if username == nil { username = try await client.account(token: response.token).username }
        try install(response, dataKey: dataKey, username: username ?? "")
        let token: String
        do {
            token = try await saveNewPasswordWrap(token: response.token, dataKey: dataKey, userID: response.userID,
                                                  currentAuthKey: keys.authKey, salt: newSalt, keys: keys)
        } catch {
            throw SyncAccountError.resetIncomplete(error.localizedDescription)
        }
        await AgentPublisherRebind.rebindLocalGrants(client: client, ledger: ledger, token: token, authKey: keys.authKey)
    }

    /// Requests deletion (held 7 days by the server) and forgets this library's binding.
    public func deleteAccount(username: String, password: String) async throws -> Date {
        let session = try currentSession()
        let authKey = try await authKey(for: session, password: password)
        let due = try await client.deleteAccount(token: session.token, authKey: authKey,
                                                 username: username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        for item in SyncSecretItem.allCases { try? secrets.remove(item) }
        try ledger.clearBinding()
        return Date(timeIntervalSince1970: TimeInterval(due))
    }

    public func accountInfo() async throws -> SyncAccountInfo {
        let session = try currentSession()
        return try await withSession(session) { try await self.client.account(token: session.token) }
    }

    public func devices() async throws -> [SyncDevice] {
        let session = try currentSession()
        return try await withSession(session) { try await self.client.devices(token: session.token) }
    }

    public func revokeDevice(_ deviceID: String, password: String) async throws {
        let session = try currentSession()
        let authKey = try await authKey(for: session, password: password)
        try await client.revokeDevice(token: session.token, deviceID: deviceID, authKey: authKey)
    }

    /// A library restored from this account is bound to the same server and account under its own
    /// new library ID. It copies no token, key or marker: it signs in on its own, as its own device.
    public static func bindRestoredLibrary(from ledger: SyncLedger, to target: SyncLedger) throws {
        guard let binding = ledger.binding, let server = try? SyncServerURL(binding.serverURL) else { throw SyncError.notSignedIn }
        try target.bind(server: server, userID: binding.userID, username: binding.username)
    }

    /// The session and the current auth key, for actions the server confirms with the password.
    func confirmPassword(_ password: String) async throws -> (SyncSession, Data) {
        let session = try currentSession()
        return (session, try await authKey(for: session, password: password))
    }

    // MARK: Helpers

    func currentSession() throws -> SyncSession {
        try refuseDemo()
        return try SyncSession.load(server: client.server, ledger: ledger, secrets: secrets)
    }

    private func withSession<T>(_ session: SyncSession, _ work: () async throws -> T) async throws -> T {
        do { return try await work() } catch {
            SyncSession.forgetIfUnauthorized(error, secrets: secrets)
            throw error
        }
    }

    private func authKey(for session: SyncSession, password: String) async throws -> Data {
        let salt = try await client.prelogin(username: session.binding.username)
        return try await derive(password, salt: salt).authKey
    }

    /// Returns the new device token.
    @discardableResult
    private func saveNewPasswordWrap(token: String, dataKey: SyncDataKey, userID: String, currentAuthKey: Data,
                                     salt: Data, keys: SyncKeySchedule) async throws -> String {
        let wrap = try SyncKeyWrap.wrap(dataKey, with: keys.keyEncryptionKey, kind: .password, userID: userID)
        try SyncProbe.verify(original: dataKey, unwrapped: try SyncKeyWrap.unwrap(wrap, with: keys.keyEncryptionKey, kind: .password, userID: userID),
                             userID: userID)
        let response = try await client.changePassword(token: token, SyncPasswordChangeRequest(
            currentAuthKey: currentAuthKey, newSalt: salt, newAuthKey: keys.authKey, newWrappedKey: wrap))
        guard response.wrappedKey == wrap else { throw SyncError.invalidResponse }
        try secrets.write(Data(response.token.utf8), .deviceToken)
        try ledger.setDeviceID(response.deviceID)
        return response.token
    }

    private func install(_ response: SyncAuthResponse, dataKey: SyncDataKey, username: String) throws {
        try ledger.bind(server: client.server, userID: response.userID, username: username)
        try secrets.write(Data(response.token.utf8), .deviceToken)
        try secrets.write(dataKey.bytes, .dataKey)
        if let marker = response.loginMarker { try secrets.write(Data(marker.utf8), .loginMarker) }
        try ledger.setDeviceID(response.deviceID)
        if ledger.serverEpoch == nil, let epoch = response.serverEpoch { try ledger.resetUploadState(epoch: epoch) }
    }

    private func storedMarker() -> String? {
        ((try? secrets.read(.loginMarker)) ?? nil).flatMap { String(data: $0, encoding: .utf8) }
    }

    private func derive(_ password: String, salt: Data) async throws -> SyncKeySchedule {
        let kdf = kdf
        return try await Task.detached(priority: .userInitiated) {
            try SyncKeySchedule.derive(password: password, salt: salt, parameters: kdf)
        }.value
    }

    private func refuseDemo() throws { if isDemoProfile { throw SyncError.demoProfile } }
}

/// A sign-up prepared on this Mac and not yet sent. Holds keys in memory only.
public struct SyncPendingRegistration: @unchecked Sendable {
    public let recoverySecret: SyncRecoverySecret
    let request: SyncRegisterRequest
    let dataKey: SyncDataKey
}

public enum SyncAccountError: LocalizedError, Equatable {
    case passwordWrapOutOfDate
    case resetIncomplete(String)

    public var errorDescription: String? {
        switch self {
        case .passwordWrapOutOfDate:
            return "Your password signed in, but your encryption key was not saved with it after a reset. Enter your recovery secret to finish signing in."
        case .resetIncomplete(let detail):
            return "The reset worked and this Mac is signed in, but the new password could not be saved with your encryption key (\(detail)). Use Change Password with your new password as both the current and the new password."
        }
    }
}
