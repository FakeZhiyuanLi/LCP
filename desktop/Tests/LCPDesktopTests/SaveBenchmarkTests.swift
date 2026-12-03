import Foundation
import XCTest
@testable import LCPContextCore
import LCPContextServices
@testable import LCPDesktop

/// Build 125: how long one sidebar reorder takes on a large fictional library, end to end on the
/// main actor, with a breakdown by repository phase. A benchmark, not an assertion: it runs only
/// with `LCP_BENCHMARK=1` and prints its numbers.
///
///     LCP_BENCHMARK=1 swift test --package-path desktop --filter SaveBenchmarkTests
@MainActor
final class SaveBenchmarkTests: XCTestCase {
    private struct Passage: Encodable { let locator: SourceLocator; let text: String }
    private struct Extraction: Encodable { let schemaVersion = 1; let plainText: String; let passages: [Passage] }

    /// About 8 classes, 300 materials with extracted text, 40 transcripts of 1–5 MB and 50 chat
    /// threads with 500 citations (with page locators). Fictional throughout.
    static func buildLargeLibrary(at root: URL) throws -> (bytes: Int, classIDs: [UUID]) {
        let repository = try ContextRepository(rootURL: root)
        let term = AcademicTerm(name: "Fictional Benchmark Term", timeZoneID: "America/Los_Angeles")
        let classes = (1...8).map { ClassEnrollment(termID: term.id, courseCode: "BENCH \($0)", title: "Fictional subject \($0)") }
        try repository.update { $0.terms = [term]; $0.classes = classes }
        var bytes = 0
        func unique(_ size: Int, _ tag: String) -> Data {
            var data = Data(tag.utf8)
            data.append(Data(count: max(0, size - data.count)))
            return data
        }
        var materials: [SourceMaterial] = []
        var revisions: [MaterialRevision] = []
        for index in 0..<300 {
            let course = classes[index % classes.count]
            let original = try repository.storePayload(unique(150_000, "original-\(index)"), mediaType: "application/pdf")
            let passages = (1...3).map { Passage(locator: .page($0), text: "Fictional page \($0) of handout \(index). " + String(repeating: "Sample sentence. ", count: 600)) }
            let extraction = try JSONEncoder().encode(Extraction(plainText: passages.map(\.text).joined(separator: "\n"), passages: passages))
            let text = try repository.storePayload(extraction, mediaType: "application/json")
            bytes += 150_000 + extraction.count
            var material = SourceMaterial(classID: course.id, title: "Fictional handout \(index)", kind: "document", origin: "imported")
            let revision = MaterialRevision(materialID: material.id, original: original, text: text, extractionState: "ready",
                                            originalFilename: "handout-\(index).pdf")
            material.currentRevisionID = revision.id
            materials.append(material)
            revisions.append(revision)
        }
        try repository.update { $0.materials = materials; $0.materialRevisions = revisions }
        var recordings: [LectureRecording] = []
        var transcripts: [TranscriptRevision] = []
        for index in 0..<40 {
            let course = classes[index % classes.count]
            let size = 1_000_000 + (index % 5) * 1_000_000
            let content = try repository.storePayload(unique(size, "transcript-\(index)"), mediaType: "application/json")
            bytes += size
            let job = "fictional-job-\(index)"
            let recording = LectureRecording(classID: course.id, filename: "BENCH-\(index)_2026-11-19_1200.m4a", sizeBytes: 1,
                                             sha256: String(repeating: "a", count: 64), acceptedJobID: job)
            recordings.append(recording)
            transcripts.append(TranscriptRevision(recordingID: recording.id, acceptedJobID: job, content: content,
                                                  cues: [TranscriptCue(start: 0, end: 1, text: "Fictional speech \(index)")], duration: 1))
        }
        try repository.update { $0.recordings = recordings; $0.transcriptRevisions = transcripts }
        var threads: [ChatThread] = []
        for index in 0..<50 {
            let course = classes[index % classes.count]
            let ownMaterials = zip(materials, revisions).filter { $0.0.classID == course.id }
            var messages: [ChatMessage] = []
            for turn in 0..<5 {
                let cited = (0..<2).map { offset -> SourceCitation in
                    let (material, revision) = ownMaterials[(index * 5 + turn * 2 + offset) % ownMaterials.count]
                    return SourceCitation(classID: course.id, sourceKind: "material", sourceID: material.id, revisionID: revision.id,
                                          payloadSHA256: revision.text!.sha256, locator: .page(1 + (turn + offset) % 3), label: material.title)
                }
                messages.append(ChatMessage(role: .user, content: "Fictional question \(turn)", contextClassIDs: [course.id]))
                messages.append(ChatMessage(role: .assistant, content: "Fictional answer \(turn)", agentIdentity: "Fictional tutor",
                                            citations: cited, contextClassIDs: [course.id]))
            }
            let now = Date()
            threads.append(ChatThread(classID: course.id, title: "Fictional thread \(index)", createdAt: now, updatedAt: now, messages: messages))
        }
        try repository.update { $0.chatThreads = threads }
        return (bytes, classes.map(\.id))
    }

