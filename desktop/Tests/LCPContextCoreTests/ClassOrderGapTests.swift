import Foundation
import XCTest
@testable import LCPContextCore

/// Build 124: a dragged class drops into a gap between the term's visible rows. Gap k is between
/// visible row k−1 and row k; the two gaps beside the dragged class change nothing.
final class ClassOrderGapTests: XCTestCase {
    private let fall = UUID(), spring = UUID()

    private func term(_ codes: [String]) -> [ClassEnrollment] {
        codes.map { ClassEnrollment(termID: fall, courseCode: $0, title: "Fictional \($0)") }
    }

    private func apply(_ positions: [UUID: Int?], to classes: [ClassEnrollment]) -> [ClassEnrollment] {
        classes.map { course in
            var course = course
            if let position = positions[course.id] { course.sidebarPosition = position }
            return course
        }
    }

    private func codes(_ classes: [ClassEnrollment], visible: (ClassEnrollment) -> Bool = { _ in true }) -> [String] {
        ClassOrder.withinTerm(classes).filter(visible).map(\.courseCode)
    }

    func testEveryGapPutsTheClassExactlyThereAndNeighbouringGapsDoNothing() throws {
        let classes = term(["A", "B", "C", "D", "E", "F"])
        let order = ["A", "B", "C", "D", "E", "F"]
        for dragged in [0, 2, 5] {
            let id = ClassOrder.withinTerm(classes)[dragged].id
            for gap in 0...6 {
                let positions = ClassOrder.positions(moving: id, toGap: gap, termID: fall, in: classes, visible: { _ in true })
                if gap == dragged || gap == dragged + 1 {
                    XCTAssertNil(positions, "Gap \(gap) beside \(order[dragged]) changes nothing")
                    XCTAssertTrue(ClassOrder.isNoOpGap(gap, draggedIndex: dragged))
                    continue
                }
                XCTAssertFalse(ClassOrder.isNoOpGap(gap, draggedIndex: dragged))
                var expected = order
                let moving = expected.remove(at: dragged)
                expected.insert(moving, at: gap > dragged ? gap - 1 : gap)
                XCTAssertEqual(codes(apply(try XCTUnwrap(positions), to: classes)), expected, "\(order[dragged]) to gap \(gap)")
            }
            XCTAssertNil(ClassOrder.positions(moving: id, toGap: 7, termID: fall, in: classes, visible: { _ in true }), "Out of range")
            XCTAssertNil(ClassOrder.positions(moving: id, toGap: -1, termID: fall, in: classes, visible: { _ in true }))
        }
    }

    func testHiddenArchivedClassesKeepTheirPlaces() throws {
        var classes = term(["A", "B", "C", "D", "E", "F"])
        classes[1].archived = true
        let visible: (ClassEnrollment) -> Bool = { !$0.archived }
        XCTAssertEqual(codes(classes, visible: visible), ["A", "C", "D", "E", "F"])
        let e = try XCTUnwrap(classes.first { $0.courseCode == "E" })
        // Gap 1 is between the visible A and C.
        let moved = apply(try XCTUnwrap(ClassOrder.positions(moving: e.id, toGap: 1, termID: fall, in: classes, visible: visible)), to: classes)
        XCTAssertEqual(codes(moved, visible: visible), ["A", "E", "C", "D", "F"])
        XCTAssertEqual(codes(moved), ["A", "B", "E", "C", "D", "F"], "B stays between A and the moved class")
        // The last gap goes after the last visible row.
        let a = try XCTUnwrap(classes.first { $0.courseCode == "A" })
        let last = apply(try XCTUnwrap(ClassOrder.positions(moving: a.id, toGap: 5, termID: fall, in: classes, visible: visible)), to: classes)
        XCTAssertEqual(codes(last, visible: visible), ["C", "D", "E", "F", "A"])
    }

    func testAnotherTermOrAHiddenClassIsRefused() throws {
        var classes = term(["A", "B", "C"])
        classes.append(ClassEnrollment(termID: spring, courseCode: "S", title: "Fictional S"))
        let s = try XCTUnwrap(classes.last)
        XCTAssertNil(ClassOrder.positions(moving: s.id, toGap: 0, termID: fall, in: classes, visible: { _ in true }), "Another term")
        classes[0].archived = true
        XCTAssertNil(ClassOrder.positions(moving: classes[0].id, toGap: 3, termID: fall, in: classes, visible: { !$0.archived }), "Not a visible row")
    }

    func testDroppingNeverChangesDefaultColours() throws {
        var classes = term(["C", "A", "F", "B", "E", "D"])
        let colours = ClassColor.assignments(for: classes)
        let ids = classes.map(\.id)
        for (code, gap) in [("F", 0), ("A", 6), ("D", 2)] {
            let id = try XCTUnwrap(classes.first { $0.courseCode == code }).id
            classes = apply(try XCTUnwrap(ClassOrder.positions(moving: id, toGap: gap, termID: fall, in: classes, visible: { _ in true })), to: classes)
        }
        XCTAssertEqual(classes.map(\.id), ids)
        XCTAssertEqual(ClassColor.assignments(for: classes), colours)
    }
}
