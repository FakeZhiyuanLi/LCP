import CryptoKit
import Foundation
@testable import LCPContextServices

/// One grant in the stub server, following sync/lcp_sync/agent_grants.py and agent_shares.py.
struct StubGrant {
    var grantID: String
    var userID: String
    var name: String
    var classIDs: [String]
    var startDate: String?
    var startAt: Double?
    var token: String?
    var tokenExpiresAt: Int
    var createdAt: Int
    var revokedAt: Int?
    var publisherDeviceID: String
    var latestSeq = 0
    var publishedAt: Int?
    var publishedByDeviceID: String?
    var recordingCount: Int?
    var linked: [String: Int] = [:]
    var audit: [(tool: String, outcome: String, at: Int)] = []
    var lastGeneration: [String: Any]?
    var payloadPuts = 0
}

extension SyncStubServer {
    typealias Reply = (Int, [String: String], Data, URL?)

    var allTokensIssued: [String] { agentGrants.values.compactMap(\.token) }

    func addAudit(_ grantID: String, tool: String, outcome: String = "allowed") {
        lock.withLock { agentGrants[grantID]?.audit.append((tool, outcome, now)) }
    }

    func grant(_ grantID: String) -> StubGrant? { lock.withLock { agentGrants[grantID] } }

    /// Another device of the same account publishes or rebinds, for 409 and not_publisher tests.
    func setGrant(_ grantID: String, _ change: (inout StubGrant) -> Void) {
        lock.withLock { if var grant = agentGrants[grantID] { change(&grant); agentGrants[grantID] = grant } }
    }

