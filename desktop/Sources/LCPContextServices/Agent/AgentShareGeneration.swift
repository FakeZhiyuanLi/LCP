import Foundation

/// The share generation body, exactly sync/lcp_sync/agent_dto.py `GenerationBody`: every field
/// present (absent values as JSON null), UUIDs uppercase, nothing else. It is a schema of its own,
/// not the backup projection: no sessionDetails, location or other free text, and only the
/// current transcript of each recording.
public struct AgentShareGeneration: Encodable, Equatable, Sendable {
    public static let maxClasses = 64
    public static let maxRecordings = 2_000

    public var baseSeq: Int
    public var classes: [Class]
    public var recordings: [Recording]
    /// The transcript digests the recordings reference, each once.
    public var payloads: [String] {
        var seen = Set<String>()
        return recordings.compactMap { $0.transcript?.sha256 }.filter { seen.insert($0).inserted }
    }

    public init(baseSeq: Int, classes: [Class], recordings: [Recording]) {
        self.baseSeq = baseSeq; self.classes = classes; self.recordings = recordings
    }

    public struct Class: Encodable, Equatable, Sendable {
        public var id: UUID
        public var courseCode: String
        public var title: String
        public var term: String?
        public var section: String
        public var instructor: String

        public init(id: UUID, courseCode: String, title: String, term: String?, section: String, instructor: String) {
            self.id = id; self.courseCode = courseCode; self.title = title; self.term = term
            self.section = section; self.instructor = instructor
        }

        enum CodingKeys: String, CodingKey { case id, courseCode, title, term, section, instructor }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id.uuidString, forKey: .id)
            try c.encode(courseCode, forKey: .courseCode)
            try c.encode(title, forKey: .title)
            try c.encode(term, forKey: .term)
            try c.encode(section, forKey: .section)
            try c.encode(instructor, forKey: .instructor)
        }
    }

    public struct Transcript: Encodable, Equatable, Sendable {
        public var revisionID: UUID
        public var sha256: String
        public var byteCount: Int
        public var acceptedJobID: String

        public init(revisionID: UUID, sha256: String, byteCount: Int, acceptedJobID: String) {
            self.revisionID = revisionID; self.sha256 = sha256; self.byteCount = byteCount; self.acceptedJobID = acceptedJobID
        }

        enum CodingKeys: String, CodingKey { case revisionID, sha256, byteCount, acceptedJobID }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(revisionID.uuidString, forKey: .revisionID)
            try c.encode(sha256, forKey: .sha256)
            try c.encode(byteCount, forKey: .byteCount)
            try c.encode(acceptedJobID, forKey: .acceptedJobID)
        }
    }

    public struct Recording: Encodable, Equatable, Sendable {
        public var id: UUID
        public var classID: UUID
        public var filename: String
        /// ISO 8601 with a time zone, or nil when unknown.
        public var capturedAt: String?
        public var timeZoneID: String?
        public var duration: Double?
        public var retired: Bool
        public var transcript: Transcript?

        public init(id: UUID, classID: UUID, filename: String, capturedAt: String?, timeZoneID: String?, duration: Double?,
                    retired: Bool, transcript: Transcript?) {
            self.id = id; self.classID = classID; self.filename = filename; self.capturedAt = capturedAt
            self.timeZoneID = timeZoneID; self.duration = duration; self.retired = retired; self.transcript = transcript
        }

        enum CodingKeys: String, CodingKey { case id, classID, filename, capturedAt, timeZoneID, duration, retired, transcript }
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id.uuidString, forKey: .id)
            try c.encode(classID.uuidString, forKey: .classID)
            try c.encode(filename, forKey: .filename)
            try c.encode(capturedAt, forKey: .capturedAt)
            try c.encode(timeZoneID, forKey: .timeZoneID)
            try c.encode(duration, forKey: .duration)
            try c.encode(retired, forKey: .retired)
            try c.encode(transcript, forKey: .transcript)
        }
    }

    enum CodingKeys: String, CodingKey { case schemaVersion = "schema_version", baseSeq = "base_seq", classes, recordings, payloads }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(1, forKey: .schemaVersion)
        try c.encode(baseSeq, forKey: .baseSeq)
        try c.encode(classes, forKey: .classes)
        try c.encode(recordings, forKey: .recordings)
        try c.encode(payloads, forKey: .payloads)
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }
}
