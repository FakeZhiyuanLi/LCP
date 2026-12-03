import AppKit
import XCTest
import LCPContextCore
@testable import LCPDesktop

/// Build 124: one insertion line per gap in a term's rows, placed from the rows' real frames, and
/// every line shown moves the class exactly there. Fictional classes only.
@MainActor
final class ClassDropGeometryTests: XCTestCase {
    /// Rows as the sidebar lays them out: 3 pt apart, some without a subtitle (32 pt) and some with
    /// one (46 pt).
    private func rows(_ heights: [CGFloat], spacing: CGFloat = 3) -> [CGRect] {
        var y: CGFloat = 0
        return heights.map { height in
            defer { y += height + spacing }
            return CGRect(x: 0, y: y, width: 200, height: height)
        }
    }

    func testThePointerMapsToOneGapPerBoundary() {
        let frames = rows([32, 46, 32])   // 0–32, 35–81, 84–116
        XCTAssertEqual(ClassDropGeometry.gap(at: -5, rows: frames), 0, "Above the first row")
        XCTAssertEqual(ClassDropGeometry.gap(at: 10, rows: frames), 0, "Upper half of row 0")
        XCTAssertEqual(ClassDropGeometry.gap(at: 20, rows: frames), 1, "Lower half of row 0")
        XCTAssertEqual(ClassDropGeometry.gap(at: 33.5, rows: frames), 1, "The spacing belongs to the gap between")
        XCTAssertEqual(ClassDropGeometry.gap(at: 50, rows: frames), 1, "Upper half of the taller row 1 (midpoint 58)")
        XCTAssertEqual(ClassDropGeometry.gap(at: 70, rows: frames), 2, "Lower half of row 1")
        XCTAssertEqual(ClassDropGeometry.gap(at: 82.5, rows: frames), 2)
        XCTAssertEqual(ClassDropGeometry.gap(at: 99, rows: frames), 2, "Upper half of row 2 (midpoint 100)")
        XCTAssertEqual(ClassDropGeometry.gap(at: 101, rows: frames), 3)
        XCTAssertEqual(ClassDropGeometry.gap(at: 140, rows: frames), 3, "Below the last row")
    }

    func testOneLineCentredInEachGap() {
        let frames = rows([32, 46, 32])
        XCTAssertEqual(ClassDropGeometry.lineY(gap: 0, rows: frames), 0, "Top edge")
        XCTAssertEqual(ClassDropGeometry.lineY(gap: 1, rows: frames), 33.5, "Middle of the 3 pt spacing")
        XCTAssertEqual(ClassDropGeometry.lineY(gap: 2, rows: frames), 82.5)
        XCTAssertEqual(ClassDropGeometry.lineY(gap: 3, rows: frames), 116, "Bottom edge")
        XCTAssertNil(ClassDropGeometry.lineY(gap: 4, rows: frames))
        XCTAssertNil(ClassDropGeometry.lineY(gap: 0, rows: []))
        // Each gap has exactly one line: no two gaps share a position.
        let lines = (0...3).compactMap { ClassDropGeometry.lineY(gap: $0, rows: frames) }
        XCTAssertEqual(Set(lines).count, 4)
    }

    private struct Term {
        let model: WorkspaceModel
        let termID: UUID
        @MainActor var order: [String] {
            model.visibleClassGroups.first { $0.term?.id == termID }!.classes.map(\.title)
        }
        @MainActor func id(_ title: String) -> UUID { model.state.classes.first { $0.title == title }!.id }
    }

