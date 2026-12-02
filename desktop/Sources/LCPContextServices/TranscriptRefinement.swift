import AVFoundation
import CryptoKit
import Foundation
import LCPContextCore

/// Splits transcripts saved as whole-recording text (no word timings) into sentence sections
/// with approximate times, using only the recording on this Mac. Nothing is sent anywhere.
///
/// Each refinement adds a new transcript revision with the same text and finer cues and makes it
/// current; the old revision stays, so existing citations still resolve to it. A transcript
/// refined by the current alignment version (or with real timings) is left alone, so running it
/// twice changes nothing; one refined by an older version is refined again from its original text.
@MainActor
public struct TranscriptRefinement {
    public enum Outcome: Equatable, Sendable {
        case refined(sections: Int)
        case unchanged
    }

    /// What the refinement needs from the library, gathered on the main actor.
    public struct Plan: Sendable {
        public let recordingID: UUID
        let revisionID: UUID
        let audioURL: URL
        let sizeBytes: UInt64
        let sha256: String
        let text: String
        let duration: Double
        let covered: Double?
        /// The current transcript is an approximate one from an older alignment version.
        public let isReRefine: Bool
    }

    public enum RefineError: LocalizedError {
        case audioChanged, cannotPlace
        public var errorDescription: String? {
            switch self {
            case .audioChanged: "Skipped: the lecture audio on this Mac doesn't match the recording."
            case .cannotPlace: "Skipped: LCP couldn't place this transcript's text in its recording."
            }
        }
    }

    private let library: URL
    private let repository: ContextRepository

    public init(library: URL, repository: ContextRepository) {
        self.library = library
        self.repository = repository
    }

    /// Lectures whose current transcript is whole-recording text and whose audio is on this Mac.
    public func candidates() -> [LectureRecording] {
        repository.state.recordings.filter { plan(for: $0) != nil }
    }

    private func plan(for recording: LectureRecording) -> Plan? {
        guard !recording.retired, let path = recording.localAudioPath, path.hasPrefix("/"),
              FileManager.default.fileExists(atPath: path),
              let revision = repository.state.transcriptRevisions.first(where: { $0.id == recording.currentTranscriptRevisionID }),
              revision.duration.isFinite, revision.duration > 0 else { return nil }
        let text: String
        let isReRefine: Bool
        if revision.timingSource == "approximate" {
            guard (revision.alignmentVersion ?? 1) < ApproximateAlignment.methodVersion else { return nil }
            // Start again from the original whole-recording text when it is still in the library.
            let original = repository.state.transcriptRevisions
                .filter { $0.recordingID == recording.id && $0.acceptedJobID == revision.acceptedJobID && Self.isWholeRecording($0) }
                .max { $0.createdAt < $1.createdAt }
            text = original.map { $0.cues.map(\.text).joined() } ?? revision.cues.map(\.text).joined(separator: " ")
            isReRefine = true
        } else {
            guard Self.isWholeRecording(revision) else { return nil }
            // Whole-recording passages split the text at whitespace and keep every character.
            text = revision.cues.map(\.text).joined()
            isReRefine = false
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return Plan(recordingID: recording.id, revisionID: revision.id, audioURL: URL(fileURLWithPath: path),
                    sizeBytes: recording.sizeBytes, sha256: recording.sha256, text: text, duration: revision.duration,
                    covered: revision.coveredDuration, isReRefine: isReRefine)
    }

    private static func isWholeRecording(_ revision: TranscriptRevision) -> Bool {
        guard revision.timingSource != "approximate", revision.duration > 0, !revision.cues.isEmpty else { return false }
        return revision.usesRecordingTiming == true || revision.cues.allSatisfy { $0.start == 0 && $0.end >= revision.duration - 0.01 }
    }

    public func plan(_ recordingID: UUID) -> Plan? {
        repository.state.recordings.first { $0.id == recordingID }.flatMap { plan(for: $0) }
    }

    /// The slow part (reading the audio), safe off the main actor. Verifies the audio is the
    /// recording's exact file before using it.
    public nonisolated static func sections(for plan: Plan) throws -> [TranscriptCue] {
        let handle = try FileHandle(forReadingFrom: plan.audioURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        var size: UInt64 = 0
        while let chunk = try handle.read(upToCount: 4 * 1_024 * 1_024), !chunk.isEmpty {
            hasher.update(data: chunk)
            size += UInt64(chunk.count)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard size == plan.sizeBytes, digest == plan.sha256 else { throw RefineError.audioChanged }
        // Only the covered span: a trimmed or send-limited transcript never reaches past it.
        let limit = min(plan.duration, plan.covered.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? plan.duration)
        let cues = try ApproximateAlignment.align(text: plan.text, audio: plan.audioURL, limit: limit)
        guard !cues.isEmpty else { throw RefineError.cannotPlace }
        return cues
    }

    /// Saves the sections as a new current revision. No change if the transcript moved on meanwhile.
    public func commit(_ plan: Plan, sections cues: [TranscriptCue]) throws -> Outcome {
        guard let recording = repository.state.recordings.first(where: { $0.id == plan.recordingID }),
              recording.currentTranscriptRevisionID == plan.revisionID,
              let old = repository.state.transcriptRevisions.first(where: { $0.id == plan.revisionID }),
              !cues.isEmpty else { return .unchanged }
        struct Payload: Encodable {
            let schema_version = 1
            let filename: String
            let size_bytes: UInt64
            let sha256: String
            let accepted_job_id: String
            let cues: [TranscriptCue]
            let audio_events: [TranscriptAudioEvent]
            let uses_recording_timing = false
            let timing_source = "approximate"
            let alignment_version = ApproximateAlignment.methodVersion
            let refined_from_revision_id: String
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(Payload(filename: recording.filename, size_bytes: recording.sizeBytes, sha256: recording.sha256,
                                              accepted_job_id: old.acceptedJobID, cues: cues, audio_events: old.audioEvents,
                                              refined_from_revision_id: old.id.uuidString))
        let content = try repository.storePayload(data, mediaType: "application/vnd.lcp.transcript+json")
        let revision = TranscriptRevision(recordingID: recording.id, acceptedJobID: old.acceptedJobID, content: content, cues: cues,
                                          audioEvents: old.audioEvents, duration: old.duration, usesRecordingTiming: false,
                                          coveredDuration: old.coveredDuration, volumeNormalized: old.volumeNormalized,
                                          coverageReason: old.coverageReason, timingSource: "approximate",
                                          alignmentVersion: ApproximateAlignment.methodVersion)
        try repository.update { state in
            guard let index = state.recordings.firstIndex(where: { $0.id == plan.recordingID }),
                  state.recordings[index].currentTranscriptRevisionID == plan.revisionID else {
                throw CocoaError(.userCancelled)
            }
            state.transcriptRevisions.append(revision)
            state.recordings[index].currentTranscriptRevisionID = revision.id
            state.recordings[index].status.observedAt = Date()
        }
        return .refined(sections: cues.count)
    }

    /// Everything on the main actor (tests and small libraries).
    public func refine(_ recordingID: UUID) throws -> Outcome {
        guard let plan = plan(recordingID) else { return .unchanged }
        return try commit(plan, sections: Self.sections(for: plan))
    }
}
