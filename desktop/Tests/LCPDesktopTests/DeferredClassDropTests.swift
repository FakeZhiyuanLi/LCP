import Foundation
import SwiftUI
import XCTest
import LCPContextCore
@testable import LCPDesktop

/// Build 127: a drop only records the move while AppKit ends the drag; the order shows after the
/// session ends (or a fallback) and saves after it has been drawn; quick reorders save once; a
/// failure restores and reports; quitting saves a drop not yet shown; the drag log carries no
/// class names, IDs or titles. Fictional classes only.
@MainActor
final class DeferredClassDropTests: XCTestCase {
    private var roots: [URL] = []
    private var lines: [String] = []

    override func setUp() {
        super.setUp()
        lines = []
        ClassDragLog.observer = { [weak self] line in MainActor.assumeIsolated { self?.lines.append(line) } }
    }

    override func tearDown() {
        ClassDragLog.observer = nil
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }

    private func library() -> (WorkspaceModel, AcademicTerm, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-deferred-drop-\(UUID())")
        roots.append(root)
        let path = root.appendingPathComponent("Library")
        let model = WorkspaceModel(arguments: ["--profile-root", path.path])
        model.canvasSyncInterval = .manual
        let term = AcademicTerm(name: "Fictional Fall", timeZoneID: "America/Los_Angeles")
        model.mutate { state in
            state.terms = [term]
            state.classes = ["Drama", "Algebra", "Ceramics", "Biology"].map { ClassEnrollment(termID: term.id, title: $0) }
        }
        return (model, term, path)
    }

