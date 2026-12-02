import AVFoundation
import CryptoKit
import Darwin
import Foundation
import LCPContextCore

public enum LectureTranscriptSource: Sendable {
    case recording, newSubmission, transcriptionID(String), jsonFile(URL)
}

public struct LocalLectureTranscription: Sendable {
    private let recording: LectureRecording
    private let directory: URL
    private let responseURL: URL

    public init(library: URL, recording: LectureRecording) {
        self.recording = recording
        directory = library.appendingPathComponent("Pending Transcripts", isDirectory: true)
        let identity = "\(recording.id.uuidString)/\(recording.sizeBytes)/\(recording.sha256)"
        let digest = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        responseURL = directory.appendingPathComponent(digest + ".json")
    }

    public var hasSavedResponse: Bool { FileManager.default.fileExists(atPath: responseURL.path) }

    public struct Prepared: Sendable {
        public let transcript: ElevenLabsTranscriptionResult
        /// Seconds from the start that were sent when trailing silence was left out; nil = all.
        public let coveredDuration: Double?
        /// True when a quiet recording was sent as a volume-normalized copy.
        public let volumeNormalized: Bool
        /// Why only `coveredDuration` was sent.
        public let coverageReason: TranscriptCoverageReason?
        fileprivate let responseHash: String
        fileprivate let pendingHash: String?

        /// Internal so tests can save a parsed fictional response without audio.
        init(transcript: ElevenLabsTranscriptionResult, responseHash: String, pendingHash: String?, coveredDuration: Double? = nil,
             volumeNormalized: Bool = false, coverageReason: TranscriptCoverageReason? = nil) {
            self.transcript = transcript; self.responseHash = responseHash; self.pendingHash = pendingHash
            self.coveredDuration = coveredDuration; self.volumeNormalized = volumeNormalized
            self.coverageReason = coveredDuration == nil ? nil : coverageReason ?? .trailingSilence
        }
    }

    /// `sendLimit`: send at most this many seconds from the start (a recorder left running with no
    /// clear end of sound). The trailing-silence trim still applies when it is shorter.
    public func prepare(source: LectureTranscriptSource, sendLimit: TimeInterval? = nil,
                        client: () async throws -> ElevenLabsTranscriptionClient) async throws -> Prepared {
        guard let path = recording.localAudioPath, path.hasPrefix("/") else { throw ElevenLabsTranscriptionError.invalidAudio }
        let audio = URL(fileURLWithPath: path)
        let verified = try await AudioPlaybackService.verifyAudio(url: audio, recording: recording)
        let duration = try AVAudioPlayer(data: verified).duration
        guard duration.isFinite, duration > 0 else { throw ElevenLabsTranscriptionError.invalidAudio }
        let lease = try lock()
        defer { close(lease) }
        try Task.checkCancellation()
        let response: Data
        let supplied: Bool
        var covered: Double?
        var normalized = false
        var reason: TranscriptCoverageReason?
        switch source {
        case .recording where hasSavedResponse:
            supplied = false
            response = try Self.read(responseURL)
            (covered, normalized, reason) = readCoverage()
        case .recording, .newSubmission:
            supplied = false
            // Leave out long trailing silence (0 to the end of sound plus a margin), and raise the
            // volume of a quiet recording. Either way a temporary copy is sent; the original is
            // never modified, so cue times stay aligned.
            let analysis = try? TrailingSilenceDetector.analyze(url: audio)
            var end = analysis?.trimEnd
            reason = end == nil ? nil : .trailingSilence
            if let sendLimit, sendLimit > 0, sendLimit < (end ?? duration) - 1 {
                end = sendLimit
                reason = .sendLimit
            }
            var copy: URL?
            if analysis?.needsNormalization == true {
                copy = try VolumeNormalizer.makeNormalizedCopy(of: audio, until: end)
                normalized = true
            } else if let end {
                copy = try await TrailingSilenceDetector.makeTrimmedCopy(of: audio, until: end)
            }
            defer { if let copy { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) } }
            if let copy {
                if let end {
                    let sent = try await AVURLAsset(url: copy).load(.duration).seconds
                    covered = sent.isFinite && sent > 0 ? min(sent, duration) : end
                }
                try Task.checkCancellation()
                response = try await client().upload(audioURL: copy, expectedSize: nil, expectedSHA256: nil)
            } else {
                response = try await client().upload(audioURL: audio, expectedSize: recording.sizeBytes,
                                                     expectedSHA256: recording.sha256)
            }
            // Keep a successful paid response even if parsing, saving, or the app fails next.
            try saveResponse(response)
            try saveCoverage(covered, normalized: normalized, reason: reason)
        case .transcriptionID(let id):
            supplied = true
            response = try await client().retrieveTranscript(id: id)
        case .jsonFile(let url):
            supplied = true
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            response = try Self.read(url)
        }

