import Foundation

/// An `lcpa_` agent token. It is shown to the student once and handed to the agent; LCP never
/// stores it. Printing or logging the value shows only a redacted form.
public struct AgentToken: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let reveal: String
    init(_ value: String) { reveal = value }
    public var description: String { "lcpa_…(redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["token": description]) }
}

/// How an agent connects: the remote MCP endpoint and the bearer header.
public struct AgentConnectionDetails: Equatable, Sendable {
    public let mcpURL: URL
    public let authorizationHeader: String

    public init(server: SyncServerURL, token: AgentToken) {
        mcpURL = server.mcpURL
        authorizationHeader = "Authorization: Bearer " + token.reveal
    }
}

public struct AgentGrantRequest: Sendable {
    public var authKey: Data
    public var name: String
    public var classIDs: [UUID]
    /// An ISO 8601 instant with a time zone, or a date (00:00 UTC), as the server accepts.
    public var startDate: String?

    public init(authKey: Data, name: String, classIDs: [UUID], startDate: String?) {
        self.authKey = authKey; self.name = name; self.classIDs = classIDs; self.startDate = startDate
    }
}

public struct AgentGrantCreated: Sendable, CustomStringConvertible {
    public let grantID: String
    public let token: AgentToken
    public let tokenExpiresAt: Date
    public let name: String
    public let classIDs: [UUID]
    public let startDate: String?
    public let publisherDeviceID: String
    public let createdAt: Date
    public var description: String { "AgentGrantCreated(\(grantID), \(name))" }
}

public struct AgentGrantRotation: Sendable {
    public let grantID: String
    public let token: AgentToken
    public let tokenExpiresAt: Date
}

public enum AgentGrantStatus: String, Decodable, Sendable {
    case active, expired, revoked
    case rotationRequired = "rotation_required"
}

public struct AgentGrantSummary: Decodable, Equatable, Identifiable, Sendable {
    public var grantID: String
    public var name: String
    public var classIDs: [UUID]
    public var startDate: String?
    public var status: AgentGrantStatus
    public var createdAt: Int
    public var tokenExpiresAt: Int
    public var revokedAt: Int?
    public var publisherDeviceID: String
    public var currentSeq: Int
    public var publishedAt: Int?
    public var publishedByDeviceID: String?
    public var recordingCount: Int?
    public var lastUsedAt: Int?
    public var id: String { grantID }

    enum CodingKeys: String, CodingKey {
        case grantID = "grant_id", name, classIDs = "class_ids", startDate = "start_date", status, createdAt = "created_at"
        case tokenExpiresAt = "token_expires_at", revokedAt = "revoked_at", publisherDeviceID = "publisher_device_id"
        case currentSeq = "current_seq", publishedAt = "published_at", publishedByDeviceID = "published_by_device_id"
        case recordingCount = "recording_count", lastUsedAt = "last_used_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        grantID = try c.decode(String.self, forKey: .grantID)
        name = try c.decode(String.self, forKey: .name)
        classIDs = try c.decode([String].self, forKey: .classIDs).compactMap(UUID.init(uuidString:))
        startDate = try c.decodeIfPresent(String.self, forKey: .startDate)
        status = try c.decode(AgentGrantStatus.self, forKey: .status)
        createdAt = try c.decode(Int.self, forKey: .createdAt)
        tokenExpiresAt = try c.decode(Int.self, forKey: .tokenExpiresAt)
        revokedAt = try c.decodeIfPresent(Int.self, forKey: .revokedAt)
        publisherDeviceID = try c.decode(String.self, forKey: .publisherDeviceID)
        currentSeq = try c.decode(Int.self, forKey: .currentSeq)
        publishedAt = try c.decodeIfPresent(Int.self, forKey: .publishedAt)
        publishedByDeviceID = try c.decodeIfPresent(String.self, forKey: .publishedByDeviceID)
        recordingCount = try c.decodeIfPresent(Int.self, forKey: .recordingCount)
        lastUsedAt = try c.decodeIfPresent(Int.self, forKey: .lastUsedAt)
    }
}

public struct AgentGrantUsage: Decodable, Equatable, Sendable {
    public struct Call: Decodable, Equatable, Sendable {
        public var tool: String
        public var outcome: String
        public var at: Int
    }
    public struct Publication: Decodable, Equatable, Sendable {
        public var seq: Int
        public var deviceID: String
        public var createdAt: Int
        enum CodingKeys: String, CodingKey { case seq, deviceID = "device_id", createdAt = "created_at" }
    }
    public var calls: [Call]
    public var publications: [Publication]
    enum CodingKeys: String, CodingKey { case calls = "usage", publications }
}

public struct AgentSharePublished: Decodable, Equatable, Sendable {
    public var seq: Int
    public var chargedBytes: Int
    enum CodingKeys: String, CodingKey { case seq, chargedBytes = "charged_bytes" }
}

public enum AgentAccessError: LocalizedError, Equatable {
    case server(SyncServerError)
    case disclosureRequired
    case notCreatedHere
    case noClasses
    case shareTooLarge

    public var errorDescription: String? {
        switch self {
        case .disclosureRequired: return "Read and accept who can read a shared class before sharing."
        case .notCreatedHere: return "This grant was created on another Mac or library, so this library does not publish to it."
        case .noClasses: return "Choose at least one class to share."
        case .shareTooLarge: return "A share can include at most 64 classes."
        case .server(let failure):
            switch failure.code {
            case "not_publisher": return "Another device publishes this share. To publish from this library instead, take over publishing with your password."
            case "stale_base_seq": return "The share was published from another device since this library's last publish. LCP stopped instead of replacing it."
            case "outside_grant": return "Part of the share was outside the classes or start date this grant allows, so nothing was published."
            case "unknown_class", "payloads_mismatch": return "The share did not match its own class or transcript list. Update LCP Desktop."
            case "missing_payloads": return "Some transcripts had not reached the server. LCP will upload them again."
            case "payload_size_mismatch": return "A shared transcript did not match its declared size."
            case "token_expired": return "This agent's token has expired. Rotate the grant to give the agent a new token."
            case "token_revoked": return "This agent's token was replaced or revoked. Rotate the grant to give the agent a new token."
            case "grant_revoked": return "This grant was revoked. Create a new grant to share again."
            case "too_many_grants": return "This account already has 20 active grants. Revoke one before creating another."
            case "quota_exceeded": return "Your LCP Sync storage quota is full, so the share could not be published."
            case "index_quota_exceeded": return "The server's search space for shared transcripts is full. Share fewer classes or ask the operator."
            case "rate_limited": return "The server is limiting requests. LCP will try again later."
            case "invalid_credentials": return "The password is incorrect."
            case "not_found": return "The server has no such grant for this account."
            default: return failure.errorDescription
            }
        }
    }
}
