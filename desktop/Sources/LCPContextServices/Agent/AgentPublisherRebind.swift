import Foundation

/// After a password change, a reset or a token rotation, this library has a new device ID (or the
/// grant still names an old one). With the auth key in hand, make this device the publisher of the
/// grants this library created again, and continue from its own last share.
enum AgentPublisherRebind {
    static func rebindLocalGrants(client: SyncHTTPClient, ledger: SyncLedger, token: String, authKey: Data,
                                  only grantID: String? = nil) async {
        let records = ledger.agentGrants.filter { grantID == nil || $0.grantID == grantID }
        guard !records.isEmpty else { return }
        var rebound = Set<String>()
        for record in records {
            do {
                _ = try await client.rebindAgentPublisher(token: token, grantID: record.grantID, authKey: authKey)
                rebound.insert(record.grantID)
            } catch {
                var failed = record
                failed.lastStatus = "Could not update the publisher: \(error.localizedDescription)"
                try? ledger.updateAgentGrant(failed)
            }
        }
        guard !rebound.isEmpty, let listing = try? await client.agentGrants(token: token) else { return }
        let own = ledger.ownDeviceIDs
        for var record in ledger.agentGrants where rebound.contains(record.grantID) {
            guard let remote = listing.first(where: { $0.grantID == record.grantID }) else { continue }
            if record.alert == .deviceChanged || record.alert == .notPublisher { record.alert = nil }
            if remote.currentSeq != record.lastSeq, let by = remote.publishedByDeviceID, own.contains(by) {
                record.lastSeq = remote.currentSeq
                record.lastDigest = nil
            }
            record.lastStatus = "This Mac publishes this share."
            try? ledger.updateAgentGrant(record)
        }
    }
}