    private func titles(_ model: WorkspaceModel) -> [String] { model.activeClasses.map(\.title) }
    private func id(_ model: WorkspaceModel, _ title: String) -> UUID { model.state.classes.first { $0.title == title }!.id }
    private func saved(_ path: URL) -> [String] {
        WorkspaceModel(arguments: ["--profile-root", path.path]).activeClasses.map(\.title)
    }

    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 3, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(condition(), "Timed out", file: file, line: line)
    }

    private func events() -> [String] { lines.map { $0.components(separatedBy: ",")[0] } }

    func testADropOnlyRecordsTheMove() throws {
        let (model, term, _) = library()
        let before = model.state
        XCTAssertTrue(model.queueClassDrop(id(model, "Ceramics"), toGap: 0, termID: term.id))
        XCTAssertEqual(model.state, before, "performDrop changes no state")
        XCTAssertTrue(model.pendingClassOrders.isEmpty)
        XCTAssertNil(model.classOrderSaveTask, "and starts no save")
        XCTAssertEqual(model.classOrderSaveCount, 0)
        XCTAssertNotNil(model.queuedClassDrop)
        // Refused drops record nothing: a gap beside the class.
        model.queuedClassDrop = nil
        XCTAssertFalse(model.queueClassDrop(id(model, "Ceramics"), toGap: 2, termID: term.id))
        XCTAssertNil(model.queuedClassDrop)
    }

    func testTheOrderShowsAfterTheSessionEndsAndSavesAfterItIsDrawn() async throws {
        let (model, term, path) = library()
        let revision = model.state.revision
        XCTAssertTrue(model.queueClassDrop(id(model, "Ceramics"), toGap: 0, termID: term.id))
        model.classDragSessionEnded(.move)
        XCTAssertEqual(titles(model), ["Algebra", "Biology", "Ceramics", "Drama"], "Not in the session-end callback itself")
        await waitUntil { self.titles(model).first == "Ceramics" }
        await model.pendingClassOrderSaves()
        XCTAssertEqual(saved(path), ["Ceramics", "Algebra", "Biology", "Drama"])
        XCTAssertGreaterThan(model.state.revision, revision)
        XCTAssertEqual(model.classOrderSaveCount, 1)
        XCTAssertNil(model.errorMessage)
        let order = events().filter { $0 != "drag session ended" }
        XCTAssertEqual(order, ["optimistic order applied", "order update rendered", "order save started", "order save finished"])
        XCTAssertTrue(lines.contains { $0.hasPrefix("optimistic order applied") && $0.hasSuffix("after session end") })
        XCTAssertTrue(lines.contains { $0.hasPrefix("drag session ended") && $0.contains("operation move") })
    }

    func testWithoutASessionEndTheFallbackShowsTheOrder() async throws {
        let (model, term, path) = library()
        XCTAssertTrue(model.queueClassDrop(id(model, "Drama"), toGap: 0, termID: term.id))
        XCTAssertEqual(titles(model).first, "Algebra")
        await waitUntil { self.titles(model).first == "Drama" }
        await model.pendingClassOrderSaves()
        XCTAssertEqual(saved(path).first, "Drama")
        XCTAssertTrue(lines.contains { $0.hasPrefix("optimistic order applied") && $0.hasSuffix("after fallback timer") })
    }

    func testQuickReordersSaveOnceWithTheFinalOrder() async throws {
        let (model, term, path) = library()
        XCTAssertTrue(model.moveClass(id(model, "Drama"), by: -1))        // A B D C
        XCTAssertTrue(model.moveClass(id(model, "Drama"), by: -1))        // A D B C
        XCTAssertTrue(model.queueClassDrop(id(model, "Biology"), toGap: 0, termID: term.id))
        model.applyQueuedClassDrop(trigger: .sessionEnd)                  // B A D C
        XCTAssertEqual(titles(model), ["Biology", "Algebra", "Drama", "Ceramics"])
        await model.pendingClassOrderSaves()
        XCTAssertEqual(model.classOrderSaveCount, 1, "One save for all three")
        XCTAssertEqual(saved(path), ["Biology", "Algebra", "Drama", "Ceramics"])
        XCTAssertTrue(lines.contains("order save started, count 3"))
    }

    func testAFailedSaveAfterADropRestoresTheSavedOrderAndReports() async throws {
        let (model, term, path) = library()
        model.classOrderSaveFault = { throw DesktopUIError.message("Fictional disk full.") }
        XCTAssertTrue(model.queueClassDrop(id(model, "Drama"), toGap: 0, termID: term.id))
        model.classDragSessionEnded(.move)
        await waitUntil { model.errorMessage != nil }
        XCTAssertEqual(model.errorMessage, "Fictional disk full.")
        XCTAssertEqual(titles(model), ["Algebra", "Biology", "Ceramics", "Drama"])
        XCTAssertEqual(saved(path), ["Algebra", "Biology", "Ceramics", "Drama"])
        XCTAssertTrue(model.pendingClassOrders.isEmpty)
        XCTAssertTrue(events().contains("order save failed"))
    }

    func testQuittingSavesADropNotYetShown() async throws {
        let (model, term, path) = library()
        XCTAssertTrue(model.queueClassDrop(id(model, "Drama"), toGap: 0, termID: term.id))
        model.flushPendingClassOrders()   // what applicationShouldTerminate does
        XCTAssertNil(model.queuedClassDrop)
        XCTAssertEqual(saved(path).first, "Drama")
        XCTAssertEqual(model.classOrderSaveCount, 1)
        // The fallback and the queued save find nothing left to do.
        try? await Task.sleep(for: .milliseconds(Int(WorkspaceModel.classDropFallbackAfterEnd * 1000) + 100))
        await model.pendingClassOrderSaves()
        XCTAssertEqual(model.classOrderSaveCount, 1)
        XCTAssertEqual(titles(model).first, "Drama")
        XCTAssertNil(model.errorMessage)
    }

    /// The planner's coursework isn't re-ranked for a save that only changed class order.
    func testAnOrderOnlySaveIsRecognised() async throws {
        let (model, _, _) = library()
        let before = model.state.revision
        XCTAssertTrue(model.moveClass(id(model, "Drama"), by: -1))
        await model.pendingClassOrderSaves()
        XCTAssertTrue(model.isClassOrderSave(from: before, to: model.state.revision))
        let afterOrder = model.state.revision
        model.setClassColor(id(model, "Drama"), .teal)
        XCTAssertFalse(model.isClassOrderSave(from: afterOrder, to: model.state.revision))
    }

    // MARK: The drag log

    private static let uuidPattern = try! NSRegularExpression(pattern: "[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-")
    private static let linePattern = try! NSRegularExpression(pattern:
        #"^[a-zA-Z -]+(, [0-9]+\.[0-9] ms)?(, main thread cpu [0-9]+\.[0-9] ms)?(, count [0-9]+)?(, operation [a-z]+)?(, after [a-z ]+)?$"#)

    private func assertSafe(_ line: String, titles: [String] = [], file: StaticString = #filePath, line number: UInt = #line) {
        let range = NSRange(line.startIndex..., in: line)
        XCTAssertNotNil(Self.linePattern.firstMatch(in: line, range: range), "Unexpected format: \(line)", file: file, line: number)
        XCTAssertNil(Self.uuidPattern.firstMatch(in: line, range: range), "An ID in: \(line)", file: file, line: number)
        for title in titles { XCTAssertFalse(line.contains(title), "A class name in: \(line)", file: file, line: number) }
    }

    func testEveryLogFormatHasOnlyEventNamesDurationsAndCounts() {
        for event in ClassDragLog.Event.allCases {
            assertSafe(ClassDragLog.message(event))
            assertSafe(ClassDragLog.message(event, ms: 12.34, cpuMs: 3.21, count: 3))
            for operation in ClassDragLog.Operation.allCases { assertSafe(ClassDragLog.message(event, ms: 0.5, operation: operation)) }
            for trigger in ClassDragLog.Trigger.allCases { assertSafe(ClassDragLog.message(event, count: 1, trigger: trigger)) }
        }
        XCTAssertEqual(ClassDragLog.subsystem, "org.lcp.Desktop")
        XCTAssertEqual(ClassDragLog.category, "drag")
    }

    func testTheLinesOfARealDropNameNoClass() async throws {
        let (model, term, _) = library()
        let names = model.state.classes.flatMap { [$0.title, $0.id.uuidString, $0.shortLabel] } + [term.name, term.id.uuidString]
        model.classDragStarted()
        XCTAssertTrue(model.queueClassDrop(id(model, "Biology"), toGap: 0, termID: term.id))
        model.classDragSessionEnded(.move)
        await waitUntil { self.titles(model).first == "Biology" }
        await model.pendingClassOrderSaves()
        XCTAssertGreaterThanOrEqual(lines.count, 6)
        for line in lines { assertSafe(line, titles: names) }
    }

    /// Every call passes an event and numbers: no interpolated text reaches the log.
    func testLogCallsInterpolateNothing() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/LCPDesktop")
        var calls = 0
        for file in try FileManager.default.contentsOfDirectory(atPath: sources.path) where file.hasSuffix(".swift") {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            for line in text.components(separatedBy: "\n") where line.contains("ClassDragLog.log(") {
                calls += 1
                XCTAssertFalse(line.contains("\\("), "\(file): \(line)")
                XCTAssertFalse(line.contains("\""), "\(file): \(line)")
            }
        }
        XCTAssertGreaterThanOrEqual(calls, 10)
    }

    // MARK: The drop and the source

    func testPerformDropOnlyQueuesAndProposesWhatTheSourceAllows() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/LCPDesktop/ClassOrdering.swift"), encoding: .utf8)
        let perform = try XCTUnwrap(source.range(of: "func performDrop(info: DropInfo) -> Bool {"))
        let body = String(source[perform.upperBound...].prefix(700))
        XCTAssertTrue(body.contains("model.queueClassDrop("))
        XCTAssertFalse(body.contains("dropClass("))
        XCTAssertTrue(source.contains("DropProposal(operation: targetGap(info) == nil ? .forbidden : ClassRowDragSource.acceptedOperation)"))
        if #available(macOS 26.0, *) {
            XCTAssertEqual(ClassRowDragSource.acceptedOperation, .move)
            XCTAssertTrue(ClassRowDragSource.reportsSessionEnd)
        } else {
            XCTAssertEqual(ClassRowDragSource.acceptedOperation, .copy)
            XCTAssertFalse(ClassRowDragSource.reportsSessionEnd)
        }
        XCTAssertEqual(ClassRowDragSource.operation(.move), .move)
        XCTAssertEqual(ClassRowDragSource.operation(.cancel), .cancel)
    }

    // MARK: Render cost

    func testAMaterialRowComparesOnItsDataOnly() {
        let (model, _, _) = library()
        let classID = UUID()
        let material = SourceMaterial(classID: classID, title: "Fictional handout")
        func row(_ material: SourceMaterial, expanded: Bool = false) -> MaterialLibraryRow {
            MaterialLibraryRow(model: model, classID: classID, material: material, current: nil, history: [], isExpanded: expanded,
                               showsDivider: true, actions: .init(toggleHistory: {}, reviewCoursework: { _ in }, revise: { _ in }, relink: { _ in }))
        }
        XCTAssertEqual(row(material), row(material), "New closures alone don't rebuild the row")
        var renamed = material
        renamed.title = "Fictional handout, revised"
        XCTAssertNotEqual(row(material), row(renamed))
        XCTAssertNotEqual(row(material), row(material, expanded: true))
    }
}
