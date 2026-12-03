import Foundation
import XCTest
@testable import LCPContextCore

/// Build 125: a save that leaves the set of payload references unchanged doesn't re-read every
/// payload; newly referenced payloads are still verified; the full refresh still finds damage
/// made outside the app. Fictional data only.
@MainActor
final class RepositorySaveCostTests: XCTestCase {
    private func temporaryRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lcp-save-cost-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func blob(_ root: URL, _ reference: PayloadReference) -> URL {
        root.appendingPathComponent("payloads").appendingPathComponent(reference.sha256 + ".blob")
    }

    private func seed(_ repository: ContextRepository) throws -> (ClassEnrollment, PayloadReference) {
        let term = AcademicTerm(name: "Fictional fall")
        let course = ClassEnrollment(termID: term.id, courseCode: "SYN 101", title: "Synthetic context")
        let original = try repository.storePayload(Data("A fictional source.".utf8), mediaType: "text/plain")
        var material = SourceMaterial(classID: course.id, title: "Fictional reading")
        let revision = MaterialRevision(materialID: material.id, original: original, text: original, extractorVersion: "synthetic-1", extractionState: "ready")
        material.currentRevisionID = revision.id
        try repository.update { state in
            state.terms.append(term); state.classes.append(course)
            state.materials.append(material); state.materialRevisions.append(revision)
        }
        return (course, original)
    }

    func testASaveWithTheSamePayloadsCarriesAvailabilityForwardAndRefreshStillFindsDamage() throws {
        let root = try temporaryRoot()
        let repository = try ContextRepository(rootURL: root)
        let (_, original) = try seed(repository)
        XCTAssertEqual(repository.unavailablePayloads, [])
        // Damage the payload outside the app (same size, different bytes).
        try Data("A fictional SOURCE.".utf8).write(to: blob(root, original))
        var reads: [String] = []
        ContextRepository.phaseObserver = { name, _ in reads.append(name) }
        defer { ContextRepository.phaseObserver = nil }
        try repository.update { $0.classes[0].sidebarPosition = 0 }
        XCTAssertEqual(repository.unavailablePayloads, [], "No payload reference changed, so nothing was re-read")
        XCTAssertTrue(reads.contains("update.payloadAvailability"))
        // The full refresh still reads every payload and reports the damage.
        try repository.refresh()
        XCTAssertEqual(repository.unavailablePayloads, [original])
        // Once known to be unavailable, a later save re-checks it rather than assuming it is fine.
        try repository.update { $0.classes[0].sidebarPosition = 1 }
        XCTAssertEqual(repository.unavailablePayloads, [original])
        try Data("A fictional source.".utf8).write(to: blob(root, original))
        try repository.update { $0.classes[0].sidebarPosition = 2 }
        XCTAssertEqual(repository.unavailablePayloads, [], "A repaired payload is noticed on the next save")
        // A fresh open does the full check too.
        try Data("A fictional SOURCE.".utf8).write(to: blob(root, original))
        XCTAssertEqual(try ContextRepository(rootURL: root).unavailablePayloads, [original])
    }

    func testANewlyReferencedPayloadIsStillVerified() throws {
        let root = try temporaryRoot()
        let repository = try ContextRepository(rootURL: root)
        let (course, _) = try seed(repository)
        let fresh = try repository.storePayload(Data("Another fictional source.".utf8), mediaType: "text/plain")
        try Data("Another fictional SOURCE.".utf8).write(to: blob(root, fresh))
        var material = SourceMaterial(classID: course.id, title: "Second fictional reading")
        let revision = MaterialRevision(materialID: material.id, original: fresh, text: fresh, extractorVersion: "synthetic-1", extractionState: "ready")
        material.currentRevisionID = revision.id
        let before = repository.state
        XCTAssertThrowsError(try repository.update { $0.materials.append(material); $0.materialRevisions.append(revision) },
                             "A corrupt payload is refused when it is first referenced")
        XCTAssertEqual(repository.state, before)
        // Repaired, it commits and is available.
        try Data("Another fictional source.".utf8).write(to: blob(root, fresh))
        try repository.update { $0.materials.append(material); $0.materialRevisions.append(revision) }
        XCTAssertEqual(repository.unavailablePayloads, [])
    }

