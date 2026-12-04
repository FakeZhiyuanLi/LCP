import Foundation
import XCTest
import LCPContextCore
@testable import LCPContextServices

/// Build 132: AI in notes — what is sent, what may be cited, and how answers become note Markdown.
/// Fictional text only; the provider is a URLProtocol fixture, never a real service.
@MainActor
final class NoteAITests: XCTestCase {
    static let sha = String(repeating: "ab", count: 32)
    static let note = """
    # Fictional Heaps
    A binary heap stores a complete tree in an array.

    ![Heap diagram](lcp-asset:\(sha)?name=heap.png&type=image/png&size=900)
    [Lab handout.pdf](lcp-asset:\(sha)?name=Lab%20handout.pdf&type=application/pdf&size=100)

    > [!BOOKMARK] [Fictional Heap Society](https://example.org/heaps)
    > Heaps explained.
    > ![](lcp-asset:\(sha)?name=favicon.png&type=image/png&size=12)
    """

    func testEveryActionBuildsTheRightRequest() {
        let selection = "The height of a heap with n nodes is log n."
        let actions: [NoteAIAction] = [.ask("Give an example"), .explain, .summarize, .improve, .proofread, .shorter, .translate("Spanish"),
                                       .latex, .flashcards, .quiz]
        for action in actions {
            let request = NoteAIRequests.make(action, noteTitle: "Fictional Heaps", note: Self.note, selection: selection, classContext: nil)
            XCTAssertTrue(request.prompt.contains(action.instruction), "\(action)")
            XCTAssertTrue(request.prompt.contains("<selection>\n\(selection)\n</selection>"), "\(action)")
            XCTAssertEqual(request.prompt.contains("<note>\n"), action.sendsNote, "\(action): the whole note only for questions about it")
            XCTAssertFalse(request.prompt.contains("<lcp_context>\n"), "Class context is off unless chosen")
            let titles = request.disclosure.map(\.title)
            XCTAssertEqual(titles, [action.id == "ask" ? "Your request" : "Instruction", "Selected text", action.sendsNote ? "This note" : "Note title", "Not sent"], "\(action)")
        }
        XCTAssertTrue(NoteAIAction.translate("Spanish").replacesSelection)
        XCTAssertTrue(NoteAIAction.latex.replacesSelection)
        XCTAssertFalse(NoteAIAction.flashcards.replacesSelection)
        // No selection: the note is the subject.
        let ask = NoteAIRequests.make(.ask("Outline this"), noteTitle: "Fictional Heaps", note: Self.note, selection: nil, classContext: nil)
        XCTAssertTrue(ask.prompt.contains("<note>\n"))
        XCTAssertEqual(ask.disclosure.first, NoteAIDisclosure(title: "Your request", detail: "Outline this"))
    }

    func testAssetBytesAndLinksAreNeverSent() {
        let request = NoteAIRequests.make(.explain, noteTitle: "Fictional Heaps", note: Self.note, selection: nil, classContext: nil)
        XCTAssertFalse(request.prompt.contains("lcp-asset"), "No asset link, so no way to fetch its bytes")
        XCTAssertFalse(request.prompt.contains(Self.sha))
        XCTAssertTrue(request.prompt.contains("[Image: Heap diagram]"))
        XCTAssertTrue(request.prompt.contains("[File: Lab handout.pdf]"))
        XCTAssertTrue(request.prompt.contains("> [!BOOKMARK] [Fictional Heap Society](https://example.org/heaps)"), "A bookmark's text, not its icon")
        XCTAssertTrue(request.disclosure.contains { $0.title == "This note" && $0.detail.contains("as their captions only") })
        XCTAssertTrue(request.disclosure.contains { $0.title == "Not sent" && $0.detail.hasPrefix("Images, files, audio and video") })
    }

