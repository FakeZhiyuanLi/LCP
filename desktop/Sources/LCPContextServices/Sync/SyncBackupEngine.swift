import CryptoKit
import Foundation
import LCPContextCore

public struct SyncBackupResult: Equatable, Sendable {
    /// The posted generation, or nil when the library was already up to date.
    public var seq: Int?
    public var uploadedPayloads: Int
    public var uploadedBytes: Int
    public var upToDate: Bool
    /// The server's epoch changed, so this run checked and re-sent a complete generation.
    public var fullUpload: Bool
}

/// One backup: diff the projection against the ledger, upload the missing blobs (one
/// `/blobs/missing` call for the blobs the ledger already knows, then PUTs), then post one
/// generation whose referenced set is the manifest blob plus every payload blob it names.
public final class SyncBackupEngine: @unchecked Sendable {
    private let client: SyncHTTPClient
    private let ledger: SyncLedger
    private let secrets: SyncSecretStore
    private let isDemoProfile: Bool
    private let now: @Sendable () -> Date

    public init(client: SyncHTTPClient, ledger: SyncLedger, secrets: SyncSecretStore, isDemoProfile: Bool,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.client = client; self.ledger = ledger; self.secrets = secrets
        self.isDemoProfile = isDemoProfile; self.now = now
    }

    /// `payload` returns verified bytes for a transcript payload reference. After another Mac posted
    /// to this library's lineage, backup stops until the student chooses `overrideConflict`.
    public func backUp(state: ContextState, overrideConflict: Bool = false,
                       payload: @escaping @Sendable (PayloadReference) throws -> Data) async throws -> SyncBackupResult {
        guard !isDemoProfile else { throw SyncError.demoProfile }
        let session = try SyncSession.load(server: client.server, ledger: ledger, secrets: secrets)
        if let conflict = ledger.backupConflictSeq, !overrideConflict { throw SyncError.backupConflict(latestSeq: conflict) }
        do {
            return try await run(session: session, state: state, override: overrideConflict, payload: payload)
        } catch {
            SyncSession.forgetIfUnauthorized(error, secrets: secrets)
            throw error
        }
    }

