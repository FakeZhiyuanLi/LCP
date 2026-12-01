import Foundation

/// What an authenticated sync request needs: the binding from the ledger plus the token and
/// data key from this library's Keychain items.
public struct SyncSession: Sendable {
    public let server: SyncServerURL
    public let binding: SyncLedger.Binding
    public let token: String
    public let dataKey: SyncDataKey

    public var blobContext: SyncBlobContext {
        SyncBlobContext(userID: binding.userID, libraryID: binding.libraryID, keyVersion: dataKey.version)
    }

    public static func load(server: SyncServerURL, ledger: SyncLedger, secrets: SyncSecretStore) throws -> SyncSession {
        guard let binding = ledger.binding, let tokenData = try secrets.read(.deviceToken),
              let token = String(data: tokenData, encoding: .utf8), let keyData = try secrets.read(.dataKey) else {
            throw SyncError.notSignedIn
        }
        try ledger.requireBinding(server: server, userID: binding.userID)
        return SyncSession(server: server, binding: binding, token: token, dataKey: try SyncDataKey(bytes: keyData))
    }

    /// A token the server no longer accepts (expired, idle, or revoked from another Mac) is
    /// forgotten. The data key stays in this Mac's Keychain; signing in issues a new token.
    static func forgetIfUnauthorized(_ error: Error, secrets: SyncSecretStore) {
        guard case SyncError.server(let failure) = error, failure.status == 401 else { return }
        try? secrets.remove(.deviceToken)
    }
}
