import AppKit
import XCTest
import LCPContextCore
import LCPContextServices
@testable import LCPDesktop

/// A scripted provider: answers by action, fails, or holds the stream open (for Stop and Esc).
final class FakeNoteAIProvider: URLProtocol, @unchecked Sendable {
    enum Mode { case answer, fail, hold }
    nonisolated(unsafe) static var mode = Mode.answer
    nonisolated(unsafe) static var prompts: [String] = []
    nonisolated(unsafe) static var held: [FakeNoteAIProvider] = []

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "fake-notes-ai.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    static func answer(for prompt: String) -> [String] {
        if prompt.contains("Make flashcards") { return ["Q: What is a heap?\nA: A complete binary tree.\n\n", "Q: Cost of insert?\nA: $O(\\log n)$"] }
        if prompt.contains("Write a short quiz") { return ["Q: Root of a min-heap?\nA: The smallest key.\n\nQ: Height?\nA: $\\log_2 n$"] }
        if prompt.contains("mathematical expression in LaTeX") { return ["The area is $\\pi r^2$ and ", "$a^2 + b^2 = c^2$."] }
        if prompt.contains("structured study notes") {
            let stamp = prompt.components(separatedBy: "\n").first { $0.hasPrefix("[") }.map { String($0.prefix { $0 != " " }) } ?? "[0:00]"
            return ["## Heaps\n- **Heap**: a complete tree \(stamp)\n", "- Insert is $O(\\log n)$ \(stamp)"]
        }
        if prompt.contains("Proofread") { return ["The heap is a tree."] }
        return ["A heap keeps the smallest key at the root. ", "| Op | Cost |\n| --- | --- |\n| insert | $O(\\log n)$ |"]
    }

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open(); var buffer = [UInt8](repeating: 0, count: 65_536)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; body.append(buffer, count: n) }
            stream.close()
        }
        let prompt = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["input"] as? String ?? ""
        Self.prompts.append(prompt)
        if Self.mode == .fail {
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: "HTTP/1.1", headerFields: [:])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("{\"error\":{\"message\":\"Fictional outage\"}}".utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!,
                            cacheStoragePolicy: .notAllowed)
        let parts = Self.answer(for: prompt)
        send(parts[0])
        if Self.mode == .hold { Self.held.append(self); return }
        for part in parts.dropFirst() { send(part) }
        client?.urlProtocol(self, didLoad: Data("data: {\"type\":\"response.completed\",\"response\":{\"usage\":{\"total_tokens\":12}}}\n\n".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    func send(_ delta: String) {
        let data = try! JSONEncoder().encode(["type": "response.output_text.delta", "delta": delta])
        client?.urlProtocol(self, didLoad: Data("data: \(String(decoding: data, as: UTF8.self))\n\n".utf8))
    }
    override func stopLoading() {}
}

/// Build 132: AI in the note editor with the fake provider. Fictional notes and lectures only.
@MainActor
final class NoteAIEditorTests: XCTestCase {
    private var windows: [NSWindow] = []
    private var roots: [URL] = []
    override func setUp() { super.setUp(); FakeNoteAIProvider.mode = .answer; FakeNoteAIProvider.prompts = []; FakeNoteAIProvider.held = [] }
    override func tearDown() {
        windows.forEach { $0.close() }; windows = []
        roots.forEach { try? FileManager.default.removeItem(at: $0) }; roots = []
        super.tearDown()
    }

    static let profile = AgentProviderProfile(name: "Fictional AI", baseURL: "https://fake-notes-ai.invalid/v1", model: "fixture-1")

    static func providers() -> AgentProviders {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeNoteAIProvider.self]
        return AgentProviders(profiles: { _ in [profile] }, apiKey: { _, _ in "fictional-key" }, http: UniversityHTTP(configuration: configuration))
    }

    private struct Fixture {
        let model: WorkspaceModel
        let repository: ContextRepository
        let course: ClassEnrollment
        let view: NoteTextView
        let document: NoteDocument
        let environment: NoteAIEnvironment
    }

    private func fixture(_ text: String) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-note-ai-\(UUID())")
        roots.append(root)
        let model = WorkspaceModel(arguments: ["--profile-root", root.path], agentProviders: Self.providers())
        let repository = try XCTUnwrap(model.repository)
        let course = ClassEnrollment(courseCode: "CS 201", title: "Fictional Data Structures")
        try repository.update { $0.classes.append(course) }
        model.refresh()
        let document = NoteDocument(classID: course.id)
        document.title = "Fictional Heaps"
        document.body = text
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        windows.append(window)
        let view = NoteTextView.make(readOnly: false)
        view.frame = window.contentView!.bounds
        window.contentView!.addSubview(view)
        let environment = model.noteAI(for: document)
        view.aiEnvironment = environment
        view.onEdit = { [weak document] in document?.body = $0 }
        view.load(text)
        window.makeFirstResponder(view)
        return Fixture(model: model, repository: repository, course: course, view: view, document: document, environment: environment)
    }

    private func settle() { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }

    /// Waits for the session to reach a phase.
    private func wait(_ session: NoteAISession, until phase: (NoteAIBlockModel.Phase) -> Bool, timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        while !phase(session.model.phase), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertTrue(phase(session.model.phase), "Phase: \(session.model.phase)")
    }

    private func open(_ f: Fixture, _ action: NoteAIAction, selection: NSRange? = nil) -> NoteAISession {
        let session = f.view.openAI(action, selection: selection)!
        let deadline = Date().addingTimeInterval(2)
        while session.model.profiles.isEmpty, Date() < deadline { settle() }
        return session
    }

    // MARK: Pending block

    func testAnAnswerStreamsIntoThePendingBlockThenInsertsBelow() throws {
        let text = "# Fictional Heaps\nA heap is a tree.\n\nLast paragraph."
        let f = try fixture(text)
        f.view.setSelectedRange(NSRange(location: 20, length: 0))
        let session = open(f, .ask(""))
        XCTAssertNotNil(session.hosting.superview, "The prompt shows at the block")
        XCTAssertFalse(session.model.includeClassContext, "Class context is off by default")
        session.model.prompt = "Explain heaps with a table"
        session.refreshDisclosure()
        XCTAssertEqual(session.model.disclosure.map(\.title), ["Your request", "This note", "Not sent"], "Exactly what is sent")
        XCTAssertGreaterThan(f.view.noteLayout.presentation.extraBelow?.height ?? 0, 40, "Room is reserved under the block; nothing is covered")
        session.send()
        wait(session) { $0 == .done }
        XCTAssertEqual(FakeNoteAIProvider.prompts.count, 1)
        XCTAssertEqual(FakeNoteAIProvider.prompts.first, session.sent.first?.prompt)
        XCTAssertTrue(session.model.text.contains("| insert | $O(\\log n)$ |"), "Tables and LaTeX arrive as note Markdown")
        XCTAssertEqual(f.view.string, text, "Nothing in the note before Insert")
        XCTAssertEqual(f.document.body, text)
        XCTAssertTrue(f.repository.state.activities.isEmpty, "Nothing saved")
        session.insert(replacing: false)
        settle()
        XCTAssertNil(f.view.aiSession)
        XCTAssertTrue(f.view.string.hasPrefix("# Fictional Heaps\nA heap is a tree.\n\nA heap keeps the smallest key"), f.view.string)
        XCTAssertTrue(f.view.string.hasSuffix("\n\nLast paragraph."))
        XCTAssertEqual(f.document.body, f.view.string, "The insert reaches the note's autosave path")
        f.view.undoManager?.undo()
        XCTAssertEqual(f.view.string, text, "One undoable edit")
    }

    func testReplaceSelectionTryAgainAndDiscard() throws {
        let text = "Intro.\n\nthe heap are a tree.\n\nEnd."
        let f = try fixture(text)
        let selection = (text as NSString).range(of: "the heap are a tree.")
        let session = open(f, .proofread, selection: selection)
        XCTAssertEqual(session.model.disclosure.map(\.title), ["Instruction", "Selected text", "Note title", "Not sent"])
        session.send()
        wait(session) { $0 == .done }
        XCTAssertTrue(session.model.hasSelection)
        // Try again sends the same request again.
        session.model.retry()
        wait(session) { $0 == .done }
        XCTAssertEqual(FakeNoteAIProvider.prompts.count, 2)
        XCTAssertEqual(FakeNoteAIProvider.prompts[0], FakeNoteAIProvider.prompts[1])
        session.insert(replacing: true)
        XCTAssertEqual(f.view.string, "Intro.\n\nThe heap is a tree.\n\nEnd.")
        // Discard leaves the note as it is.
        let again = open(f, .summarize, selection: (f.view.string as NSString).range(of: "The heap is a tree."))
        again.send()
        wait(again) { $0 == .done }
        let before = f.view.string
        again.model.discard()
        XCTAssertNil(f.view.aiSession)
        XCTAssertEqual(f.view.string, before)
        XCTAssertNil(f.view.noteLayout.presentation.extraBelow, "The reserved room goes with it")
    }

    func testNothingIsSavedBeforeInsertAndProvenanceIsRecorded() throws {
        let f = try fixture("A heap is a tree.")
        guard case .saved = f.document.commit(in: f.model) else { return XCTFail("Not saved") }
        let firstRevision = try XCTUnwrap(f.repository.state.activityRevisions.last)
        XCTAssertNil(firstRevision.aiAssists)
        let session = open(f, .explain, selection: NSRange(location: 0, length: 17))
        session.send()
        wait(session) { $0 == .done }
        XCTAssertFalse(f.document.isDirty, "An answer waiting for review isn't a change")
        let revisions = f.repository.state.activityRevisions.count
        session.insert(replacing: false)
        XCTAssertTrue(f.document.isDirty)
        XCTAssertEqual(f.repository.state.activityRevisions.count, revisions, "Autosave decides when to save")
        XCTAssertEqual(f.document.draft.aiAssists?.count, 1, "Kept with the draft until saved")
        guard case .saved = f.document.commit(in: f.model) else { return XCTFail("Not saved") }
        let revision = try XCTUnwrap(f.repository.state.activityRevisions.last)
        let assist = try XCTUnwrap(revision.aiAssists?.first)
        XCTAssertEqual(assist.action, "explain")
        XCTAssertEqual(assist.provider, "Fictional AI")
        XCTAssertEqual(assist.model, "fixture-1")
        XCTAssertGreaterThan(assist.characters, 20)
        let entry = try XCTUnwrap(f.repository.state.activities.first)
        XCTAssertEqual(entry.kind, "note", "Still a student note")
        XCTAssertNil(entry.agentIdentity)
        // The next ordinary save records no AI.
        f.document.body += "\n\nMy own line."
        guard case .saved = f.document.commit(in: f.model) else { return XCTFail() }
        XCTAssertNil(f.repository.state.activityRevisions.last?.aiAssists)
        XCTAssertEqual(NoteAIProvenance.summary([assist]), "Includes AI-written text (Explain) from Fictional AI")
    }

    // MARK: Selection actions

    func testSelectionActionsBuildTheirRequestsAndHandleAnswers() throws {
        let text = "Area of a circle: pi r squared. Pythagoras: a squared plus b squared equals c squared."
        let f = try fixture(text)
        let all = NSRange(location: 0, length: (text as NSString).length)
        func run(_ action: NoteAIAction) -> NoteAISession {
            let session = open(f, action, selection: all)
            session.send()
            wait(session) { $0 == .done }
            return session
        }
        for action in NoteAIAction.selectionActions + [.translate("Spanish")] {
            let session = run(action)
            let prompt = try XCTUnwrap(FakeNoteAIProvider.prompts.last)
            XCTAssertTrue(prompt.contains("<selection>\n\(text)\n</selection>"), "\(action)")
            XCTAssertEqual(prompt.contains("<note>\n"), action.sendsNote, "\(action)")
            if action == .latex {
                XCTAssertEqual(session.model.text, "The area is $\\pi r^2$ and $a^2 + b^2 = c^2$.")
                session.insert(replacing: true)
                XCTAssertEqual(f.view.string, "The area is $\\pi r^2$ and $a^2 + b^2 = c^2$.", "Convert to LaTeX replaces the selection")
                f.view.undoManager?.undo()
                XCTAssertEqual(f.view.string, text)
            } else if action == .flashcards {
                XCTAssertEqual(session.model.text, "> [!TOGGLE]- What is a heap?\n> A complete binary tree.\n\n> [!TOGGLE]- Cost of insert?\n> $O(\\log n)$")
                session.insert(replacing: false)
                XCTAssertEqual(NoteBlockEditing.blocks(in: f.view.string).filter { $0.kind == .toggle }.count, 2, "Flashcards are toggles")
                f.view.undoManager?.undo()
            } else if action == .quiz {
                XCTAssertTrue(session.model.text.hasPrefix("**1.** Root of a min-heap?\n> [!TOGGLE]- Answer\n> The smallest key."))
                session.model.discard()
            } else {
                session.model.discard()
            }
            settle()
        }
        XCTAssertEqual(f.view.string, text)
    }

    // MARK: Errors

    func testErrorStopAndEscLeaveTheNoteUnchanged() throws {
        let text = "A heap is a tree."
        let f = try fixture(text)
        FakeNoteAIProvider.mode = .fail
        let failing = open(f, .explain, selection: NSRange(location: 0, length: 6))
        failing.send()
        wait(failing) { if case .failed = $0 { return true }; return false }
        XCTAssertNotNil(failing.model.errorDetails, "Copy Error Details, as in Chat")
        XCTAssertEqual(f.view.string, text)
        failing.model.discard()
        // Stop while streaming.
        FakeNoteAIProvider.mode = .hold
        let held = open(f, .summarize, selection: NSRange(location: 0, length: 6))
        held.send()
        wait(held) { $0 == .streaming }
        XCTAssertFalse(held.model.text.isEmpty, "The first part is shown while streaming")
        held.model.stop()
        XCTAssertEqual(held.model.phase, .stopped)
        XCTAssertEqual(f.view.string, text)
        held.model.discard()
        // Esc: stops a running request, then closes the block.
        let escaped = open(f, .summarize, selection: NSRange(location: 0, length: 6))
        escaped.send()
        wait(escaped) { $0 == .streaming }
        f.view.cancelOperation(nil)
        XCTAssertEqual(escaped.model.phase, .stopped)
        f.view.cancelOperation(nil)
        XCTAssertNil(f.view.aiSession)
        XCTAssertEqual(f.view.string, text)
        XCTAssertTrue(f.repository.state.activities.isEmpty)
    }

    // MARK: Lecture notes

    func testLectureNotesAreChunkedCitedAndSaved() throws {
        let f = try fixture("Lecture notes below.")
        // A long fictional transcript in this class.
        let cues = (0..<700).map { TranscriptCue(start: Double($0) * 5, end: Double($0) * 5 + 4, text: "Fictional sentence \($0) about heaps, sift-up and priority queues.") }
        var recording = LectureRecording(classID: f.course.id, filename: "CS201_lecture.caf", sizeBytes: 10, sha256: String(repeating: "a", count: 64),
                                         capturedAt: Date(), acceptedJobID: "job", status: LectureStatusFacts(transcriptAvailable: "available"))
        let raw: [String: Any] = ["schema_version": 1, "filename": recording.filename, "size_bytes": 10, "sha256": recording.sha256, "accepted_job_id": "job",
                                  "cues": cues.map { ["start": $0.start, "end": $0.end, "text": $0.text] }]
        let payload = try f.repository.storePayload(JSONSerialization.data(withJSONObject: raw, options: [.sortedKeys]), mediaType: "application/json")
        let transcript = TranscriptRevision(recordingID: recording.id, acceptedJobID: "job", content: payload, cues: cues, duration: 3_500)
        recording.currentTranscriptRevisionID = transcript.id
        let saved = recording
        try f.repository.update { $0.recordings.append(saved); $0.transcriptRevisions.append(transcript) }
        f.model.refresh()
        let lecture = try XCTUnwrap(f.environment.transcripts().first)
        let session = try XCTUnwrap(f.view.openLectureNotes(lecture, at: 0))
        let deadline = Date().addingTimeInterval(2)
        while session.model.profiles.isEmpty, Date() < deadline { settle() }
        let parts = NoteAILectureNotes.chunks(cues).count
        XCTAssertGreaterThan(parts, 1)
        XCTAssertTrue(session.model.disclosure.contains { $0.title == "Transcript" && $0.detail.contains("in \(parts) parts") })
        session.send()
        wait(session) { $0 == .done }
        XCTAssertEqual(session.sent.count, parts, "One request per part, each within the budget")
        XCTAssertTrue(session.sent.allSatisfy { $0.prompt.utf8.count < NoteAILectureNotes.chunkBytes + 3_000 })
        let citations = NoteCitations.citations(in: session.model.text)
        XCTAssertEqual(citations.count, parts, "A timestamp citation from each part")
        XCTAssertTrue(citations.allSatisfy { $0.classID == f.course.id && $0.revisionID == transcript.id && $0.payloadSHA256 == payload.sha256 })
        XCTAssertTrue(session.model.text.hasPrefix("## Notes: \(lecture.title)\n[\(lecture.title)](lcp://recording/\(recording.id.uuidString))"))
        session.insert(replacing: false)
        guard case .saved = f.document.commit(in: f.model) else { return XCTFail("The cited notes save") }
        XCTAssertEqual(Set(f.repository.state.activities.first?.citations ?? []), Set(citations), "Pinned to the exact transcript moments")
        XCTAssertEqual(f.repository.state.activityRevisions.last?.aiAssists?.first?.action, "lecture-notes")
    }
}
