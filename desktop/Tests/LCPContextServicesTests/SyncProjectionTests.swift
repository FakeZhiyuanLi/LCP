import Foundation
import LCPContextCore
import XCTest
@testable import LCPContextServices

final class SyncProjectionTests: XCTestCase {
    /// Fills every field that must never leave the Mac with recognisable values and checks
    /// that none of them reach the encoded projection or manifest.
    func testSentinelValuesNeverReachTheProjectionOrManifest() throws {
        let fixture = SentinelFixture()
        let projection = SyncProjection(state: fixture.state)
        let manifest = SyncManifest(createdAt: Date(timeIntervalSince1970: 1_800_000_000), projection: projection,
                                    payloads: projection.transcriptRevisions.map {
                                        .init(sha256: $0.payloadSHA256, byteCount: $0.payloadByteCount, blobID: String(repeating: "b", count: 64))
                                    })
        let encoded = [try SyncProjection.encode(projection), try SyncManifest.encode(manifest)]
        for data in encoded {
            let text = String(decoding: data, as: UTF8.self)
            for sentinel in fixture.sentinels {
                XCTAssertFalse(text.contains(sentinel), "leaked \(sentinel)")
                XCTAssertFalse(text.lowercased().contains(sentinel.lowercased()), "leaked \(sentinel)")
            }
            // The allowed academic information is present.
            XCTAssertTrue(text.contains("Fictional Seminar"))
            XCTAssertTrue(text.contains("fictional-lecture.m4a"))
            XCTAssertTrue(text.contains(fixture.transcriptDigest))
        }
    }

    func testProjectionIsAnExplicitAllowList() throws {
        let fixture = SentinelFixture()
        let data = try SyncProjection.encode(SyncProjection(state: fixture.state))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["schemaVersion", "terms", "courses", "classes", "recordings", "transcriptRevisions", "pinnedPayloads"])
        XCTAssertEqual(object["schemaVersion"] as? Int, 1)
        func keys(_ name: String) -> Set<String> {
            Set(((object[name] as? [[String: Any]])?.first ?? [:]).keys)
        }
        XCTAssertEqual(keys("terms"), ["id", "name", "startDate", "endDate", "timeZoneID", "archived"])
        XCTAssertEqual(keys("courses"), ["id", "code", "title"])
        XCTAssertEqual(keys("classes"), ["id", "termID", "courseID", "courseCode", "title", "section", "instructor", "archived",
                                         "credits", "sessionDetails", "location"])
        XCTAssertEqual(keys("recordings"), ["id", "classID", "acceptedJobID", "filename", "sizeBytes", "sha256", "capturedAt",
                                            "timeZoneID", "legacyLocalTimestamp", "retired", "currentTranscriptRevisionID"])
        XCTAssertEqual(keys("transcriptRevisions"), ["id", "recordingID", "acceptedJobID", "createdAt", "duration",
                                                     "payloadSHA256", "payloadByteCount"])
        XCTAssertEqual(keys("pinnedPayloads"), ["sha256", "byteCount"])
    }

    /// Build 122: a chosen class colour is backed up; unset colours add no key, and manifests
    /// from earlier builds (no key) still decode.
    func testClassColourIsBackedUpOnlyWhenChosen() throws {
        var state = ContextState()
        var chosen = ClassEnrollment(courseCode: "FICT 101", title: "Fictional Logic")
        chosen.color = "teal"
        let plain = ClassEnrollment(courseCode: "FICT 202", title: "Fictional Literature")
        state.classes = [chosen, plain]
        let projection = SyncProjection(state: state)
        let data = try SyncProjection.encode(projection)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let classes = try XCTUnwrap(object["classes"] as? [[String: Any]])
        XCTAssertEqual(classes[0]["color"] as? String, "teal")
        XCTAssertNil(classes[1]["color"], "No key when unset")
        XCTAssertEqual(try JSONDecoder().decode(SyncProjection.self, from: data).classes.map(\.color), ["teal", nil])
        var older = object
        older["classes"] = classes.map { $0.filter { $0.key != "color" } }
        let decoded = try JSONDecoder().decode(SyncProjection.self, from: JSONSerialization.data(withJSONObject: older))
        XCTAssertEqual(decoded.classes.map(\.color), [nil, nil])
    }

    /// Build 123: the class order is backed up only where the student reordered; older manifests decode.
    func testClassOrderIsBackedUpOnlyWhenSet() throws {
        var state = ContextState()
        var placed = ClassEnrollment(courseCode: "FICT 101", title: "Fictional Logic")
        placed.sidebarPosition = 1
        state.classes = [placed, ClassEnrollment(courseCode: "FICT 202", title: "Fictional Literature")]
        let data = try SyncProjection.encode(SyncProjection(state: state))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let classes = try XCTUnwrap(object["classes"] as? [[String: Any]])
        XCTAssertEqual(classes[0]["sidebarPosition"] as? Int, 1)
        XCTAssertNil(classes[1]["sidebarPosition"])
        XCTAssertEqual(try JSONDecoder().decode(SyncProjection.self, from: data).classes.map(\.sidebarPosition), [1, nil])
        var older = object
        older["classes"] = classes.map { $0.filter { $0.key != "sidebarPosition" } }
        XCTAssertEqual(try JSONDecoder().decode(SyncProjection.self, from: JSONSerialization.data(withJSONObject: older)).classes.map(\.sidebarPosition), [nil, nil])
    }

    func testPinsOnlyCoverBackedUpTranscriptsAndPurgedRevisionsStayOut() throws {
        let fixture = SentinelFixture()
        let projection = SyncProjection(state: fixture.state)
        XCTAssertEqual(projection.pinnedPayloads.map(\.sha256), [fixture.transcriptDigest], "material pins are not backed up")
        let purged = SyncProjection(state: fixture.state, excluding: [fixture.transcriptRevisionID])
        XCTAssertTrue(purged.transcriptRevisions.isEmpty)
        XCTAssertTrue(purged.pinnedPayloads.isEmpty)
        XCTAssertNil(purged.recordings.first?.currentTranscriptRevisionID)
    }

    func testManifestReferencedSetIsTheManifestPlusEveryPayloadBlob() {
        let manifest = SyncManifest(createdAt: Date(), projection: SyncProjection(state: ContextState()), payloads: [
            .init(sha256: "a", byteCount: 1, blobID: "blob-a"), .init(sha256: "b", byteCount: 1, blobID: "blob-b"),
        ])
        XCTAssertEqual(manifest.referencedBlobIDs(manifestBlobID: "m"), ["m", "blob-a", "blob-b"])
    }
}

