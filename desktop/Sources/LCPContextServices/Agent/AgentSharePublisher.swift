import CryptoKit
import Foundation
import LCPContextCore

public struct AgentPublishOutcome: Equatable, Sendable {
    public enum Result: Equatable, Sendable {
        case published(seq: Int)
        case upToDate
        case stopped(AgentShareAlert)
        case unavailable(String)
        case failed(String)
    }
    public let grantID: String
    public let result: Result
    public let uploadedPayloads: Int
}

/// Publishes the share of every active grant this library created and recorded in its ledger.
/// Grants the server lists that this library did not create are never published to. Payloads go
/// first, then one generation with this library's base_seq. Another publisher, a stale base or a
/// share published elsewhere stops publishing to that grant until the student takes over.
public final class AgentSharePublisher: @unchecked Sendable {
    private let client: SyncHTTPClient
    private let ledger: SyncLedger
    private let secrets: SyncSecretStore
    private let isDemoProfile: Bool
    private let now: @Sendable () -> Date
    private let pace: @Sendable (Int) async -> Void

    /// `pace` runs before each payload upload with the number already uploaded in this run; by
    /// default a large first share is spread out after its first 10 uploads, so it stays under the
    /// server's per-address rate limit.
    public init(client: SyncHTTPClient, ledger: SyncLedger, secrets: SyncSecretStore, isDemoProfile: Bool,
                now: @escaping @Sendable () -> Date = { Date() },
                pace: @escaping @Sendable (Int) async -> Void = { uploaded in
                    if uploaded >= 10 { try? await Task.sleep(nanoseconds: 250_000_000) }
                }) {
        self.client = client; self.ledger = ledger; self.secrets = secrets; self.isDemoProfile = isDemoProfile
        self.now = now; self.pace = pace
    }

    public func publish(state: ContextState, unavailablePayloads: Set<String> = [], only grantID: String? = nil,
                        payload: @escaping @Sendable (PayloadReference) throws -> Data) async throws -> [AgentPublishOutcome] {
        guard !isDemoProfile else { throw SyncError.demoProfile }
        let records = ledger.agentGrants.filter { grantID == nil || $0.grantID == grantID }
        guard !records.isEmpty, ledger.agentDisclosureAcceptedAt != nil else { return [] }
        let session = try SyncSession.load(server: client.server, ledger: ledger, secrets: secrets)
        let remote: [String: AgentGrantSummary]
        do {
            remote = Dictionary(try await client.agentGrants(token: session.token).map { ($0.grantID, $0) }, uniquingKeysWith: { a, _ in a })
        } catch {
            if case AgentAccessError.server(let failure) = error { SyncSession.forgetIfUnauthorized(SyncError.server(failure), secrets: secrets) }
            throw error
        }
        var outcomes: [AgentPublishOutcome] = []
        for record in records {
            try Task.checkCancellation()
            outcomes.append(await publish(record, remote: remote[record.grantID], session: session, state: state,
                                          unavailable: unavailablePayloads, payload: payload))
        }
        return outcomes
    }

