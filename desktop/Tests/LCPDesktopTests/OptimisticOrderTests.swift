import Foundation
import XCTest
import LCPContextCore
@testable import LCPDesktop

/// Build 125: a reorder shows at once and saves afterwards; a failed save puts the old order back
/// and shows the error; quick reorders persist in order. Fictional classes only.
@MainActor
final class OptimisticOrderTests: XCTestCase {
    private var roots: [URL] = []
    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }

    private func library() -> (WorkspaceModel, AcademicTerm, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-optimistic-\(UUID())")
        roots.append(root)
        let path = root.appendingPathComponent("Library")
        let model = WorkspaceModel(arguments: ["--profile-root", path.path])
        model.canvasSyncInterval = .manual
        let term = AcademicTerm(name: "Fictional Fall", timeZoneID: "America/Los_Angeles")
        model.mutate { state in
            state.terms = [term]
            state.classes = ["Drama", "Algebra", "Ceramics", "Biology"].map { ClassEnrollment(termID: term.id, title: $0) }
        }
        return (model, term, path)
    }

    private func titles(_ model: WorkspaceModel) -> [String] { model.activeClasses.map(\.title) }
    private func id(_ model: WorkspaceModel, _ title: String) -> UUID { model.state.classes.first { $0.title == title }!.id }
    private func saved(_ path: URL) -> [String] {
        let reopened = WorkspaceModel(arguments: ["--profile-root", path.path])
        return reopened.activeClasses.map(\.title)
    }

    func testTheNewOrderShowsAtOnceAndThenPersists() async throws {
        let (model, _, path) = library()
        let revision = model.state.revision
        XCTAssertTrue(model.moveClass(id(model, "Drama"), by: -3))
        XCTAssertEqual(titles(model), ["Drama", "Algebra", "Biology", "Ceramics"], "Visible before any save work")
        XCTAssertEqual(model.state.revision, revision, "Nothing saved yet")
        await model.pendingClassOrderSaves()
        XCTAssertGreaterThan(model.state.revision, revision)
        XCTAssertEqual(titles(model), ["Drama", "Algebra", "Biology", "Ceramics"])
        XCTAssertEqual(saved(path), ["Drama", "Algebra", "Biology", "Ceramics"])
        XCTAssertNil(model.errorMessage)
    }

    func testAFailedSavePutsTheOldOrderBackAndShowsTheError() async throws {
        let (model, _, path) = library()
        model.classOrderSaveFault = { throw DesktopUIError.message("Fictional disk full.") }
        XCTAssertTrue(model.dropClass(id(model, "Ceramics"), toGap: 0, termID: model.state.terms[0].id))
        XCTAssertEqual(titles(model).first, "Ceramics")
        await model.pendingClassOrderSaves()
        XCTAssertEqual(titles(model), ["Algebra", "Biology", "Ceramics", "Drama"], "Back to the saved order")
        XCTAssertEqual(model.errorMessage, "Fictional disk full.")
        XCTAssertEqual(saved(path), ["Algebra", "Biology", "Ceramics", "Drama"])
    }

    func testQuickReordersPersistInOrderAndTheLastWins() async throws {
        let (model, _, path) = library()
        XCTAssertTrue(model.moveClass(id(model, "Drama"), by: -1))        // A B D C
        XCTAssertTrue(model.moveClass(id(model, "Drama"), by: -1))        // A D B C
        XCTAssertTrue(model.moveClass(id(model, "Algebra"), by: 1))       // D A B C
        XCTAssertEqual(titles(model), ["Drama", "Algebra", "Biology", "Ceramics"])
        await model.pendingClassOrderSaves()
        XCTAssertEqual(titles(model), ["Drama", "Algebra", "Biology", "Ceramics"])
        XCTAssertEqual(saved(path), ["Drama", "Algebra", "Biology", "Ceramics"])
        // Sort A to Z is optimistic too.
        model.sortTermAToZ(model.state.terms[0].id)
        XCTAssertEqual(titles(model), ["Algebra", "Biology", "Ceramics", "Drama"])
        await model.pendingClassOrderSaves()
        XCTAssertEqual(saved(path), ["Algebra", "Biology", "Ceramics", "Drama"])
    }

    func testAnotherEditWhileASaveIsPendingKeepsTheNewOrder() async throws {
        let (model, _, path) = library()
        XCTAssertTrue(model.moveClass(id(model, "Drama"), by: -3))
        // A different save lands first and the repository state is adopted: the pending order stays.
        let drama = id(model, "Drama")
        model.setClassColor(drama, .teal)
        XCTAssertEqual(titles(model).first, "Drama")
        await model.pendingClassOrderSaves()
        XCTAssertEqual(saved(path).first, "Drama")
        XCTAssertEqual(model.state.classes.first { $0.id == drama }?.color, "teal")
    }

    /// Review fix: quitting right after a reorder (before its save runs) still saves it.
    func testAPendingReorderIsSavedWhenLCPQuits() async throws {
        let (model, _, path) = library()
        XCTAssertTrue(model.moveClass(id(model, "Drama"), by: -3))
        XCTAssertTrue(model.moveClass(id(model, "Biology"), by: 1))
        let expected = ["Drama", "Algebra", "Ceramics", "Biology"]
        XCTAssertEqual(titles(model), expected)
        model.flushPendingClassOrders()   // what applicationShouldTerminate does
        XCTAssertTrue(model.pendingClassOrders.isEmpty)
        XCTAssertEqual(saved(path), expected, "Saved before the delayed save would have run")
        let revision = model.state.revision
        await model.pendingClassOrderSaves()
        XCTAssertEqual(model.state.revision, revision, "The queued saves see the flush and don't save again")
        XCTAssertEqual(titles(model), expected)
        XCTAssertNil(model.errorMessage)
    }
}