/// A ContextState whose non-backed-up fields carry sentinel paths, IDs and secrets.
struct SentinelFixture {
    var state = ContextState()
    var sentinels: [String] = []
    let transcriptDigest = String(repeating: "c", count: 64)
    let transcriptRevisionID = UUID()

    init() {
        let materialDigest = String(repeating: "e", count: 64)
        let term = AcademicTerm(name: "Fictional Term", startDate: LocalDate(year: 2026, month: 9, day: 24),
                                endDate: LocalDate(year: 2026, month: 12, day: 12))
        let course = AcademicCourse(code: "FIC 101", title: "Fictional Studies")
        var enrollment = ClassEnrollment(termID: term.id, courseID: course.id, canvasCourseID: "918273645", canvasAutoImportEnabled: true,
                                         courseCode: "FIC 101", title: "Fictional Seminar", section: "A", instructor: "Prof. Example",
                                         credits: 4, recordingDestination: RecordingDestination(driveFolderID: "SENTINEL-DRIVE-DEST-ID",
                                                                                                exactCourseCode: "SENTINEL-DEST-CODE"),
                                         sessionDetails: "Tue 10:00", location: "Room 1")
        var folder = ClassDriveFolder(for: enrollment)
        folder.folderID = "SENTINEL-DRIVE-FOLDER-ID"
        enrollment.driveFolder = folder
        let material = SourceMaterial(classID: enrollment.id, title: "SENTINEL-MATERIAL-TITLE", origin: "SENTINEL-MATERIAL-ORIGIN")
        let materialRevision = MaterialRevision(materialID: material.id, original: PayloadReference(sha256: materialDigest, byteCount: 3),
                                                originalFilename: "SENTINEL-MATERIAL-FILE.pdf",
                                                importedSource: ImportedMaterialSource(provider: "Google Drive", title: "SENTINEL-IMPORT",
                                                                                       url: URL(string: "https://drive.example/SENTINEL-DRIVE-FILE-ID")!))
        let citation = SourceCitation(classID: enrollment.id, sourceKind: "transcript", sourceID: UUID(), revisionID: transcriptRevisionID,
                                      payloadSHA256: transcriptDigest, label: "SENTINEL-CITATION-LABEL")
        let recordingID = UUID()
        var status = LectureStatusFacts(serverReceived: "SENTINEL-STATUS", drivePublication: "SENTINEL-DRIVE-PUBLICATION")
        status.transcriptAvailable = "available"
        let recording = LectureRecording(id: recordingID, classID: enrollment.id, filename: "fictional-lecture.m4a", sizeBytes: 1_024,
                                         sha256: String(repeating: "d", count: 64), capturedAt: Date(timeIntervalSince1970: 1_790_000_000),
                                         timeZoneID: "America/Los_Angeles", legacyLocalTimestamp: "2026-09-21_1000",
                                         acceptedJobID: "job-fictional-1", currentTranscriptRevisionID: transcriptRevisionID, status: status,
                                         localAudioPath: "/Users/fictional/SENTINEL-LOCAL-AUDIO/lecture.m4a",
                                         associationHistory: [RecordingAssociationRevision(fromClassID: nil, toClassID: enrollment.id,
                                                                                            retainedCitations: [citation])])
        let revision = TranscriptRevision(id: transcriptRevisionID, recordingID: recordingID, acceptedJobID: "job-fictional-1",
                                          content: PayloadReference(sha256: transcriptDigest, byteCount: 42, mediaType: "application/vnd.lcp.transcript+json"),
                                          cues: [TranscriptCue(start: 0, end: 1, text: "SENTINEL-CUE-TEXT-IN-STATE")], duration: 1)
        let connection = AgentConnection(name: "SENTINEL-CONNECTION-NAME", clientVersion: "SENTINEL-CLIENT")
        let grant = AgentGrant(connectionID: connection.id, allowedClassIDs: [enrollment.id])
        let proposal = AgentProposal(classID: enrollment.id, agentIdentity: "SENTINEL-AGENT", idempotencyKey: "SENTINEL-IDEMPOTENCY",
                                     title: "SENTINEL-PROPOSAL", body: "SENTINEL-PROPOSAL-BODY")
        let activity = ActivityEntry(classID: enrollment.id, title: "SENTINEL-ACTIVITY-TITLE", body: "SENTINEL-ACTIVITY-BODY")
        let coursework = CourseworkItem(classID: enrollment.id, title: "SENTINEL-COURSEWORK", submissionURL: "https://canvas.example/SENTINEL-SUBMISSION")
        let thread = ChatThread(classID: enrollment.id, title: "SENTINEL-CHAT-TITLE", messages: [
            ChatMessage(role: .user, content: "SENTINEL-CHAT-TEXT lcps_SENTINELDEVICETOKEN sk-SENTINELAPIKEY org.lcp.Desktop.sync.SENTINEL"),
        ])
        state.terms = [term]
        state.courses = [course]
        state.classes = [enrollment]
        state.materials = [material]
        state.materialRevisions = [materialRevision]
        state.recordings = [recording]
        state.transcriptRevisions = [revision]
        state.connections = [connection]
        state.grants = [grant]
        state.proposals = [proposal]
        state.activities = [activity]
        state.coursework = [coursework]
        state.chatThreads = [thread]
        state.pinnedCitations = [citation]
        state.pinnedPayloads = [revision.content, materialRevision.original]
        state.feedGeneration = FeedGeneration(id: "SENTINEL-FEED-GENERATION", producer: "SENTINEL-FEED-PRODUCER",
                                              environment: "SENTINEL-FEED-ENV", exportedAt: Date(), indexSHA256: "SENTINEL-FEED-INDEX")
        sentinels = [
            "SENTINEL", "918273645", "/Users/fictional", "lcps_", "sk-", "org.lcp.Desktop", materialDigest,
            material.id.uuidString, materialRevision.id.uuidString, connection.id.uuidString, grant.id.uuidString,
            proposal.id.uuidString, activity.id.uuidString, coursework.id.uuidString, thread.id.uuidString,
            citation.id.uuidString, folder.requestID.uuidString, "drive.example", "canvas.example",
            "localAudioPath", "associationHistory", "status", "driveFolder", "recordingDestination", "canvasCourseID",
        ]
    }
}