        let transcript = try ElevenLabsTranscriptionClient.parse(response, sourceDuration: duration)
        let responseHash = Self.hash(response)
        let pendingHash = supplied ? (try? Self.read(responseURL)).map(Self.hash) : responseHash
        return Prepared(transcript: transcript, responseHash: responseHash, pendingHash: pendingHash, coveredDuration: covered,
                        volumeNormalized: normalized, coverageReason: reason)
    }

    /// The saved response remains available until the exact revision has committed.
    /// A newer concurrent response must never be removed by an older completion.
    public func finish(_ result: Prepared) {
        guard let pendingHash = result.pendingHash, hasSavedResponse, let lease = try? lock() else { return }
        defer { close(lease) }
        if let bytes = try? Self.read(responseURL), Self.hash(bytes) == pendingHash {
            try? FileManager.default.removeItem(at: responseURL)
            try? FileManager.default.removeItem(at: coverageURL)
        }
    }

    /// How much of the recording the saved response covers, kept beside it for recovery.
    private var coverageURL: URL { responseURL.deletingPathExtension().appendingPathExtension("coverage.json") }

    private struct Coverage: Codable {
        var covered_seconds: Double?
        var volume_normalized: Bool?
        var coverage_reason: String?
    }

    private func saveCoverage(_ seconds: Double?, normalized: Bool, reason: TranscriptCoverageReason?) throws {
        guard seconds != nil || normalized else { try? FileManager.default.removeItem(at: coverageURL); return }
        try JSONEncoder().encode(Coverage(covered_seconds: seconds, volume_normalized: normalized ? true : nil,
                                          coverage_reason: seconds == nil ? nil : reason?.rawValue))
            .write(to: coverageURL, options: .atomic)
    }

    private func readCoverage() -> (covered: Double?, normalized: Bool, reason: TranscriptCoverageReason?) {
        guard let data = try? Data(contentsOf: coverageURL),
              let coverage = try? JSONDecoder().decode(Coverage.self, from: data) else { return (nil, false, nil) }
        let covered = coverage.covered_seconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        return (covered, coverage.volume_normalized == true, coverage.coverage_reason.flatMap(TranscriptCoverageReason.init))
    }

    private func lock() throws -> Int32 {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(responseURL.appendingPathExtension("lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(.EACCES) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw LocalError.inProgress
        }
        return fd
    }

    private func saveResponse(_ data: Data) throws {
        let temp = directory.appendingPathComponent(UUID().uuidString + ".tmp")
        defer { try? FileManager.default.removeItem(at: temp) }
        try data.write(to: temp, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
        guard rename(temp.path, responseURL.path) == 0 else { throw POSIXError(.EIO) }
    }

    private static func read(_ url: URL) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        defer { try? file.close() }
        let limit = ElevenLabsTranscriptionClient.maximumResponseBytes
        var stat = Darwin.stat()
        guard fstat(fd, &stat) == 0, (stat.st_mode & S_IFMT) == S_IFREG else { throw CocoaError(.fileReadUnknown) }
        guard stat.st_size <= limit else { throw ElevenLabsTranscriptionError.responseTooLarge }
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw ElevenLabsTranscriptionError.responseTooLarge }
        guard data.count == stat.st_size else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }

    private static func hash(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private enum LocalError: LocalizedError {
        case inProgress, revisionChanged
        var errorDescription: String? {
            switch self {
            case .inProgress: "Another transcription request is already working on this recording."
            case .revisionChanged: "This lecture received a newer transcript while this request was running. Reopen the lecture to review it."
            }
        }
    }

    @MainActor public func save(_ result: Prepared, in repository: ContextRepository) throws {
        let transcript = result.transcript
        let job = "local-elevenlabs-\(recording.id.uuidString)-\(result.responseHash)"
        struct Payload: Encodable {
            let schema_version = 1
            let filename: String
            let size_bytes: UInt64
            let sha256: String
            let accepted_job_id: String
            let cues: [TranscriptCue]
            let audio_events: [TranscriptAudioEvent]
            let uses_recording_timing: Bool
            /// Build 112: where section times come from, the word timings (so sections can be
            /// rebuilt without asking ElevenLabs again) and ElevenLabs' transcription ID.
            let timing_source: String
            let words: TranscriptWordList.Stored?
            let transcription_id: String?
        }
        let payload = Payload(filename: recording.filename, size_bytes: recording.sizeBytes, sha256: recording.sha256,
                              accepted_job_id: job, cues: transcript.cues, audio_events: transcript.audioEvents,
                              uses_recording_timing: transcript.usesRecordingTiming, timing_source: transcript.timingSource,
                              words: transcript.words.isEmpty ? nil : TranscriptWordList(transcript.words).stored,
                              transcription_id: transcript.transcriptionID)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(payload)
        guard data.count <= 32 * 1_024 * 1_024 else { throw ElevenLabsTranscriptionError.responseTooLarge }
        let content = try repository.storePayload(data, mediaType: "application/vnd.lcp.transcript+json")
        try repository.update { state in
            guard let index = state.recordings.firstIndex(where: { $0.id == recording.id }),
                  state.recordings[index].filename == recording.filename,
                  state.recordings[index].sizeBytes == recording.sizeBytes,
                  state.recordings[index].sha256 == recording.sha256 else {
                throw ElevenLabsTranscriptionError.invalidAudio
            }
            if state.recordings[index].acceptedJobID == job,
               state.transcriptRevisions.contains(where: { $0.id == state.recordings[index].currentTranscriptRevisionID && $0.content == content }) { return }
            guard state.recordings[index].currentTranscriptRevisionID == recording.currentTranscriptRevisionID else {
                throw LocalError.revisionChanged
            }
            let revision: TranscriptRevision
            if let existing = state.transcriptRevisions.first(where: {
                $0.recordingID == recording.id && $0.acceptedJobID == job && $0.content == content
            }) { revision = existing } else {
                revision = TranscriptRevision(recordingID: recording.id, acceptedJobID: job, content: content,
                                              cues: transcript.cues, audioEvents: transcript.audioEvents,
                                              duration: transcript.duration, usesRecordingTiming: transcript.usesRecordingTiming,
                                              coveredDuration: result.coveredDuration,
                                              volumeNormalized: result.volumeNormalized,
                                              coverageReason: result.coverageReason?.rawValue,
                                              timingSource: transcript.timingSource)
                state.transcriptRevisions.append(revision)
            }
            state.recordings[index].acceptedJobID = job
            state.recordings[index].currentTranscriptRevisionID = revision.id
            state.recordings[index].status.processing = "local_transcribed"
            state.recordings[index].status.quality = "unreviewed"
            state.recordings[index].status.transcriptAvailable = "available"
            state.recordings[index].status.drivePublication = "not_published"
            state.recordings[index].status.observedAt = Date()
        }
    }
}
