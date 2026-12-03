import Foundation
import XCTest
import LCPContextCore
import LCPContextServices
@testable import LCPDesktop

/// Build 126: saves made through the workspace adopt the state the repository just wrote, and
/// match a fresh full read of storage. Changes made outside the workspace are still picked up.
/// Fictional data only.
@MainActor
final class SaveAdoptionTests: XCTestCase {
    private var roots: [URL] = []
    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }

    private func library() throws -> (WorkspaceModel, URL, ClassEnrollment) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-adopt-\(UUID())")
        roots.append(root)
        let path = root.appendingPathComponent("Library")
        let model = WorkspaceModel(arguments: ["--profile-root", path.path])
        model.canvasSyncInterval = .manual
        let term = AcademicTerm(name: "Fictional Fall", timeZoneID: "America/Los_Angeles")
        let course = ClassEnrollment(termID: term.id, canvasCourseID: "90001", courseCode: "FICT 101", title: "Fictional Logic")
        model.mutate { $0.terms = [term]; $0.classes = [course] }
        XCTAssertNil(model.errorMessage)
        return (model, path, course)
    }

    /// The state a fresh repository reads from disk, with its availability.
    private func storage(_ path: URL) throws -> (ContextState, Int) {
        let fresh = try ContextRepository(rootURL: path)
        return (fresh.state, fresh.unavailablePayloads.count)
    }

    private func assertMatchesStorage(_ model: WorkspaceModel, _ path: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        let (state, missing) = try storage(path)
        XCTAssertEqual(model.state, state, "The workspace shows what is stored", file: file, line: line)
        XCTAssertEqual(model.missingPayloadCount, missing, file: file, line: line)
    }

    private func importText(_ model: WorkspaceModel, _ classID: UUID, _ name: String, _ text: String) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID())-\(name)")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(text.utf8).write(to: file)
        let repository = try XCTUnwrap(model.repository)
        model.performSave { _ = try MaterialService(repository: repository).importMaterial(from: file, classID: classID) }
    }

    func testGroupAAndGroupBSavesMatchAFreshRead() throws {
        let (model, path, course) = try library()
        // Group a: one update.
        model.setCanvasAutoImport(classID: course.id, enabled: false)
        XCTAssertEqual(model.notice, "Automatic Canvas import is paused for this class.")
        try assertMatchesStorage(model, path)
        model.unlinkCanvasCourse(classID: course.id)
        try assertMatchesStorage(model, path)
        // Group b: storePayload plus update (a material import).
        try importText(model, course.id, "notes.txt", "Fictional lecture notes about inference.")
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.state.materials.count, 1)
        try assertMatchesStorage(model, path)
        // Group b: a service that reads, then updates (an agent proposal accepted as a note).
        let proposal = AgentProposal(classID: course.id, agentIdentity: "Fictional agent", idempotencyKey: "fictional-1",
                                     title: "Fictional review list", body: "- Practise two proofs")
        model.mutate { $0.proposals.append(proposal) }
        model.acceptProposal(proposal.id)
        XCTAssertEqual(model.notice, "Reviewed proposal saved to class notes.")
        XCTAssertTrue(model.state.activities.contains { $0.id == proposal.id })
        try assertMatchesStorage(model, path)
        // Group b: cache cleanup (it works out availability itself).
        model.performSave { _ = try model.repository!.purgeUnpinnedTranscriptCaches() }
        try assertMatchesStorage(model, path)
    }

    func testAFailurePartWayLeavesTheWorkspaceMatchingStorage() throws {
        let (model, path, course) = try library()
        let repository = try XCTUnwrap(model.repository)
        model.performSave {
            try repository.update { $0.classes[0].section = "A" }        // saved
            throw DesktopUIError.message("Fictional failure after the first step.")
        }
        XCTAssertEqual(model.errorMessage, "Fictional failure after the first step.")
        XCTAssertEqual(model.state.classes.first { $0.id == course.id }?.section, "A", "The saved step shows")
        try assertMatchesStorage(model, path)
    }

    func testChangesFromOutsideTheWorkspaceAreStillPickedUp() throws {
        let (model, path, course) = try library()
        // A second repository on the same library stands in for the MCP helper or agent bridge.
        let outside = try ContextRepository(rootURL: path)
        try outside.update { $0.activities.append(ActivityEntry(classID: course.id, title: "Written elsewhere", body: "Fictional")) }
        XCTAssertFalse(model.state.activities.contains { $0.title == "Written elsewhere" })
        XCTAssertTrue(model.refreshIfChanged())
        XCTAssertTrue(model.state.activities.contains { $0.title == "Written elsewhere" })
        try assertMatchesStorage(model, path)
        // And the explicit refresh path.
        try outside.update { $0.activities.append(ActivityEntry(classID: course.id, title: "Second outside note", body: "Fictional")) }
        model.refresh()
        try assertMatchesStorage(model, path)
        // A save in the workspace after an outside change shows both (update reads storage first).
        try outside.update { $0.classes[0].section = "B" }
        model.setCanvasAutoImport(classID: course.id, enabled: true)
        XCTAssertEqual(model.state.classes[0].section, "B")
        try assertMatchesStorage(model, path)
    }

    func testMissingPayloadCountStaysCorrect() throws {
        let (model, path, course) = try library()
        try importText(model, course.id, "a.txt", "First fictional source.")
        XCTAssertEqual(model.missingPayloadCount, 0)
        // Damage one payload outside the app; the full refresh reports it.
        let reference = try XCTUnwrap(model.state.materialRevisions.first?.original)
        let blob = path.appendingPathComponent("payloads").appendingPathComponent(reference.sha256 + ".blob")
        try Data("First fictional SOURCE.".utf8).write(to: blob)
        model.refresh()
        XCTAssertEqual(model.missingPayloadCount, 1)
        // A save that adds no payload keeps the count.
        model.setCanvasAutoImport(classID: course.id, enabled: false)
        XCTAssertEqual(model.missingPayloadCount, 1)
        // A save that adds a payload keeps it too, and counts only real damage.
        try importText(model, course.id, "b.txt", "Second fictional source.")
        XCTAssertEqual(model.missingPayloadCount, 1)
        try assertMatchesStorage(model, path)
    }
}