    func testReorderOnALargeLibrary() async throws {
        guard ProcessInfo.processInfo.environment["LCP_BENCHMARK"] == "1" else {
            throw XCTSkip("Benchmark: run with LCP_BENCHMARK=1")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-benchmark-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("Library")
        let built = try Self.buildLargeLibrary(at: library)
        let model = WorkspaceModel(arguments: ["--profile-root", library.path])
        model.canvasSyncInterval = .manual
        XCTAssertNil(model.errorMessage)
        let citations = ContextRepository.allCitations(model.state).count
        print("BENCH library: \(model.state.classes.count) classes, \(model.state.materials.count) materials, " +
              "\(model.state.transcriptRevisions.count) transcripts, \(model.state.chatThreads?.count ?? 0) threads, " +
              "\(citations) citations, \(built.bytes / 1_000_000) MB of payloads")

        var phases: [String: [Duration]] = [:]
        ContextRepository.phaseObserver = { name, duration in phases[name, default: []].append(duration) }
        defer { ContextRepository.phaseObserver = nil }
        let clock = ContinuousClock()
        var visible: [Duration] = [], total: [Duration] = []
        for round in 0..<6 {
            let id = built.classIDs[round % 2 == 0 ? 3 : 4]
            let start = clock.now
            XCTAssertTrue(model.moveClass(id, by: round % 2 == 0 ? 1 : -1))
            visible.append(clock.now - start)
            await model.pendingClassOrderSaves()
            total.append(clock.now - start)
            XCTAssertNil(model.errorMessage)
        }
        // The save's own main-actor work: the same update a reorder makes, plus adopting the result.
        var save: [Duration] = []
        phases = [:]
        for round in 0..<6 {
            let start = clock.now
            model.mutate { state in state.classes[round % state.classes.count].sidebarPosition = round }
            save.append(clock.now - start)
        }
        func ms(_ values: [Duration]) -> String {
            let sorted = values.map { Double($0.components.attoseconds) / 1e15 + Double($0.components.seconds) * 1e3 }.sorted()
            return String(format: "median %.1f ms (min %.1f, max %.1f)", sorted[sorted.count / 2], sorted.first!, sorted.last!)
        }
        print("BENCH reorder, new order visible: \(ms(visible))")
        print("BENCH reorder, until saved (includes the one-frame wait): \(ms(total))")
        print("BENCH save work on the main actor (update + adopt): \(ms(save))")
        for name in phases.keys.sorted() { print("BENCH   \(name): \(ms(phases[name]!)) ×\(phases[name]!.count / 6)") }
    }

    /// Build 126: other saves on the large library, with the full re-read after the save (as before
    /// 126: `perform` / `refresh()`) and with the adopted state (126: `performSave` /
    /// `adoptRepositoryState()`). Same library and order, three rounds each.
    func testOtherSavesOnALargeLibrary() async throws {
        guard ProcessInfo.processInfo.environment["LCP_BENCHMARK"] == "1" else {
            throw XCTSkip("Benchmark: run with LCP_BENCHMARK=1")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-benchmark-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("Library")
        let built = try Self.buildLargeLibrary(at: library)
        let model = WorkspaceModel(arguments: ["--profile-root", library.path])
        model.canvasSyncInterval = .manual
        let repository = try XCTUnwrap(model.repository)
        let classID = built.classIDs[0]
        let clock = ContinuousClock()
        func time(_ work: () throws -> Void) rethrows -> Double {
            let start = clock.now
            try work()
            let elapsed = clock.now - start
            return Double(elapsed.components.seconds) * 1e3 + Double(elapsed.components.attoseconds) / 1e15
        }
        func median(_ values: [Double]) -> String { String(format: "%.1f ms", values.sorted()[values.count / 2]) }
        func file(_ index: Int) throws -> URL {
            let url = root.appendingPathComponent("fictional-note-\(index).txt")
            try Data("Fictional study note \(index) about proofs and examples.".utf8).write(to: url)
            return url
        }
        func proposal(_ index: Int) -> UUID {
            let proposal = AgentProposal(classID: classID, agentIdentity: "Fictional agent", idempotencyKey: "bench-\(index)",
                                         title: "Fictional review \(index)", body: "- Practise two proofs")
            model.mutate { $0.proposals.append(proposal) }
            return proposal.id
        }
        var link = ([Double](), [Double]()), imports = ([Double](), [Double]()), accepts = ([Double](), [Double]())
        for round in 0..<3 {
            link.0.append(try time {
                try repository.update { $0.classes[0].canvasCourseID = "9\(round)1"; $0.classes[0].canvasAutoImportEnabled = true }
                model.refresh()
            })
            link.1.append(time { XCTAssertTrue(model.storeCanvasLink(classID: classID, courseID: "9\(round)2")) })
            let before = try file(round * 2), after = try file(round * 2 + 1)
            imports.0.append(time { model.perform { _ = try MaterialService(repository: repository).importMaterial(from: before, classID: classID) } })
            imports.1.append(time { model.performSave { _ = try MaterialService(repository: repository).importMaterial(from: after, classID: classID) } })
            let first = proposal(round * 2), second = proposal(round * 2 + 1)
            accepts.0.append(time { model.perform { _ = try ProposalService(repository: repository).accept(first) } })
            accepts.1.append(time { model.acceptProposal(second) })
            XCTAssertNil(model.errorMessage)
        }
        print("BENCH link a Canvas course (save part): before \(median(link.0)), after \(median(link.1))")
        print("BENCH import one small material: before \(median(imports.0)), after \(median(imports.1))")
        print("BENCH accept a proposal as a note: before \(median(accepts.0)), after \(median(accepts.1))")
    }
}
