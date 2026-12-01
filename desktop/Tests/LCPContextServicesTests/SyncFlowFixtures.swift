import CryptoKit
import Foundation
import LCPContextCore
@testable import LCPContextServices

extension Argon2id.Parameters {
    /// Cheap parameters for flow tests; the production value is checked in SyncArgon2Tests.
    static let testing = Argon2id.Parameters(iterations: 1, memoryKiB: 64, parallelism: 1, outputLength: 32)
}

/// One fictional library with its own ledger and in-memory Keychain items.
@MainActor
final class SyncTestLibrary {
    let root: URL
    let repository: ContextRepository
    let ledger: SyncLedger
    let secrets = InMemorySyncSecretStore()
    var classID = UUID()
    var recordingIDs: [UUID] = []
    var revisionIDs: [UUID] = []

    init(root: URL? = nil) throws {
        self.root = root ?? FileManager.default.temporaryDirectory.appendingPathComponent("LCPSync-\(UUID().uuidString)", isDirectory: true)
        repository = try ContextRepository(rootURL: self.root)
        ledger = try SyncLedger(libraryRoot: self.root)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func account(_ server: SyncStubServer, demo: Bool = false) -> SyncAccountService {
        SyncAccountService(client: server.client(), ledger: ledger, secrets: secrets, isDemoProfile: demo,
                           kdf: .testing, deviceName: "Fictional Mac")
    }

    func engine(_ server: SyncStubServer, demo: Bool = false) -> SyncBackupEngine {
        SyncBackupEngine(client: server.client(), ledger: ledger, secrets: secrets, isDemoProfile: demo)
    }

    func backUp(_ server: SyncStubServer, demo: Bool = false) async throws -> SyncBackupResult {
        let repository = repository
        return try await engine(server, demo: demo).backUp(state: repository.state) { try repository.verifiedPayloadData($0) }
    }

    static func transcript(_ filename: String, _ words: [String], timing: Bool? = nil) -> Data {
        var object: [String: Any] = [
            "schema_version": 1, "filename": filename, "size_bytes": 2_048, "sha256": String(repeating: "a", count: 64),
            "accepted_job_id": "job-" + filename,
            "cues": words.enumerated().map { ["start": Double($0.offset), "end": Double($0.offset) + 0.5, "text": $0.element, "speaker": "S1"] },
            "audio_events": [["start": 0.1, "end": 0.2, "text": "(fictional laughter)", "type": "audio_event"]],
        ]
        if let timing { object["uses_recording_timing"] = timing }
        return try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    /// A term, course and class; two recordings, the first with two transcript revisions; one explicit
    /// pin; plus a material, chat thread and Canvas link that never leave the Mac.
    func populate() throws {
        let term = AcademicTerm(name: "Fictional Autumn", startDate: LocalDate(year: 2026, month: 9, day: 24),
                                endDate: LocalDate(year: 2026, month: 12, day: 12))
        let course = AcademicCourse(code: "FIC 210", title: "Fictional Methods")
        let enrollment = ClassEnrollment(termID: term.id, courseID: course.id, canvasCourseID: "12345", courseCode: "FIC 210",
                                         title: "Fictional Methods Lecture", section: "B", instructor: "Dr. Example", credits: 4,
                                         sessionDetails: "Mon/Wed 09:00", location: "Hall 2")
        classID = enrollment.id
        let first = Self.transcript("fictional-one.m4a", ["alpha", "beta", "gamma"])
        let firstRepair = Self.transcript("fictional-one.m4a", ["alpha", "beta", "gamma", "delta"], timing: true)
        let second = Self.transcript("fictional-two.m4a", ["epsilon"])
        let refs = try [first, firstRepair, second].map {
            try repository.storePayload($0, mediaType: "application/vnd.lcp.transcript+json")
        }
        let material = try repository.storePayload(Data("fictional reading".utf8), mediaType: "text/plain")
        let one = LectureRecording(classID: enrollment.id, filename: "fictional-one.m4a", sizeBytes: 2_048,
                                   sha256: String(repeating: "1", count: 64), capturedAt: Date(timeIntervalSince1970: 1_790_000_000),
                                   timeZoneID: "America/Los_Angeles", acceptedJobID: "job-repair",
                                   localAudioPath: "/tmp/fictional-one.m4a")
        let two = LectureRecording(classID: enrollment.id, filename: "fictional-two.m4a", sizeBytes: 4_096,
                                   sha256: String(repeating: "2", count: 64), legacyLocalTimestamp: "2026-09-23_0900",
                                   acceptedJobID: "job-two", retired: false)
        let r1 = TranscriptRevision(recordingID: one.id, acceptedJobID: "job-original", content: refs[0],
                                    cues: [TranscriptCue(start: 0, end: 0.5, text: "alpha", speaker: "S1"),
                                           TranscriptCue(start: 1, end: 1.5, text: "beta", speaker: "S1"),
                                           TranscriptCue(start: 2, end: 2.5, text: "gamma", speaker: "S1")],
                                    audioEvents: [TranscriptAudioEvent(start: 0.1, end: 0.2, text: "(fictional laughter)")],
                                    createdAt: Date(timeIntervalSince1970: 1_790_000_100), duration: 2.5)
        let r2 = TranscriptRevision(recordingID: one.id, acceptedJobID: "job-repair", content: refs[1],
                                    cues: ["alpha", "beta", "gamma", "delta"].enumerated().map {
                                        TranscriptCue(start: Double($0.offset), end: Double($0.offset) + 0.5, text: $0.element, speaker: "S1")
                                    },
                                    audioEvents: [TranscriptAudioEvent(start: 0.1, end: 0.2, text: "(fictional laughter)")],
                                    createdAt: Date(timeIntervalSince1970: 1_790_000_200), duration: 3.5, usesRecordingTiming: true)
        let r3 = TranscriptRevision(recordingID: two.id, acceptedJobID: "job-two", content: refs[2],
                                    cues: [TranscriptCue(start: 0, end: 0.5, text: "epsilon", speaker: "S1")],
                                    audioEvents: [TranscriptAudioEvent(start: 0.1, end: 0.2, text: "(fictional laughter)")],
                                    createdAt: Date(timeIntervalSince1970: 1_790_000_300), duration: 0.5)
        recordingIDs = [one.id, two.id]
        revisionIDs = [r1.id, r2.id, r3.id]
        try repository.update { state in
            state.terms = [term]
            state.courses = [course]
            state.classes = [enrollment]
            var currentOne = one; currentOne.currentTranscriptRevisionID = r2.id
            var currentTwo = two; currentTwo.currentTranscriptRevisionID = r3.id
            state.recordings = [currentOne, currentTwo]
            state.transcriptRevisions = [r1, r2, r3]
            state.pinnedPayloads = [refs[0], material]
            let materialRecord = SourceMaterial(classID: enrollment.id, title: "Fictional reading")
            state.materials = [materialRecord]
            state.materialRevisions = [MaterialRevision(materialID: materialRecord.id, original: material, originalFilename: "reading.txt")]
            state.chatThreads = [ChatThread(classID: enrollment.id, title: "Fictional chat",
                                            messages: [ChatMessage(role: .user, content: "fictional question",
                                                                       contextClassIDs: [enrollment.id])])]
        }
    }

    /// Adds one more recording with a transcript.
    func addLecture(_ filename: String, words: [String]) throws -> PayloadReference {
        let reference = try repository.storePayload(Self.transcript(filename, words), mediaType: "application/vnd.lcp.transcript+json")
        try repository.update { state in
            var recording = LectureRecording(classID: state.classes.first?.id, filename: filename, sizeBytes: 1_000,
                                             sha256: String(repeating: "3", count: 64), acceptedJobID: "job-" + filename)
            let revision = TranscriptRevision(recordingID: recording.id, acceptedJobID: "job-" + filename, content: reference,
                                              cues: words.enumerated().map {
                                                  TranscriptCue(start: Double($0.offset), end: Double($0.offset) + 0.5, text: $0.element, speaker: "S1")
                                              }, duration: Double(words.count))
            recording.currentTranscriptRevisionID = revision.id
            state.recordings.append(recording)
            state.transcriptRevisions.append(revision)
        }
        return reference
    }
}
