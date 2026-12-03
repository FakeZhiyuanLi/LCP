import AppKit
import SwiftUI
import XCTest
import LCPContextCore
@testable import LCPContextServices
@testable import LCPDesktop

/// Build 120: plans stay until a new one succeeds, are marked out of date instead of discarded,
/// save once, and the page's width rule. Fictional classes and a fake provider only.
@MainActor
final class PlannerRedesignTests: XCTestCase {
    private var roots: [URL] = []

    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        PlannerFixtureReply.requests = []
        super.tearDown()
    }

    private struct Fixture {
        let model: WorkspaceModel
        let first: ClassEnrollment
        let second: ClassEnrollment
        let profile: AgentProviderProfile
        let session: PlannerSession
    }

    private func fixture() throws -> Fixture {
        PlannerFixtureReply.requests = []
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-planner-\(UUID())")
        roots.append(root)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PlannerFixtureReply.self]
        let profile = AgentProviderProfile(name: "Fictional tutor", baseURL: "https://planner-fixture.example.invalid/v1", model: "fixture")
        let providers = AgentProviders(profiles: { _ in [profile] }, apiKey: { _, _ in "fictional-key" },
                                       http: UniversityHTTP(configuration: configuration))
        let model = WorkspaceModel(arguments: ["--profile-root", root.path], agentProviders: providers)
        model.canvasSyncInterval = .manual
        let first = ClassEnrollment(courseCode: "FICT 101", title: "Fictional Logic")
        let second = ClassEnrollment(courseCode: "FICT 202", title: "Fictional Literature")
        try XCTUnwrap(model.repository).update {
            $0.classes = [first, second]
            $0.activities.append(ActivityEntry(classID: first.id, title: "Inference notes", body: "Construct a truth table."))
        }
        model.refresh()
        let session = model.plannerSession(for: nil)
        session.announce = { _ in }
        return Fixture(model: model, first: first, second: second, profile: profile, session: session)
    }

    private func makePlan(_ f: Fixture, action: String = "Draw the truth table.") async throws {
        let before = PlannerFixtureReply.requests.count
        f.session.generate(in: f.model, using: f.profile)
        try await waitFor("request sent") { PlannerFixtureReply.requests.count == before + 1 }
        PlannerFixtureReply.requests.last?.finish(action: action)
        try await waitFor("plan finished") { !f.session.isGenerating }
    }

    // MARK: Plans don't disappear

    func testASelectionChangeKeepsThePlanAndMarksItOutOfDate() async throws {
        let f = try fixture()
        try await makePlan(f)
        let plan = try XCTUnwrap(f.session.plan)
        XCTAssertEqual(f.session.planState(in: f.model), .current)
        XCTAssertEqual(Set(plan.classIDs), [f.first.id, f.second.id])

        f.session.selectClasses([f.first.id])
        XCTAssertEqual(f.session.plan?.id, plan.id, "Changing the classes keeps the plan")
        XCTAssertEqual(f.session.planState(in: f.model), .outOfDate(planClasses: ["FICT 101", "FICT 202"]))

        // Save still goes to the plan's own classes.
        XCTAssertTrue(f.session.save(in: f.model))
        let saved = f.model.state.activities.filter { $0.kind == "agent_plan" }
        XCTAssertEqual(Set(saved.map(\.classID)), [f.first.id, f.second.id])

        f.session.selectClasses([f.first.id, f.second.id])
        XCTAssertEqual(f.session.planState(in: f.model), .current)
    }

    func testAFailedRegenerationKeepsTheOldPlanWithTheError() async throws {
        let f = try fixture()
        var announced: [String] = []
        f.session.announce = { announced.append($0) }
        try await makePlan(f)
        let plan = try XCTUnwrap(f.session.plan)
        XCTAssertEqual(announced, ["Generating a study plan.", "Study plan ready. Review it before saving."])

        f.session.generate(in: f.model, using: f.profile)
        try await waitFor("second request") { PlannerFixtureReply.requests.count == 2 }
        XCTAssertEqual(f.session.plan?.id, plan.id, "The old plan stays visible while regenerating")
        XCTAssertEqual(f.session.phase, .waiting)
        XCTAssertNotNil(f.session.startedAt)
        PlannerFixtureReply.requests[1].fail(status: 401)
        try await waitFor("request failed") { !f.session.isGenerating }

        XCTAssertEqual(f.session.plan?.id, plan.id, "A failed request leaves the earlier plan")
        guard case let .error(message, details)? = f.session.notice else { return XCTFail("Expected an error notice") }
        XCTAssertTrue(message.hasPrefix("Couldn't make the plan."))
        XCTAssertTrue(message.hasSuffix("Your earlier plan is unchanged."))
        XCTAssertNotNil(details, "Copy Error Details has something to copy")
        XCTAssertFalse(try XCTUnwrap(details).contains("fictional-key"))
        XCTAssertEqual(announced.last, message)
        XCTAssertNil(f.session.phase)
    }

    func testAPlanThatFinishesAfterTheSelectionChangedIsKeptAsOutOfDate() async throws {
        let f = try fixture()
        f.session.generate(in: f.model, using: f.profile)
        try await waitFor("request sent") { PlannerFixtureReply.requests.count == 1 }
        f.session.selectClasses([f.second.id])
        PlannerFixtureReply.requests[0].finish(action: "Draw the truth table.")
        try await waitFor("plan finished") { !f.session.isGenerating }
        XCTAssertNotNil(f.session.plan, "The late plan is kept")
        XCTAssertNil(f.session.notice)
        XCTAssertEqual(f.session.planState(in: f.model), .outOfDate(planClasses: ["FICT 101", "FICT 202"]))
    }

    func testStopKeepsTheEarlierPlan() async throws {
        let f = try fixture()
        f.session.generate(in: f.model, using: f.profile)
        try await waitFor("request sent") { PlannerFixtureReply.requests.count == 1 }
        f.session.cancel()
        try await waitFor("stopped") { !f.session.isGenerating }
        XCTAssertNil(f.session.plan)
        XCTAssertEqual(f.session.notice, .info("Stopped."))

        try await makePlan(f)
        let plan = try XCTUnwrap(f.session.plan)
        f.session.generate(in: f.model, using: f.profile)
        try await waitFor("second request") { PlannerFixtureReply.requests.count == 3 }
        f.session.cancel()
        try await waitFor("stopped again") { !f.session.isGenerating }
        XCTAssertEqual(f.session.plan?.id, plan.id)
        XCTAssertEqual(f.session.notice, .info("Stopped. Your earlier plan is unchanged."))
    }

    func testABlankRequestSendsTheDefaultRequest() async throws {
        let f = try fixture()
        XCTAssertEqual(f.session.objective, "", "The editor starts empty")
        f.session.objective = "   "
        try await makePlan(f)
        let defaultRequest = ClassPlannerService.defaultObjective(acrossClasses: true)
        XCTAssertEqual(f.session.plan?.objective, defaultRequest)
        let input = try XCTUnwrap(PlannerFixtureReply.bodies.last?["input"] as? String)
        XCTAssertTrue(input.contains(defaultRequest))

        let classPlanner = f.model.plannerSession(for: f.first.id)
        classPlanner.announce = { _ in }
        classPlanner.generate(in: f.model, using: f.profile)
        try await waitFor("class request") { PlannerFixtureReply.requests.count == 2 }
        PlannerFixtureReply.requests[1].finish(action: "Draw the table.")
        try await waitFor("class plan") { classPlanner.plan != nil }
        XCTAssertEqual(classPlanner.plan?.objective, ClassPlannerService.defaultObjective(acrossClasses: false))
    }

    func testArchivingAClassHidesThePlanWithAReason() async throws {
        let f = try fixture()
        try await makePlan(f)
        f.model.mutate { state in
            let index = state.classes.firstIndex { $0.id == f.second.id }!
            state.classes[index].archived = true
        }
        XCTAssertEqual(f.session.planState(in: f.model),
                       .hidden(reason: "Your last plan was hidden because FICT 202 was archived. Restore the class to see it again."))
        XCTAssertNotNil(f.session.plan)
        // Notes are immutable, so only a class without notes can be removed from the library.
        f.model.mutate { $0.classes.removeAll { $0.id == f.second.id } }
        XCTAssertFalse(f.model.state.classes.contains { $0.id == f.second.id })
        XCTAssertEqual(f.session.planState(in: f.model), .hidden(reason: "Your last plan was hidden because FICT 202 was deleted."))
    }

    // MARK: Saving

    func testASecondSaveOfTheSamePlanIsRefused() async throws {
        let f = try fixture()
        try await makePlan(f)
        XCTAssertNil(f.session.plan?.savedAt)
        XCTAssertTrue(f.session.save(in: f.model))
        XCTAssertNotNil(f.session.plan?.savedAt)
        XCTAssertFalse(f.session.save(in: f.model))
        XCTAssertEqual(f.model.state.activities.filter { $0.kind == "agent_plan" }.count, 2, "One note per class, once")

        // A new plan can be saved again.
        try await makePlan(f, action: "Compare the narrators.")
        XCTAssertNil(f.session.plan?.savedAt)
        XCTAssertTrue(f.session.save(in: f.model))
        XCTAssertEqual(f.model.state.activities.filter { $0.kind == "agent_plan" }.count, 4)
    }

    // MARK: Disabled reasons

    func testGenerateSaysWhyItIsUnavailable() throws {
        let f = try fixture()
        XCTAssertEqual(f.session.generateBlocker(in: f.model, profilesLoaded: false, hasProfile: false), "Loading your AI services…")
        XCTAssertEqual(f.session.generateBlocker(in: f.model, profilesLoaded: true, hasProfile: false), "Connect an AI service first.")
        XCTAssertNil(f.session.generateBlocker(in: f.model, profilesLoaded: true, hasProfile: true))
        f.session.selectClasses([])
        XCTAssertEqual(f.session.generateBlocker(in: f.model, profilesLoaded: true, hasProfile: true), "Check at least one class.")
        f.model.mutate { state in
            for index in state.classes.indices { state.classes[index].archived = true }
        }
        XCTAssertTrue(f.model.activeClasses.isEmpty)
        XCTAssertEqual(f.session.generateBlocker(in: f.model, profilesLoaded: true, hasProfile: true), "Add a class to start planning.")
    }

    // MARK: Layout

    func testTwoColumnsFromEightHundredPointsOfContent() {
        let inset = WorkspaceLayout.pageInset
        XCTAssertEqual(PlannerLayout.contentWidth(viewportWidth: 2_000), WorkspaceLayout.pageWidth - 2 * inset, "Capped like Home")
        XCTAssertTrue(PlannerLayout.usesTwoColumns(viewportWidth: 800 + 2 * inset))
        XCTAssertFalse(PlannerLayout.usesTwoColumns(viewportWidth: 800 + 2 * inset - 1))
        XCTAssertTrue(PlannerLayout.usesTwoColumns(viewportWidth: 2_000))
        // The 980 pt minimum window leaves about 750 pt beside the sidebar: one column.
        XCTAssertFalse(PlannerLayout.usesTwoColumns(viewportWidth: 750))
        XCTAssertEqual(PlannerLayout.contextWidth, 290)
    }

    func testOneColumnPutsTheRequestAndPlanAboveComingUp() {
        XCTAssertEqual(PlannerLayout.oneColumnOrder, [.classes, .request, .plan, .comingUp])
        let spoken = PlannerLayout.Section.allCases.sorted { PlannerLayout.voiceOverPriority($0) > PlannerLayout.voiceOverPriority($1) }
        XCTAssertEqual(spoken.first, .request, "VoiceOver reads the request first")
        XCTAssertEqual(spoken, [.request, .plan, .classes, .comingUp])
    }

    // MARK: Shared editor

    func testTheSharedEditorKeepsChatsDefaults() {
        let chat = ChatDraftTextView()
        XCTAssertFalse(chat.tabMovesFocus)
        chat.isEditable = true
        chat.insertTab(nil)
        XCTAssertEqual(chat.string, "\t", "Chat's editor still types a tab")

        let planner = ChatDraftTextView()
        planner.tabMovesFocus = true
        planner.isEditable = true
        planner.insertTab(nil)
        XCTAssertEqual(planner.string, "", "The planner's editor moves focus instead")
        var binding = ""
        let editor = ChatDraftEditor(text: Binding(get: { binding }, set: { binding = $0 }), isEditable: true, acceptsFiles: false,
                                     attach: { _ in false }, fileHover: { _ in })
        XCTAssertEqual(editor.accessibilityLabel, "Chat message")
        XCTAssertFalse(editor.tabMovesFocus)
        XCTAssertNil(editor.fill)
    }

    func testPlannerPreviewFixturesNeedADemoLibrary() throws {
        let f = try fixture()
        XCTAssertFalse(f.model.allowsSyntheticDiagnostics)
        f.model.applySyntheticPlannerPreview(state: "unsaved", classScope: false)
        XCTAssertNil(f.session.plan, "A normal launch never reaches the fixture")
        XCTAssertFalse(f.session.isGenerating)
    }

    private func waitFor(_ label: String, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        _ = try XCTUnwrap(condition() ? true : nil, label, file: file, line: line)
    }
}

private final class PlannerFixtureReply: URLProtocol, @unchecked Sendable {
    @MainActor static var requests: [PlannerFixtureReply] = []
    @MainActor static var bodies: [[String: Any]] = []
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "planner-fixture.example.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body = Self.read(request)
        Task { @MainActor in
            Self.bodies.append(body)
            Self.requests.append(self)
        }
    }
    override func stopLoading() {}

    func finish(action: String) {
        let step = ["source": "S1", "action": action, "why": "Practice the exercise.", "doneWhen": "each row is complete.", "evidence": "truth table"]
        let answer = try! JSONEncoder().encode(["steps": [step]])
        respond(status: 200, data: try! JSONEncoder().encode(["output_text": String(decoding: answer, as: UTF8.self)]))
    }

    func fail(status: Int) {
        respond(status: status, data: Data(#"{"error":{"message":"Fictional key rejected."}}"#.utf8))
    }

    private func respond(status: Int, data: Data) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func read(_ request: URLRequest) -> [String: Any] {
        var data = request.httpBody
        if data == nil, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 16_384)
            var collected = Data()
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                collected.append(buffer, count: count)
            }
            data = collected
        }
        return data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }
}
