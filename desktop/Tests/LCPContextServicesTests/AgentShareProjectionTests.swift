import Foundation
import LCPContextCore
import XCTest
@testable import LCPContextServices

final class AgentShareProjectionTests: XCTestCase {
    /// Two classes, one granted. Everything outside the grant, and every field the agent DTO
    /// does not allow, carries a sentinel that must never reach the share.
    struct Fixture {
        var state = ContextState()
        let granted = UUID(), other = UUID()
        let currentRevision = UUID(), oldRevision = UUID(), otherRevision = UUID()
        let sharedRecording = UUID(), undatedRecording = UUID(), earlyRecording = UUID(), otherRecording = UUID()
        let currentDigest = String(repeating: "a", count: 64)
        let oldDigest = String(repeating: "b", count: 64)
        let otherDigest = String(repeating: "c", count: 64)
        let materialDigest = String(repeating: "e", count: 64)

        init() {
            let term = AcademicTerm(name: "Fictional Autumn")
            let course = AcademicCourse(code: "FIC 101", title: "SENTINEL-COURSE-TITLE")
            let shared = ClassEnrollment(id: granted, termID: term.id, courseID: course.id, canvasCourseID: "918273645", courseCode: "FIC 101",
                                         title: "Fictional Seminar", section: "A", instructor: "Dr. Example", credits: 4,
                                         recordingDestination: RecordingDestination(driveFolderID: "SENTINEL-DRIVE-DEST", exactCourseCode: "SENTINEL-DEST-CODE"),
                                         sessionDetails: "SENTINEL-SESSION-DETAILS", location: "SENTINEL-LOCATION")
            let hidden = ClassEnrollment(id: other, termID: term.id, courseCode: "OUT 999", title: "SENTINEL-OUT-OF-GRANT-CLASS",
                                         instructor: "SENTINEL-OUT-OF-GRANT-INSTRUCTOR")
            func reference(_ digest: String) -> PayloadReference { PayloadReference(sha256: digest, byteCount: 120, mediaType: "application/vnd.lcp.transcript+json") }
            let october = Date(timeIntervalSince1970: 1_791_000_000) // 2026-10-03
            state.terms = [term]
            state.courses = [course]
            state.classes = [shared, hidden]
            state.recordings = [
                LectureRecording(id: sharedRecording, classID: granted, filename: "fictional-shared.m4a", sizeBytes: 10,
                                 sha256: String(repeating: "1", count: 64), capturedAt: october, timeZoneID: "America/Los_Angeles",
                                 legacyLocalTimestamp: "SENTINEL-LEGACY", acceptedJobID: "job-current", currentTranscriptRevisionID: currentRevision,
                                 status: LectureStatusFacts(serverReceived: "SENTINEL-STATUS", drivePublication: "SENTINEL-DRIVE-PUBLICATION"),
                                 localAudioPath: "/Users/fictional/SENTINEL-LOCAL-AUDIO.m4a",
                                 associationHistory: [RecordingAssociationRevision(fromClassID: nil, toClassID: granted)]),
                LectureRecording(id: undatedRecording, classID: granted, filename: "fictional-undated.m4a", sizeBytes: 10,
                                 sha256: String(repeating: "2", count: 64)),
                LectureRecording(id: earlyRecording, classID: granted, filename: "fictional-early.m4a", sizeBytes: 10,
                                 sha256: String(repeating: "3", count: 64), capturedAt: Date(timeIntervalSince1970: 1_780_000_000)),
                LectureRecording(id: otherRecording, classID: other, filename: "SENTINEL-OUT-OF-GRANT-RECORDING.m4a", sizeBytes: 10,
                                 sha256: String(repeating: "4", count: 64), capturedAt: october, acceptedJobID: "job-other",
                                 currentTranscriptRevisionID: otherRevision),
            ]
            state.transcriptRevisions = [
                TranscriptRevision(id: oldRevision, recordingID: sharedRecording, acceptedJobID: "SENTINEL-OLD-JOB", content: reference(oldDigest),
                                   cues: [TranscriptCue(start: 0, end: 1, text: "SENTINEL-OLD-CUE")], duration: 1),
                TranscriptRevision(id: currentRevision, recordingID: sharedRecording, acceptedJobID: "job-current", content: reference(currentDigest),
                                   cues: [TranscriptCue(start: 0, end: 1, text: "SENTINEL-CUE-TEXT")],
                                   audioEvents: [TranscriptAudioEvent(start: 0, end: 1, text: "SENTINEL-AUDIO-EVENT")], duration: 1_234.5),
                TranscriptRevision(id: otherRevision, recordingID: otherRecording, acceptedJobID: "job-other", content: reference(otherDigest),
                                   cues: [TranscriptCue(start: 0, end: 1, text: "SENTINEL-OTHER-CUE")], duration: 1),
            ]
            let material = SourceMaterial(classID: granted, title: "SENTINEL-MATERIAL")
            state.materials = [material]
            state.materialRevisions = [MaterialRevision(materialID: material.id, original: PayloadReference(sha256: materialDigest, byteCount: 3))]
            state.chatThreads = [ChatThread(classID: granted, title: "SENTINEL-CHAT", messages: [
                ChatMessage(role: .user, content: "SENTINEL-CHAT-TEXT lcps_SENTINEL", contextClassIDs: [granted]),
            ])]
            state.pinnedPayloads = [reference(oldDigest)]
        }
    }