    func testClassContextIsListedAndItsSourcesAreTheOnlyCitations() {
        let classID = UUID()
        let source = SourceCitation(classID: classID, sourceKind: "material", sourceID: UUID(), revisionID: UUID(),
                                    payloadSHA256: String(repeating: "1", count: 64), locator: .page(2), label: "Fictional reader p. 2")
        let context = ClassPlannerContext(classIDs: [classID], classLabels: ["CS 201"], markdown: "[Fictional reader p. 2](\(CitationLink.url(for: source).absoluteString))\nHeaps are trees.",
                                          sourceCitations: [source], sourceCount: 1, omissions: [], repositoryRevision: 7)
        let request = NoteAIRequests.make(.ask("Explain heaps"), noteTitle: "Fictional Heaps", note: "Notes", selection: nil, classContext: context)
        XCTAssertTrue(request.prompt.contains("<lcp_context>\n" + context.markdown))
        XCTAssertEqual(request.disclosure.first { $0.title == "Class context" }?.detail, "CS 201: 1 source, \(context.markdown.utf8.count) bytes")
        XCTAssertEqual(request.allowedCitations, [source])
        // Rewrites never take class context, even if offered.
        XCTAssertFalse(NoteAIRequests.make(.proofread, noteTitle: "x", note: "y", selection: "z", classContext: context).prompt.contains("<lcp_context>\n"))
        // The answer may cite the supplied source; a made-up or altered citation becomes plain text.
        var forged = source; forged.revisionID = UUID()
        let other = SourceCitation(classID: UUID(), sourceKind: "material", sourceID: UUID(), revisionID: UUID(),
                                   payloadSHA256: String(repeating: "2", count: 64), label: "Elsewhere")
        let answer = "Heaps are trees \(NoteCitations.link(for: source)). See \(NoteCitations.link(for: forged, label: "Forged")) and \(NoteCitations.link(for: other))"
            + " and [a lecture](lcp://recording/123) and ![x](lcp-asset:\(Self.sha)) and [the web](https://example.org)."
        let cleaned = NoteAIText.restrictingCitations(answer, allowed: request.allowedCitations)
        XCTAssertEqual(NoteCitations.citations(in: cleaned), [source])
        XCTAssertTrue(cleaned.contains("See Forged and Elsewhere and a lecture and x and [the web](https://example.org)."), cleaned)
    }

    func testAnswersBecomeNoteMarkdown() {
        let cards = NoteAIText.noteMarkdown(for: .flashcards, answer: "Q: What is a heap?\nA: A complete binary tree with the heap property.\n\n**Q2:** Insert cost?\nA: $O(\\log n)$", allowed: [])
        XCTAssertEqual(cards, "> [!TOGGLE]- What is a heap?\n> A complete binary tree with the heap property.\n\n> [!TOGGLE]- Insert cost?\n> $O(\\log n)$")
        let lines = NoteBlocks.lines(in: cards)
        XCTAssertEqual(lines.filter { $0.kind == .calloutHeader(.toggle) }.count, 2, "Each card is a toggle")
        let quiz = NoteAIText.noteMarkdown(for: .quiz, answer: "1. Q: Root of a min-heap?\n   A: The smallest key.\n2. Q: Height?\n   A: $\\lfloor \\log_2 n \\rfloor$", allowed: [])
        XCTAssertEqual(quiz, "**1.** Root of a min-heap?\n> [!TOGGLE]- Answer\n> The smallest key.\n\n**2.** Height?\n> [!TOGGLE]- Answer\n> $\\lfloor \\log_2 n \\rfloor$")
        XCTAssertEqual(NoteAIText.noteMarkdown(for: .latex, answer: "  The area is $\\pi r^2$.\n", allowed: []), "The area is $\\pi r^2$.")
        // An answer that isn't in Q/A form is kept as written.
        XCTAssertEqual(NoteAIText.noteMarkdown(for: .flashcards, answer: "Sorry, nothing to quiz.", allowed: []), "Sorry, nothing to quiz.")
    }

