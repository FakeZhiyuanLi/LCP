import CryptoKit
import Foundation
import LCPContextCore

public enum SyncRestoreError: LocalizedError, Equatable {
    case unsupportedBackup
    case noBackups
    case damagedManifest

    public var errorDescription: String? {
        switch self {
        case .unsupportedBackup: return "This backup was made by a newer version of LCP Desktop. Update LCP Desktop to restore it."
        case .noBackups: return "This library has no backups on the server yet."
        case .damagedManifest: return "The backup's index could not be decrypted or read, so nothing was restored."
        }
    }
}

/// A transcript revision left out of a restore because its blob was missing or damaged.
public struct SyncUnavailableTranscript: Equatable, Identifiable, Sendable {
    public let recordingID: UUID
    public let revisionID: UUID
    public let filename: String
    public var id: UUID { revisionID }
}

/// A downloaded, decrypted and verified backup, ready to install into a new library.
public struct SyncRestorePlan: Sendable {
    public let libraryID: String
    public let seq: Int
    public let payloadDirectory: URL
    public let unavailable: [SyncUnavailableTranscript]
    public let estimatedBytes: UInt64
    public let currentOnlyEstimatedBytes: UInt64
    public let stateLimit: UInt64
    let complete: ContextState
    let currentOnly: ContextState

    public var fitsLimit: Bool { estimatedBytes <= stateLimit }
    public var currentOnlyFitsLimit: Bool { currentOnlyEstimatedBytes <= stateLimit }

    public func state(currentRevisionsOnly: Bool) -> ContextState { currentRevisionsOnly ? currentOnly : complete }
}

/// Restore into a new library (docs/sync-design.md, "Restore"): download and decrypt the manifest
/// and blobs, verify every payload digest, rebuild a ContextState with no association history, and
/// install it through ContextRepository's staging, validation and commit path. Never `update()`.
public final class SyncRestoreService: @unchecked Sendable {
    public static let transcriptMediaType = "application/vnd.lcp.transcript+json"
    private let client: SyncHTTPClient
    private let ledger: SyncLedger
    private let secrets: SyncSecretStore
    private let stateLimit: UInt64

    public init(client: SyncHTTPClient, ledger: SyncLedger, secrets: SyncSecretStore,
                stateLimit: UInt64 = ContextRepository.maximumStateBytes) {
        self.client = client; self.ledger = ledger; self.secrets = secrets; self.stateLimit = stateLimit
    }

    public func libraries() async throws -> [SyncLibrarySummary] {
        let session = try SyncSession.load(server: client.server, ledger: ledger, secrets: secrets)
        return try await client.libraries(token: session.token).libraries.filter { $0.generationCount > 0 }
    }

    public func generations(libraryID: String) async throws -> [SyncGenerationSummary] {
        let session = try SyncSession.load(server: client.server, ledger: ledger, secrets: secrets)
        return try await client.generations(token: session.token, libraryID: libraryID, limit: 50).generations
    }

    /// Downloads generation `seq` (the latest when nil) into `workDirectory/payloads`.
    /// Decrypted transcripts are written only under `workDirectory`, which is removed again if
    /// preparation fails; after a successful prepare the caller removes it once installed or cancelled.
    public func prepare(libraryID: String, seq: Int? = nil, workDirectory: URL) async throws -> SyncRestorePlan {
        do { return try await download(libraryID: libraryID, seq: seq, workDirectory: workDirectory) }
        catch {
            try? FileManager.default.removeItem(at: workDirectory)
            throw error
        }
    }