    private func publish(_ stored: AgentGrantRecord, remote: AgentGrantSummary?, session: SyncSession, state: ContextState,
                         unavailable: Set<String>, payload: @Sendable (PayloadReference) throws -> Data) async -> AgentPublishOutcome {
        var record = stored
        func finish(_ result: AgentPublishOutcome.Result, status: String, uploaded: Int = 0) -> AgentPublishOutcome {
            record.lastStatus = status
            if case .stopped(let alert) = result { record.alert = alert }
            try? ledger.updateAgentGrant(record)
            return AgentPublishOutcome(grantID: record.grantID, result: result, uploadedPayloads: uploaded)
        }
        guard let remote else { return finish(.unavailable("missing"), status: "This grant is no longer on the server.") }
        guard remote.status != .revoked else { return finish(.unavailable("revoked"), status: "Revoked. Nothing is shared.") }
        if let alert = record.alert {
            return AgentPublishOutcome(grantID: record.grantID, result: .stopped(alert), uploadedPayloads: 0)
        }
        let device = ledger.deviceID
        let own = ledger.ownDeviceIDs
        guard remote.publisherDeviceID == device else {
            let alert: AgentShareAlert = own.contains(remote.publisherDeviceID) ? .deviceChanged : .notPublisher
            return finish(.stopped(alert), status: alert.message)
        }
        if remote.currentSeq != record.lastSeq, let by = remote.publishedByDeviceID, own.contains(by) {
            // This library's own earlier publish committed but its reply or ledger write was lost.
            record.lastSeq = remote.currentSeq
            record.lastDigest = nil
        }
        // A generation from another device moves the sequence on. While this library's own generation
        // should be current (it has a digest), a different publishing device also stops it; after a
        // take-over the digest is cleared and the next publish replaces the other device's share.
        let foreign = record.lastDigest != nil && remote.publishedByDeviceID.map { !own.contains($0) } == true
        if remote.currentSeq != record.lastSeq || foreign {
            return finish(.stopped(.publishedElsewhere), status: AgentShareAlert.publishedElsewhere.message)
        }
        let share = AgentShareProjection(state: state, classIDs: remote.classIDs, startDate: remote.startDate, unavailablePayloads: unavailable)
        let digest = share.digest
        if digest == record.lastDigest { return AgentPublishOutcome(grantID: record.grantID, result: .upToDate, uploadedPayloads: 0) }
        var uploaded = 0
        do {
            for reference in share.payloads where !record.uploaded.contains(reference.sha256) {
                await pace(uploaded)
                try await upload(reference, grantID: record.grantID, session: session, payload: payload)
                record.uploaded.insert(reference.sha256)
                uploaded += 1
            }
            let generation = share.generation(baseSeq: record.lastSeq)
            let published: AgentSharePublished
            do {
                published = try await client.postShareGeneration(token: session.token, grantID: record.grantID, generation)
            } catch AgentAccessError.server(let failure) where failure.code == "missing_payloads" {
                // The server dropped staged uploads (gc); upload those again and retry once.
                let missing = Set(failure.missing ?? [])
                for reference in share.payloads where missing.contains(reference.sha256) {
                    try await upload(reference, grantID: record.grantID, session: session, payload: payload)
                    uploaded += 1
                }
                published = try await client.postShareGeneration(token: session.token, grantID: record.grantID, generation)
            }
            record.lastSeq = published.seq
            record.lastDigest = digest
            record.uploaded = Set(share.payloads.map(\.sha256))
            record.lastPublishedAt = now()
            let count = share.recordings.count
            return finish(.published(seq: published.seq), status: "Shared \(share.classes.count) class\(share.classes.count == 1 ? "" : "es") and \(count) lecture\(count == 1 ? "" : "s").", uploaded: uploaded)
        } catch AgentAccessError.server(let failure) where failure.code == "stale_base_seq" {
            return finish(.stopped(.staleBase), status: AgentShareAlert.staleBase.message, uploaded: uploaded)
        } catch AgentAccessError.server(let failure) where failure.code == "not_publisher" {
            return finish(.stopped(.notPublisher), status: AgentShareAlert.notPublisher.message, uploaded: uploaded)
        } catch {
            if case AgentAccessError.server(let failure) = error { SyncSession.forgetIfUnauthorized(SyncError.server(failure), secrets: secrets) }
            return finish(.failed(error.localizedDescription), status: "Last publish failed: \(error.localizedDescription)", uploaded: uploaded)
        }
    }

    private func upload(_ reference: PayloadReference, grantID: String, session: SyncSession,
                        payload: @Sendable (PayloadReference) throws -> Data) async throws {
        let bytes = try payload(reference)
        guard bytes.count == reference.byteCount,
              SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == reference.sha256 else {
            throw ContextRepositoryError.invalidPayload
        }
        _ = try await client.putSharePayload(token: session.token, grantID: grantID, sha256: reference.sha256, data: bytes)
    }
}
