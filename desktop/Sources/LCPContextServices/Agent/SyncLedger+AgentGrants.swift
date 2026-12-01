import Foundation

/// Why publishing to a grant stopped until the student acts.
public enum AgentShareAlert: String, Sendable {
    /// Another device is the grant's publisher (403 not_publisher, or the listing says so).
    case notPublisher = "not_publisher"
    /// The grant's publisher is this library's earlier device ID: this Mac signed in again.
    case deviceChanged = "device_changed"
    /// The share was published by another device, or the server's sequence moved on.
    case publishedElsewhere = "published_elsewhere"
    /// The server refused this library's base_seq (409 stale_base_seq).
    case staleBase = "stale_base_seq"

    public var message: String {
        switch self {
        case .deviceChanged:
            return "This Mac's LCP Sync sign-in changed, so the server sees it as a new device. Take over publishing with your password to keep updating this share."
        case .notPublisher:
            return "Another device publishes this share. Take over publishing with your password to publish from this library."
        case .publishedElsewhere:
            return "This share was published from another device. LCP stopped instead of replacing it; take over publishing to continue from here."
        case .staleBase:
            return "The server has a newer share than this library expected. LCP stopped instead of replacing it; take over publishing to continue from here."
        }
    }
}

/// A grant this library created. The agent token is never recorded.
public struct AgentGrantRecord: Equatable, Sendable {
    public let grantID: String
    public var name: String
    public var createdAt: Date
    public var lastSeq: Int
    public var lastDigest: String?
    public var lastPublishedAt: Date?
    public var lastStatus: String?
    public var alert: AgentShareAlert?
    public var uploaded: Set<String>
}

extension SyncLedger {
    public var agentDisclosureAcceptedAt: Date? {
        meta("agent_disclosure_accepted_at").flatMap(Double.init).map(Date.init(timeIntervalSince1970:))
    }

    public func acceptAgentDisclosure(at date: Date = Date()) throws {
        try setMeta("agent_disclosure_accepted_at", String(date.timeIntervalSince1970))
    }

    public var agentGrants: [AgentGrantRecord] {
        query("""
            SELECT grant_id, name, created_at, last_seq, COALESCE(last_digest, ''), COALESCE(last_published_at, ''),
                COALESCE(last_status, ''), COALESCE(alert, ''), uploaded FROM agent_grants ORDER BY created_at, grant_id
            """).map { row in
            AgentGrantRecord(grantID: row[0], name: row[1], createdAt: Date(timeIntervalSince1970: Double(row[2]) ?? 0),
                             lastSeq: Int(row[3]) ?? 0, lastDigest: row[4].isEmpty ? nil : row[4],
                             lastPublishedAt: Double(row[5]).map(Date.init(timeIntervalSince1970:)),
                             lastStatus: row[6].isEmpty ? nil : row[6], alert: AgentShareAlert(rawValue: row[7]),
                             uploaded: Set(row[8].split(separator: ",").map(String.init)))
        }
    }

    public func agentGrant(_ grantID: String) -> AgentGrantRecord? { agentGrants.first { $0.grantID == grantID } }

    public func recordAgentGrant(_ grantID: String, name: String, createdAt: Date) throws {
        try run("INSERT OR IGNORE INTO agent_grants (grant_id, name, created_at) VALUES (?, ?, ?)",
                [grantID, name, String(createdAt.timeIntervalSince1970)])
    }

    public func updateAgentGrant(_ record: AgentGrantRecord) throws {
        try run("""
            UPDATE agent_grants SET name = ?, last_seq = ?, last_digest = ?, last_published_at = ?, last_status = ?, alert = ?, uploaded = ?
            WHERE grant_id = ?
            """, [record.name, String(record.lastSeq), record.lastDigest ?? "",
                  record.lastPublishedAt.map { String($0.timeIntervalSince1970) } ?? "", record.lastStatus ?? "",
                  record.alert?.rawValue ?? "", record.uploaded.sorted().joined(separator: ","), record.grantID])
    }

    public func removeAgentGrant(_ grantID: String) throws {
        try run("DELETE FROM agent_grants WHERE grant_id = ?", [grantID])
    }
}
