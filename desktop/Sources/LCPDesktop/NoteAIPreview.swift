import AppKit
import LCPContextCore
import LCPContextServices

/// Synthetic previews only (`--demo` with a temporary profile and `--preview-note-ai`): a fictional AI
/// service answered inside LCP by this URL protocol. It is installed only for those previews; a normal
/// launch never registers it and never reaches it.
final class FictionalNoteAIProvider: URLProtocol, @unchecked Sendable {
    static let host = "fictional-notes-ai.example.invalid"
    /// Hold the stream open after the first parts (the "streaming" screenshot).
    nonisolated(unsafe) static var holds = false

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    static func answer(for prompt: String) -> [String] {
        if prompt.contains("Make flashcards") {
            return ["Q: What property does a min-heap keep?\nA: Every parent is no larger than its children, so the smallest key is at the root.\n\n",
                    "Q: How long does inserting into a heap take?\nA: $O(\\log n)$, because the new key sifts up one level at a time.\n\n",
                    "Q: How is a heap stored?\nA: As a complete binary tree in an array: the children of index $i$ are $2i+1$ and $2i+2$."]
        }
        if prompt.contains("Write a short quiz") {
            return ["Q: Where is the smallest key in a min-heap?\nA: At the root.\n\n", "Q: What does heapify cost?\nA: $O(n)$ when built bottom-up."]
        }
        if prompt.contains("mathematical expression in LaTeX") {
            return ["the parent of index $i$ is $\\lfloor (i-1)/2 \\rfloor$, ", "and a heap with $n$ keys has height $\\lfloor \\log_2 n \\rfloor$."]
        }
        if prompt.contains("structured study notes") {
            let stamps = prompt.components(separatedBy: "\n").filter { $0.hasPrefix("[") }.map { String($0.prefix { $0 != " " }) }
            func stamp(_ i: Int) -> String { stamps.isEmpty ? "" : " " + stamps[min(i, stamps.count - 1)] }
            return ["## Binary heaps\n- A **heap** is a complete binary tree stored in an array\(stamp(2)).\n",
                    "- **Min-heap property**: every parent is no larger than its children, so the minimum is at the root\(stamp(3)).\n\n",
                    "## Operations\n- **Insert**: place the key in the next free slot and sift it up\(stamp(6)).\n",
                    "- **Remove-min**: move the last leaf to the root and sift it down\(stamp(7)).\n- Both take $O(\\log n)$\(stamp(8)).\n\n",
                    "## Building a heap\n- Bottom-up heapify takes linear time: $T(n) = O(n)$\(stamp(5))."]
        }
        if prompt.contains("Explain the selected text") {
            return ["**In short:** a heap keeps its smallest key at the top, so you can always find the minimum instantly.\n\n",
                    "Think of a tournament bracket: each match winner (the smaller key) moves up, so the overall winner is at the root. ",
                    "Because the tree is *complete*, its height is only $\\lfloor \\log_2 n \\rfloor$, which is why insert and remove-min are fast:\n\n",
                    "| Operation | Cost |\n| --- | --- |\n| Find min | $O(1)$ |\n| Insert | $O(\\log n)$ |\n| Remove min | $O(\\log n)$ |"]
        }
        return ["Here is a worked example of **sift-up** after inserting 2 into the min-heap `[3, 5, 8, 9]`:\n\n",
                "1. Append 2 at index 4: `[3, 5, 8, 9, 2]`.\n2. Its parent is index $\\lfloor (4-1)/2 \\rfloor = 1$ (key 5); swap: `[3, 2, 8, 9, 5]`.\n",
                "3. The new parent is index 0 (key 3); swap: `[2, 3, 8, 9, 5]`.\n4. 2 is at the root, so stop.\n\n",
                "```python\ndef sift_up(heap, i):\n    while i > 0 and heap[(i - 1) // 2] > heap[i]:\n        heap[(i - 1) // 2], heap[i] = heap[i], heap[(i - 1) // 2]\n        i = (i - 1) // 2\n```"]
    }

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open(); var buffer = [UInt8](repeating: 0, count: 65_536)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; body.append(buffer, count: n) }
            stream.close()
        }
        let prompt = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["input"] as? String ?? ""
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                                              headerFields: ["Content-Type": "text/event-stream"])!, cacheStoragePolicy: .notAllowed)
        let parts = Self.answer(for: prompt)
        let sending = Self.holds ? Array(parts.prefix(2)) : parts
        for (index, part) in sending.enumerated() {
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.15 * Double(index)) { [self] in self.send(part) }
        }
        guard !Self.holds else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.15 * Double(parts.count) + 0.05) { [self] in
            client?.urlProtocol(self, didLoad: Data("data: {\"type\":\"response.completed\",\"response\":{\"usage\":{\"total_tokens\":42}}}\n\n".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private func send(_ delta: String) {
        let data = try! JSONEncoder().encode(["type": "response.output_text.delta", "delta": delta])
        client?.urlProtocol(self, didLoad: Data("data: \(String(decoding: data, as: UTF8.self))\n\n".utf8))
    }
    override func stopLoading() {}
}

extension WorkspaceModel {
    /// Synthetic previews only: the fictional AI service for `--preview-note-ai`.
    func installFictionalNoteAI() {
        guard allowsSyntheticDiagnostics else { return }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FictionalNoteAIProvider.self]
        let profile = AgentProviderProfile(name: "Fictional AI service", baseURL: "https://\(FictionalNoteAIProvider.host)/v1", model: "fictional-notes-1")
        agentProviders = AgentProviders(profiles: { _ in [profile] }, apiKey: { _, _ in "fictional-preview-key" },
                                        http: UniversityHTTP(configuration: configuration))
    }

    /// Synthetic previews only: a fictional note for the AI screenshots, and a transcribed lecture.
    func seedSyntheticAINote(for course: ClassEnrollment) -> ActivityEntry? {
        guard allowsSyntheticDiagnostics, let repository else { return nil }
        if let existing = state.activities.first(where: { $0.classID == course.id && $0.title == "🧠 Fictional Heaps" }) { return existing }
        _ = try? seedSyntheticTranscript(for: course, approximate: false, daysAgo: 1)
        let body = """
        # Binary heaps
        A heap keeps the smallest key at the root, so finding the minimum is instant and inserting or removing takes logarithmic time.

        ## Index arithmetic
        In the array form, the parent of index i is floor of (i minus 1) over 2, and a heap with n keys has height floor of log base 2 of n.

        ## Flashcards

        """
        let note = ActivityEntry(classID: course.id, title: "🧠 Fictional Heaps", body: body, eventAt: Date(), recordedAt: Date())
        do { try repository.update { $0.activities.append(note) } } catch { return nil }
        adoptRepositoryState()
        return state.activities.first { $0.id == note.id }
    }

    /// Synthetic previews only: AI states for screenshots.
    static func driveSyntheticNoteAI(_ which: String) {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.frame.width >= 900 }), let content = window.contentView,
              let editor = findEditor(in: content) else { return }
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(editor)
        let ns = editor.string as NSString
        let paragraph = ns.range(of: "A heap keeps the smallest key at the root")
        let sentence = ns.range(of: "A heap keeps the smallest key at the root, so finding the minimum is instant and inserting or removing takes logarithmic time.")
        let maths = ns.range(of: "the parent of index i is floor of (i minus 1) over 2, and a heap with n keys has height floor of log base 2 of n.")
        func send(_ session: NoteAISession?) {
            guard let session else { return }
            func go(_ tries: Int) {
                if session.model.profiles.isEmpty, tries > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { go(tries - 1) }; return }
                session.send()
            }
            go(20)
        }
        switch which {
        case "ask":
            editor.setSelectedRange(NSRange(location: paragraph.location, length: 0))
            let session = editor.openAI(.ask(""))
            session?.model.prompt = "Show a worked example of sift-up with code"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { session?.refreshDisclosure() }
        case "streaming", "done":
            FictionalNoteAIProvider.holds = which == "streaming"
            editor.setSelectedRange(NSRange(location: paragraph.location, length: 0))
            let session = editor.openAI(.ask("Show a worked example of sift-up with code"), selection: sentence)
            send(session)
        case "explain":
            let session = editor.openAI(.explain, selection: sentence)
            send(session)
        case "flashcards":
            let heading = editor.blocks.first { (editor.string as NSString).substring(with: $0.range) == "## Flashcards" }
            let session = editor.openAI(.flashcards, selection: sentence, block: heading)
            send(session)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                session?.insert(replacing: false)
                window.makeFirstResponder(nil)
            }
        case "latex-before":
            editor.setSelectedRange(maths)
        case "latex-after":
            let session = editor.openAI(.latex, selection: maths)
            send(session)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                session?.insert(replacing: true)
                window.makeFirstResponder(nil)
            }
        case "lecture":
            editor.setSelectedRange(NSRange(location: ns.length, length: 0))
            guard let lecture = editor.aiEnvironment?.transcripts().first else { return }
            let session = editor.openLectureNotes(lecture, at: ns.length)
            send(session)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
                editor.scrollToVisible(session?.hosting.frame.insetBy(dx: 0, dy: -40) ?? .zero)
            }
        default: break
        }
    }

    /// Synthetic previews only: the AI menus, for a menu capture.
    static func openSyntheticAIMenu(_ which: String) {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.frame.width >= 900 }), let content = window.contentView,
              let editor = findEditor(in: content) else { return }
        window.makeFirstResponder(editor)
        let ns = editor.string as NSString
        let sentence = ns.range(of: "A heap keeps the smallest key at the root, so finding the minimum is instant and inserting or removing takes logarithmic time.")
        if which == "ai-toolbar" {
            editor.setSelectedRange(sentence)
            editor.updateSelectionToolbar()
            editor.showAIMenu(for: sentence)
        } else {
            let blocks = editor.blocks
            let frames = editor.blockFrames(blocks)
            guard let index = blocks.firstIndex(where: { NSLocationInRange(sentence.location, $0.range) }) else { return }
            editor.showHandle(at: NSPoint(x: 60, y: frames[index].midY))
            let menu = editor.blockMenu(for: blocks[index], index: index)
            menu.popUp(positioning: nil, at: NSPoint(x: 6, y: frames[index].minY + 22), in: editor)
        }
    }
}