    func handleAgent(method: String, url: URL, headers: [String: String], body: Data) -> Reply {
        guard let bearer = headers["Authorization"], bearer.hasPrefix("Bearer lcps_"),
              let who = tokens[String(bearer.dropFirst(7))] else { return error(401, "unauthorized") }
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        let parts = url.path.dropFirst("/api/agent/v1/".count).split(separator: "/").map(String.init)
        guard parts.first == "grants" else { return error(404, "not_found") }
        if parts.count == 1 {
            if method == "GET" { return ok(["grants": agentGrantOrder.compactMap { agentGrants[$0] }.filter { $0.userID == who.userID }.map(listing)]) }
            if method == "POST" { return createGrant(json, who: who) }
            return error(405, "method_not_allowed")
        }
        let grantID = parts[1]
        guard grantID.count == 32 else { return error(400, "invalid_id") }
        guard var grant = agentGrants[grantID], grant.userID == who.userID else { return error(404, "not_found") }
        switch (method, Array(parts.dropFirst(2))) {
        case ("POST", ["rotate"]):
            guard checkAuthKey(json["auth_key"], who.userID) else { return error(403, "invalid_credentials") }
            guard grant.revokedAt == nil else { return error(409, "grant_revoked") }
            grant.token = "lcpa_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
            grant.tokenExpiresAt = now + 180 * 86_400
            agentGrants[grantID] = grant
            return ok(["grant_id": grantID, "token": grant.token!, "token_expires_at": grant.tokenExpiresAt])
        case ("POST", ["publisher"]):
            guard checkAuthKey(json["auth_key"], who.userID) else { return error(403, "invalid_credentials") }
            guard grant.revokedAt == nil else { return error(409, "grant_revoked") }
            grant.publisherDeviceID = who.deviceID
            agentGrants[grantID] = grant
            return ok(["grant_id": grantID, "publisher_device_id": who.deviceID])
        case ("POST", ["revoke"]):
            grant.revokedAt = grant.revokedAt ?? now
            grant.token = nil
            grant.linked = [:]
            grant.lastGeneration = nil
            agentGrants[grantID] = grant
            return (204, [:], Data(), nil)
        case ("GET", ["usage"]):
            let limit = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "limit" }?.value.flatMap(Int.init) ?? 50
            let calls = grant.audit.reversed().prefix(limit).map { ["tool": $0.tool, "outcome": $0.outcome, "at": $0.at] as [String: Any] }
            let publications: [[String: Any]] = grant.publishedAt.map {
                [["seq": grant.latestSeq, "device_id": grant.publishedByDeviceID ?? "", "created_at": $0]]
            } ?? []
            return ok(["usage": Array(calls), "publications": publications])
        case ("PUT", let rest) where rest.count == 2 && rest[0] == "payloads":
            guard grant.revokedAt == nil else { return error(404, "not_found") }
            guard grant.publisherDeviceID == who.deviceID else { return error(403, "not_publisher") }
            guard SHA256.hash(data: body).map({ String(format: "%02x", $0) }).joined() == rest[1] else { return error(400, "digest_mismatch") }
            guard let document = try? JSONSerialization.jsonObject(with: body) as? [String: Any], document["cues"] is [Any] else {
                return error(400, "invalid_payload")
            }
            let created = grant.linked[rest[1]] == nil
            grant.linked[rest[1]] = body.count
            grant.payloadPuts += 1
            agentGrants[grantID] = grant
            return (created ? 201 : 200, ["Content-Type": "application/json"], encode(["created": created]), nil)
        case ("POST", ["generations"]):
            return publish(json, grant: grant, who: who)
        default:
            return error(404, "not_found")
        }
    }

    private func listing(_ grant: StubGrant) -> [String: Any] {
        let status = grant.revokedAt != nil ? "revoked" : grant.token == nil ? "rotation_required" : now >= grant.tokenExpiresAt ? "expired" : "active"
        func value(_ x: Any?) -> Any { x ?? NSNull() }
        return ["grant_id": grant.grantID, "name": grant.name, "class_ids": grant.classIDs.sorted(), "capabilities": ["read_context"],
                "start_date": value(grant.startDate), "status": status, "created_at": grant.createdAt,
                "token_issued_at": grant.createdAt, "token_expires_at": grant.tokenExpiresAt, "revoked_at": value(grant.revokedAt),
                "publisher_device_id": grant.publisherDeviceID, "current_seq": grant.latestSeq, "published_at": value(grant.publishedAt),
                "published_by_device_id": value(grant.publishedByDeviceID), "recording_count": value(grant.recordingCount),
                "last_used_at": value(grant.audit.last?.at)]
    }

    private func createGrant(_ json: [String: Any], who: (userID: String, deviceID: String)) -> Reply {
        guard Set(json.keys).isSubset(of: ["auth_key", "name", "class_ids", "capabilities", "start_date"]),
              let name = json["name"] as? String, !name.isEmpty, name.count <= 100,
              let classes = json["class_ids"] as? [String], !classes.isEmpty, classes.count <= 64,
              classes.allSatisfy({ UUID(uuidString: $0) != nil }), let capabilities = json["capabilities"] as? [String] else {
            return error(400, "invalid_request")
        }
        guard Set(classes).count == classes.count else { return error(400, "duplicate_ids") }
        guard capabilities == ["read_context"] else { return error(400, "unsupported_capability") }
        var startAt: Double?
        if let start = json["start_date"] as? String {
            guard let parsed = Self.parseStart(start) else { return error(400, "invalid_request") }
            startAt = parsed
        }
        guard checkAuthKey(json["auth_key"], who.userID) else { return error(403, "invalid_credentials") }
        guard agentGrants.values.filter({ $0.userID == who.userID && $0.revokedAt == nil }).count < 20 else {
            return error(409, "too_many_grants")
        }
        let grantID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let token = "lcpa_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        agentGrants[grantID] = StubGrant(grantID: grantID, userID: who.userID, name: name, classIDs: classes.map { $0.uppercased() },
                                         startDate: json["start_date"] as? String, startAt: startAt, token: token,
                                         tokenExpiresAt: now + 180 * 86_400, createdAt: now, publisherDeviceID: who.deviceID)
        agentGrantOrder.append(grantID)
        return (201, ["Content-Type": "application/json"], encode([
            "grant_id": grantID, "token": token, "token_expires_at": now + 180 * 86_400, "name": name, "class_ids": classes,
            "capabilities": capabilities, "start_date": (json["start_date"] as? String) as Any? ?? NSNull(),
            "publisher_device_id": who.deviceID, "created_at": now,
        ]), nil)
    }

    /// Strict like agent_dto.GenerationBody (extra="forbid", every field present) and agent_shares._check_scope.
    private func publish(_ json: [String: Any], grant: StubGrant, who: (userID: String, deviceID: String)) -> Reply {
        guard grant.revokedAt == nil else { return error(404, "not_found") }
        guard grant.publisherDeviceID == who.deviceID else { return error(403, "not_publisher") }
        guard Set(json.keys) == ["schema_version", "base_seq", "classes", "recordings", "payloads"],
              json["schema_version"] as? Int == 1, let base = json["base_seq"] as? Int,
              let classes = json["classes"] as? [[String: Any]], let recordings = json["recordings"] as? [[String: Any]],
              let payloads = json["payloads"] as? [String] else { return error(400, "invalid_request") }
        for item in classes {
            guard Set(item.keys) == ["id", "courseCode", "title", "term", "section", "instructor"],
                  Self.uuid(item["id"]), item["courseCode"] is String, item["title"] is String,
                  item["term"] is String || item["term"] is NSNull, item["section"] is String, item["instructor"] is String,
                  (item["courseCode"] as! String).count <= 64, (item["title"] as! String).count <= 256 else { return error(400, "invalid_request") }
        }
        for item in recordings {
            guard Set(item.keys) == ["id", "classID", "filename", "capturedAt", "timeZoneID", "duration", "retired", "transcript"],
                  Self.uuid(item["id"]), Self.uuid(item["classID"]), let filename = item["filename"] as? String, !filename.isEmpty,
                  item["capturedAt"] is NSNull || (item["capturedAt"] as? String).flatMap(Self.parseInstant) != nil,
                  item["timeZoneID"] is String || item["timeZoneID"] is NSNull,
                  item["duration"] is NSNull || item["duration"] is NSNumber, item["retired"] is Bool else { return error(400, "invalid_request") }
            if let transcript = item["transcript"] as? [String: Any] {
                guard Set(transcript.keys) == ["revisionID", "sha256", "byteCount", "acceptedJobID"], Self.uuid(transcript["revisionID"]),
                      (transcript["sha256"] as? String)?.count == 64, transcript["byteCount"] is Int, transcript["acceptedJobID"] is String else {
                    return error(400, "invalid_request")
                }
            } else if !(item["transcript"] is NSNull) { return error(400, "invalid_request") }
        }
        let classIDs = classes.map { ($0["id"] as! String).uppercased() }
        let allowed = Set(grant.classIDs)
        guard Set(classIDs).isSubset(of: allowed), recordings.allSatisfy({ allowed.contains(($0["classID"] as! String).uppercased()) }) else {
            return error(400, "outside_grant")
        }
        if let start = grant.startAt {
            for item in recordings {
                guard let captured = (item["capturedAt"] as? String).flatMap(Self.parseInstant), captured >= start else {
                    return error(400, "outside_grant")
                }
            }
        }
        var sizes: [String: Int] = [:]
        for item in recordings {
            guard classIDs.contains((item["classID"] as! String).uppercased()) else { return error(400, "unknown_class") }
            if let transcript = item["transcript"] as? [String: Any] {
                sizes[transcript["sha256"] as! String] = transcript["byteCount"] as? Int
            }
        }
        guard Set(payloads).isSubset(of: Set(sizes.keys)) else { return error(400, "outside_grant") }
        guard Set(payloads) == Set(sizes.keys) else { return error(400, "payloads_mismatch") }
        guard base == grant.latestSeq else {
            return (409, ["Content-Type": "application/json"], encode(["error": "stale_base_seq", "latest_seq": grant.latestSeq]), nil)
        }
        let missing = sizes.keys.filter { grant.linked[$0] == nil }.sorted()
        guard missing.isEmpty else {
            return (400, ["Content-Type": "application/json"], encode(["error": "missing_payloads", "missing": missing]), nil)
        }
        var updated = grant
        updated.latestSeq += 1
        updated.publishedAt = now
        updated.publishedByDeviceID = who.deviceID
        updated.recordingCount = recordings.count
        updated.lastGeneration = json
        agentGrants[grant.grantID] = updated
        return (201, ["Content-Type": "application/json"], encode(["seq": updated.latestSeq, "charged_bytes": sizes.values.reduce(0, +)]), nil)
    }

    static func uuid(_ value: Any?) -> Bool {
        guard let text = value as? String else { return false }
        return UUID(uuidString: text) != nil && text == text.uppercased()
    }

    static func parseInstant(_ value: String) -> Double? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: value) { return date.timeIntervalSince1970 }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value)?.timeIntervalSince1970
    }

    static func parseStart(_ value: String) -> Double? {
        if value.count == 10 { return parseInstant(value + "T00:00:00Z") }
        return parseInstant(value)
    }
}
