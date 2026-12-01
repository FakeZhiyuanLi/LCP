import XCTest
import LCPContextCore
import LCPContextServices
@testable import LCPDesktop

@MainActor
final class CanvasReviewQueueTests: XCTestCase {
    /// The Settings queue covers every class. A review opened there applies to
    /// its own class whatever the workspace currently shows.
    func testSettingsQueueReviewAppliesWhateverTheWorkspaceShows() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = WorkspaceModel(arguments: ["--profile-root", root.path])
        model.canvasSyncInterval = .manual
        let repository = try XCTUnwrap(model.repository)
        let term = AcademicTerm(name: "Fictional Fall 2026", timeZoneID: "America/Los_Angeles")
        let graphs = ClassEnrollment(termID: term.id, courseCode: "SYN 46", title: "Synthetic algorithms")
        let poetry = ClassEnrollment(termID: term.id, courseCode: "SYN 12", title: "Synthetic poetry")
        try repository.update { $0.terms = [term]; $0.classes = [graphs, poetry] }
        let document = UniversityDocument(filename: "Assignment.txt", data: Data("Fictional graph assignment".utf8),
            sourceURL: URL(string: "https://canvas.eee.uci.edu/courses/46/assignments/11")!, remoteID: "46/assignments/11",
            courseworkContext: .init(title: "Graph assignment", dueAt: Date(timeIntervalSince1970: 1_795_420_800)))
        _ = try MaterialService(repository: repository).importUniversityDocument(document, classID: graphs.id,
            provider: "uci-canvas", remoteID: "46/assignments/11", title: "Graph assignment")
        model.refresh()

        for route in [WorkspaceRoute.welcome, .classDetail(poetry.id)] {
            model.selection = route
            model.presentNextCanvasReview()
            let review = try XCTUnwrap(model.presentedCanvasCourseworkReview)
            XCTAssertEqual(review.proposed.classID, graphs.id)
            try model.acceptCourseworkReview(review)
            XCTAssertEqual(repository.state.coursework.map(\.classID), [graphs.id])
            XCTAssertTrue(model.canvasSyncPendingReviews.isEmpty)
            try repository.update { $0.coursework = [] }
            model.refresh()
        }

        // CourseworkService's own checks still apply: a review of an outdated
        // material revision is refused even when opened from Settings.
        model.selection = .welcome
        model.presentNextCanvasReview()
        let stale = try XCTUnwrap(model.presentedCanvasCourseworkReview)
        let revised = UniversityDocument(filename: "Assignment.txt", data: Data("Revised fictional graph assignment".utf8),
            sourceURL: document.sourceURL, remoteID: "46/assignments/11",
            courseworkContext: .init(title: "Graph assignment", dueAt: Date(timeIntervalSince1970: 1_795_507_200)))
        _ = try MaterialService(repository: repository).importUniversityDocument(revised, classID: graphs.id,
            provider: "uci-canvas", remoteID: "46/assignments/11", title: "Graph assignment")
        XCTAssertThrowsError(try model.acceptCourseworkReview(stale))
        XCTAssertTrue(repository.state.coursework.isEmpty)
    }
}
