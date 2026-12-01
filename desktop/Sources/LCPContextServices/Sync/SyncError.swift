import Foundation

/// A JSON error from the LCP Sync server (`{"error": "<code>", ...}`), with a user-facing message.
public struct SyncServerError: LocalizedError, Equatable, Sendable {
    public let status: Int
    public let code: String
    public var retryAfter: Int?
    public var latestSeq: Int?
    public var missing: [String]?

    public init(status: Int, code: String, retryAfter: Int? = nil, latestSeq: Int? = nil, missing: [String]? = nil) {
        self.status = status; self.code = code; self.retryAfter = retryAfter
        self.latestSeq = latestSeq; self.missing = missing
    }

    public var errorDescription: String? {
        switch code {
        case "invalid_request": return "The server did not accept the request. Check what you entered, or update LCP Desktop."
        case "unauthorized": return "This Mac is no longer signed in to LCP Sync. Sign in again."
        case "invalid_credentials": return "The username or password is incorrect."
        case "invalid_invite": return "This invite code is not valid. It may be mistyped, already used or expired."
        case "invites_disabled": return "This server is not accepting new accounts yet. Ask its operator."
        case "username_taken": return "That username is taken. Choose another."
        case "user_id_taken": return "Account setup collided with an existing account. Try signing up again."
        case "invalid_reset_code": return "This reset code is not valid. It may be mistyped, already used or expired. Ask the operator for a new code."
        case "account_pending_deletion": return "This account is scheduled for deletion. Ask the server operator to cancel the deletion before signing in."
        case "credentials_changed": return "Your password was changed elsewhere. Sign in with the new password."
        case "slow_down": return "Too many attempts. Wait a minute and try again."
        case "busy": return "The server is busy. Try again in a moment."
        case "rate_limited": return "Too many requests in a short time. LCP will try again later."
        case "not_found": return "The server has no such item for this account."
        case "invalid_id": return "The server rejected an identifier as malformed."
        case "length_required": return "The server needs the size of each upload. Update LCP Desktop."
        case "body_too_large": return "A file is larger than the server accepts."
        case "incomplete_body": return "An upload was interrupted. LCP will try again."
        case "digest_mismatch": return "An upload was damaged in transit. LCP will try again."
        case "quota_exceeded": return "Your LCP Sync storage quota is full. Ask the operator for more space."
        case "server_storage_low": return "The server is low on disk space. Ask its operator."
        case "duplicate_blob_ids", "duplicate_ids": return "The backup listed a file twice. Update LCP Desktop."
        case "manifest_not_referenced": return "The backup index was not part of the backup. Update LCP Desktop."
        case "missing_blobs": return "Some backup files were missing on the server. LCP will upload them again on the next backup."
        case "stale_base_seq": return "Another Mac backed up this library since this Mac's last backup."
        case "latest_generation": return "The newest backup of a library cannot be removed this way."
        case "method_not_allowed", "http_error": return "The server does not support this request. Check the server address."
        case "internal_error": return "The server had an internal error. Try again later."
        case "grant_revoked": return "This agent access was revoked."
        case "too_many_grants": return "This account has the maximum number of agent grants."
        case "unsupported_capability": return "The server does not support that agent capability."
        case "invalid_payload": return "The server rejected a transcript as invalid."
        case "not_publisher": return "Another Mac publishes this agent share."
        case "outside_grant": return "A shared item is outside what the agent grant allows."
        case "missing_payloads": return "Some shared transcripts have not reached the server yet."
        case "payload_size_mismatch": return "A shared transcript does not match its declared size."
        case "index_quota_exceeded": return "The server's search index quota for agent shares is full."
        default: return "The server returned an error (HTTP \(status)). Try again later."
        }
    }
}

public enum SyncError: LocalizedError, Equatable {
    case invalidServerURL
    case redirectRefused
    case responseTooLarge
    case invalidResponse
    case network(Int)
    case server(SyncServerError)
    case notSignedIn
    case demoProfile
    case differentAccount(username: String, server: String)
    case libraryUnavailable
    case operationInProgress
    case restoreTooLarge(estimatedBytes: UInt64, limit: UInt64)
    case missingRecoveryKey
    case backupConflict(latestSeq: Int)

    public var serverCode: String? {
        if case .server(let failure) = self { return failure.code }
        return nil
    }

    public var errorDescription: String? {
        switch self {
        case .invalidServerURL: return "Enter the server address as https://your-server.example. LCP Sync uses HTTPS only."
        case .redirectRefused: return "The server tried to redirect LCP to another address. LCP Sync does not follow redirects; check the server address."
        case .responseTooLarge: return "The server sent more data than expected."
        case .invalidResponse: return "The server sent a response LCP could not read. Check the server address."
        case .network(let code): return "Could not reach the LCP Sync server. Check the network and try again. (\(code))"
        case .server(let failure): return failure.errorDescription
        case .notSignedIn: return "Sign in to LCP Sync first."
        case .demoProfile: return "The demo profile never syncs."
        case let .differentAccount(username, server):
            return "This library backs up to \(username) on \(server). Sign in to that account, or restore into a new library."
        case .libraryUnavailable: return "Open a library before using LCP Sync."
        case .operationInProgress: return "Another sync operation is in progress."
        case let .restoreTooLarge(estimated, limit):
            let format = ByteCountFormatter()
            return "The restored library would be \(format.string(fromByteCount: Int64(estimated))), over the \(format.string(fromByteCount: Int64(limit))) library limit."
        case .missingRecoveryKey:
            return "This Mac does not hold the account's encryption key. Enter the recovery secret."
        case .backupConflict:
            return "Another Mac backed up this library since this Mac's last backup. Automatic backup is paused so neither Mac overwrites the other. Choose Back Up Anyway to make this Mac's copy the newest backup, or restore the other backup into a new library."
        }
    }
}
