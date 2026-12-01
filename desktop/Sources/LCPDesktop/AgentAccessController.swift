import Foundation
import LCPContextCore
import LCPContextServices

/// Settings > Agent access for one library. Agent tokens live only in memory while their
/// one-time sheet is open; they are never written to disk, the ledger or the Keychain.
@MainActor
final class AgentAccessController: ObservableObject {
    struct TokenPresentation: Identifiable {
        let id = UUID()
        let grantName: String
        let token: AgentToken
        let details: AgentConnectionDetails
    }

    unowned let sync: SyncController
    @Published private(set) var grants: [AgentGrantView] = []
    @Published private(set) var usage: [String: AgentGrantUsage] = [:]
    @Published private(set) var disclosureAccepted = false
    @Published private(set) var activity: String?
    @Published private(set) var publishing = false
    @Published var tokenToShow: TokenPresentation?
    @Published var errorMessage: String?
    @Published var notice: String?

    init(sync: SyncController) {
        self.sync = sync
        disclosureAccepted = (try? sync.makeAgentServices().0.disclosureAccepted) ?? false
    }

    func acceptDisclosure() {
        do {
            try sync.makeAgentServices().0.acceptDisclosure()
            disclosureAccepted = true
        } catch { errorMessage = error.localizedDescription }
    }

    func refresh() {
        guard sync.isSignedIn else { grants = []; return }
        perform(nil) { service in
            self.disclosureAccepted = service.disclosureAccepted
            self.grants = try await service.grants()
        }
    }

    /// `startDate` is local midnight of the chosen day, sent with this Mac's time zone.
    func create(name: String, classIDs: [UUID], startDate: Date?, password: String) {
        perform("Creating the grant…") { service in
            let start = startDate.map { day -> String in
                let formatter = ISO8601DateFormatter()
                formatter.timeZone = .current
                formatter.formatOptions = [.withInternetDateTime]
                return formatter.string(from: Calendar.current.startOfDay(for: day))
            }
            let created = try await service.createGrant(name: name, classIDs: classIDs, startDate: start, password: password)
            self.tokenToShow = TokenPresentation(grantName: created.name, token: created.token,
                                                 details: service.connectionDetails(for: created.token))
            self.grants = try await service.grants()
            await self.publishAll(manual: true, only: created.grantID)
        }
    }

    func rotate(_ grant: AgentGrantView, password: String) {
        perform("Rotating the token…") { service in
            let rotated = try await service.rotate(grant.id, password: password)
            self.tokenToShow = TokenPresentation(grantName: grant.summary.name, token: rotated.token,
                                                 details: service.connectionDetails(for: rotated.token))
            self.grants = try await service.grants()
            if grant.createdHere { await self.publishAll(manual: false, only: grant.id) }
        }
    }

    func revoke(_ grant: AgentGrantView) {
        perform("Revoking…") { service in
            try await service.revoke(grant.id)
            self.grants = try await service.grants()
            self.notice = "\(grant.summary.name) can no longer read your classes. The server deleted its share."
        }
    }

    func takeOver(_ grant: AgentGrantView, password: String) {
        perform("Taking over publishing…") { service in
            try await service.takeOverPublishing(grant.id, password: password)
            await self.publishAll(manual: true, only: grant.id)
        }
    }

    func loadUsage(_ grant: AgentGrantView) {
        perform(nil) { service in self.usage[grant.id] = try await service.usage(grant.id) }
    }

    func dismissToken() { tokenToShow = nil }

    func publishNow(_ grant: AgentGrantView? = nil) {
        Task { @MainActor in await publishAll(manual: true, only: grant?.id) }
    }

    func publishAll(manual: Bool, only grantID: String? = nil) async {
        guard !publishing else { return }
        guard sync.sharePublishingAllowed, let repository = sync.workspaceModel?.repository else {
            if manual { errorMessage = "Publishing waits until the current recording, restore or transfer finishes." }
            return
        }
        guard let publisher = try? sync.makeAgentServices().1 else { return }
        publishing = true
        defer { publishing = false }
        let state = repository.state
        let unavailable = Set(repository.unavailablePayloads.map(\.sha256))
        let task = Task.detached(priority: .utility) {
            try await publisher.publish(state: state, unavailablePayloads: unavailable, only: grantID) { try repository.verifiedPayloadData($0) }
        }
        do {
            let outcomes = try await task.value
            if manual, let failure = outcomes.compactMap({ outcome -> String? in
                if case .failed(let message) = outcome.result { return message }
                return nil
            }).first { errorMessage = failure }
        } catch {
            if manual { errorMessage = error.localizedDescription }
        }
        if let service = try? sync.makeAgentServices().0, let listed = try? await service.grants() { grants = listed }
    }

    private func perform(_ label: String?, _ work: @escaping @MainActor (AgentAccessService) async throws -> Void) {
        guard activity == nil else { return }
        errorMessage = nil
        if label != nil { notice = nil }
        activity = label ?? ""
        Task { @MainActor in
            defer { activity = nil }
            do { try await work(try sync.makeAgentServices().0) }
            catch { errorMessage = error.localizedDescription }
        }
    }
}
