import Foundation

/// A grant as the server lists it, with this library's own record when the library created it.
public struct AgentGrantView: Identifiable, Equatable, Sendable {
    public let summary: AgentGrantSummary
    public let local: AgentGrantRecord?
    public var id: String { summary.grantID }
    /// Only grants this library created are published from it.
    public var createdHere: Bool { local != nil }
    public var expiresAt: Date { Date(timeIntervalSince1970: TimeInterval(summary.tokenExpiresAt)) }

    /// The token expires within 14 days (or has expired) and the grant is still in use.
    public func expiresSoon(now: Date = Date()) -> Bool {
        summary.status != .revoked && expiresAt.timeIntervalSince(now) < 14 * 86_400
    }
}

/// Settings > Agent access: create, list, rotate, revoke and take over publishing of grants.
/// Creating, rotating and taking over need the password. Tokens are returned to the caller to
/// show once and are never stored.
public final class AgentAccessService: @unchecked Sendable {
    private let account: SyncAccountService
    private let ledger: SyncLedger
    private let isDemoProfile: Bool

    public init(account: SyncAccountService, ledger: SyncLedger, isDemoProfile: Bool) {
        self.account = account; self.ledger = ledger; self.isDemoProfile = isDemoProfile
    }

    private var client: SyncHTTPClient { account.client }

    public var disclosureAccepted: Bool { ledger.agentDisclosureAcceptedAt != nil }

    public func acceptDisclosure() throws {
        guard !isDemoProfile else { throw SyncError.demoProfile }
        try ledger.acceptAgentDisclosure()
    }

    public func createGrant(name: String, classIDs: [UUID], startDate: String?, password: String) async throws -> AgentGrantCreated {
        guard !isDemoProfile else { throw SyncError.demoProfile }
        guard disclosureAccepted else { throw AgentAccessError.disclosureRequired }
        let classes = Array(NSOrderedSet(array: classIDs)) as? [UUID] ?? classIDs
        guard !classes.isEmpty else { throw AgentAccessError.noClasses }
        guard classes.count <= AgentShareGeneration.maxClasses else { throw AgentAccessError.shareTooLarge }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = String((trimmed.isEmpty ? "Agent" : trimmed).prefix(100))
        let (session, authKey) = try await account.confirmPassword(password)
        let created = try await client.createAgentGrant(token: session.token, AgentGrantRequest(
            authKey: authKey, name: label, classIDs: classes, startDate: startDate))
        // The token is shown only if this library can publish the grant; otherwise the new grant is
        // revoked again, so no grant exists whose token nobody saw.
        do {
            guard created.publisherDeviceID == ledger.deviceID else { throw AgentAccessError.notCreatedHere }
            try ledger.recordAgentGrant(created.grantID, name: created.name, createdAt: created.createdAt)
        } catch {
            try? await client.revokeAgentGrant(token: session.token, grantID: created.grantID)
            throw error
        }
        return created
    }

    public func grants() async throws -> [AgentGrantView] {
        let session = try account.currentSession()
        let local = Dictionary(ledger.agentGrants.map { ($0.grantID, $0) }, uniquingKeysWith: { a, _ in a })
        return try await client.agentGrants(token: session.token).map { AgentGrantView(summary: $0, local: local[$0.grantID]) }
    }

    /// A new token for the agent. For a grant this library created, this device also becomes its
    /// publisher again (its device ID changes with each sign-in), so the share stays current.
    public func rotate(_ grantID: String, password: String) async throws -> AgentGrantRotation {
        let (session, authKey) = try await account.confirmPassword(password)
        let rotated = try await client.rotateAgentGrant(token: session.token, grantID: grantID, authKey: authKey)
        if ledger.agentGrant(grantID) != nil {
            await AgentPublisherRebind.rebindLocalGrants(client: client, ledger: ledger, token: session.token,
                                                         authKey: authKey, only: grantID)
        }
        return rotated
    }

    /// Ends the agent's access; the server deletes the share. This library stops publishing to it.
    public func revoke(_ grantID: String) async throws {
        let session = try account.currentSession()
        do { try await client.revokeAgentGrant(token: session.token, grantID: grantID) }
        catch AgentAccessError.server(let failure) where failure.status == 404 {
            // Already gone from the server (revoked elsewhere or the account was reset): forget it here too.
        }
        try ledger.removeAgentGrant(grantID)
    }

    /// Makes this device the publisher of a grant this library created and continues from the
    /// server's current share, replacing it at the next publish. Needs the password.
    public func takeOverPublishing(_ grantID: String, password: String) async throws {
        guard var record = ledger.agentGrant(grantID) else { throw AgentAccessError.notCreatedHere }
        let (session, authKey) = try await account.confirmPassword(password)
        _ = try await client.rebindAgentPublisher(token: session.token, grantID: grantID, authKey: authKey)
        guard let remote = try await client.agentGrants(token: session.token).first(where: { $0.grantID == grantID }) else {
            throw AgentAccessError.server(SyncServerError(status: 404, code: "not_found"))
        }
        record.lastSeq = remote.currentSeq
        record.lastDigest = nil
        record.uploaded = []
        record.alert = nil
        record.lastStatus = "This library publishes this share."
        try ledger.updateAgentGrant(record)
    }

    public func usage(_ grantID: String, limit: Int = 20) async throws -> AgentGrantUsage {
        let session = try account.currentSession()
        return try await client.agentGrantUsage(token: session.token, grantID: grantID, limit: limit)
    }

    public func connectionDetails(for token: AgentToken) -> AgentConnectionDetails {
        AgentConnectionDetails(server: client.server, token: token)
    }
}