    private func download(libraryID: String, seq: Int?, workDirectory: URL) async throws -> SyncRestorePlan {
        let session = try SyncSession.load(server: client.server, ledger: ledger, secrets: secrets)
        let listing = try await client.generations(token: session.token, libraryID: libraryID,
                                                   limit: 1, beforeSeq: seq.map { $0 + 1 })
        guard let generation = listing.generations.first, seq == nil || generation.seq == seq else { throw SyncRestoreError.noBackups }
        let context = SyncBlobContext(userID: session.binding.userID, libraryID: libraryID, keyVersion: session.dataKey.version)
        let manifestBox = try await client.getBlob(token: session.token, libraryID: libraryID, blobID: generation.manifestBlobID)
        let manifest: SyncManifest
        do {
            manifest = try SyncManifest.decode(SyncBlobCipher.open(manifestBox, expectedID: generation.manifestBlobID,
                                                                   key: session.dataKey, context: context, role: .manifest))
        } catch SyncRestoreError.unsupportedBackup { throw SyncRestoreError.unsupportedBackup }
        catch { throw SyncRestoreError.damagedManifest }

        let payloads = workDirectory.appendingPathComponent("payloads", isDirectory: true)
        try FileManager.default.createDirectory(at: payloads, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let blobs = Dictionary(manifest.payloads.map { ($0.sha256, $0) }, uniquingKeysWith: { a, _ in a })
        var transcripts: [String: ParsedTranscript] = [:]
        for item in manifest.projection.payloads where transcripts[item.sha256] == nil {
            try Task.checkCancellation()
            guard let blob = blobs[item.sha256], blob.byteCount == item.byteCount else { continue }
            let box: Data
            do { box = try await client.getBlob(token: session.token, libraryID: libraryID, blobID: blob.blobID) }
            catch SyncError.server(let failure) where failure.status == 404 { continue }
            guard let plaintext = try? SyncBlobCipher.open(box, expectedID: blob.blobID, key: session.dataKey, context: context,
                                                           role: .payload(sha256: item.sha256)),
                  UInt64(plaintext.count) == item.byteCount,
                  SHA256.hash(data: plaintext).map({ String(format: "%02x", $0) }).joined() == item.sha256,
                  let parsed = ParsedTranscript(plaintext) else { continue }
            try plaintext.write(to: payloads.appendingPathComponent(item.sha256 + ".blob"), options: .atomic)
            transcripts[item.sha256] = parsed
        }
        let (complete, unavailable) = Self.rebuild(manifest.projection, transcripts: transcripts, currentOnly: false)
        let (currentOnly, _) = Self.rebuild(manifest.projection, transcripts: transcripts, currentOnly: true)
        return SyncRestorePlan(libraryID: libraryID, seq: generation.seq, payloadDirectory: workDirectory,
                               unavailable: unavailable,
                               estimatedBytes: try ContextRepository.encodedStateByteCount(complete),
                               currentOnlyEstimatedBytes: try ContextRepository.encodedStateByteCount(currentOnly),
                               stateLimit: stateLimit, complete: complete, currentOnly: currentOnly)
    }

    /// Installs the plan into an empty library through the existing restore commit.
    @MainActor
    public static func install(_ plan: SyncRestorePlan, into repository: ContextRepository, currentRevisionsOnly: Bool,
                               beforeCommit: @MainActor () throws -> Void = {}) async throws {
        let estimate = currentRevisionsOnly ? plan.currentOnlyEstimatedBytes : plan.estimatedBytes
        guard estimate <= plan.stateLimit else { throw SyncError.restoreTooLarge(estimatedBytes: estimate, limit: plan.stateLimit) }
        try await repository.restoreRebuiltStateInBackground(plan.state(currentRevisionsOnly: currentRevisionsOnly),
                                                             payloadsFrom: plan.payloadDirectory,
                                                             expectedRevision: repository.state.revision, beforeCommit: beforeCommit)
    }

    static func rebuild(_ projection: SyncProjection, transcripts: [String: ParsedTranscript],
                        currentOnly: Bool) -> (ContextState, [SyncUnavailableTranscript]) {
        var state = ContextState()
        state.terms = projection.terms.map {
            AcademicTerm(id: $0.id, name: $0.name, startDate: $0.startDate.map { LocalDate(year: $0.year, month: $0.month, day: $0.day) },
                         endDate: $0.endDate.map { LocalDate(year: $0.year, month: $0.month, day: $0.day) },
                         timeZoneID: $0.timeZoneID, archived: $0.archived)
        }
        state.courses = projection.courses.map { AcademicCourse(id: $0.id, code: $0.code, title: $0.title) }
        state.classes = projection.classes.map {
            {
                var course = ClassEnrollment(id: $0.id, termID: $0.termID, courseID: $0.courseID, courseCode: $0.courseCode, title: $0.title,
                                             section: $0.section, instructor: $0.instructor, credits: $0.credits, archived: $0.archived,
                                             sessionDetails: $0.sessionDetails, location: $0.location)
                course.color = $0.color
                course.sidebarPosition = $0.sidebarPosition
                return course
            }($0)
        }
        let recordings = Dictionary(projection.recordings.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let currentIDs = Set(projection.recordings.compactMap(\.currentTranscriptRevisionID))
        var unavailable: [SyncUnavailableTranscript] = []
        for record in projection.transcriptRevisions where recordings[record.recordingID] != nil {
            if currentOnly && !currentIDs.contains(record.id) { continue }
            let revision = transcripts[record.payloadSHA256].map { parsed in
                TranscriptRevision(
                    id: record.id, recordingID: record.recordingID, acceptedJobID: record.acceptedJobID,
                    content: PayloadReference(sha256: record.payloadSHA256, byteCount: record.payloadByteCount, mediaType: transcriptMediaType),
                    cues: parsed.cues, audioEvents: parsed.audioEvents, createdAt: record.createdAt, duration: record.duration,
                    usesRecordingTiming: parsed.usesRecordingTiming)
            }
            // A missing or damaged blob, or a revision the library's own rules reject, is set aside
            // so the rest of the library still restores.
            guard let revision, ContextRepository.transcriptRevisionIsValid(revision) else {
                unavailable.append(SyncUnavailableTranscript(recordingID: record.recordingID, revisionID: record.id,
                                                             filename: recordings[record.recordingID]?.filename ?? ""))
                continue
            }
            state.transcriptRevisions.append(revision)
        }
        let restored = Dictionary(state.transcriptRevisions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        state.recordings = projection.recordings.map { record in
            let current = record.currentTranscriptRevisionID.flatMap { id in
                restored[id].flatMap { $0.recordingID == record.id && $0.acceptedJobID == record.acceptedJobID ? id : nil }
            }
            var status = LectureStatusFacts()
            status.transcriptAvailable = record.retired ? "retired" : current == nil ? "unavailable" : "available"
            return LectureRecording(id: record.id, classID: record.classID, filename: record.filename, sizeBytes: record.sizeBytes,
                                    sha256: record.sha256, capturedAt: record.capturedAt, timeZoneID: record.timeZoneID,
                                    legacyLocalTimestamp: record.legacyLocalTimestamp, acceptedJobID: record.acceptedJobID, currentTranscriptRevisionID: current, status: status,
                                    retired: record.retired, associationHistory: nil)
        }
        // Every restored revision is pinned so Clear Unpinned Cache keeps it. The projection's explicit
        // pins only name backed-up transcript payloads, so this covers every one that was restored.
        var pins: [String: PayloadReference] = [:]
        for revision in state.transcriptRevisions { pins[revision.content.sha256] = revision.content }
        state.pinnedPayloads = pins.values.sorted { $0.sha256 < $1.sha256 }
        return (state, unavailable)
    }
}

/// Cues, audio events and the timing flag rebuilt from a transcript payload's JSON.
struct ParsedTranscript {
    let cues: [TranscriptCue]
    let audioEvents: [TranscriptAudioEvent]
    let usesRecordingTiming: Bool?

    init?(_ data: Data) {
        struct Cue: Decodable { let start: Double; let end: Double; let text: String; let speaker: String? }
        struct Event: Decodable { let start: Double; let end: Double; let text: String; let type: String? }
        struct Payload: Decodable {
            let cues: [Cue]
            let audio_events: [Event]?
            let uses_recording_timing: Bool?
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data), payload.cues.count <= 200_000 else { return nil }
        cues = payload.cues.map { TranscriptCue(start: $0.start, end: $0.end, text: $0.text, speaker: $0.speaker) }
        audioEvents = (payload.audio_events ?? []).map { TranscriptAudioEvent(start: $0.start, end: $0.end, text: $0.text, type: $0.type ?? "audio_event") }
        usesRecordingTiming = payload.uses_recording_timing
    }
}