    func testSentinelOutOfGrantAndDisallowedFieldsNeverAppear() throws {
        let fixture = Fixture()
        let share = AgentShareProjection(state: fixture.state, classIDs: [fixture.granted], startDate: nil)
        let text = String(decoding: try share.generation(baseSeq: 0).encoded(), as: UTF8.self)
        for sentinel in ["SENTINEL", "918273645", "/Users/fictional", "lcps_", fixture.other.uuidString, fixture.otherRecording.uuidString,
                         fixture.otherRevision.uuidString, fixture.otherDigest, fixture.oldRevision.uuidString, fixture.oldDigest,
                         fixture.materialDigest, "OUT 999", "Hall", "sessionDetails", "location", "localAudioPath", "audioEvents", "cues",
                         "status", "credits", "canvas", "drive", "associationHistory", "sizeBytes", "\"sha256\":\"1111"] {
            XCTAssertFalse(text.contains(sentinel), "leaked \(sentinel)")
        }
        XCTAssertTrue(text.contains("Fictional Seminar"))
        XCTAssertTrue(text.contains("Dr. Example"))
        XCTAssertTrue(text.contains("fictional-shared.m4a"))
        XCTAssertTrue(text.contains(fixture.currentDigest))
        XCTAssertEqual(share.payloads.map(\.sha256), [fixture.currentDigest])
    }

    func testShareIsTheAgentDTOAllowList() throws {
        let fixture = Fixture()
        let share = AgentShareProjection(state: fixture.state, classIDs: [fixture.granted], startDate: nil)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: try share.generation(baseSeq: 4).encoded()) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["schema_version", "base_seq", "classes", "recordings", "payloads"])
        XCTAssertEqual(object["base_seq"] as? Int, 4)
        let classes = try XCTUnwrap(object["classes"] as? [[String: Any]])
        XCTAssertEqual(classes.count, 1)
        XCTAssertEqual(Set(classes[0].keys), ["id", "courseCode", "title", "term", "section", "instructor"])
        XCTAssertEqual(classes[0]["term"] as? String, "Fictional Autumn")
        XCTAssertEqual(classes[0]["id"] as? String, fixture.granted.uuidString)
        let recordings = try XCTUnwrap(object["recordings"] as? [[String: Any]])
        XCTAssertEqual(Set(recordings.map { $0["id"] as! String }),
                       Set([fixture.sharedRecording, fixture.undatedRecording, fixture.earlyRecording].map(\.uuidString)))
        for recording in recordings {
            XCTAssertEqual(Set(recording.keys), ["id", "classID", "filename", "capturedAt", "timeZoneID", "duration", "retired", "transcript"])
        }
        let shared = try XCTUnwrap(recordings.first { $0["id"] as? String == fixture.sharedRecording.uuidString })
        XCTAssertEqual(shared["capturedAt"] as? String, "2026-10-03T04:00:00Z")
        XCTAssertEqual(shared["duration"] as? Double, 1_234.5)
        let transcript = try XCTUnwrap(shared["transcript"] as? [String: Any])
        XCTAssertEqual(Set(transcript.keys), ["revisionID", "sha256", "byteCount", "acceptedJobID"])
        XCTAssertEqual(transcript["revisionID"] as? String, fixture.currentRevision.uuidString)
        let undated = try XCTUnwrap(recordings.first { $0["id"] as? String == fixture.undatedRecording.uuidString })
        XCTAssertTrue(undated["capturedAt"] is NSNull)
        XCTAssertTrue(undated["transcript"] is NSNull)
        XCTAssertTrue(undated["duration"] is NSNull)
    }

    func testStartDateLeavesOutEarlierAndUndatedLectures() throws {
        let fixture = Fixture()
        for start in ["2026-09-24", "2026-09-24T00:00:00-07:00"] {
            let share = AgentShareProjection(state: fixture.state, classIDs: [fixture.granted], startDate: start)
            XCTAssertEqual(share.generation(baseSeq: 0).recordings.map(\.id), [fixture.sharedRecording], start)
        }
        let late = AgentShareProjection(state: fixture.state, classIDs: [fixture.granted], startDate: "2026-12-01")
        XCTAssertTrue(late.generation(baseSeq: 0).recordings.isEmpty)
        XCTAssertTrue(late.payloads.isEmpty)
        XCTAssertEqual(AgentShareProjection.startInstant("2026-09-24"), Date(timeIntervalSince1970: 1_790_208_000))
        XCTAssertNil(AgentShareProjection.startInstant("2026-09-24T00:00:00"), "an instant needs a time zone")
    }

    func testUnavailablePayloadsAndLongTextStayWithinTheDTO() {
        var fixture = Fixture()
        fixture.state.classes[0].title = String(repeating: "t", count: 400)
        fixture.state.classes[0].courseCode = String(repeating: "c", count: 90)
        let share = AgentShareProjection(state: fixture.state, classIDs: [fixture.granted], startDate: nil,
                                         unavailablePayloads: [fixture.currentDigest])
        let generation = share.generation(baseSeq: 0)
        XCTAssertEqual(generation.classes[0].title.count, 256)
        XCTAssertEqual(generation.classes[0].courseCode.count, 64)
        XCTAssertNil(generation.recordings.first { $0.id == fixture.sharedRecording }?.transcript, "a transcript missing on this Mac is not shared")
        XCTAssertTrue(generation.payloads.isEmpty)
        XCTAssertEqual(share.digest, AgentShareProjection(state: fixture.state, classIDs: [fixture.granted], startDate: nil,
                                                          unavailablePayloads: [fixture.currentDigest]).digest)
        XCTAssertNotEqual(share.digest, AgentShareProjection(state: fixture.state, classIDs: [fixture.granted], startDate: nil).digest)
    }
}
