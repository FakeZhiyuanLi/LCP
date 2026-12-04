import AppKit
import XCTest
import LCPContextCore
import LCPContextServices
@testable import LCPDesktop

/// Build 130: page features — icon, placeholder, counts, Trash, duplicate, moving notes, find,
/// and the empty-paragraph height. Fictional data only.
@MainActor
final class NotePageTests: XCTestCase {
    private var roots: [URL] = []
    private var windows: [NSWindow] = []
    override func tearDown() {
        windows.forEach { $0.close() }; windows = []
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }

    private func library() -> (WorkspaceModel, ClassEnrollment, ClassEnrollment) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-page-\(UUID())")
        roots.append(root)
        let model = WorkspaceModel(arguments: ["--profile-root", root.appendingPathComponent("Library").path])
        model.canvasSyncInterval = .manual
        let term = AcademicTerm(name: "Fictional Fall", timeZoneID: "America/Los_Angeles")
        let physics = ClassEnrollment(termID: term.id, courseCode: "FICT 101", title: "Fictional Physics")
        let poetry = ClassEnrollment(termID: term.id, courseCode: "FICT 202", title: "Fictional Poetry")
        model.mutate { $0.terms = [term]; $0.classes = [physics, poetry] }
        return (model, physics, poetry)
    }

    func testIconTitleAndThePlaceholder() {
        XCTAssertEqual(NotePageText.split("🧪 Lab plan").icon, "🧪")
        XCTAssertEqual(NotePageText.split("🧪 Lab plan").text, "Lab plan")
        XCTAssertNil(NotePageText.split("Lab plan").icon)
        XCTAssertEqual(NotePageText.join(icon: "📐", text: "Geometry"), "📐 Geometry")
        XCTAssertEqual(NotePageText.join(icon: nil, text: "Geometry"), "Geometry")
        XCTAssertTrue(NotePageText.listTitle("").placeholder)
        XCTAssertEqual(NotePageText.listTitle("").text, "Untitled")
        XCTAssertTrue(NotePageText.listTitle("🧪 ").placeholder, "An icon alone is still untitled")
        XCTAssertFalse(NotePageText.listTitle("Lab").placeholder)
        // A new note's title is empty (the grey placeholder shows), and it saves as "Untitled".
        let (model, physics, _) = library()
        let document = model.notes.newNote(classID: physics.id)
        XCTAssertEqual(document.title, "")
        document.body = "Text"
        _ = model.notes.commit(document)
        XCTAssertEqual(model.state.activities.first?.title, "Untitled")
        XCTAssertTrue(NotePageText.listTitle(model.state.activities.first!.title).placeholder, "The list shows it grey, not as a real title")
    }

    func testWordAndCharacterCounts() {
        let counts = NotePageText.counts("# Heading\n- **Bold** item\n> [!NOTE] Two words\n<u>under</u> $x^2$")
        XCTAssertEqual(counts.words, 6, "Heading, Bold, item, Two, words, under — markup and the equation left out")
        XCTAssertGreaterThan(counts.characters, 25)
    }

    func testTrashAndRestore() throws {
        let (model, physics, _) = library()
        model.mutate { $0.activities.append(ActivityEntry(classID: physics.id, title: "Fictional note", body: "Searchable fictional words")) }
        let entry = try XCTUnwrap(model.state.activities.first)
        let revisions = model.state.activityRevisions.count
        model.trashNote(entry.id)
        XCTAssertTrue(model.isTrashed(entry.id))
        XCTAssertTrue(model.state.activities.contains { $0.id == entry.id }, "Soft delete: the note and its revisions stay")
        XCTAssertEqual(model.state.activityRevisions.count, revisions, "No new revision")
        XCTAssertEqual(model.notesInClass(physics.id).count, 0)
        XCTAssertEqual(model.trashedNotes(in: physics.id).map(\.id), [entry.id])
        let page = try RetrievalService(repository: model.repository!).search(ContextQuery(classIDs: [physics.id], text: "Searchable"))
        XCTAssertTrue(page.results.isEmpty, "Not searched while in Trash")
        model.restoreNote(entry.id)
        XCTAssertFalse(model.isTrashed(entry.id))
        XCTAssertEqual(model.notesInClass(physics.id).map(\.id), [entry.id])
    }

    func testDuplicateAndMoveToAnotherClass() throws {
        let (model, physics, poetry) = library()
        model.mutate { $0.activities.append(ActivityEntry(classID: physics.id, title: "Plain note", body: "No sources")) }
        let plain = try XCTUnwrap(model.state.activities.first)
        let copy = try XCTUnwrap(model.duplicateNote(plain.id))
        XCTAssertEqual(model.state.activities.first { $0.id == copy }?.title, "Plain note (copy)")
        let movedID = try model.moveNote(plain.id, to: poetry.id)
        XCTAssertEqual(model.state.activities.first { $0.id == movedID }?.classID, poetry.id)
        XCTAssertEqual(model.state.activities.first { $0.id == movedID }?.body, "No sources")
        XCTAssertTrue(model.isTrashed(plain.id), "The original goes to Trash with its history")
        // A note with citations is refused: citations belong to their class.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID())-handout.txt")
        try Data("Fictional handout text.".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let repository = try XCTUnwrap(model.repository)
        model.performSave { _ = try MaterialService(repository: repository).importMaterial(from: file, classID: physics.id) }
        let citation = try XCTUnwrap(NoteSourceCatalog.items(in: model, classID: physics.id, query: "").first?.citation)
        model.mutate { $0.activities.append(ActivityEntry(classID: physics.id, title: "Cited", body: "x", citations: [citation])) }
        let cited = try XCTUnwrap(model.state.activities.first { $0.title == "Cited" })
        XCTAssertThrowsError(try model.moveNote(cited.id, to: poetry.id)) { error in
            XCTAssertTrue(error.localizedDescription.contains("citations"), error.localizedDescription)
        }
        XCTAssertEqual(model.state.activities.first { $0.id == cited.id }?.classID, physics.id)
    }

    func testAnEmptyParagraphIsOneBodyLine() {
        let view = NoteTextView.make(readOnly: false)
        view.textContainer?.size = NSSize(width: 500, height: CGFloat.greatestFiniteMagnitude)
        view.load("Short.\n\nNext.")
        let layout = view.noteLayout
        layout.ensureLayout(for: view.textContainer!)
        let paragraph = layout.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil)
        let blank = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: 7), effectiveRange: nil)
        let font = view.styler.bodyFont
        let bodyLine = layout.defaultLineHeight(for: font)
        XCTAssertEqual(blank.height, bodyLine + font.pointSize * 0.22, accuracy: 0.6, "Line height plus line spacing, no paragraph spacing")
        XCTAssertLessThan(blank.height, paragraph.height, "Not taller than a line of text")
    }

    func testFindAndReplace() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        windows.append(window)
        let scroll = NSScrollView(frame: window.contentView!.bounds)
        let view = NoteTextView.make(readOnly: false)
        scroll.documentView = view
        window.contentView!.addSubview(scroll)
        view.load("Fictional velocity and fictional mass.")
        window.makeFirstResponder(view)
        XCTAssertTrue(view.usesFindBar)
        view.findAction(.showFindInterface)
        XCTAssertTrue(scroll.isFindBarVisible, "⌘F shows the find bar")
        view.findAction(.showReplaceInterface)
        XCTAssertTrue(scroll.isFindBarVisible, "⌥⌘F shows it with replace")
        let item = NSMenuItem(); item.tag = NSTextFinder.Action.showReplaceInterface.rawValue
        XCTAssertTrue(view.validateUserInterfaceItem(item))
    }

    static let newSyntax = """
    [TOC]

    # Fictional Waves
    Some <span data-color="red">red</span>, <span data-bg="yellow">marked</span>, <u>underlined</u> and ==highlighted== text.

    > [!TOGGLE]- ## Worked example
    > Inside the toggle heading.

    #### Small heading

    ```python
    def speed(d, t):  # metres per second
        return d / t
    ```

    | Wave | Speed |
    | :--- | ----: |
    | Sound | 343 |
    """

    func testTheNewSyntaxRoundTripsByteForByte() throws {
        let (model, physics, _) = library()
        let document = model.notes.newNote(classID: physics.id)
        document.title = "🌊 Fictional waves"
        document.body = Self.newSyntax
        guard case .saved(let id) = model.notes.commit(document) else { return XCTFail("Not saved") }
        let reopened = WorkspaceModel(arguments: ["--profile-root", model.rootURL.path])
        let entry = try XCTUnwrap(reopened.state.activities.first { $0.id == id })
        XCTAssertEqual(Data(entry.body.utf8), Data(Self.newSyntax.utf8))
        XCTAssertEqual(entry.title, "🌊 Fictional waves")
        let view = NoteTextView.make(readOnly: false)
        view.load(entry.body)
        view.restyle(force: true)
        XCTAssertEqual(view.string, Self.newSyntax, "Styling never rewrites the text")
        XCTAssertEqual(NoteTOCEntry.entries(in: entry.body).map(\.title), ["Fictional Waves", "Worked example", "Small heading"])
        XCTAssertEqual(NoteTOCEntry.entries(in: entry.body).map(\.level), [1, 2, 4])
        XCTAssertEqual(NoteBlocks.lines(in: entry.body).first?.kind, .toc)
        // Read views degrade readably: plain text keeps the words.
        XCTAssertTrue(NoteInline.plainText("Some <span data-color=\"red\">red</span> text").contains("Some red text"))
    }

    func testCodeLanguagesAndHighlighting() {
        XCTAssertEqual(NoteCodeHighlighter.language("py"), "python")
        XCTAssertEqual(NoteCodeHighlighter.language("TS"), "typescript")
        XCTAssertEqual(NoteCodeHighlighter.language("zsh"), "bash")
        XCTAssertEqual(NoteCodeHighlighter.languages.count, 12)
        let tokens = NoteCodeHighlighter.highlight("def f(x):  # note\n    return \"text\" + 2", language: "python").map(\.1)
        XCTAssertTrue(tokens.contains(.keyword) && tokens.contains(.comment) && tokens.contains(.string) && tokens.contains(.number))
        XCTAssertEqual(NoteCodeHighlighter.highlight("SELECT name FROM t -- all", language: "sql").first?.1, .keyword)
        XCTAssertTrue(NoteCodeHighlighter.highlight("\\frac{a}{b}", language: "latex").contains { $0.1 == .keyword })
    }
}
