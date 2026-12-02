import AppKit
import SwiftUI
import XCTest
import LCPContextCore
@testable import LCPContextServices
@testable import LCPDesktop

/// Build 111: the app's accent color, class search keys, material name matches (which replace
/// the Materials filter) and readable result names. Fictional classes and sources only.
@MainActor
final class ClassSearchTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }

    private func makeModel() throws -> (WorkspaceModel, ClassEnrollment) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-search-\(UUID())")
        roots.append(root)
        let model = WorkspaceModel(arguments: ["--profile-root", root.appendingPathComponent("Library").path])
        model.canvasSyncInterval = .manual
        let course = ClassEnrollment(courseCode: "FICT 46", title: "Fictional Structures")
        model.mutate { $0.classes = [course] }
        model.selection = .classDetail(course.id)
        return (model, course)
    }

    // MARK: Accent color

    private var desktopDirectory: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    func testTheAppDeclaresLCPTealAsItsAccentColor() throws {
        let colorset = desktopDirectory.appendingPathComponent("Resources/Assets.xcassets/AccentColor.colorset/Contents.json")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: colorset)) as? [String: Any])
        let colors = try XCTUnwrap(json["colors"] as? [[String: Any]])
        func hex(dark: Bool) throws -> Int {
            let entry = try XCTUnwrap(colors.first { entry in
                let appearances = entry["appearances"] as? [[String: String]] ?? []
                return appearances.contains { $0["value"] == "dark" } == dark
            })
            let components = try XCTUnwrap((entry["color"] as? [String: Any])?["components"] as? [String: String])
            func channel(_ key: String) throws -> Int { try XCTUnwrap(Int(try XCTUnwrap(components[key]).dropFirst(2), radix: 16)) }
            return try channel("red") << 16 | channel("green") << 8 | channel("blue")
        }
        XCTAssertEqual(try hex(dark: false), WorkspacePalette.accentHex.light)
        XCTAssertEqual(try hex(dark: true), WorkspacePalette.accentHex.dark)

        let plist = try XCTUnwrap(NSDictionary(contentsOf: desktopDirectory.appendingPathComponent("Resources/Info.plist")))
        XCTAssertEqual(plist["NSAccentColorName"] as? String, "AccentColor")
        let project = try String(contentsOf: desktopDirectory.appendingPathComponent("LCPDesktop.xcodeproj/project.pbxproj"), encoding: .utf8)
        XCTAssertTrue(project.contains("Assets.xcassets in Resources"), "The asset catalog is built into the app")
        XCTAssertTrue(project.contains("ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME = AccentColor"))
        // Destructive and Record controls stay red.
        XCTAssertEqual(RecordingColors.startRecording, Color.red)
    }

    // MARK: Class search keys

    func testCommandFAndEscapeAtTheModel() throws {
        let (model, _) = try makeModel()
        model.selectClassSection(.lectures)
        model.focusClassSearch()
        XCTAssertTrue(model.classSearchFocused)
        model.searchText = "graphs"
        XCTAssertEqual(model.classPageContent, .search)
        model.escapeClassSearch()
        XCTAssertEqual(model.searchText, "")
        XCTAssertFalse(model.classSearchFocused)
        XCTAssertFalse(model.searchHasRun)
        XCTAssertEqual(model.classPageContent, .section(.lectures), "Escape returns to the previous tab")
    }

    // MARK: Material names

    private func material(_ course: ClassEnrollment, title: String, filename: String, kind: String = "document",
                          extraction: String = "ready", provider: String? = nil) -> (SourceMaterial, MaterialRevision) {
        var material = SourceMaterial(classID: course.id, title: title, kind: kind, origin: "imported")
        let original = PayloadReference(sha256: String(repeating: "c", count: 64), byteCount: 10)
        let text = extraction == "ready" ? PayloadReference(sha256: String(repeating: "d", count: 64), byteCount: 5) : nil
        let revision = MaterialRevision(materialID: material.id, original: original, text: text, extractionState: extraction,
                                        originalFilename: filename,
                                        importedSource: provider.map { ImportedMaterialSource(provider: $0, title: title, url: URL(string: "https://example.invalid/f")!) })
        material.currentRevisionID = revision.id
        return (material, revision)
    }

    func testClassSearchMatchesMaterialTitlesAndFilenamesIncludingUnreadableFiles() throws {
        let (model, course) = try makeModel()
        let outline = material(course, title: "Course Outline", filename: "Fictional_Syllabus_v2.pdf", extraction: "unsupported")
        let notes = material(course, title: "Syllabus Week 3 Notes", filename: "week3.docx", provider: "Canvas")
        let graphs = material(course, title: "Graph Theory", filename: "graphs.pdf")
        model.state.materials += [outline.0, notes.0, graphs.0]
        model.state.materialRevisions += [outline.1, notes.1, graphs.1]

        let matches = model.materialNameMatches(classID: course.id, query: "  SYLLABUS ")
        XCTAssertEqual(matches.map(\.title), ["Syllabus Week 3 Notes", "Course Outline"], "Title matches first, then filename matches")
        XCTAssertEqual(matches.map(\.matchedFilename), [false, true])
        XCTAssertEqual(matches[0].typeLabel, "DOCX")
        XCTAssertEqual(matches[0].sourceLabel, "Canvas")
        XCTAssertEqual(matches[1].typeLabel, "PDF")
        XCTAssertEqual(matches[1].sourceLabel, "Imported")
        XCTAssertEqual(matches[1].filename, "Fictional_Syllabus_v2.pdf")
        // A material without extracted text still opens with Read, on its original.
        XCTAssertEqual(matches[1].citation.sourceKind, "material")
        XCTAssertEqual(matches[1].citation.payloadSHA256, String(repeating: "c", count: 64))
        XCTAssertEqual(matches[0].citation.payloadSHA256, String(repeating: "d", count: 64))
        XCTAssertEqual(model.materialNameMatches(classID: course.id, query: "graph theory").map(\.title), ["Graph Theory"])
        XCTAssertEqual(model.materialNameMatches(classID: course.id, query: "").count, 0)
        XCTAssertEqual(model.materialNameMatches(classID: UUID(), query: "syllabus").count, 0, "Only the class's own materials")
    }

    // MARK: Readable result names

    func testSearchResultsUseTheLectureNameAndMaterialTitle() throws {
        let (model, course) = try makeModel()
        let filename = "ICS-46_2026-11-24_1535_A9224922-0000-4000-8000-000000000001.m4a"
        let capturedAt = ISO8601DateFormatter().date(from: "2026-11-24T23:35:00Z")!
        let recording = LectureRecording(classID: course.id, filename: filename, sizeBytes: 1, sha256: String(repeating: "a", count: 64),
                                         capturedAt: capturedAt, timeZoneID: "America/Los_Angeles")
        model.state.recordings.append(recording)
        let citation = SourceCitation(classID: course.id, sourceKind: "transcript", sourceID: recording.id, revisionID: UUID(),
                                      payloadSHA256: String(repeating: "e", count: 64), locator: .cues(start: 3, end: 3),
                                      label: "\(filename) [12:34]")
        let lecture = ContextSearchResult(citation: citation, title: filename,
                                          excerpt: String(repeating: "A fictional passage about heaps. ", count: 30),
                                          provenance: "Accepted lecture transcript · job local-elevenlabs-0000-fictional", sourceKind: "transcript")
        let row = SearchResultPresentation(lecture, state: model.state, includesClass: false)
        XCTAssertEqual(row.title, "Tue, Nov 24 · 3:35 PM")
        XCTAssertEqual(row.subtitle, "Lecture · 12:34")
        XCTAssertFalse(row.title.contains(".m4a"))
        XCTAssertFalse(row.subtitle.contains("job"))
        XCTAssertTrue(row.details.contains(filename))
        XCTAssertTrue(row.details.contains { $0.contains("local-elevenlabs-0000-fictional") })
        XCTAssertEqual(SearchResultPresentation(lecture, state: model.state, includesClass: true).title, "FICT 46 · Tue, Nov 24 · 3:35 PM")
        XCTAssertEqual(SearchResultPresentation.snippetLineLimit, 3)

        let source = material(course, title: "Graph Theory", filename: "graphs.pdf")
        model.state.materials.append(source.0)
        model.state.materialRevisions.append(source.1)
        let materialCitation = SourceCitation(classID: course.id, sourceKind: "material", sourceID: source.0.id, revisionID: source.1.id,
                                              payloadSHA256: String(repeating: "d", count: 64), locator: .page(3),
                                              label: "Graph Theory · revision 1 · page 3")
        let page = ContextSearchResult(citation: materialCitation, title: "Graph Theory", excerpt: "Fictional excerpt",
                                       provenance: "imported", sourceKind: "material")
        let materialRow = SearchResultPresentation(page, state: model.state, includesClass: false)
        XCTAssertEqual(materialRow.title, "Graph Theory")
        XCTAssertEqual(materialRow.subtitle, "Material · page 3")
        XCTAssertTrue(materialRow.details.contains("graphs.pdf"))
    }
}
