import Combine
import Foundation
import LCPContextCore
import LCPContextServices
import SwiftUI

/// One workspace keeps a university planner and a separate planner for each class.
///
/// A plan stays until a new one succeeds: changing the classes, a failed or stopped request, or a
/// plan that arrives after the selection changed never removes it. A plan whose classes differ
/// from the selection is shown as out of date and still saves to its own classes.
@MainActor
final class PlannerSession: ObservableObject {
    struct Plan: Identifiable {
        let id = UUID()
        let result: ClassPlanResult
        /// The request that was sent (the default request when the editor was blank).
        let objective: String
        let profile: AgentProviderProfile
        var generatedAt = Date()
        var savedAt: Date?
        var classIDs: [UUID] { result.context.classIDs }
    }

    enum Phase: Equatable {
        case gathering, waiting
    }

    /// What the page shows for the current plan.
    enum PlanState: Equatable {
        case none
        case current
        /// The plan's classes differ from the selection. Labels name the classes it was made for.
        case outOfDate(planClasses: [String])
        /// A class in the plan was archived or deleted, so the plan is hidden.
        case hidden(reason: String)
    }

    enum Notice: Equatable {
        case error(String, details: String?)
        case info(String)

        var text: String {
            switch self {
            case .error(let text, _), .info(let text): text
            }
        }
    }

    let classID: UUID?
    /// The editor's text. It starts empty; a blank request sends the default request.
    @Published var objective = ""
    @Published var selectedProfileID: UUID?
    @Published private(set) var selectedClassIDs: Set<UUID>?
    @Published private(set) var plan: Plan?
    @Published private(set) var notice: Notice?
    @Published private(set) var phase: Phase?
    @Published private(set) var startedAt: Date?
    @Published private var task: Task<Void, Never>?
    var isGenerating: Bool { task != nil }
    var status: String? { notice?.text }
    /// VoiceOver announcements. Tests replace it to read what was announced.
    var announce: (String) -> Void = { message in
        AccessibilityNotification.Announcement(message).post()
    }

    init(classID: UUID?) {
        self.classID = classID
    }

    func classIDs(in model: WorkspaceModel) -> [UUID] {
        if let classID { return model.state.classes.contains { $0.id == classID } ? [classID] : [] }
        let active = model.activeClasses.map(\.id)
        guard let selectedClassIDs else { return active }
        return active.filter(selectedClassIDs.contains)
    }

    /// Changing the classes keeps the plan; it is shown as out of date when its classes differ.
    func selectClasses(_ ids: Set<UUID>) {
        guard classID == nil, ids != selectedClassIDs else { return }
        selectedClassIDs = ids
    }

    func planState(in model: WorkspaceModel) -> PlanState {
        guard let plan else { return .none }
        let classes = Dictionary(uniqueKeysWithValues: model.state.classes.map { ($0.id, $0) })
        let labels = plan.result.context.classLabels
        for (index, id) in plan.classIDs.enumerated() {
            let label = classes[id]?.shortLabel ?? (labels.indices.contains(index) ? Self.shortLabel(labels[index]) : "A class")
            guard let course = classes[id] else {
                return .hidden(reason: "Your last plan was hidden because \(label) was deleted.")
            }
            if course.archived {
                return .hidden(reason: "Your last plan was hidden because \(label) was archived. Restore the class to see it again.")
            }
        }
        guard Set(plan.classIDs) == Set(classIDs(in: model)) else {
            return .outOfDate(planClasses: plan.classIDs.compactMap { classes[$0]?.shortLabel })
        }
        return .current
    }

    /// Why Generate Plan is unavailable, or nil when it can run. `profilesLoaded` is false while
    /// the AI services are still loading.
    func generateBlocker(in model: WorkspaceModel, profilesLoaded: Bool, hasProfile: Bool) -> String? {
        if model.restorePending { return "Wait for the library restore to finish." }
        if classID == nil && model.activeClasses.isEmpty { return "Add a class to start planning." }
        if classIDs(in: model).isEmpty { return classID == nil ? "Check at least one class." : "This class is no longer in the library." }
        if !profilesLoaded { return "Loading your AI services…" }
        if !hasProfile { return "Connect an AI service first." }
        return nil
    }

