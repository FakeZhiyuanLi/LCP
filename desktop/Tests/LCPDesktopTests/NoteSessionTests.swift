import AppKit
import PDFKit
import XCTest
import LCPContextCore
import LCPContextServices
@testable import LCPDesktop

/// Build 128: notes as pages — byte-exact Markdown, autosave without flooding the history,
/// draft recovery, conflicts, citations as mentions, PDF export and math in chat. Fictional data only.
@MainActor
final class NoteSessionTests: XCTestCase {
    private var roots: [URL] = []
    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }

    static let body = """
    # Fictional Kinematics
    The roots are $x = \\frac{-b \\pm \\sqrt{b^2-4ac}}{2a}$, costing $5 and $10 to print.

    - [ ] Read the fictional handout
    - [x] Solve problem 3
      - Nested detail

    > [!TIP] Remember
    > Units matter.

    > [!TOGGLE]- Worked example
    > $$\\int_0^1 x^2\\,dx = \\tfrac{1}{3}$$

    | Quantity | Unit |
    | --- | --- |
    | Speed | m/s |

    ```swift
    let v = 3 // $not math$
    ```

    $$
    \\begin{aligned} f(x) &= (x+1)^2 \\\\ &= x^2 + 2x + 1 \\end{aligned}
    $$
    Trailing spaces stay.   \n
    """

    private func library() throws -> (WorkspaceModel, ClassEnrollment, ClassEnrollment, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-notes-\(UUID())")
        roots.append(root)
        let path = root.appendingPathComponent("Library")
        let model = WorkspaceModel(arguments: ["--profile-root", path.path])
        model.canvasSyncInterval = .manual
        let term = AcademicTerm(name: "Fictional Fall", timeZoneID: "America/Los_Angeles")
        let physics = ClassEnrollment(termID: term.id, courseCode: "FICT 101", title: "Fictional Physics")
        let poetry = ClassEnrollment(termID: term.id, courseCode: "FICT 202", title: "Fictional Poetry")
        model.mutate { $0.terms = [term]; $0.classes = [physics, poetry] }
        XCTAssertNil(model.errorMessage)
        return (model, physics, poetry, path)
    }

    private func importMaterial(_ model: WorkspaceModel, _ classID: UUID, _ name: String, _ text: String) throws -> SourceMaterial {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID())-\(name)")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(text.utf8).write(to: file)
        let repository = try XCTUnwrap(model.repository)
        var material: SourceMaterial?
        model.performSave { material = try MaterialService(repository: repository).importMaterial(from: file, classID: classID) }
        return try XCTUnwrap(material)
    }

    private func revisions(_ model: WorkspaceModel) -> Int { model.state.activityRevisions.count }

    // MARK: Format

    func testTheBodyRoundTripsByteForByte() throws {
        let (model, physics, _, path) = try library()
        let document = model.notes.newNote(classID: physics.id)
        document.title = "Fictional formulas"
        document.body = Self.body
        guard case .saved(let id) = model.notes.commit(document) else { return XCTFail("Not saved") }
        let reopened = WorkspaceModel(arguments: ["--profile-root", path.path])
        let entry = try XCTUnwrap(reopened.state.activities.first { $0.id == id })
        XCTAssertEqual(Data(entry.body.utf8), Data(Self.body.utf8))
        XCTAssertEqual(reopened.state.activityRevisions.first { $0.activityID == id }?.body, Self.body)
        // The editor holds exactly the Markdown, with or without the caret in it.
        let view = NoteTextView.make(readOnly: false)
        view.load(entry.body)
        XCTAssertEqual(view.string, Self.body)
        view.setSelectedRange(NSRange(location: 40, length: 0))
        view.restyle(force: true)
        XCTAssertEqual(view.string, Self.body)
        XCTAssertEqual(NoteTextView.make(readOnly: true).string, "")
    }

    func testOpeningAndLeavingAnUneditedNoteChangesNothing() throws {
        let (model, physics, _, _) = try library()
        let entry = ActivityEntry(classID: physics.id, title: "Fictional note", body: Self.body)
        model.mutate { $0.activities.append(entry) }
        let before = model.state
        let document = model.notes.open(try XCTUnwrap(model.state.activities.first))
        XCTAssertFalse(document.isDirty)
        XCTAssertEqual(model.notes.commit(document), .unchanged)
        model.notes.leave(classID: physics.id)
        model.notes.commitAll()
        XCTAssertEqual(model.state, before, "No revision, no change")
        XCTAssertFalse(FileManager.default.fileExists(atPath: model.notes.store!.url(for: document.id).path), "No draft either")
    }

    // MARK: Autosave

    func testEditsGoToADraftAndCommitOnceOnLeaveIdleAndSave() throws {
        let (model, physics, _, _) = try library()
        let start = revisions(model)
        let document = model.notes.newNote(classID: physics.id)
        XCTAssertNotNil(document.focusTitle, "New Note focuses the title")
        for character in "Velocity is the rate of change." { document.body.append(character) }
        model.notes.flushDraft(document)
        XCTAssertEqual(revisions(model), start, "No revision per keystroke")
        let draft = try XCTUnwrap(model.notes.store?.all().first)
        XCTAssertEqual(draft.body, "Velocity is the rate of change.")
        // Leaving the note commits one revision and clears the draft.
        model.notes.leave(classID: physics.id)
        XCTAssertEqual(revisions(model), start + 1)
        XCTAssertEqual(model.state.activities.first?.title, "Untitled")
        XCTAssertTrue(model.notes.store!.all().isEmpty)
        // Idle: no revision before the interval, one after.
        document.body += " More."
        model.notes.saveIdleNotes(now: document.lastEdit.addingTimeInterval(5))
        XCTAssertEqual(revisions(model), start + 1)
        model.notes.saveIdleNotes(now: document.lastEdit.addingTimeInterval(31))
        XCTAssertEqual(revisions(model), start + 2)
        // ⌘S, then ⌘S with nothing new.
        document.title = "Fictional velocity"
        XCTAssertEqual(model.notes.commit(document), .saved(document.noteID!))
        XCTAssertEqual(model.notes.commit(document), .unchanged)
        XCTAssertEqual(revisions(model), start + 3)
        XCTAssertEqual(model.state.activities.count, 1)
    }

    func testAnUncommittedDraftIsRecoveredOnLaunch() throws {
        let (model, physics, _, path) = try library()
        let document = model.notes.newNote(classID: physics.id)
        document.title = "Fictional lab plan"
        document.body = "- [ ] Measure the fictional pendulum"
        model.notes.flushDraft(document)
        // A new launch on the same library (the first never saved).
        let relaunched = WorkspaceModel(arguments: ["--profile-root", path.path])
        XCTAssertEqual(relaunched.notice?.hasPrefix("Recovered 1 unsaved note"), true)
        XCTAssertTrue(relaunched.state.activities.isEmpty)
        let recovered = try XCTUnwrap(relaunched.notes.document(for: physics.id))
        XCTAssertEqual(recovered.title, "Fictional lab plan")
        XCTAssertEqual(recovered.body, "- [ ] Measure the fictional pendulum")
        relaunched.notes.leave(classID: physics.id)
        XCTAssertEqual(relaunched.state.activities.map(\.title), ["Fictional lab plan"])
    }

    func testAChangeUnderneathIsAConflictAndNothingIsOverwritten() throws {
        let (model, physics, _, _) = try library()
        model.mutate { $0.activities.append(ActivityEntry(classID: physics.id, title: "Shared note", body: "Original text.")) }
        let document = model.notes.open(try XCTUnwrap(model.state.activities.first))
        document.body = "My edit."
        // An accepted proposal (or another window) saves a new revision meanwhile.
        model.mutate { $0.activities[0].body = "Their edit." }
        XCTAssertEqual(model.notes.commit(document), .conflict)
        XCTAssertTrue(document.conflict)
        XCTAssertEqual(model.state.activities.first?.body, "Their edit.", "Not overwritten")
        // Keep Mine: a new note with my text; theirs stays.
        model.notes.keepMineAsNewNote(document)
        XCTAssertEqual(Set(model.state.activities.map(\.body)), ["Their edit.", "My edit."])
        XCTAssertTrue(model.state.activities.contains { $0.title == "Shared note (my version)" })
    }

    func testReloadTheirsDiscardsTheDraft() throws {
        let (model, physics, _, _) = try library()
        model.mutate { $0.activities.append(ActivityEntry(classID: physics.id, title: "Shared note", body: "Original text.")) }
        let document = model.notes.open(try XCTUnwrap(model.state.activities.first))
        document.body = "My edit."
        model.notes.flushDraft(document)
        model.mutate { $0.activities[0].body = "Their edit." }
        XCTAssertEqual(model.notes.commit(document), .conflict)
        model.notes.reloadTheirs(document)
        XCTAssertEqual(document.body, "Their edit.")
        XCTAssertFalse(document.isDirty)
        XCTAssertTrue(model.notes.store!.all().isEmpty)
        XCTAssertEqual(model.state.activities.count, 1)
    }

    // MARK: Citations

    func testCitationsAreExactlyTheMentionsAndForeignSourcesAreRefused() throws {
        let (model, physics, poetry, _) = try library()
        let handout = try importMaterial(model, physics.id, "kinematics.txt", "Fictional notes on velocity and acceleration.")
        _ = try importMaterial(model, poetry.id, "sonnets.txt", "Fictional sonnet notes.")
        let items = NoteSourceCatalog.items(in: model, classID: physics.id, query: "")
        XCTAssertEqual(items.map(\.title), [handout.title], "Only this class's sources")
        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(item.citation.revisionID, handout.currentRevisionID, "Pinned to the exact revision")
        let document = model.notes.newNote(classID: physics.id)
        document.title = "Cited note"
        document.body = "See \(NoteCitations.link(for: item.citation, label: item.title)) for the definition."
        XCTAssertEqual(model.notes.commit(document), .saved(document.noteID!))
        XCTAssertEqual(model.state.activities.first?.citations, [item.citation])
        // Removing the mention removes the citation on the next save.
        document.body = "No sources now."
        _ = model.notes.commit(document)
        XCTAssertEqual(model.state.activities.first?.citations, [])
        // A source from another class is refused.
        let foreign = try XCTUnwrap(NoteSourceCatalog.items(in: model, classID: poetry.id, query: "").first)
        XCTAssertThrowsError(try NoteSourceCatalog.validate(foreign.citation, classID: physics.id, in: model))
        document.body = "Sneaky \(NoteCitations.link(for: foreign.citation))"
        guard case .failed(let message) = document.commit(in: model) else { return XCTFail("Should be refused") }
        XCTAssertTrue(message.contains("another class"))
        XCTAssertEqual(model.state.activities.first?.body, "No sources now.")
    }

    /// A note saved before mentions (here a plan saved with "Save to Each Class's Notes") keeps its
    /// sources attached: the body is never rewritten, they are carried forward, and Remove works.
    func testOlderCitationsStayAttachedWithoutChangingTheText() throws {
        let (model, physics, _, _) = try library()
        _ = try importMaterial(model, physics.id, "kinematics.txt", "Fictional notes on velocity.")
        _ = try importMaterial(model, physics.id, "forces.txt", "Fictional notes on forces.")
        let citations = NoteSourceCatalog.items(in: model, classID: physics.id, query: "").map(\.citation)
        XCTAssertEqual(citations.count, 2)
        // What WorkspaceModel.saveReviewedPlan writes for each class.
        let planBody = "Request\nPlan my fictional week.\n\nGenerated plan\n1. Review velocity.\n2. Practise forces."
        model.mutate { $0.activities.append(ActivityEntry(classID: physics.id, kind: "agent_plan", title: "Agent plan · FICT 101",
                                                           body: planBody, citations: citations, agentIdentity: "LCP study planner",
                                                           inputContextManifest: citations)) }
        let document = model.notes.open(try XCTUnwrap(model.state.activities.first))
        XCTAssertEqual(document.attached, citations)
        XCTAssertEqual(document.citations, citations)
        XCTAssertEqual(model.notes.commit(document), .unchanged, "Opening it changes nothing")
        // An edit keeps the sources and changes only what was typed.
        document.body += "\n3. Rest."
        guard case .saved = model.notes.commit(document) else { return XCTFail("Not saved") }
        var saved = try XCTUnwrap(model.state.activities.first)
        XCTAssertEqual(saved.body, planBody + "\n3. Rest.", "The text is exactly what was typed")
        XCTAssertEqual(saved.citations, citations, "Carried forward")
        XCTAssertEqual(saved.version, 2)
        XCTAssertEqual(saved.kind, "agent_plan")
        XCTAssertEqual(saved.agentIdentity, "LCP study planner")
        XCTAssertEqual(saved.inputContextManifest, citations)
        XCTAssertEqual(model.state.activityRevisions.first { $0.id == saved.revisionID }?.citations, citations)
        // A mention joins them; Remove drops one attached source on the next save.
        let first = try XCTUnwrap(NoteSourceCatalog.items(in: model, classID: physics.id, query: "").first)
        var mentionCitation = first.citation
        mentionCitation.id = UUID()
        document.body += "\nSee " + NoteCitations.link(for: mentionCitation, label: "the handout") + "."
        document.removeAttached(citations[1].id)
        XCTAssertTrue(document.isDirty)
        _ = model.notes.commit(document)
        saved = try XCTUnwrap(model.state.activities.first)
        XCTAssertEqual(saved.citations, [mentionCitation, citations[0]], "Mentions, then the still-attached sources")
        XCTAssertFalse(saved.body.contains("Sources:"))
        // Removed stays removed in later revisions.
        document.body += " Done."
        _ = model.notes.commit(document)
        XCTAssertEqual(model.state.activities.first?.citations, [mentionCitation, citations[0]])
        XCTAssertEqual(document.attached, [citations[0]])
    }

    // MARK: PDF

    func testThePDFHasTheTextAndNoLinksOrPaths() throws {
        let (model, physics, _, _) = try library()
        let exam = try importMaterial(model, physics.id, "exam.txt", "Fictional exam 1 study guide.")
        let item = try XCTUnwrap(NoteSourceCatalog.items(in: model, classID: physics.id, query: "").first)
        let document = model.notes.newNote(classID: physics.id)
        document.title = "Fictional exam review"
        document.body = "Review \(NoteCitations.link(for: item.citation, label: "Exam 1")).\n\n" + Self.body
        let data = NotePDF.data(for: document, in: model)
        let pdf = try XCTUnwrap(PDFDocument(data: data))
        XCTAssertEqual(pdf.pageCount, 1)
        let text = try XCTUnwrap(pdf.string)
        XCTAssertTrue(text.contains("Fictional exam review"))
        XCTAssertTrue(text.contains("Exam 1 · \(exam.title)"), text)
        XCTAssertTrue(text.contains("Read the fictional handout"))
        XCTAssertTrue(text.contains("Speed"))
        XCTAssertFalse(text.contains("lcp://"))
        XCTAssertFalse(text.contains("/Users/") || text.contains(model.rootURL.path) || text.contains("/private/"))
        // A long note paginates.
        document.body = (1...160).map { "- Fictional step \($0)" }.joined(separator: "\n")
        let long = try XCTUnwrap(PDFDocument(data: NotePDF.data(for: document, in: model)))
        XCTAssertGreaterThanOrEqual(long.pageCount, 3)
        XCTAssertEqual(NotePDF.paperSize(for: Locale(identifier: "en_US")), NSSize(width: 612, height: 792))
        XCTAssertEqual(NotePDF.paperSize(for: Locale(identifier: "en_GB")).width, 595.28, accuracy: 0.01)
    }

    // MARK: Chat and plans

    func testTheReadRendererWaitsForAClosedSpanWhileStreaming() {
        XCTAssertNil(AgentOutputMath.segments("The answer is $x^2 + "), "An open span keeps the standard renderer")
        XCTAssertNil(AgentOutputMath.segments("It costs $5 and $10."))
        XCTAssertEqual(AgentOutputMath.segments("The answer is $x^2$."), [.markdown("The answer is $x^2$.")])
        let visual = "Intro $a$\n```lcp-visual\n{}\n```\nAfter"
        XCTAssertEqual(AgentOutputMath.segments(visual), [.markdown("Intro $a$\n"), .visual("```lcp-visual\n{}\n```"), .markdown("\nAfter")])
    }

    // MARK: Editor

    func testEditsAreUndoableAndCheckboxesHaveLabels() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NoteTextView.make(readOnly: false)
        view.frame = window.contentView!.bounds
        window.contentView!.addSubview(view)
        view.load("- [ ] Fictional task\n- Second")
        window.makeFirstResponder(view)
        view.setSelectedRange(NSRange(location: 20, length: 0))
        view.insertNewline(nil)
        XCTAssertEqual(view.string, "- [ ] Fictional task\n- [ ] \n- Second")
        view.undoManager?.undo()
        XCTAssertEqual(view.string, "- [ ] Fictional task\n- Second")
        XCTAssertEqual(NoteEditorAccessibility.checkbox(label: "Fictional task", checked: false), "To-do, not done: Fictional task")
        XCTAssertEqual(NoteEditorAccessibility.toggle(title: "Worked example", open: true), "Toggle, expanded: Worked example")
        // Away from the caret the checkbox is drawn and exposed to VoiceOver.
        window.makeFirstResponder(nil)
        view.restyle(force: true)
        let labels = (view.accessibilityChildren() ?? []).compactMap { ($0 as? NSAccessibilityElement)?.accessibilityLabel() }
        XCTAssertTrue(labels.contains("To-do, not done: Fictional task"), "\(labels)")
    }
}
