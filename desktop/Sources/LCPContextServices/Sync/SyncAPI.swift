import Foundation

/// Request and response shapes for `/api/sync/v1`, following sync/lcp_sync. Binary values are
/// standard base64; times are Unix seconds.
public struct SyncRegisterRequest: Sendable {
    public var inviteCode: String
    public var userID: String
    public var username: String
    public var authKey: Data
    public var salt: Data
    public var wrappedKey: Data
    public var recoveryWrappedKey: Data
    public var deviceName: String

    public init(inviteCode: String, userID: String, username: String, authKey: Data, salt: Data,
                wrappedKey: Data, recoveryWrappedKey: Data, deviceName: String) {
        self.inviteCode = inviteCode; self.userID = userID; self.username = username; self.authKey = authKey
        self.salt = salt; self.wrappedKey = wrappedKey; self.recoveryWrappedKey = recoveryWrappedKey; self.deviceName = deviceName
    }
}

public struct SyncLoginRequest: Sendable {
    public var username: String
    public var authKey: Data
    public var deviceName: String
    public var loginMarker: String?

    public init(username: String, authKey: Data, deviceName: String, loginMarker: String?) {
        self.username = username; self.authKey = authKey; self.deviceName = deviceName; self.loginMarker = loginMarker
    }
}

public struct SyncResetRequest: Sendable {
    public var resetCode: String
    public var newSalt: Data
    public var newAuthKey: Data
    /// Omitted to recover with the recovery secret: the server keeps the stored wrap.
    public var newWrappedKey: Data?

    public init(resetCode: String, newSalt: Data, newAuthKey: Data, newWrappedKey: Data?) {
        self.resetCode = resetCode; self.newSalt = newSalt; self.newAuthKey = newAuthKey; self.newWrappedKey = newWrappedKey
    }
}

public struct SyncPasswordChangeRequest: Sendable {
    public var currentAuthKey: Data
    public var newSalt: Data
    public var newAuthKey: Data
    public var newWrappedKey: Data

    public init(currentAuthKey: Data, newSalt: Data, newAuthKey: Data, newWrappedKey: Data) {
        self.currentAuthKey = currentAuthKey; self.newSalt = newSalt; self.newAuthKey = newAuthKey; self.newWrappedKey = newWrappedKey
    }
}

/// Register, login and reset responses. Register returns no wraps.
public struct SyncAuthResponse: Equatable, Sendable {
    public var token: String
    public var deviceID: String
    public var userID: String
    public var loginMarker: String?
    public var serverEpoch: String?
    public var wrappedKey: Data?
    public var recoveryWrappedKey: Data?
}

public struct SyncPasswordChangeResponse: Equatable, Sendable {
    public var token: String
    public var deviceID: String
    public var wrappedKey: Data
    public var recoveryWrappedKey: Data
}

public struct SyncAccountInfo: Decodable, Equatable, Sendable {
    public var userID: String
    public var username: String
    public var bytesUsed: Int
    public var quotaBytes: Int
    public var createdAt: Int
    public var deleteDueAt: Int?

    enum CodingKeys: String, CodingKey {
        case userID = "user_id", username, bytesUsed = "bytes_used", quotaBytes = "quota_bytes"
        case createdAt = "created_at", deleteDueAt = "delete_due_at"
    }
}

public struct SyncDevice: Decodable, Equatable, Identifiable, Sendable {
    public var deviceID: String
    public var name: String
    public var createdAt: Int
    public var lastUsedAt: Int?
    public var current: Bool
    public var id: String { deviceID }

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id", name, createdAt = "created_at", lastUsedAt = "last_used_at", current
    }
}

public struct SyncLibrarySummary: Decodable, Equatable, Identifiable, Sendable {
    public var libraryID: String
    public var latestSeq: Int
    public var createdAt: Int
    public var generationCount: Int
    public var latestGenerationAt: Int?
    public var blobCount: Int
    public var bytes: Int
    public var id: String { libraryID }

    enum CodingKeys: String, CodingKey {
        case libraryID = "library_id", latestSeq = "latest_seq", createdAt = "created_at"
        case generationCount = "generation_count", latestGenerationAt = "latest_generation_at"
        case blobCount = "blob_count", bytes
    }
}

public struct SyncLibraryList: Decodable, Equatable, Sendable {
    public var libraries: [SyncLibrarySummary]
    public var serverEpoch: String
    enum CodingKeys: String, CodingKey { case libraries, serverEpoch = "server_epoch" }
}

public struct SyncGenerationSummary: Decodable, Equatable, Identifiable, Sendable {
    public var seq: Int
    public var manifestBlobID: String
    public var blobCount: Int
    public var bytes: Int
    public var createdAt: Int
    public var id: Int { seq }

    enum CodingKeys: String, CodingKey {
        case seq, manifestBlobID = "manifest_blob_id", blobCount = "blob_count", bytes, createdAt = "created_at"
    }
}

public struct SyncGenerationList: Decodable, Equatable, Sendable {
    public var latestSeq: Int
    public var generations: [SyncGenerationSummary]
    public var serverEpoch: String
    enum CodingKeys: String, CodingKey { case latestSeq = "latest_seq", generations, serverEpoch = "server_epoch" }
}

public struct SyncGenerationPosted: Decodable, Equatable, Sendable {
    public var seq: Int
    public var serverEpoch: String
    enum CodingKeys: String, CodingKey { case seq, serverEpoch = "server_epoch" }
}

/// The server's base URL: `https://host[:port][/prefix]/api/sync/v1`. HTTPS only, without
/// credentials, query or fragment.
public struct SyncServerURL: Equatable, Hashable, Sendable {
    public static let apiPath = "/api/sync/v1"
    public let apiBase: URL
    public let displayString: String

    public init(_ text: String) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= 2_048, let parts = URLComponents(string: trimmed), parts.scheme?.lowercased() == "https",
              let host = parts.host?.lowercased(), !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, (parts.port ?? 443) > 0 else { throw SyncError.invalidServerURL }
        var path = parts.path
        while path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix(Self.apiPath) { path.removeLast(Self.apiPath.count) }
        var origin = URLComponents()
        origin.scheme = "https"; origin.host = host; origin.port = parts.port; origin.path = path
        guard let display = origin.string, let base = URL(string: display + Self.apiPath) else { throw SyncError.invalidServerURL }
        displayString = display
        apiBase = base
    }

    /// The agent API root, `/api/agent/v1`, beside the sync API on the same server.
    public static let agentAPIPath = "/api/agent/v1"

    /// The remote MCP endpoint an agent connects to with its `lcpa_` token.
    public var mcpURL: URL { URL(string: displayString + Self.agentAPIPath + "/mcp")! }

    func agentURL(_ path: String, query: [URLQueryItem] = []) -> URL {
        var components = URLComponents(string: displayString + Self.agentAPIPath)!
        components.path += path
        if !query.isEmpty { components.queryItems = query }
        return components.url!
    }

    func url(_ path: String, query: [URLQueryItem] = []) -> URL {
        var components = URLComponents(url: apiBase, resolvingAgainstBaseURL: false)!
        components.path += path
        if !query.isEmpty { components.queryItems = query }
        return components.url!
    }
}