    func generate(in model: WorkspaceModel, using profile: AgentProviderProfile) {
        guard !isGenerating, !model.restorePending, let repository = model.repository else { return }
        let ids = classIDs(in: model)
        let request = ClassPlannerService.request(for: objective, acrossClasses: classID == nil)
        guard !ids.isEmpty else { return }
        if classID == nil { selectedClassIDs = Set(ids) }
        notice = nil
        phase = .gathering
        startedAt = Date()
        announce("Generating a study plan.")
        let root = model.rootURL
        let providers = model.agentProviders
        let diagnostics = AgentRequestDiagnostics()
        task = Task { [weak model] in
            defer {
                task = nil
                phase = nil
                startedAt = nil
            }
            var stage = AgentRequestDiagnostics.ChatStage.credential
            do {
                try Task.checkCancellation()
                diagnostics.chatStage(stage)
                let key = try await providers.apiKey(root, profile)
                try Task.checkCancellation()
                stage = .context
                diagnostics.chatStage(stage)
                let result = try await ClassPlannerService(repository: repository, http: providers.http)
                    .generate(classIDs: ids, objective: request, profile: profile, apiKey: key, onRequestReady: {
                        stage = .generation
                        diagnostics.chatStage(.generation)
                        self.phase = .waiting
                    })
                try Task.checkCancellation()
                guard let model, model.rootURL == root, model.repository === repository else { return }
                // A plan that finishes after the selection changed is kept; the page marks it out of date.
                plan = Plan(result: result, objective: request, profile: profile)
                announce("Study plan ready. Review it before saving.")
            } catch {
                if Task.isCancelled || error is CancellationError {
                    notice = .info(plan == nil ? "Stopped." : "Stopped. Your earlier plan is unchanged.")
                    announce(notice?.text ?? "Stopped.")
                } else {
                    let providerError = error as? AgentProviderError
                    diagnostics.chatStage(stage, failed: true, error: providerError)
                    let message = "Couldn't make the plan. " + error.localizedDescription
                        + (plan == nil ? "" : " Your earlier plan is unchanged.")
                    notice = .error(message, details: diagnostics.supportDetails(stage: stage, error: providerError))
                    announce(message)
                }
            }
        }
    }

    func cancel() { task?.cancel() }

    /// Saves the plan once, to its own classes. A second save of the same plan is refused.
    @discardableResult
    func save(in model: WorkspaceModel) -> Bool {
        guard var current = plan, current.savedAt == nil else { return false }
        let result = current.result
        guard model.saveAgentPlan(classIDs: current.classIDs, objective: current.objective, plan: result.response.text,
                                  profile: current.profile, context: result.context, generatedLocally: result.isLocalReply) else {
            return false
        }
        current.savedAt = Date()
        plan = current
        return true
    }

    func dismissNotice() { notice = nil }

    /// "ICS 46: Data Structures" → "ICS 46", for a plan's class label after the class is gone.
    private static func shortLabel(_ label: String) -> String {
        label.components(separatedBy: ": ").first ?? label
    }

    // MARK: Synthetic previews

    /// Synthetic previews only (`--demo` with a temporary library): shows a fixture state.
    func applyPreview(plan: Plan?, notice: Notice?, generating: Phase?, startedAt: Date?, selection: Set<UUID>?, objective: String) {
        self.plan = plan
        self.notice = notice
        self.objective = objective
        if let selection { selectedClassIDs = selection }
        if let generating {
            phase = generating
            self.startedAt = startedAt
            task = Task { try? await Task.sleep(for: .seconds(3_600)) }
        }
    }
}
