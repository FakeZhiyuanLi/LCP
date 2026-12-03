import Foundation
import XCTest
@testable import LCPContextCore

/// Build 123: the student's class order. Unordered terms stay A to Z; saved positions come first;
/// moves never reorder `state.classes`, so default colours never change. Fictional classes only.
final class ClassOrderTests: XCTestCase {
    private let fall = AcademicTerm(name: "Fictional Fall", timeZoneID: "America/Los_Angeles")
    private let spring = AcademicTerm(name: "Fictional Spring", timeZoneID: "America/Los_Angeles")

    /// Created in a non-alphabetical order on purpose.
    private func library() -> [ClassEnrollment] {
        [ClassEnrollment(termID: fall.id, courseCode: "FICT 300", title: "C"),
         ClassEnrollment(termID: fall.id, courseCode: "FICT 100", title: "A"),
         ClassEnrollment(termID: spring.id, courseCode: "FICT 900", title: "S"),
         ClassEnrollment(termID: fall.id, courseCode: "FICT 200", title: "B"),
         ClassEnrollment(termID: nil, courseCode: "FICT 050", title: "No term"),
         ClassEnrollment(termID: fall.id, courseCode: "FICT 400", title: "D")]
    }

    private func labels(_ classes: [ClassEnrollment]) -> [String] { classes.map(\.courseCode) }

    private func apply(_ positions: [UUID: Int?], to classes: [ClassEnrollment]) -> [ClassEnrollment] {
        classes.map { course in
            var course = course
            if let position = positions[course.id] { course.sidebarPosition = position }
            return course
        }
    }

    func testAnUnorderedTermIsAToZByTermThenNoTerm() {
        let classes = library()
        XCTAssertEqual(labels(ClassOrder.sorted(classes, terms: [fall, spring])),
                       ["FICT 100", "FICT 200", "FICT 300", "FICT 400", "FICT 900", "FICT 050"])
        XCTAssertEqual(labels(ClassOrder.sorted(classes, terms: [spring, fall])).prefix(2), ["FICT 900", "FICT 100"], "Terms keep their order")
    }

    func testSavedPositionsComeFirstAndANewClassGoesToTheEnd() throws {
        var classes = library()
        let d = try XCTUnwrap(classes.first { $0.courseCode == "FICT 400" })
        classes = apply(try XCTUnwrap(ClassOrder.positions(moving: d.id, by: -3, in: classes, visible: { _ in true })), to: classes)
        XCTAssertEqual(labels(ClassOrder.sorted(classes, terms: [fall, spring])).prefix(4), ["FICT 400", "FICT 100", "FICT 200", "FICT 300"])
        // A class added later has no position, so it follows the ordered ones.
        classes.append(ClassEnrollment(termID: fall.id, courseCode: "FICT 001", title: "New"))
        XCTAssertEqual(labels(ClassOrder.sorted(classes, terms: [fall, spring])).prefix(5), ["FICT 400", "FICT 100", "FICT 200", "FICT 300", "FICT 001"])
    }

    func testMoveUpAndDownStopAtTheEndsOfTheTerm() throws {
        let classes = library()
        let first = try XCTUnwrap(classes.first { $0.courseCode == "FICT 100" })
        let last = try XCTUnwrap(classes.first { $0.courseCode == "FICT 400" })
        XCTAssertNil(ClassOrder.positions(moving: first.id, by: -1, in: classes, visible: { _ in true }), "Already first")
        XCTAssertNil(ClassOrder.positions(moving: last.id, by: 1, in: classes, visible: { _ in true }), "Already last")
        XCTAssertFalse(ClassOrder.canMove(first.id, by: -1, in: classes, visible: { _ in true }))
        XCTAssertTrue(ClassOrder.canMove(first.id, by: 1, in: classes, visible: { _ in true }))
        let moved = apply(try XCTUnwrap(ClassOrder.positions(moving: first.id, by: 1, in: classes, visible: { _ in true })), to: classes)
        XCTAssertEqual(labels(ClassOrder.sorted(moved, terms: [fall, spring])).prefix(4), ["FICT 200", "FICT 100", "FICT 300", "FICT 400"])
        // Only the moved term gets positions.
        XCTAssertTrue(moved.filter { $0.termID != fall.id }.allSatisfy { $0.sidebarPosition == nil })
    }

