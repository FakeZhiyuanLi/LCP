import AppKit
import SwiftUI
import XCTest
import LCPContextCore
@testable import LCPDesktop

/// Build 123: class order, collapsible terms, the Colour menu and the Appearance setting.
/// Fictional classes only.
@MainActor
final class SidebarCustomizationTests: XCTestCase {
    private var roots: [URL] = []
    private var suites: [String] = []

    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        for suite in suites { UserDefaults().removePersistentDomain(forName: suite) }
        roots = []; suites = []
        super.tearDown()
    }

    private func defaults() -> UserDefaults {
        let name = "LCP-tests-\(UUID().uuidString)"
        suites.append(name)
        return UserDefaults(suiteName: name)!
    }

    private struct Library {
        let model: WorkspaceModel
        let fall: AcademicTerm
        let spring: AcademicTerm
        @MainActor func id(_ code: String) -> UUID { model.state.classes.first { $0.courseCode == code }!.id }
    }

    private func library(root: URL? = nil) -> Library {
        let root = root ?? FileManager.default.temporaryDirectory.appendingPathComponent("LCP-sidebar-\(UUID())")
        roots.append(root)
        let model = WorkspaceModel(arguments: ["--profile-root", root.appendingPathComponent("Library").path])
        model.canvasSyncInterval = .manual
        let fall = AcademicTerm(name: "Fictional Fall", timeZoneID: "America/Los_Angeles")
        let spring = AcademicTerm(name: "Fictional Spring", timeZoneID: "America/Los_Angeles")
        model.mutate { state in
            state.terms = [fall, spring]
            state.classes = [
                ClassEnrollment(termID: fall.id, courseCode: "FICT 300", title: "Fictional C"),
                ClassEnrollment(termID: fall.id, courseCode: "FICT 100", title: "Fictional A"),
                ClassEnrollment(termID: spring.id, courseCode: "FICT 900", title: "Fictional S"),
                ClassEnrollment(termID: fall.id, courseCode: "FICT 200", title: "Fictional B"),
                ClassEnrollment(termID: fall.id, courseCode: "FICT 400", title: "Fictional D"),
            ]
        }
        return Library(model: model, fall: fall, spring: spring)
    }

    private func codes(_ classes: [ClassEnrollment]) -> [String] { classes.map(\.courseCode) }

    // MARK: Order

    func testEveryListOfClassesUsesTheSameOrder() throws {
        let l = library()
        XCTAssertEqual(codes(l.model.activeClasses), ["FICT 100", "FICT 200", "FICT 300", "FICT 400", "FICT 900"])
        XCTAssertTrue(l.model.moveClass(l.id("FICT 400"), by: -3))
        let expected = ["FICT 400", "FICT 100", "FICT 200", "FICT 300", "FICT 900"]
        // Planner chips and Settings sharing use activeClasses; Home and the sidebar use the groups;
        // the lecture class picker uses the full list; arrow keys walk sidebarRoutes.
        XCTAssertEqual(codes(l.model.activeClasses), expected)
        XCTAssertEqual(codes(l.model.visibleClasses), expected)
        XCTAssertEqual(codes(l.model.visibleClassGroups.flatMap(\.classes)), expected)
        XCTAssertEqual(codes(l.model.state.sortedClasses(includingArchived: true)), expected)
        let routes = l.model.sidebarRoutes.compactMap { route -> String? in
            if case .classDetail(let id) = route { return l.model.state.classes.first { $0.id == id }?.courseCode }
            return nil
        }
        XCTAssertEqual(routes, expected)
        // The library array is untouched.
        XCTAssertEqual(codes(l.model.state.classes), ["FICT 300", "FICT 100", "FICT 900", "FICT 200", "FICT 400"])
    }

    func testMovesRespectTheEndsAndDefaultColoursNeverChange() {
        let l = library()
        let colours = l.model.classColors
        XCTAssertFalse(l.model.canMoveClass(l.id("FICT 100"), by: -1))
        XCTAssertFalse(l.model.canMoveClass(l.id("FICT 400"), by: 1))
        XCTAssertFalse(l.model.canMoveClass(l.id("FICT 900"), by: -1), "Alone in its term")
        XCTAssertFalse(l.model.moveClass(l.id("FICT 100"), by: -1))
        XCTAssertTrue(l.model.moveClass(l.id("FICT 100"), by: 1))
        XCTAssertTrue(l.model.dropClass(l.id("FICT 400"), onto: l.id("FICT 200"), after: false))
        XCTAssertEqual(codes(l.model.activeClasses).prefix(4), ["FICT 400", "FICT 200", "FICT 100", "FICT 300"])
        XCTAssertEqual(l.model.classColors, colours, "Reordering never changes a default colour")
        l.model.sortTermAToZ(l.fall.id)
        XCTAssertFalse(l.model.termHasCustomOrder(l.fall.id))
        XCTAssertEqual(codes(l.model.activeClasses).prefix(4), ["FICT 100", "FICT 200", "FICT 300", "FICT 400"])
        XCTAssertEqual(l.model.classColors, colours)
    }

    func testADropInAnotherTermChangesNothing() {
        let l = library()
        let revision = l.model.state.revision
        XCTAssertFalse(l.model.dropClass(l.id("FICT 100"), onto: l.id("FICT 900"), after: false))
        XCTAssertEqual(l.model.state.revision, revision, "Nothing saved")
        XCTAssertTrue(l.model.state.classes.allSatisfy { $0.sidebarPosition == nil })
    }

    func testChangingTermClearsThePositionAndANewClassGoesLast() throws {
        let l = library()
        XCTAssertTrue(l.model.moveClass(l.id("FICT 400"), by: -3))
        // Reordering while the editor is open isn't a conflict.
        let editing = try XCTUnwrap(l.model.state.classes.first { $0.courseCode == "FICT 200" })
        XCTAssertTrue(l.model.moveClass(l.id("FICT 100"), by: 1))
        var moved = editing
        moved.termID = l.spring.id
        XCTAssertNotNil(l.model.saveClass(moved, existing: editing))
        XCTAssertNil(l.model.state.classes.first { $0.id == editing.id }?.sidebarPosition)
        XCTAssertEqual(codes(l.model.visibleClassGroups[1].classes), ["FICT 200", "FICT 900"], "A to Z in a term nobody reordered")
        // A new class in the reordered term appears at its end.
        _ = l.model.saveClass(ClassEnrollment(termID: l.fall.id, courseCode: "FICT 001", title: "Fictional New"), existing: nil)
        XCTAssertEqual(codes(l.model.visibleClassGroups[0].classes).last, "FICT 001")
    }

    func testArchivedClassesKeepTheirPlace() {
        let l = library()
        l.model.mutate { state in state.classes[state.classes.firstIndex { $0.courseCode == "FICT 200" }!].archived = true }
        XCTAssertTrue(l.model.moveClass(l.id("FICT 400"), by: -1))
        XCTAssertEqual(codes(l.model.activeClasses).prefix(3), ["FICT 100", "FICT 400", "FICT 300"])
        l.model.showArchived = true
        XCTAssertEqual(codes(l.model.visibleClasses).prefix(4), ["FICT 100", "FICT 200", "FICT 400", "FICT 300"])
    }

    // MARK: Collapsed terms

    func testCollapsedTermsArePerLibraryAndPerTermAndKeepTheSelectionVisible() throws {
        let l = library()
        let suite = defaults()
        l.model.devicePreferences = suite
        XCTAssertFalse(l.model.persistsDevicePreferences, "A temporary library keeps it in memory")
        l.model.selection = .classDetail(l.id("FICT 300"))
        l.model.setTermCollapsed(l.fall.id, true)
        XCTAssertTrue(l.model.isTermCollapsed(l.fall.id))
        XCTAssertFalse(l.model.isTermCollapsed(l.spring.id))
        XCTAssertTrue(suite.dictionaryRepresentation().keys.allSatisfy { !$0.hasPrefix("LCPDesktop.collapsedTerms") })
        let fallGroup = try XCTUnwrap(l.model.visibleClassGroups.first { $0.term?.id == l.fall.id })
        XCTAssertEqual(codes(l.model.sidebarRows(in: fallGroup)), ["FICT 300"], "The selected class stays visible")
        // Arrow keys walk only the visible rows.
        let walked = l.model.sidebarRoutes.compactMap { route -> String? in
            if case .classDetail(let id) = route { return l.model.state.classes.first { $0.id == id }?.courseCode }
            return nil
        }
        XCTAssertEqual(walked, ["FICT 300", "FICT 900"])
        l.model.selection = .home
        XCTAssertTrue(l.model.sidebarRows(in: fallGroup).isEmpty)
        l.model.setTermCollapsed(l.fall.id, false)
        XCTAssertEqual(l.model.sidebarRows(in: fallGroup).count, 4)

        XCTAssertEqual(WorkspaceModel.termKey(nil), "no-term")
        XCTAssertNotEqual(WorkspaceModel.collapsedTermsKey(for: URL(fileURLWithPath: "/a/Library")),
                          WorkspaceModel.collapsedTermsKey(for: URL(fileURLWithPath: "/b/Library")))
    }

    func testACollapsedTermIsRememberedForARealLibraryInItsOwnDefaults() throws {
        // A library outside the temporary folder persists, here into an injected suite.
        let caches = try XCTUnwrap(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
        let l = library(root: caches.appendingPathComponent("LCP-sidebar-test-\(UUID())"))
        let suite = defaults()
        l.model.devicePreferences = suite
        XCTAssertTrue(l.model.persistsDevicePreferences)
        l.model.setTermCollapsed(l.spring.id, true)
        let key = WorkspaceModel.collapsedTermsKey(for: l.model.rootURL)
        XCTAssertEqual(suite.stringArray(forKey: key), [l.spring.id.uuidString])
        XCTAssertNil(UserDefaults.standard.stringArray(forKey: key), "Never the real defaults in tests")
    }

    // MARK: Colour menu and appearance

    func testTheColourMenuSetsAndClearsTheStoredColour() {
        let l = library()
        let id = l.id("FICT 300")
        let automatic = l.model.automaticClassColor(id)
        XCTAssertEqual(l.model.classColor(for: id), automatic)
        l.model.setClassColor(id, .teal)
        XCTAssertEqual(l.model.state.classes.first { $0.id == id }?.color, "teal", "What Edit Class shows")
        XCTAssertEqual(l.model.classColor(for: id), .teal)
        l.model.setClassColor(id, nil)
        XCTAssertNil(l.model.state.classes.first { $0.id == id }?.color)
        XCTAssertEqual(l.model.classColor(for: id), automatic)
        XCTAssertFalse(ClassSwatchImage.image(for: .teal).isTemplate, "Menus draw the swatch in colour")
    }

    func testTheAppearanceSettingDefaultsToMatchSystem() {
        let suite = defaults()
        XCTAssertEqual(AppAppearance.stored(in: suite), .system)
        XCTAssertNil(AppAppearance.system.appearanceName)
        XCTAssertEqual(AppAppearance.light.appearanceName, .aqua)
        XCTAssertEqual(AppAppearance.dark.appearanceName, .darkAqua)
        XCTAssertEqual(AppAppearance.allCases.map(\.title), ["Match System", "Light", "Dark"])
        suite.set("dark", forKey: AppAppearance.defaultsKey)
        XCTAssertEqual(AppAppearance.stored(in: suite), .dark)
        suite.set("sepia", forKey: AppAppearance.defaultsKey)
        XCTAssertEqual(AppAppearance.stored(in: suite), .system)

        let l = library()
        l.model.devicePreferences = suite
        suite.removeObject(forKey: AppAppearance.defaultsKey)
        l.model.previewOwnsAppearance = true // don't change this test process's appearance
        l.model.appearancePreference = .dark
        XCTAssertEqual(l.model.appearancePreference, .dark)
        XCTAssertNil(suite.string(forKey: AppAppearance.defaultsKey), "A temporary library doesn't write the preference")
    }

    // MARK: Drag type

    func testClassRowDragsStayInsideTheSidebar() {
        XCTAssertEqual(ClassRowDrag.type.identifier, "org.lcp.desktop.class-row")
        XCTAssertFalse(ClassRowDrag.type.conforms(to: .fileURL))
        XCTAssertFalse(ClassRowDrag.type.conforms(to: .text))
        // Chat's and the Planner's editor accept files and text, never a class row.
        let editor = ChatDraftTextView()
        XCTAssertFalse(editor.acceptableDragTypes.contains(NSPasteboard.PasteboardType(ClassRowDrag.type.identifier)))
        // The app declares the type so it stays app-internal.
        let desktop = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let info = NSDictionary(contentsOf: desktop.appendingPathComponent("Resources/Info.plist"))
        let declared = (info?["UTExportedTypeDeclarations"] as? [[String: Any]])?.compactMap { $0["UTTypeIdentifier"] as? String } ?? []
        XCTAssertTrue(declared.contains("org.lcp.desktop.class-row"))
    }
}
