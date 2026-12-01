import CryptoKit
import Foundation
import LCPContextCore

/// What one grant shares: its allowed classes and, for each of their recordings on or after the
/// grant's start date, the recording's metadata and current transcript payload only. Retired
/// recordings are left out entirely: retiring is how a lecture is removed in LCP. Built field
/// by field into the agent DTO (agent_dto.py), never from the backup projection.
public struct AgentShareProjection: Sendable {
    public let classes: [AgentShareGeneration.Class]
    public let recordings: [AgentShareGeneration.Recording]
    /// The current transcript payloads the share references, each once.
    public let payloads: [PayloadReference]

    public init(state: ContextState, classIDs: [UUID], startDate: String?, unavailablePayloads: Set<String> = []) {
        let allowed = Set(classIDs)
        let start = startDate.flatMap(Self.startInstant)
        let terms = Dictionary(state.terms.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        let shared = state.classes.filter { allowed.contains($0.id) }.prefix(AgentShareGeneration.maxClasses)
        classes = shared.map {
            AgentShareGeneration.Class(id: $0.id, courseCode: Self.limit($0.courseCode, 64), title: Self.limit($0.title, 256),
                                       term: $0.termID.flatMap { terms[$0] }.map { Self.limit($0, 128) },
                                       section: Self.limit($0.section, 64), instructor: Self.limit($0.instructor, 256))
        }
        let sharedIDs = Set(shared.map(\.id))
        let revisions = Dictionary(state.transcriptRevisions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let eligible = state.recordings.filter { recording in
            guard let classID = recording.classID, sharedIDs.contains(classID), !recording.retired else { return false }
            guard let start else { return true }
            return recording.capturedAt.map { $0 >= start } ?? false
        }
        .sorted { ($0.capturedAt ?? .distantPast, $0.id.uuidString) > ($1.capturedAt ?? .distantPast, $1.id.uuidString) }
        .prefix(AgentShareGeneration.maxRecordings)
        var references: [PayloadReference] = []
        var seen = Set<String>()
        recordings = eligible.map { recording in
            var transcript: AgentShareGeneration.Transcript?
            var duration: Double?
            if let id = recording.currentTranscriptRevisionID, let revision = revisions[id], revision.recordingID == recording.id,
               !unavailablePayloads.contains(revision.content.sha256), revision.content.byteCount <= 32 * 1_024 * 1_024 {
                transcript = .init(revisionID: revision.id, sha256: revision.content.sha256, byteCount: Int(revision.content.byteCount),
                                   acceptedJobID: Self.limit(revision.acceptedJobID, 200))
                duration = revision.duration.isFinite && revision.duration >= 0 ? min(revision.duration, 10_000_000) : nil
                if seen.insert(revision.content.sha256).inserted { references.append(revision.content) }
            }
            return AgentShareGeneration.Recording(
                id: recording.id, classID: recording.classID!, filename: Self.limit(recording.filename, 255),
                capturedAt: recording.capturedAt.map(Self.instant), timeZoneID: recording.timeZoneID.map { Self.limit($0, 64) },
                duration: duration, retired: recording.retired, transcript: transcript)
        }
        payloads = references
    }

    public func generation(baseSeq: Int) -> AgentShareGeneration {
        AgentShareGeneration(baseSeq: baseSeq, classes: classes, recordings: recordings)
    }

    /// Identifies the shared content, so an unchanged share publishes nothing.
    public var digest: String {
        let data = (try? generation(baseSeq: 0).encoded()) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The server's start-date rule: a date means 00:00 UTC; an instant needs a time zone.
    public static func startInstant(_ value: String) -> Date? {
        if value.count == 10 { return parse(value + "T00:00:00Z") }
        return parse(value)
    }

    static func instant(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    private static func parse(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value)
    }

    /// The server's limits count Unicode code points (Python `len`), not Swift Characters.
    static func limit(_ value: String, _ count: Int) -> String {
        guard value.unicodeScalars.count > count else { return value }
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: value.unicodeScalars.prefix(count))
        return String(scalars)
    }
}
