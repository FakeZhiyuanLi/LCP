import AppKit
import AVFoundation
import SwiftUI
import XCTest
@testable import LCPClient
import LCPContextCore
@testable import LCPDesktop

/// Stage 2: the sidebar has four rows (Home, Chat, Planner, Connections) above the terms.
/// Every former row and control moved or merged; nothing was removed.
@MainActor
final class SidebarNavigationTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }

    private func makeModel(root existing: URL? = nil) throws -> (WorkspaceModel, ClassEnrollment, ClassEnrollment) {
        let root = existing ?? FileManager.default.temporaryDirectory.appendingPathComponent("LCP-sidebar-\(UUID())")
        if existing == nil { roots.append(root) }
        let model = WorkspaceModel(arguments: ["--profile-root", root.appendingPathComponent("Library").path])
        model.canvasSyncInterval = .manual
        if let logic = model.state.classes.first(where: { $0.courseCode == "FICT 101" }),
           let poetry = model.state.classes.first(where: { $0.courseCode == "FICT 202" }) {
            return (model, logic, poetry)
        }
        let logic = ClassEnrollment(courseCode: "FICT 101", title: "Fictional Logic")
        let poetry = ClassEnrollment(courseCode: "FICT 202", title: "Fictional Poetry")
        model.mutate { $0.classes = [logic, poetry] }
        return (model, logic, poetry)
    }

    // MARK: Rows

    func testSidebarTopRowsAreHomeChatPlannerConnections() throws {
        XCTAssertEqual(WorkspaceSidebarItem.primary.map(\.title), ["Home", "Chat", "Planner", "Connections"])
        XCTAssertEqual(WorkspaceSidebarItem.primary.map(\.route), [.home, .chat, .planner, .connections])
        let (model, logic, poetry) = try makeModel()
        // Arrow keys walk the four rows, then the classes. Capture is not a row.
        XCTAssertEqual(Array(model.sidebarRoutes.prefix(4)), [.home, .chat, .planner, .connections])
        XCTAssertEqual(Set(model.sidebarRoutes.dropFirst(4)), [.classDetail(logic.id), .classDetail(poetry.id)])
        XCTAssertEqual(model.sidebarRoutes.count, 6, "Recording Options is a sheet, not a row")
    }

    func testProposalsBadgeAndSectionAppearOnlyWhileProposalsArePending() throws {
        let (model, logic, _) = try makeModel()
        XCTAssertEqual(model.pendingProposalCount, 0)
        XCTAssertFalse(ConnectionsPageContent.showsProposals(state: model.state, showingReviewed: false))
        let proposal = AgentProposal(classID: logic.id, agentIdentity: "Fictional agent", idempotencyKey: "fictional-1",
                                     title: "Fictional note", body: "A fictional suggestion.")
        try XCTUnwrap(model.repository).update { $0.proposals.append(proposal) }
        model.refresh()
        XCTAssertEqual(model.pendingProposalCount, 1)
        XCTAssertTrue(ConnectionsPageContent.showsProposals(state: model.state, showingReviewed: false))
        try XCTUnwrap(model.repository).update { $0.proposals[0].state = "rejected" }
        model.refresh()
        XCTAssertEqual(model.pendingProposalCount, 0)
        XCTAssertFalse(ConnectionsPageContent.showsProposals(state: model.state, showingReviewed: false))
        // Reviewed proposals stay reachable from the Agents section.
        XCTAssertTrue(ConnectionsPageContent.showsProposals(state: model.state, showingReviewed: true))
    }

    // MARK: Saved routes

    func testEveryOldSavedRouteDecodesToItsNewPage() throws {
        let classID = UUID()
        let expected: [(String, WorkspaceRoute, WorkspaceRouteFocus?)] = [
            (#"{"welcome":{}}"#, .home, nil),
            (#"{"capture":{}}"#, .home, nil), // the Capture page became the Recording Options sheet
            (#"{"universityConnections":{}}"#, .connections, nil),
            (#"{"planner":{}}"#, .planner, nil),
            (#"{"universityChat":{}}"#, .chat, nil),
            (#"{"chatHistory":{}}"#, .chat, .savedChats),
            (#"{"classDetail":{"_0":"\#(classID.uuidString)"}}"#, .classDetail(classID), nil),
            (#"{"connections":{}}"#, .connections, nil),
            (#"{"review":{}}"#, .connections, .proposals),
        ]
        for (json, route, focus) in expected {
            let saved = try JSONDecoder().decode(SavedWorkspaceRoute.self, from: Data(json.utf8))
            XCTAssertEqual(saved.route, route, json)
            XCTAssertEqual(saved.focus, focus, json)
            XCTAssertEqual(try JSONDecoder().decode(WorkspaceRoute.self, from: Data(json.utf8)), route, json)
        }
        // Only the new form is written, and it reads back unchanged.
        for route in [WorkspaceRoute.home, .chat, .planner, .connections, .classDetail(classID)] {
            let data = try JSONEncoder().encode(route)
            let text = String(decoding: data, as: UTF8.self)
            for old in ["welcome", "universityChat", "chatHistory", "universityConnections", "review"] {
                XCTAssertFalse(text.contains(old), text)
            }
            XCTAssertEqual(try JSONDecoder().decode(WorkspaceRoute.self, from: data), route)
        }
        XCTAssertThrowsError(try JSONDecoder().decode(WorkspaceRoute.self, from: Data(#"{"unknown":{}}"#.utf8)))
    }

    func testAnExistingLibraryReopensOnTheEquivalentPage() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-sidebar-\(UUID())")
        roots.append(root)
        let (seeded, _, _) = try makeModel(root: root)
        let context = seeded.rootURL.appendingPathComponent("window-context.json")

        try Data(#"{"chatHistory":{}}"#.utf8).write(to: context)
        var (model, _, _) = try makeModel(root: root)
        XCTAssertEqual(model.selection, .chat)
        XCTAssertTrue(model.chatHistoryShown)
        XCTAssertEqual(String(decoding: try Data(contentsOf: context), as: UTF8.self), #"{"chat":{}}"#)

        try Data(#"{"review":{}}"#.utf8).write(to: context)
        (model, _, _) = try makeModel(root: root)
        XCTAssertEqual(model.selection, .connections)
        XCTAssertEqual(model.connectionsFocus, .proposals)

        try Data(#"{"capture":{}}"#.utf8).write(to: context)
        (model, _, _) = try makeModel(root: root)
        XCTAssertEqual(model.selection, .home)
    }

    // MARK: Entry points

    func testOldEntryPointsLandOnTheMergedPages() throws {
        let (model, logic, _) = try makeModel()
        XCTAssertEqual(WorkspaceViewMenuItem.allCases.map(\.title), ["Home", "Chat", "Planner", "Connections", "Recording Options…"])

        // Chat History (View menu, chat's Browse History) → Chat with saved chats shown.
        model.selection = .classDetail(logic.id)
        model.openChatHistory()
        XCTAssertEqual(model.selection, .chat)
        XCTAssertTrue(model.chatHistoryShown)
        model.showChat()
        XCTAssertEqual(model.selection, .chat)

        // Review Proposals → Connections, scrolled to proposals.
        model.showConnections(.proposals)
        XCTAssertEqual(model.selection, .connections)
        XCTAssertEqual(model.connectionsFocus, .proposals)
        // "Open Agent Connections" (chat, planner, Home) → Connections at the agents section.
        model.selection = .home
        model.showConnections(.agents)
        XCTAssertEqual(model.selection, .connections)
        XCTAssertEqual(model.connectionsFocus, .agents)
        // "Manage Connections" (Materials Drive line) → Connections at university accounts.
        model.selection = .classDetail(logic.id)
        model.showConnections(.university)
        XCTAssertEqual(model.selection, .connections)
        XCTAssertEqual(model.connectionsFocus, .university)
        // "Add BYOK Provider…" still opens its editor where you are.
        model.selection = .classDetail(logic.id)
        model.addBYOKProvider()
        XCTAssertEqual(model.presentedEditor, .newBYOKProvider)
        XCTAssertEqual(model.selection, .classDetail(logic.id))
        model.presentedEditor = nil

        // Opening a saved class chat still goes to that class's Chat tab.
        model.showClassSection(.chat, for: logic.id)
        XCTAssertEqual(model.selection, .classDetail(logic.id))
        XCTAssertEqual(model.selectedClassSection, .chat)
    }

    // MARK: Toolbar Record

    func testToolbarRecordStates() async throws {
        let (model, logic, poetry) = try makeModel()
        let root = roots[0]
        XCTAssertEqual(ToolbarRecordState(model: model).phase, .unavailable)

        var incompatible = false
        let configuration = CaptureConfiguration(stagingDirectory: root.appendingPathComponent("Incoming"),
            catalogURL: root.appendingPathComponent("classes.json"), leaseURL: root.appendingPathComponent("Capture/capture.lock"),
            legacyBundleURLs: [])
        model.captureConfiguration = configuration
        model.initializeCapture {
            let recorder = try AudioRecorder(ingestManager: IngestManager(stagingDirectory: configuration.stagingDirectory),
                dependencies: .init(hasMicrophoneUsageDescription: { true }, authorizationStatus: { .authorized },
                    requestAccess: { true }, makeRecorder: { url, _ in
                        try Data("Fictional lecture".utf8).write(to: url)
                        return ToolbarSyntheticRecorder()
                    }))
            return CaptureCoordinator(engine: recorder, configuration: configuration,
                                      compatibilityCheck: { if incompatible { throw CaptureError.incompatibleRecorder("Fictional incompatible recorder") } })
        }

        // Idle: the class on screen, else the last class recorded.
        model.selection = .classDetail(poetry.id)
        var state = ToolbarRecordState(model: model)
        XCTAssertEqual(state.phase, .idle)
        XCTAssertEqual(state.classID, poetry.id)
        XCTAssertTrue(state.canRecord(for: poetry.id))
        XCTAssertEqual(state.title, "Record")

        try await model.startLectureCapture(for: logic.id, route: .classDefault)
        model.selection = .home
        state = ToolbarRecordState(model: model)
        XCTAssertEqual(state.phase, .recording)
        XCTAssertEqual(state.title, formatDuration(model.capture?.duration ?? 0))
        XCTAssertTrue(state.showsRecordingDot)
        XCTAssertFalse(state.canRecord(for: poetry.id))

        model.stopCapture()
        state = ToolbarRecordState(model: model)
        XCTAssertEqual(state.phase, .pendingDecision)
        XCTAssertEqual(state.title, "1 recording to confirm")
        model.deferCaptureConfirmation()
        ToolbarRecordState(model: model).activate(model)
        XCTAssertNotNil(model.captureConfirmation, "The toolbar reopens the confirmation sheet")
        try model.savePendingCapture()

        state = ToolbarRecordState(model: model)
        XCTAssertEqual(state.phase, .idle)
        XCTAssertEqual(state.classID, logic.id, "With no class on screen, the last class recorded")

        incompatible = true
        model.capture?.reloadDestinations()
        state = ToolbarRecordState(model: model)
        XCTAssertEqual(state.phase, .blocked)
        XCTAssertFalse(state.canRecord(for: logic.id))
        XCTAssertEqual(state.issue, "Fictional incompatible recorder")
    }

    func testToolbarRecordWidthStaysSteadyWhileRecording() throws {
        let (model, _, _) = try makeModel()
        model.previewToolbarPhase = .recording
        let recording = ToolbarRecordState(model: model)
        // The elapsed time draws over a fixed template so the button doesn't resize every second.
        XCTAssertEqual(recording.widthTemplate, "00:00")
        XCTAssertEqual(recording.widthTemplate?.count, recording.title.count)
        XCTAssertEqual(ToolbarRecordState.widthTemplate(forElapsed: 3_725), "0:00:00")
        XCTAssertEqual(ToolbarRecordState.widthTemplate(forElapsed: 59), "00:00")
        for phase: ToolbarRecordState.Phase in [.idle, .pendingDecision, .blocked] {
            model.previewToolbarPhase = phase
            XCTAssertNil(ToolbarRecordState(model: model).widthTemplate)
        }
    }

    // MARK: Home and terms

    func testShowArchivedIsOnHomeAndNotInTheSidebar() throws {
        let (model, _, _) = try makeModel()
        let archived = ClassEnrollment(courseCode: "FICT 001", title: "Fictional Archive", archived: true)
        model.mutate { $0.classes.append(archived) }
        // Home's header holds what the sidebar's "+ Add" menu and Archived checkbox held.
        XCTAssertEqual(HomeControl.allCases.map(\.title), ["Show Archived", "New Term…", "New Class"])
        XCTAssertFalse(model.visibleClasses.contains { $0.id == archived.id })
        HomeControl.showArchived.perform(model)
        XCTAssertTrue(model.showArchived)
        XCTAssertTrue(model.visibleClasses.contains { $0.id == archived.id })
        HomeControl.showArchived.perform(model)
        XCTAssertFalse(model.showArchived)
        HomeControl.newTerm.perform(model)
        XCTAssertEqual(model.presentedEditor, .newTerm)
        model.presentedEditor = nil
        HomeControl.newClass.perform(model)
        XCTAssertEqual(model.presentedEditor, .newClass)
        // The sidebar's bottom keeps only Settings and the version footer.
        XCTAssertEqual(WorkspaceSidebarItem.footer, ["Settings"])
    }

    func testNewClassFromATermHeaderUsesThatTerm() throws {
        let (model, _, _) = try makeModel()
        let autumn = AcademicTerm(name: "Fictional Autumn"), spring = AcademicTerm(name: "Fictional Spring")
        model.mutate { $0.terms = [autumn, spring] }

        model.newClass(inTerm: autumn.id)
        XCTAssertEqual(model.presentedEditor, .newClassInTerm(autumn.id))
        let termID = ClassEditor.initialTermID(for: try XCTUnwrap(model.presentedEditor), state: model.state)
        XCTAssertEqual(termID, autumn.id)
        // The plain New Class… still defaults to the latest open term.
        XCTAssertEqual(ClassEditor.initialTermID(for: .newClass, state: model.state), spring.id)

        let saved = try XCTUnwrap(model.saveClass(ClassEnrollment(termID: termID, title: "Fictional Rhetoric"), existing: nil))
        XCTAssertEqual(model.state.classes.first { $0.id == saved.id }?.termID, autumn.id)
        XCTAssertEqual(model.visibleClassGroups.first { $0.term?.id == autumn.id }?.classes.map(\.title), ["Fictional Rhetoric"])
    }

    // MARK: Helpers

    private func waitFor(_ label: String, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        _ = try XCTUnwrap(condition() ? true : nil, label, file: file, line: line)
    }
}

private final class ToolbarSyntheticRecorder: AudioRecording {
    weak var delegate: (any AVAudioRecorderDelegate)?
    var currentTime: TimeInterval { 1 }
    func prepareToRecord() -> Bool { true }
    func record() -> Bool { true }
    func stop() {}
    func deleteRecording() -> Bool { true }
}
