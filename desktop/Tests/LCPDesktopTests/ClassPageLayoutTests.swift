import AppKit
import AVFoundation
import SwiftUI
import XCTest
@testable import LCPClient
import LCPContextCore
@testable import LCPContextServices
@testable import LCPDesktop

/// The class page has five tabs. Every control from the former eight tabs stays reachable:
/// Coursework moved into Plan, Capture into the Lectures header, History became Notes,
/// and Search Sources became the class search field.
@MainActor
final class ClassPageLayoutTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }

    private func makeModel() throws -> (WorkspaceModel, ClassEnrollment, ClassEnrollment) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-class-page-\(UUID())")
        roots.append(root)
        let model = WorkspaceModel(arguments: ["--profile-root", root.appendingPathComponent("Library").path])
        model.canvasSyncInterval = .manual
        let logic = ClassEnrollment(courseCode: "FICT 101", title: "Fictional Logic")
        let poetry = ClassEnrollment(courseCode: "FICT 202", title: "Fictional Poetry")
        model.mutate { $0.classes = [logic, poetry] }
        XCTAssertNil(model.errorMessage)
        return (model, logic, poetry)
    }

    // MARK: Tabs

    func testClassPageHasFiveTabsInOrder() {
        XCTAssertEqual(CourseSection.allCases, [.planner, .chat, .materials, .lectures, .notes])
        XCTAssertEqual(CourseSection.allCases.map(\.rawValue), ["Plan", "Chat", "Materials", "Lectures", "Notes"])
        XCTAssertEqual(Set(CourseSection.allCases.map(\.symbol)).count, 5)
    }

    func testDeepLinksLandOnTheirNewTabs() throws {
        let (model, logic, poetry) = try makeModel()

        // Class menu "New Note…" (formerly "New Study Note…") opens the Notes tab with the editor.
        model.newNote(for: logic.id)
        XCTAssertEqual(model.selection, .classDetail(logic.id))
        XCTAssertEqual(model.selectedClassSection, .notes)
        XCTAssertEqual(model.presentedEditor, .newActivity)
        model.presentedEditor = nil

        // The planner and chat deep links (openPlanner, openClassChat, openChatHistoryThread) run
        // showClassSection inside the app's workspace queue, which needs the running app.
        model.showClassSection(.planner, for: poetry.id)
        XCTAssertEqual(model.selection, .classDetail(poetry.id))
        XCTAssertEqual(model.selectedClassSection, .planner)

        model.showClassSection(.chat, for: logic.id)
        XCTAssertEqual(model.selection, .classDetail(logic.id))
        XCTAssertEqual(model.selectedClassSection, .chat)

        // An unknown class leaves the page as it is.
        model.showClassSection(.notes, for: UUID())
        XCTAssertEqual(model.selection, .classDetail(logic.id))
        XCTAssertEqual(model.selectedClassSection, .chat)

        // Former Coursework tab: its list and actions now live in Plan.
        model.openCoursework(for: poetry.id)
        XCTAssertEqual(model.selection, .classDetail(poetry.id))
        XCTAssertEqual(model.selectedClassSection, .planner)

        // Former Capture tab: recording now lives in the Lectures header.
        model.openClassRecording(for: logic.id)
        XCTAssertEqual(model.selection, .classDetail(logic.id))
        XCTAssertEqual(model.selectedClassSection, .lectures)

        // Former Search Sources tab: the class search field shows results over the current tab.
        model.selectClassSection(.materials)
        model.openClassSearch(for: logic.id, query: "inference")
        XCTAssertEqual(model.classPageContent, .search)
        XCTAssertEqual(model.selectedClassSection, .materials)
        model.clearClassSearch()
        XCTAssertEqual(model.classPageContent, .section(.materials))
    }

    func testDeepLinksAndClassChangesLeaveSearch() throws {
        let (model, logic, poetry) = try makeModel()
        model.selection = .classDetail(logic.id)
        model.selectClassSection(.lectures)
        model.searchText = "evidence"
        XCTAssertEqual(model.classPageContent, .search)

        model.selection = .classDetail(poetry.id)
        XCTAssertEqual(model.searchText, "")
        XCTAssertEqual(model.classPageContent, .section(.lectures))

        model.searchText = "evidence"
        model.showClassSection(.chat, for: poetry.id)
        XCTAssertEqual(model.classPageContent, .section(.chat))

        model.searchText = "evidence"
        model.selectClassSection(.notes)
        XCTAssertEqual(model.classPageContent, .section(.notes))
        XCTAssertEqual(model.searchText, "")
    }

    // MARK: Search field

    func testClassSearchShowsMaterialsLecturesAndNotesThenReturnsToTheTab() throws {
        let (model, logic, poetry) = try makeModel()
        let repository = try XCTUnwrap(model.repository)
        let file = roots[0].appendingPathComponent("syllabus.txt")
        try Data("Fictional syllabus: modus ponens evidence.".utf8).write(to: file)
        _ = try MaterialService(repository: repository).importMaterial(from: file, classID: logic.id)
        try repository.update {
            $0.activities.append(ActivityEntry(classID: logic.id, title: "Inference note", body: "Modus ponens evidence from section."))
            $0.activities.append(ActivityEntry(classID: poetry.id, title: "Other class", body: "Modus ponens evidence elsewhere."))
        }
        try addTranscript(repository, classID: logic.id, name: "Week 1 lecture", text: "Modus ponens evidence in lecture.")
        model.refresh()

        model.selection = .classDetail(logic.id)
        model.selectClassSection(.planner)
        XCTAssertEqual(model.classPageContent, .section(.planner))

        model.searchText = "modus evidence"
        XCTAssertEqual(model.classPageContent, .search)
        XCTAssertEqual(model.selectedClassSection, .planner, "Search must not replace the tab underneath")
        model.runSearch()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(Set(model.searchResults.map(\.sourceKind)), ["material", "activity", "transcript"])
        XCTAssertTrue(model.searchResults.allSatisfy { $0.citation.classID == logic.id })

        model.clearClassSearch()
        XCTAssertEqual(model.classPageContent, .section(.planner))
        XCTAssertTrue(model.searchResults.isEmpty)
        XCTAssertFalse(model.searchHasRun)

        // Whitespace alone is not a query.
        model.searchText = "   "
        XCTAssertEqual(model.classPageContent, .section(.planner))
    }

    // MARK: Plan absorbs Coursework

    func testPlanCourseworkListsEveryItemOnceWithFocusFirst() throws {
        let classID = UUID()
        let essay = CourseworkItem(classID: classID, title: "Essay draft", kind: "assignment", status: "not_started")
        let quiz = CourseworkItem(classID: classID, title: "Quiz 1", kind: "quiz", status: "graded")
        let canvasMaterial = UUID()
        let linked = CourseworkItem(classID: classID, title: "Problem set", kind: "assignment", status: "in_progress",
                                    sourceCitation: SourceCitation(classID: classID, sourceKind: "material", sourceID: canvasMaterial,
                                                                   revisionID: UUID(), payloadSHA256: "fictional", label: "Problem set"))
        let focus = [
            PlannerSource(id: canvasMaterial, classLabel: "FICT 101", title: "Problem set", kind: "assignment",
                          timing: "Due Fri", progress: "Canvas: unsubmitted", citation: nil, excerpt: ""),
            PlannerSource(id: essay.id, classLabel: "FICT 101", title: "Essay draft", kind: "assignment",
                          timing: "Due Mon", progress: "LCP: not started", citation: nil, excerpt: ""),
            PlannerSource(id: UUID(), classLabel: "FICT 101", title: "Unsaved Canvas reading", kind: "assignment",
                          timing: "Due Tue", progress: "Canvas: unsubmitted", citation: nil, excerpt: "")
        ]
        let list = ClassCourseworkList(items: [quiz, linked, essay], focus: focus)
        XCTAssertEqual(list.focused.map(\.title), ["Problem set", "Essay draft", "Unsaved Canvas reading"])
        XCTAssertEqual(list.focused.map { $0.item?.id }, [linked.id, essay.id, nil])
        XCTAssertEqual(list.others.map(\.title), ["Quiz 1"])
        let all = list.focused + list.others
        XCTAssertEqual(Set(all.compactMap { $0.item?.id }), [essay.id, quiz.id, linked.id])
        XCTAssertEqual(all.count, 4, "Each coursework item appears once")
        XCTAssertEqual(ClassCourseworkAction.allCases.map(\.title), ["Refresh Canvas", "Add Coursework…", "University Services…"])
    }

    // MARK: Notes

    func testCoverCountsNotes() throws {
        let (model, logic, _) = try makeModel()
        XCTAssertEqual(model.classCoverStats(for: logic.id), ["0 materials", "0 notes", "0 lectures"])
        try XCTUnwrap(model.repository).update {
            $0.activities.append(ActivityEntry(classID: logic.id, title: "First", body: "Fictional note."))
        }
        model.refresh()
        XCTAssertEqual(model.classCoverStats(for: logic.id), ["0 materials", "1 note", "0 lectures"])
    }

    // MARK: Materials

    func testMaterialsAddMenuOffersEveryImportActionAndHidesAnUnlinkedDriveLine() {
        var course = ClassEnrollment(courseCode: "FICT 101", title: "Fictional Logic")
        XCTAssertEqual(MaterialAddAction.actions(for: course).map(\.title),
                       ["Import Files…", "Add Web Link…", "University Services…", "Set Up Google Drive Folder"])
        XCTAssertNil(ClassDriveFolderLine(course: course, status: "No Google Drive folder linked."))

        course.driveFolder = ClassDriveFolder(for: course)
        XCTAssertEqual(MaterialAddAction.actions(for: course).map(\.title),
                       ["Import Files…", "Add Web Link…", "University Services…", "Retry Folder Setup"])
        XCTAssertEqual(ClassDriveFolderLine(course: course, status: "Connect Google Drive in Connections."),
                       .needsAttention(status: "Connect Google Drive in Connections."))

        course.driveFolder?.folderID = "fictional_Folder-1"
        XCTAssertEqual(MaterialAddAction.actions(for: course).map(\.title),
                       ["Import Files…", "Add Web Link…", "University Services…"])
        XCTAssertEqual(ClassDriveFolderLine(course: course, status: "FICT 101"),
                       .linked(name: "FICT 101", url: URL(string: "https://drive.google.com/drive/folders/fictional_Folder-1")))

        XCTAssertEqual(MaterialLibraryView.readLabel(for: "Week 1 handout"), "Read Week 1 handout")
    }

    // MARK: Lectures absorbs Capture

    func testRecordControlIdleRecordingAndInUseByAnotherClass() async throws {
        let (model, logic, poetry) = try makeModel()
        let staging = roots[0].appendingPathComponent("Capture")
        let config = CaptureConfiguration(stagingDirectory: staging.appendingPathComponent("Incoming"),
            catalogURL: staging.appendingPathComponent("classes.json"), leaseURL: staging.appendingPathComponent("capture.lock"), legacyBundleURLs: [])
        XCTAssertEqual(ClassRecordControl(model: model, enrollment: logic).phase, .unavailable)

        let recorder = try AudioRecorder(ingestManager: IngestManager(stagingDirectory: config.stagingDirectory),
            dependencies: .init(hasMicrophoneUsageDescription: { true }, authorizationStatus: { .authorized },
                requestAccess: { false }, makeRecorder: { url, _ in
                    try Data("Fictional lecture".utf8).write(to: url)
                    return SyntheticLectureRecorder()
                }))
        let coordinator = CaptureCoordinator(engine: recorder, configuration: config, compatibilityCheck: {})
        model.initializeCapture { coordinator }

        let idle = ClassRecordControl(model: model, enrollment: logic)
        XCTAssertEqual(idle.phase, .idle)
        XCTAssertTrue(idle.canRecord)
        XCTAssertEqual(idle.recordAccessibilityLabel, "Start recording for FICT 101")

        model.selection = .classDetail(logic.id)
        try await model.startLectureCapture(for: logic.id, route: .classDefault)
        let recording = ClassRecordControl(model: model, enrollment: logic)
        XCTAssertEqual(recording.phase, .recording)
        XCTAssertFalse(recording.canRecord)
        XCTAssertEqual(recording.elapsedLabel, formatDuration(coordinator.duration))

        let elsewhere = ClassRecordControl(model: model, enrollment: poetry)
        XCTAssertEqual(elsewhere.phase, .inUseElsewhere(owner: "FICT 101"))
        XCTAssertFalse(elsewhere.canRecord)
        XCTAssertEqual(elsewhere.inUseMessage, "Capture in use by FICT 101")

        coordinator.stop()
        XCTAssertEqual(ClassRecordControl(model: model, enrollment: poetry).phase, .awaitingDecision)
        try model.savePendingCapture()
        XCTAssertEqual(ClassRecordControl(model: model, enrollment: poetry).phase, .idle)
        XCTAssertTrue(ClassRecordControl(model: model, enrollment: poetry).canRecord)
        XCTAssertEqual(model.state.recordings.map(\.classID), [logic.id])
    }

    func testRecordControlKeepsTheRestoreGuard() throws {
        let (model, logic, _) = try makeModel()
        let staging = roots[0].appendingPathComponent("Capture")
        let config = CaptureConfiguration(stagingDirectory: staging.appendingPathComponent("Incoming"),
            catalogURL: staging.appendingPathComponent("classes.json"), leaseURL: staging.appendingPathComponent("capture.lock"), legacyBundleURLs: [])
        let recorder = try AudioRecorder(ingestManager: IngestManager(stagingDirectory: config.stagingDirectory),
            dependencies: .init(hasMicrophoneUsageDescription: { true }, authorizationStatus: { .authorized },
                requestAccess: { false }, makeRecorder: { _, _ in SyntheticLectureRecorder() }))
        model.initializeCapture { CaptureCoordinator(engine: recorder, configuration: config, compatibilityCheck: { throw CaptureError.permissionDenied }) }
        let control = ClassRecordControl(model: model, enrollment: logic)
        XCTAssertFalse(control.canRecord, "An incompatible recorder blocks Record exactly as on the Capture tab")
        XCTAssertNotNil(control.issue)
    }

    // MARK: Hosted page

    func testEveryTabAndSearchRenderAtTheMinimumWindowSize() async throws {
        _ = NSApplication.shared
        let (model, logic, _) = try makeModel()
        model.selection = .classDetail(logic.id)
        let window = NSWindow(contentViewController: NSHostingController(rootView: WorkspaceView(model: model)))
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.setContentSize(NSSize(width: 980, height: 660))
        window.orderBack(nil)
        let content = try XCTUnwrap(window.contentView)
        // SwiftUI text fields and borderless menus are AppKit views: the header's search field
        // and the cover's ⋯ "Class actions" menu (the first popup) appear on every tab.
        for section in CourseSection.allCases {
            model.selectClassSection(section)
            try await waitFor("\(section.rawValue) tab with the class header") {
                let views = self.viewSummary(in: content)
                // Class search covers material titles and filenames; there is no separate filter.
                return views.contains("field:Search class") && views.first { $0.hasPrefix("popup:") } == "popup:"
                    && !views.contains("field:Filter materials")
                    && views.filter { $0 == "field:Search class" }.count == 1
            }
        }
        model.selectClassSection(.materials)
        model.searchText = "fictional"
        try await waitFor("search replaces the tab") { model.classPageContent == .search }
        model.clearClassSearch()
        try await waitFor("back on Materials") { model.classPageContent == .section(.materials) }
    }

    // MARK: Hosted class search keys

    func testCommandFFocusesTheSearchFieldAndEscapeClearsIt() async throws {
        _ = NSApplication.shared
        let (model, logic, _) = try makeModel()
        model.selection = .classDetail(logic.id)
        model.selectClassSection(.notes)
        let window = NSWindow(contentViewController: NSHostingController(rootView: ClassSearchField(model: model, classLabel: logic.shortLabel)
            .frame(width: 320, height: 40)))
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(100))

        let commandF = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3))
        XCTAssertTrue(window.performKeyEquivalent(with: commandF), "⌘F is handled by the class search field")
        try await waitFor("⌘F focuses Search class") {
            model.classSearchFocused && (window.firstResponder as? NSTextView)?.isFieldEditor == true
        }

        model.searchText = "fictional"
        XCTAssertEqual(model.classPageContent, .search)
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        window.sendEvent(escape)
        try await waitFor("Escape clears the search") { model.searchText.isEmpty && !model.classSearchFocused }
        XCTAssertEqual(model.classPageContent, .section(.notes), "Escape returns to the tab underneath")
    }

    private func viewSummary(in view: NSView) -> [String] {
        var out: [String] = []
        if let field = view as? NSTextField, field.isEditable { out.append("field:\(field.placeholderString ?? "")") }
        if let popup = view as? NSPopUpButton { out.append("popup:\(popup.title)") }
        return out + view.subviews.flatMap { viewSummary(in: $0) }
    }

    private func waitFor(_ label: String, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        _ = try XCTUnwrap(condition() ? true : nil, label, file: file, line: line)
    }

    // MARK: Helpers

    private func addTranscript(_ repository: ContextRepository, classID: UUID, name: String, text: String) throws {
        var recording = LectureRecording(classID: classID, filename: name + ".m4a", sizeBytes: 123,
            sha256: String(repeating: "b", count: 64), capturedAt: Date(), acceptedJobID: name,
            status: LectureStatusFacts(transcriptAvailable: "available"))
        let cue = TranscriptCue(start: 0, end: 1, text: text)
        let raw: [String: Any] = ["schema_version": 1, "filename": recording.filename, "size_bytes": 123,
            "sha256": recording.sha256, "accepted_job_id": name,
            "cues": [["start": 0, "end": 1, "text": cue.text]]]
        let payload = try repository.storePayload(JSONSerialization.data(withJSONObject: raw, options: [.sortedKeys]), mediaType: "application/json")
        let revision = TranscriptRevision(recordingID: recording.id, acceptedJobID: name, content: payload, cues: [cue], duration: 1)
        recording.currentTranscriptRevisionID = revision.id
        let final = recording
        try repository.update { $0.recordings.append(final); $0.transcriptRevisions.append(revision) }
    }
}

private final class SyntheticLectureRecorder: AudioRecording {
    weak var delegate: (any AVAudioRecorderDelegate)?
    var currentTime: TimeInterval { 1 }
    func prepareToRecord() -> Bool { true }
    func record() -> Bool { true }
    func stop() {}
    func deleteRecording() -> Bool { true }
}
