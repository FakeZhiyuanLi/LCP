import CryptoKit
import Foundation
import LCPContextCore

/// The versioned, allow-listed backup projection (docs/sync-design.md, "What is backed up").
/// Each kind has its own DTO; the app's domain structs are never encoded directly, so a new
/// domain field stays on the Mac until it is added here on purpose.
public struct SyncProjection: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public var schemaVersion: Int
    public var terms: [Term]
    public var courses: [Course]
    public var classes: [Class]
    public var recordings: [Recording]
    public var transcriptRevisions: [TranscriptRevisionRecord]
    public var pinnedPayloads: [PinnedPayload]

    public struct DateOnly: Codable, Equatable, Sendable {
        public var year: Int, month: Int, day: Int
    }

    public struct Term: Codable, Equatable, Sendable {
        public var id: UUID
        public var name: String
        public var startDate: DateOnly?
        public var endDate: DateOnly?
        public var timeZoneID: String
        public var archived: Bool
    }

    public struct Course: Codable, Equatable, Sendable {
        public var id: UUID
        public var code: String
        public var title: String
    }

    public struct Class: Codable, Equatable, Sendable {
        public var id: UUID
        public var termID: UUID?
        public var courseID: UUID?
        public var courseCode: String
        public var title: String
        public var section: String
        public var instructor: String
        public var archived: Bool
        public var credits: Double?
        /// Free text the student typed.
        public var sessionDetails: String?
        public var location: String?
        /// The class colour the student chose (build 122); omitted when unset. Older apps ignore it.
        public var color: String? = nil
        /// The class's place in its term's list (build 123); omitted when unset. Older apps ignore it.
        public var sidebarPosition: Int? = nil
    }

    public struct Recording: Codable, Equatable, Sendable {
        public var id: UUID
        /// The current association only; association history is never backed up.
        public var classID: UUID?
        public var acceptedJobID: String?
        public var filename: String
        public var sizeBytes: UInt64
        public var sha256: String
        public var capturedAt: Date?
        public var timeZoneID: String?
        /// The capture time read from an older recording's filename, when no instant is known.
        public var legacyLocalTimestamp: String?
        public var retired: Bool
        public var currentTranscriptRevisionID: UUID?
    }

    /// Cues and audio events come from the payload itself.
    public struct TranscriptRevisionRecord: Codable, Equatable, Sendable {
        public var id: UUID
        public var recordingID: UUID
        public var acceptedJobID: String
        public var createdAt: Date
        public var duration: Double
        public var payloadSHA256: String
        public var payloadByteCount: UInt64
    }

    public struct PinnedPayload: Codable, Equatable, Sendable {
        public var sha256: String
        public var byteCount: UInt64
    }

    /// Projects the state, leaving out revisions the student purged. Explicit pins are kept only
    /// for transcript payloads that are themselves backed up.
    public init(state: ContextState, excluding purged: Set<UUID> = []) {
        schemaVersion = Self.currentSchemaVersion
        terms = state.terms.map {
            Term(id: $0.id, name: $0.name, startDate: $0.startDate.map(Self.dateOnly), endDate: $0.endDate.map(Self.dateOnly),
                 timeZoneID: $0.timeZoneID, archived: $0.archived)
        }
        courses = state.courses.map { Course(id: $0.id, code: $0.code, title: $0.title) }
        classes = state.classes.map {
            Class(id: $0.id, termID: $0.termID, courseID: $0.courseID, courseCode: $0.courseCode, title: $0.title,
                  section: $0.section, instructor: $0.instructor, archived: $0.archived, credits: $0.credits,
                  sessionDetails: $0.sessionDetails, location: $0.location, color: $0.color,
                  sidebarPosition: $0.sidebarPosition)
        }
        let revisions = state.transcriptRevisions.filter { !purged.contains($0.id) }
        let revisionIDs = Set(revisions.map(\.id))
        recordings = state.recordings.map {
            Recording(id: $0.id, classID: $0.classID, acceptedJobID: $0.acceptedJobID, filename: $0.filename,
                      sizeBytes: $0.sizeBytes, sha256: $0.sha256, capturedAt: $0.capturedAt, timeZoneID: $0.timeZoneID,
                      legacyLocalTimestamp: $0.legacyLocalTimestamp, retired: $0.retired,
                      currentTranscriptRevisionID: $0.currentTranscriptRevisionID.flatMap { revisionIDs.contains($0) ? $0 : nil })
        }
        transcriptRevisions = revisions.map {
            TranscriptRevisionRecord(id: $0.id, recordingID: $0.recordingID, acceptedJobID: $0.acceptedJobID,
                                     createdAt: $0.createdAt, duration: $0.duration,
                                     payloadSHA256: $0.content.sha256, payloadByteCount: $0.content.byteCount)
        }
        let transcriptDigests = Set(revisions.map(\.content.sha256))
        var seen = Set<String>()
        pinnedPayloads = state.pinnedPayloads.filter { transcriptDigests.contains($0.sha256) && seen.insert($0.sha256).inserted }
            .map { PinnedPayload(sha256: $0.sha256, byteCount: $0.byteCount) }
    }

    /// One payload per digest, in first-seen order.
    public var payloads: [PinnedPayload] {
        var seen = Set<String>()
        return transcriptRevisions.compactMap {
            seen.insert($0.payloadSHA256).inserted ? PinnedPayload(sha256: $0.payloadSHA256, byteCount: $0.payloadByteCount) : nil
        }
    }

    public static func encode(_ projection: SyncProjection) throws -> Data { try SyncManifest.encoder.encode(projection) }

    /// Identifies the projected content, so an unchanged library posts no new generation.
    public var digest: String {
        ((try? Self.encode(self)).map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }) ?? ""
    }

    private static func dateOnly(_ value: LocalDate) -> DateOnly { DateOnly(year: value.year, month: value.month, day: value.day) }
}

/// The plaintext of a manifest blob: the projection plus the blob that holds each payload.
public struct SyncManifest: Codable, Equatable, Sendable {
    public static let currentFormatVersion = 1
    public var formatVersion: Int
    public var createdAt: Date
    public var projection: SyncProjection
    public var payloads: [PayloadBlob]

    public struct PayloadBlob: Codable, Equatable, Sendable {
        public var sha256: String
        public var byteCount: UInt64
        public var blobID: String
        public init(sha256: String, byteCount: UInt64, blobID: String) {
            self.sha256 = sha256; self.byteCount = byteCount; self.blobID = blobID
        }
    }

    public init(createdAt: Date, projection: SyncProjection, payloads: [PayloadBlob]) {
        formatVersion = Self.currentFormatVersion
        self.createdAt = createdAt; self.projection = projection; self.payloads = payloads
    }

    /// `referenced_blob_ids` for a generation: the manifest blob plus every payload blob it names.
    public func referencedBlobIDs(manifestBlobID: String) -> [String] {
        var seen: Set<String> = [manifestBlobID]
        return [manifestBlobID] + payloads.map(\.blobID).filter { seen.insert($0).inserted }
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    public static func encode(_ manifest: SyncManifest) throws -> Data { try encoder.encode(manifest) }

    public static func decode(_ data: Data) throws -> SyncManifest {
        let manifest = try JSONDecoder().decode(SyncManifest.self, from: data)
        guard manifest.formatVersion == currentFormatVersion,
              manifest.projection.schemaVersion == SyncProjection.currentSchemaVersion else { throw SyncRestoreError.unsupportedBackup }
        return manifest
    }
}