    func testANewCitationIsCheckedAgainstItsBytesOnce() throws {
        let root = try temporaryRoot()
        let repository = try ContextRepository(rootURL: root)
        let (course, original) = try seed(repository)
        let materialID = repository.state.materials[0].id, revisionID = repository.state.materialRevisions[0].id
        let citations = (0..<5).map { _ in
            SourceCitation(classID: course.id, sourceKind: "material", sourceID: materialID, revisionID: revisionID, payloadSHA256: original.sha256)
        }
        var reads = 0
        repository.payloadReadObserver = { _ in reads += 1 }
        defer { repository.payloadReadObserver = nil }
        try repository.update { $0.activities.append(ActivityEntry(classID: course.id, title: "Cited note", body: "Fictional", citations: citations)) }
        // The note's own content payload is new too; the material payload is read once, not five times.
        XCTAssertLessThanOrEqual(reads, 2)
    }

    /// Review fix: a save verifies every new payload but keeps bytes only for small payloads a
    /// caller needs (a citation locator reads extracted text), within a total.
    func testASaveDoesNotKeepTheBytesOfLargePayloads() throws {
        let root = try temporaryRoot()
        let repository = try ContextRepository(rootURL: root)
        let (course, _) = try seed(repository)
        func large(_ tag: String) -> Data { var data = Data(tag.utf8); data.append(Data(count: 5 * 1_024 * 1_024)); return data }
        var materials: [SourceMaterial] = [], revisions: [MaterialRevision] = []
        for index in 0..<4 {
            let original = try repository.storePayload(large("fictional-original-\(index)"), mediaType: "application/pdf")
            var material = SourceMaterial(classID: course.id, title: "Fictional scan \(index)")
            let revision = MaterialRevision(materialID: material.id, original: original, extractorVersion: "synthetic-1", extractionState: "ready")
            material.currentRevisionID = revision.id
            materials.append(material); revisions.append(revision)
        }
        var reads = 0
        repository.payloadReadObserver = { _ in reads += 1 }
        defer { repository.payloadReadObserver = nil }
        try repository.update { $0.materials += materials; $0.materialRevisions += revisions }
        XCTAssertEqual(reads, 4, "Every new payload is still read and hashed")
        XCTAssertEqual(repository.lastSaveRetainedPayloadBytes, 0, "None of their bytes are kept")

        // A text locator needs the extracted text: a small one is kept for reuse, a large one isn't.
        struct Extraction: Encodable { let schemaVersion = 1; let plainText: String; let passages: [String] = [] }
        func material(_ text: String) throws -> (SourceMaterial, MaterialRevision, PayloadReference) {
            let extraction = try repository.storePayload(try JSONEncoder().encode(Extraction(plainText: text)), mediaType: "application/json")
            var material = SourceMaterial(classID: course.id, title: "Fictional text")
            let revision = MaterialRevision(materialID: material.id, original: extraction, text: extraction, extractorVersion: "synthetic-1", extractionState: "ready")
            material.currentRevisionID = revision.id
            return (material, revision, extraction)
        }
        for (text, kept) in [("A small fictional passage.", true), (String(repeating: "Large fictional passage. ", count: 220_000), false)] {
            let (m, r, extraction) = try material(text)
            try repository.update { $0.materials.append(m); $0.materialRevisions.append(r) }
            let cites = (0..<3).map { _ in SourceCitation(classID: course.id, sourceKind: "material", sourceID: m.id, revisionID: r.id,
                                                          payloadSHA256: extraction.sha256, locator: .text(startUTF8: 0, lengthUTF8: 5)) }
            try repository.update { $0.activities.append(ActivityEntry(classID: course.id, title: "Cited", body: "Fictional", citations: cites)) }
            XCTAssertEqual(repository.lastSaveRetainedPayloadBytes, kept ? Int(extraction.byteCount) : 0)
            XCTAssertLessThanOrEqual(repository.lastSaveRetainedPayloadBytes, ContextRepository.retainedPayloadTotal)
        }
    }
}