    private var roots: [URL] = []
    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }

    /// Six classes without course codes (no subtitles), plus a second term.
    private func term() -> Term {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-drop-\(UUID())")
        roots.append(root)
        let model = WorkspaceModel(arguments: ["--profile-root", root.appendingPathComponent("Library").path])
        model.canvasSyncInterval = .manual
        let fall = AcademicTerm(name: "Fictional Fall", timeZoneID: "America/Los_Angeles")
        let spring = AcademicTerm(name: "Fictional Spring", timeZoneID: "America/Los_Angeles")
        model.mutate { state in
            state.terms = [fall, spring]
            state.classes = ["Ceramics", "Algebra", "French", "Biology", "Economics", "Drama"].map { ClassEnrollment(termID: fall.id, title: $0) }
                + [ClassEnrollment(termID: spring.id, title: "Geology")]
        }
        return Term(model: model, termID: fall.id)
    }

    func testEveryLineShownMovesTheClassExactlyThere() throws {
        let start = ["Algebra", "Biology", "Ceramics", "Drama", "Economics", "French"]
        for dragged in [0, 2, 5] {
            for gap in 0...6 {
                let t = term()
                XCTAssertEqual(t.order, start)
                let moved = t.model.dropClass(t.id(start[dragged]), toGap: gap, termID: t.termID)
                if ClassOrder.isNoOpGap(gap, draggedIndex: dragged) {
                    XCTAssertFalse(moved, "No line and no drop beside the dragged class")
                    XCTAssertEqual(t.order, start)
                    continue
                }
                var expected = start
                let item = expected.remove(at: dragged)
                expected.insert(item, at: gap > dragged ? gap - 1 : gap)
                XCTAssertTrue(moved)
                XCTAssertEqual(t.order, expected, "\(start[dragged]) to gap \(gap)")
            }
        }
    }

    func testHiddenArchivedClassesKeepTheirPlacesAndOtherTermsAreRefused() throws {
        let t = term()
        t.model.mutate { state in state.classes[state.classes.firstIndex { $0.title == "Biology" }!].archived = true }
        XCTAssertEqual(t.order, ["Algebra", "Ceramics", "Drama", "Economics", "French"])
        XCTAssertTrue(t.model.dropClass(t.id("French"), toGap: 1, termID: t.termID))
        XCTAssertEqual(t.order, ["Algebra", "French", "Ceramics", "Drama", "Economics"])
        t.model.showArchived = true
        XCTAssertEqual(t.order, ["Algebra", "Biology", "French", "Ceramics", "Drama", "Economics"], "Biology kept its place")
        let revision = t.model.state.revision
        XCTAssertFalse(t.model.dropClass(t.id("Geology"), toGap: 0, termID: t.termID), "A class from another term")
        XCTAssertFalse(t.model.dropClass(t.id("Algebra"), toGap: 0, termID: t.model.state.terms[1].id), "Into another term")
        XCTAssertEqual(t.model.state.revision, revision, "Nothing saved")
    }

    /// Build 124 review: the mouse-up watcher clears only the line. A drop that arrives after the line
    /// is gone still succeeds, because the decision uses the dragged class and the pointer only.
    func testADropStillLandsAfterTheLineWasCleared() throws {
        let t = term()
        let rows = t.model.visibleClassGroups.first { $0.term?.id == t.termID }!.classes
        let frames = Dictionary(uniqueKeysWithValues: zip(rows.map(\.id), self.rows(Array(repeating: 32, count: rows.count))))
        let dragged = t.id("French")
        // The decision takes no insertion line at all, so the watcher clearing it can't matter.
        let gap = try XCTUnwrap(TermRowsDropDelegate.targetGap(dragging: dragged, isClassRow: true, y: 5, rows: rows, frames: frames))
        XCTAssertEqual(gap, 0)
        XCTAssertTrue(t.model.dropClass(dragged, toGap: gap, termID: t.termID))
        XCTAssertEqual(t.order.first, "French")
        // Without the app-internal type (any other drag), a stale ID decides nothing.
        XCTAssertNil(TermRowsDropDelegate.targetGap(dragging: dragged, isClassRow: false, y: 5, rows: rows, frames: frames))
        XCTAssertNil(TermRowsDropDelegate.targetGap(dragging: nil, isClassRow: true, y: 5, rows: rows, frames: frames))
    }
}