    func testSortAToZClearsTheTermsPositions() throws {
        var classes = library()
        let d = try XCTUnwrap(classes.first { $0.courseCode == "FICT 400" })
        classes = apply(try XCTUnwrap(ClassOrder.positions(moving: d.id, by: -2, in: classes, visible: { _ in true })), to: classes)
        XCTAssertTrue(classes.contains { $0.sidebarPosition != nil })
        classes = apply(ClassOrder.clearedPositions(termID: fall.id, in: classes), to: classes)
        XCTAssertTrue(classes.allSatisfy { $0.sidebarPosition == nil })
        XCTAssertEqual(labels(ClassOrder.sorted(classes, terms: [fall, spring])).prefix(4), ["FICT 100", "FICT 200", "FICT 300", "FICT 400"])
    }

    func testDropsLandBeforeOrAfterTheTargetAndOnlyWithinTheTerm() throws {
        let classes = library()
        let a = try XCTUnwrap(classes.first { $0.courseCode == "FICT 100" })
        let c = try XCTUnwrap(classes.first { $0.courseCode == "FICT 300" })
        let s = try XCTUnwrap(classes.first { $0.courseCode == "FICT 900" })
        let after = apply(try XCTUnwrap(ClassOrder.positions(dropping: a.id, onto: c.id, after: true, in: classes)), to: classes)
        XCTAssertEqual(labels(ClassOrder.sorted(after, terms: [fall, spring])).prefix(4), ["FICT 200", "FICT 300", "FICT 100", "FICT 400"])
        let before = apply(try XCTUnwrap(ClassOrder.positions(dropping: a.id, onto: c.id, after: false, in: classes)), to: classes)
        XCTAssertEqual(labels(ClassOrder.sorted(before, terms: [fall, spring])).prefix(4), ["FICT 200", "FICT 100", "FICT 300", "FICT 400"])
        XCTAssertNil(ClassOrder.positions(dropping: a.id, onto: s.id, after: false, in: classes), "Another term refuses the drop")
        XCTAssertNil(ClassOrder.positions(dropping: a.id, onto: a.id, after: false, in: classes), "Onto itself changes nothing")
    }

    func testArchivedClassesKeepTheirPlaceWhileHidden() throws {
        var classes = library()
        let b = try XCTUnwrap(classes.firstIndex { $0.courseCode == "FICT 200" })
        classes[b].archived = true
        let d = try XCTUnwrap(classes.first { $0.courseCode == "FICT 400" })
        // With B hidden, moving D up one passes C only.
        let visible: (ClassEnrollment) -> Bool = { !$0.archived }
        classes = apply(try XCTUnwrap(ClassOrder.positions(moving: d.id, by: -1, in: classes, visible: visible)), to: classes)
        XCTAssertEqual(labels(ClassOrder.sorted(classes, terms: [fall, spring])).prefix(4), ["FICT 100", "FICT 200", "FICT 400", "FICT 300"],
                       "Shown with Show Archived, B is still in its place")
        XCTAssertEqual(labels(ClassOrder.sorted(classes, terms: [fall, spring]).filter(visible)).prefix(3), ["FICT 100", "FICT 400", "FICT 300"])
    }

    func testReorderingNeverChangesDefaultColours() throws {
        var classes = library()
        let ids = classes.map(\.id)
        let before = ClassColor.assignments(for: classes)
        let d = try XCTUnwrap(classes.first { $0.courseCode == "FICT 400" })
        let a = try XCTUnwrap(classes.first { $0.courseCode == "FICT 100" })
        classes = apply(try XCTUnwrap(ClassOrder.positions(moving: d.id, by: -3, in: classes, visible: { _ in true })), to: classes)
        classes = apply(try XCTUnwrap(ClassOrder.positions(dropping: a.id, onto: d.id, after: false, in: classes)), to: classes)
        XCTAssertEqual(classes.map(\.id), ids, "The array itself is never reordered")
        XCTAssertEqual(ClassColor.assignments(for: classes), before)
        classes = apply(ClassOrder.clearedPositions(termID: fall.id, in: classes), to: classes)
        XCTAssertEqual(ClassColor.assignments(for: classes), before)
    }

    func testThePositionPersistsAndOlderLibrariesStillDecode() throws {
        var course = ClassEnrollment(courseCode: "FICT 101", title: "Fictional Logic")
        course.sidebarPosition = 2
        let data = try JSONEncoder().encode(course)
        XCTAssertEqual(try JSONDecoder().decode(ClassEnrollment.self, from: data).sidebarPosition, 2)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "sidebarPosition")
        XCTAssertNil(try JSONDecoder().decode(ClassEnrollment.self, from: JSONSerialization.data(withJSONObject: object)).sidebarPosition)
        // Build 122's model has no such key and ignores it.
        struct ClassEnrollment122: Decodable { let id: UUID; let title: String; let color: String? }
        XCTAssertEqual(try JSONDecoder().decode(ClassEnrollment122.self, from: data).title, "Fictional Logic")
    }
}