    func testLectureNotesAreChunkedAndCitedToTheExactTranscript() throws {
        let classID = UUID()
        let cues = (0..<900).map { TranscriptCue(start: Double($0) * 4, end: Double($0) * 4 + 3.5, text: "Fictional sentence \($0) about heaps and priority queues in this lecture.") }
        let recording = LectureRecording(classID: classID, filename: "CS201_lecture.caf", sizeBytes: 10, sha256: String(repeating: "c", count: 64))
        let transcript = TranscriptRevision(recordingID: recording.id, acceptedJobID: "job", content: PayloadReference(sha256: String(repeating: "d", count: 64), byteCount: 9),
                                            cues: cues, duration: 3_600)
        let chunks = NoteAILectureNotes.chunks(cues)
        XCTAssertGreaterThan(chunks.count, 1, "A long transcript is split")
        XCTAssertTrue(chunks.allSatisfy { $0.text.utf8.count <= NoteAILectureNotes.chunkBytes }, "Each part fits the budget")
        XCTAssertEqual(chunks.map(\.cues).flatMap { Array($0) }, Array(cues.indices), "Every moment, once, in order")
        let request = NoteAILectureNotes.request(lectureTitle: "Lecture · Thu, Dec 3", classLabel: "CS 201", chunk: chunks[1], part: 2, of: chunks.count)
        XCTAssertLessThan(request.prompt.utf8.count, NoteAILectureNotes.chunkBytes + 3_000, "The whole request stays within the provider budget")
        XCTAssertTrue(request.prompt.contains("part 2 of \(chunks.count)"))
        // Timestamps inside the part link to the cue at or before them; others stay plain text.
        let inside = chunks[1].cues.lowerBound + 3
        let label = NoteMedia.timestampLabel(cues[inside].start)
        let forged = SourceCitation(classID: UUID(), sourceKind: "transcript", sourceID: UUID(), revisionID: UUID(),
                                    payloadSHA256: String(repeating: "e", count: 64), locator: .cues(start: 0, end: 0), label: "x")
        let answer = "## Heaps\n- **Heap**: a tree [\(label)]\n- Earlier [0:00]\n- Forged \(NoteCitations.link(for: forged, label: "here"))"
        let linked = NoteAILectureNotes.linkTimestamps(answer, chunk: chunks[1], recording: recording, transcript: transcript)
        let citations = NoteCitations.citations(in: linked)
        XCTAssertEqual(citations.count, 1)
        XCTAssertEqual(citations.first?.classID, classID, "This class")
        XCTAssertEqual(citations.first?.sourceID, recording.id)
        XCTAssertEqual(citations.first?.revisionID, transcript.id, "The exact transcript revision")
        XCTAssertEqual(citations.first?.payloadSHA256, transcript.content.sha256)
        XCTAssertEqual(citations.first?.locator, .cues(start: inside, end: inside))
        XCTAssertTrue(linked.contains("- Earlier [0:00]"), "Outside this part: plain text")
        XCTAssertTrue(linked.contains("- Forged here"))
    }

    func testTheProviderReceivesExactlyThePromptAndStreams() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NoteAIFixtureStream.self]
        let profile = AgentProviderProfile(name: "Fictional provider", baseURL: "https://notes-ai.invalid", model: "fixture")
        let request = NoteAIRequests.make(.summarize, noteTitle: "Fictional Heaps", note: Self.note, selection: "Heaps are trees.", classContext: nil)
        let updates = UpdateLog()
        let text = try await NoteAIService.stream(request, profile: profile, apiKey: "fictional-key", http: UniversityHTTP(configuration: configuration)) { updates.append($0) }
        XCTAssertEqual(text, "- Heaps are trees.")
        XCTAssertGreaterThanOrEqual(updates.values.count, 2, "Streamed in pieces")
        let body = try XCTUnwrap(NoteAIFixtureStream.bodies.last)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["input"] as? String, request.prompt, "Exactly what the disclosure describes")
        XCTAssertNil(json["tools"], "Plain text: no display tools")
        XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("lcp-asset"))
    }
}

final class UpdateLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func append(_ value: String) { lock.lock(); stored.append(value); lock.unlock() }
    var values: [String] { lock.lock(); defer { lock.unlock() }; return stored }
}

final class NoteAIFixtureStream: URLProtocol {
    nonisolated(unsafe) static var bodies: [Data] = []
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "notes-ai.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; body.append(buffer, count: n) }
            stream.close()
        }
        Self.bodies.append(body)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for delta in ["- Heaps ", "are trees."] {
            let data = try! JSONEncoder().encode(["type": "response.output_text.delta", "delta": delta])
            client?.urlProtocol(self, didLoad: Data("data: \(String(decoding: data, as: UTF8.self))\n\n".utf8))
        }
        client?.urlProtocol(self, didLoad: Data("data: {\"type\":\"response.completed\",\"response\":{\"usage\":{\"total_tokens\":9}}}\n\n".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
