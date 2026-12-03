import Foundation
import XCTest
@testable import LCPContextCore

/// Build 122: class colours. A stored choice wins; otherwise each class takes the first palette
/// colour no other class in its term uses, in creation order, without anything being written.
final class ClassColorTests: XCTestCase {
    private func term() -> UUID { UUID() }

    func testClassesInATermGetDistinctColoursUpToThePaletteSize() {
        let fall = term()
        let classes = (1...ClassColor.allCases.count).map { ClassEnrollment(termID: fall, courseCode: "FICT \($0)", title: "Fictional \($0)") }
        let colours = ClassColor.assignments(for: classes)
        XCTAssertEqual(classes.map { colours[$0.id] }, ClassColor.allCases.map(Optional.some), "Creation order takes the palette in order")
        XCTAssertEqual(Set(colours.values).count, ClassColor.allCases.count)
        // Past the palette size, colours repeat rather than fail.
        let extra = ClassEnrollment(termID: fall, courseCode: "FICT 99", title: "Fictional extra")
        XCTAssertNotNil(ClassColor.assignments(for: classes + [extra])[extra.id])
    }

    func testTermsAreAssignedIndependently() {
        let fall = term(), spring = term()
        let a = ClassEnrollment(termID: fall, courseCode: "FICT 1", title: "A")
        let b = ClassEnrollment(termID: spring, courseCode: "FICT 2", title: "B")
        let c = ClassEnrollment(termID: nil, courseCode: "FICT 3", title: "C")
        let colours = ClassColor.assignments(for: [a, b, c])
        XCTAssertEqual(colours[a.id], ClassColor.allCases[0])
        XCTAssertEqual(colours[b.id], ClassColor.allCases[0])
        XCTAssertEqual(colours[c.id], ClassColor.allCases[0], "Classes without a term form their own group")
    }

    func testAddingAClassKeepsExistingColours() {
        let fall = term()
        var classes = (1...5).map { ClassEnrollment(termID: fall, courseCode: "FICT \($0)", title: "Fictional \($0)") }
        classes[1].color = ClassColor.allCases[6].rawValue
        let before = ClassColor.assignments(for: classes)
        let added = classes + [ClassEnrollment(termID: fall, courseCode: "FICT 6", title: "Fictional 6"),
                               ClassEnrollment(termID: term(), courseCode: "FICT 7", title: "Elsewhere")]
        let after = ClassColor.assignments(for: added)
        for course in classes { XCTAssertEqual(after[course.id], before[course.id]) }
        XCTAssertFalse(classes.map { before[$0.id] }.contains(after[added[5].id]), "The new class takes an unused colour")
    }

    func testAStoredChoiceWinsAndOthersAvoidIt() {
        let fall = term()
        var first = ClassEnrollment(termID: fall, courseCode: "FICT 1", title: "A")
        let second = ClassEnrollment(termID: fall, courseCode: "FICT 2", title: "B")
        first.color = ClassColor.allCases[1].rawValue
        var later = ClassEnrollment(termID: fall, courseCode: "FICT 3", title: "C")
        later.color = ClassColor.allCases[0].rawValue
        let colours = ClassColor.assignments(for: [first, second, later])
        XCTAssertEqual(colours[first.id], ClassColor.allCases[1])
        XCTAssertEqual(colours[later.id], ClassColor.allCases[0])
        XCTAssertEqual(colours[second.id], ClassColor.allCases[2], "Defaults skip colours other classes chose")
        // An unknown stored value (from a later palette) falls back to the default.
        var future = ClassEnrollment(termID: term(), courseCode: "FICT 4", title: "D")
        future.color = "ultraviolet"
        XCTAssertEqual(ClassColor.assignments(for: [future])[future.id], ClassColor.allCases[0])
    }

    func testTheStoredColourPersistsAndOlderLibrariesStillDecode() throws {
        var course = ClassEnrollment(courseCode: "FICT 1", title: "Fictional Logic")
        course.color = ClassColor.allCases[3].rawValue
        let data = try JSONEncoder().encode(course)
        XCTAssertEqual(try JSONDecoder().decode(ClassEnrollment.self, from: data).color, ClassColor.allCases[3].rawValue)

        // A class saved before build 122 has no colour key.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "color")
        let older = try JSONDecoder().decode(ClassEnrollment.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(older.color)
        XCTAssertEqual(older.title, "Fictional Logic")

        // An older app ignores the new key: its decoder has no `color` property.
        struct ClassEnrollment121: Decodable { let id: UUID; let title: String; let courseCode: String; let archived: Bool }
        XCTAssertEqual(try JSONDecoder().decode(ClassEnrollment121.self, from: data).title, "Fictional Logic")
    }

    @MainActor
    func testTheStoredColourSurvivesTheLibrary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try ContextRepository(rootURL: root)
        var course = ClassEnrollment(courseCode: "FICT 1", title: "Fictional Logic")
        course.color = ClassColor.allCases[5].rawValue
        try repository.update { $0.classes = [course] }
        let reopened = try ContextRepository(rootURL: root)
        XCTAssertEqual(reopened.state.classes.first?.color, ClassColor.allCases[5].rawValue)
    }
}