    private func run(session: SyncSession, state: ContextState, override: Bool,
                     payload: @escaping @Sendable (PayloadReference) throws -> Data) async throws -> SyncBackupResult {
        // Revisions that left the state since the last backup were purged by the student.
        let current = Set(state.transcriptRevisions.map(\.id))
        let newlyPurged = ledger.backedUpRevisions.subtracting(current)
        if !newlyPurged.isEmpty { try ledger.addPurged(newlyPurged) }
        let projection = SyncProjection(state: state, excluding: ledger.purgedRevisions)
        let projectionDigest = projection.digest

        let listing = try await client.libraries(token: session.token)
        var fullUpload = false
        if let known = ledger.serverEpoch, known != listing.serverEpoch {
            fullUpload = true
            try ledger.resetUploadState(epoch: listing.serverEpoch)
        }
        if !fullUpload, projectionDigest == ledger.lastManifestDigest {
            return SyncBackupResult(seq: nil, uploadedPayloads: 0, uploadedBytes: 0, upToDate: true, fullUpload: false)
        }

        var blobs = ledger.payloadBlobs
        let needed = projection.payloads
        let known = needed.compactMap { blobs[$0.sha256] }
        var missing = Set<String>()
        for start in stride(from: 0, to: known.count, by: 1_000) {
            try Task.checkCancellation()
            let chunk = Array(known[start..<min(start + 1_000, known.count)])
            missing.formUnion(try await client.missingBlobs(token: session.token, libraryID: session.binding.libraryID, ids: chunk))
        }
        if !missing.isEmpty { try ledger.forgetPayloadBlobs(missing) }

        let references = Dictionary(state.transcriptRevisions.map { ($0.content.sha256, $0.content) }, uniquingKeysWith: { a, _ in a })
        var uploaded = 0, bytes = 0
        for item in needed {
            try Task.checkCancellation()
            if let blob = blobs[item.sha256], !missing.contains(blob) { continue }
            guard let reference = references[item.sha256] else { throw SyncError.invalidResponse }
            let plaintext = try payload(reference)
            guard plaintext.count == reference.byteCount,
                  SHA256.hash(data: plaintext).map({ String(format: "%02x", $0) }).joined() == reference.sha256 else {
                throw ContextRepositoryError.invalidPayload
            }
            let sealed = try SyncBlobCipher.seal(plaintext, key: session.dataKey, context: session.blobContext,
                                                 role: .payload(sha256: item.sha256))
            _ = try await client.putBlob(token: session.token, libraryID: session.binding.libraryID, blobID: sealed.id, data: sealed.box)
            blobs[item.sha256] = sealed.id
            uploaded += 1; bytes += sealed.box.count
        }

        let manifest = SyncManifest(createdAt: now(), projection: projection, payloads: needed.map {
            SyncManifest.PayloadBlob(sha256: $0.sha256, byteCount: $0.byteCount, blobID: blobs[$0.sha256]!)
        })
        let sealedManifest = try SyncBlobCipher.seal(try SyncManifest.encode(manifest), key: session.dataKey,
                                                     context: session.blobContext, role: .manifest)
        _ = try await client.putBlob(token: session.token, libraryID: session.binding.libraryID,
                                     blobID: sealedManifest.id, data: sealedManifest.box)
        let referenced = manifest.referencedBlobIDs(manifestBlobID: sealedManifest.id)
        let posted = try await post(session: session, manifestID: sealedManifest.id, referenced: referenced,
                                    override: override, serverRestored: fullUpload)
        let kept = Dictionary(needed.map { ($0.sha256, blobs[$0.sha256]!) }, uniquingKeysWith: { a, _ in a })
        try ledger.recordBackup(seq: posted.seq, serverEpoch: posted.serverEpoch, manifestDigest: projectionDigest,
                                payloadBlobs: kept, revisions: Set(projection.transcriptRevisions.map(\.id)), at: now())
        return SyncBackupResult(seq: posted.seq, uploadedPayloads: uploaded, uploadedBytes: bytes + sealedManifest.box.count,
                                upToDate: false, fullUpload: fullUpload)
    }

    /// A stale `base_seq` means the lineage moved on without this post. It retries once only when the
    /// newest generation is this library's own earlier post whose reply was lost, when the server was
    /// restored to an older state, or when the student chose to override; otherwise backup stops.
    private func post(session: SyncSession, manifestID: String, referenced: [String], override: Bool,
                      serverRestored: Bool) async throws -> SyncGenerationPosted {
        let libraryID = session.binding.libraryID
        let earlierPending = ledger.pendingManifestBlobID
        try ledger.setPendingManifest(manifestID)
        do {
            return try await client.postGeneration(token: session.token, libraryID: libraryID, manifestBlobID: manifestID,
                                                   referencedBlobIDs: referenced, baseSeq: ledger.lastUploadedSeq)
        } catch SyncError.server(let failure) where failure.code == "stale_base_seq" {
            let listing = try await client.generations(token: session.token, libraryID: libraryID, limit: 1)
            let latest = failure.latestSeq ?? listing.latestSeq
            let ownLostPost = earlierPending != nil && listing.generations.first?.manifestBlobID == earlierPending
            let rolledBack = serverRestored || latest < ledger.lastUploadedSeq
            guard override || ownLostPost || rolledBack else {
                try? ledger.setBackupConflict(latest)
                throw SyncError.backupConflict(latestSeq: latest)
            }
            return try await client.postGeneration(token: session.token, libraryID: libraryID, manifestBlobID: manifestID,
                                                   referencedBlobIDs: referenced, baseSeq: latest)
        } catch SyncError.server(let failure) where failure.code == "missing_blobs" {
            // The next backup uploads these again.
            try? ledger.forgetPayloadBlobs(Set(failure.missing ?? []))
            throw SyncError.server(failure)
        }
    }
}
