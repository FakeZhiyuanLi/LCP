import Foundation

/// The student-side `/api/agent/v1/grants` routes, on run A's transport (HTTPS only, no
/// redirects, bounded responses, back-off on 429 and 503). Device tokens (`lcps_`) only.
extension SyncHTTPClient {
    public func createAgentGrant(token: String, _ request: AgentGrantRequest) async throws -> AgentGrantCreated {
        struct Response: Decodable {
            let grant_id: String, token: String, token_expires_at: Int, name: String, class_ids: [String]
            let start_date: String?, publisher_device_id: String, created_at: Int
        }
        var body: [String: Any] = ["auth_key": request.authKey.base64EncodedString(), "name": request.name,
                                   "class_ids": request.classIDs.map(\.uuidString), "capabilities": ["read_context"]]
        if let start = request.startDate { body["start_date"] = start }
        let response: Response = try await agent("POST", "/grants", token: token, body: body)
        return AgentGrantCreated(grantID: response.grant_id, token: AgentToken(response.token),
                                 tokenExpiresAt: Date(timeIntervalSince1970: TimeInterval(response.token_expires_at)),
                                 name: response.name, classIDs: response.class_ids.compactMap(UUID.init(uuidString:)),
                                 startDate: response.start_date, publisherDeviceID: response.publisher_device_id,
                                 createdAt: Date(timeIntervalSince1970: TimeInterval(response.created_at)))
    }

    public func agentGrants(token: String) async throws -> [AgentGrantSummary] {
        struct Response: Decodable { let grants: [AgentGrantSummary] }
        let response: Response = try await agent("GET", "/grants", token: token)
        return response.grants
    }

    public func rotateAgentGrant(token: String, grantID: String, authKey: Data) async throws -> AgentGrantRotation {
        struct Response: Decodable { let grant_id: String, token: String, token_expires_at: Int }
        let response: Response = try await agent("POST", "/grants/\(try Self.grantPath(grantID))/rotate", token: token,
                                                 body: ["auth_key": authKey.base64EncodedString()])
        return AgentGrantRotation(grantID: response.grant_id, token: AgentToken(response.token),
                                  tokenExpiresAt: Date(timeIntervalSince1970: TimeInterval(response.token_expires_at)))
    }

    /// Makes this device the grant's only publisher. Returns the publisher device ID.
    public func rebindAgentPublisher(token: String, grantID: String, authKey: Data) async throws -> String {
        struct Response: Decodable { let publisher_device_id: String }
        let response: Response = try await agent("POST", "/grants/\(try Self.grantPath(grantID))/publisher", token: token,
                                                 body: ["auth_key": authKey.base64EncodedString()])
        return response.publisher_device_id
    }

    public func revokeAgentGrant(token: String, grantID: String) async throws {
        try await mapAgentErrors {
            _ = try await send("POST", url: server.agentURL("/grants/\(try Self.grantPath(grantID))/revoke"), token: token,
                               body: try Self.encode([:]))
        }
    }

    public func agentGrantUsage(token: String, grantID: String, limit: Int = 50) async throws -> AgentGrantUsage {
        let url = server.agentURL("/grants/\(try Self.grantPath(grantID))/usage",
                                  query: [URLQueryItem(name: "limit", value: String(min(max(limit, 1), 200)))])
        return try await mapAgentErrors { try await json("GET", url: url, token: token) }
    }

    /// The exact transcript payload bytes. Returns true when the server stored new cues.
    public func putSharePayload(token: String, grantID: String, sha256: String, data: Data) async throws -> Bool {
        struct Response: Decodable { let created: Bool }
        guard sha256.utf8.count == 64, sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw SyncError.invalidResponse
        }
        guard data.count <= 32 * 1_024 * 1_024 else { throw AgentAccessError.server(SyncServerError(status: 413, code: "body_too_large")) }
        return try await mapAgentErrors {
            let (body, _) = try await send("PUT", url: server.agentURL("/grants/\(try Self.grantPath(grantID))/payloads/\(sha256)"),
                                           token: token, body: data, contentType: "application/vnd.lcp.transcript+json")
            return try Self.decode(Response.self, body).created
        }
    }

    public func postShareGeneration(token: String, grantID: String, _ generation: AgentShareGeneration) async throws -> AgentSharePublished {
        let body = try generation.encoded()
        return try await mapAgentErrors {
            let (data, _) = try await send("POST", url: server.agentURL("/grants/\(try Self.grantPath(grantID))/generations"),
                                           token: token, body: body)
            return try Self.decode(AgentSharePublished.self, data)
        }
    }

    private func agent<T: Decodable>(_ method: String, _ path: String, token: String, body: [String: Any]? = nil) async throws -> T {
        try await mapAgentErrors { try await json(method, url: server.agentURL(path), token: token, body: body) }
    }

    private func mapAgentErrors<T>(_ work: () async throws -> T) async throws -> T {
        do { return try await work() } catch SyncError.server(let failure) { throw AgentAccessError.server(failure) }
    }

    private static func grantPath(_ value: String) throws -> String {
        try requireHexID(value)
        return value
    }
}
