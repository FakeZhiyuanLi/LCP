import AppKit
import Combine
import Foundation
import LCPContextCore
import LCPContextServices
import SystemConfiguration

/// Settings > Sync state for one library: account actions, automatic backup and restore into a
/// new library. Work runs off the main actor; the UI only observes published state.
@MainActor
final class SyncController: ObservableObject {
    let root: URL
    let isDemoProfile: Bool
    @Published var serverText = ""
    @Published private(set) var binding: SyncLedger.Binding?
    @Published private(set) var isSignedIn = false
    @Published private(set) var activity: String?
    @Published var errorMessage: String?
    @Published var notice: String?
    @Published private(set) var lastBackupAt: Date?
    @Published private(set) var lastStatus: String?
    @Published private(set) var backupRunning = false
    @Published private(set) var restoreRunning = false
    @Published private(set) var devices: [SyncDevice] = []
    @Published private(set) var accountInfo: SyncAccountInfo?
    @Published private(set) var restoreLibraries: [SyncLibrarySummary] = []
    /// A sign-up prepared on this Mac, waiting for the student to confirm saving its recovery secret.
    @Published private(set) var pendingRegistration: SyncPendingRegistration?
    var recoverySecretToShow: String? { pendingRegistration?.recoverySecret.displayString }
    /// Another Mac posted to this library's backups; automatic backup waits for the student.
    @Published private(set) var backupConflict = false
    @Published var needsRecoverySecretToSignIn = false
    @Published var pendingRestoreChoice: PendingRestore?
    @Published private(set) var unavailableAfterRestore: [SyncUnavailableTranscript] = []

    struct PendingRestore: Identifiable {
        let id = UUID()
        let plan: SyncRestorePlan
        let newRoot: URL
    }

    private weak var workspace: WorkspaceModel?
    /// Settings > Agent access for this library; it shares this controller's account and ledger.
    lazy var agentAccess = AgentAccessController(sync: self)
    private var ledger: SyncLedger?
    private let secrets: SyncSecretStore
    private let configuration: URLSessionConfiguration
    private let kdf: Argon2id.Parameters
    private var scheduler: SyncAutoBackupScheduler?
    private var backupTask: Task<SyncBackupResult, Error>?
    private var subscriptions = Set<AnyCancellable>()

    init(root: URL, isDemoProfile: Bool, secrets: SyncSecretStore? = nil,
         configuration: URLSessionConfiguration = .ephemeral, kdf: Argon2id.Parameters = .sync) {
        self.root = root
        self.isDemoProfile = isDemoProfile
        self.secrets = secrets ?? KeychainSyncSecretStore(libraryRoot: root)
        self.configuration = configuration
        self.kdf = kdf
        if !isDemoProfile, FileManager.default.fileExists(atPath: root.appendingPathComponent(SyncLedger.filename).path) {
            ledger = try? SyncLedger(libraryRoot: root)
        }
        reloadState()
    }

    func attach(to workspace: WorkspaceModel) {
        self.workspace = workspace
        guard !isDemoProfile else { return }
        let scheduler = SyncAutoBackupScheduler(
            canRun: { [weak self, weak workspace] in
                guard let self, let workspace else { return false }
                return self.isSignedIn && !self.restoreRunning && self.activity == nil && workspace.syncBackupAllowed
            },
            run: { [weak self] in await self?.runBackup(manual: false) })
        self.scheduler = scheduler
        workspace.$state.map(\.revision).removeDuplicates().dropFirst()
            .sink { [weak scheduler] _ in scheduler?.revisionChanged() }.store(in: &subscriptions)
        workspace.$libraryTransfer.combineLatest(workspace.$captureIsRecording)
            .sink { [weak scheduler] transfer, recording in
                if transfer == nil && !recording { scheduler?.gateMayHaveOpened() }
            }.store(in: &subscriptions)
        if isSignedIn {
            scheduler.start()
            scheduler.revisionChanged()
        }
    }

    func close() {
        scheduler?.stop()
        scheduler = nil
        backupTask?.cancel()
        subscriptions.removeAll()
    }

    func cancelAutomaticBackup() { backupTask?.cancel() }

    var serverLocked: Bool { binding != nil }
    var effectiveServerText: String { binding?.serverURL ?? serverText }

    // MARK: Account actions

    /// Prepares keys and the recovery secret on this Mac. The account is created only when the
    /// student confirms saving the secret (`confirmRecoverySecretSaved`).
    func signUp(inviteCode: String, username: String, password: String) {
        perform("Preparing your account…") { service in
            self.pendingRegistration = try await service.prepareRegistration(inviteCode: inviteCode, username: username,
                                                                             password: password)
        }
    }

    func confirmRecoverySecretSaved() {
        guard let pending = pendingRegistration else { return }
        perform("Creating your account…") { service in
            defer { self.pendingRegistration = nil }
            try await service.completeRegistration(pending)
            self.notice = "Signed up. This library now backs up automatically."
        }
    }

    func cancelSignUp() {
        pendingRegistration = nil
        notice = "Sign-up cancelled. No account was created."
    }

    func signIn(username: String, password: String, recoverySecret: String?) {
        perform("Signing in…") { service in
            do {
                try await service.signIn(username: username, password: password, recoverySecret: recoverySecret)
                self.needsRecoverySecretToSignIn = false
                self.notice = "Signed in. This library now backs up automatically."
            } catch SyncAccountError.passwordWrapOutOfDate {
                self.needsRecoverySecretToSignIn = true
                throw SyncAccountError.passwordWrapOutOfDate
            }
        }
    }

    func signOut() {
        perform("Signing out…") { service in
            try await service.signOut()
            self.devices = []
            self.accountInfo = nil
            self.notice = "Signed out. Automatic backup is off until you sign in again."
        }
    }

    func completeReset(code: String, recoverySecret: String, newPassword: String) {
        perform("Resetting your password…") { service in
            try await service.completeReset(code: code, recoverySecret: recoverySecret, newPassword: newPassword)
            self.notice = "Password reset. This Mac is signed in with your new password."
        }
    }

    func changePassword(current: String, new: String) {
        perform("Changing your password…") { service in
            try await service.changePassword(current: current, new: new)
            self.notice = "Password changed. Other Macs must sign in again, and each agent needs a rotated token (\(SettingsSection.agentSharing.path))."
            await self.agentAccess.publishAll(manual: false)
        }
    }

    func deleteAccount(username: String, password: String) {
        perform("Requesting account deletion…") { service in
            let due = try await service.deleteAccount(username: username, password: password)
            self.devices = []
            self.accountInfo = nil
            self.notice = "Deletion requested. The server deletes the account and its backups on \(due.formatted(date: .abbreviated, time: .shortened)) unless the operator cancels it."
        }
    }

    func refreshAccount() {
        guard isSignedIn, activity == nil else { return }
        perform(nil) { service in
            self.accountInfo = try await service.accountInfo()
            self.devices = try await service.devices()
        }
    }

    func revokeDevice(_ device: SyncDevice, password: String) {
        perform("Revoking \(device.name)…") { service in
            try await service.revokeDevice(device.deviceID, password: password)
            self.devices = try await service.devices()
            self.notice = "\(device.name) can no longer use this account."
        }
    }

    // MARK: Backup

    func backUpNow() {
        Task { @MainActor in await runBackup(manual: true) }
    }

    /// After another Mac posted to this library's backups: make this Mac's copy the newest backup.
    func backUpAnyway() {
        Task { @MainActor in await runBackup(manual: true, overrideConflict: true) }
    }

    func runBackup(manual: Bool, overrideConflict: Bool = false) async {
        guard !isDemoProfile, !backupRunning, let workspace, let repository = workspace.repository, let ledger else { return }
        guard workspace.syncBackupAllowed, !restoreRunning else {
            if manual { errorMessage = "Backup waits until the current recording, restore or transfer finishes." }
            return
        }
        guard let server = try? SyncServerURL(effectiveServerText) else { return }
        let engine = SyncBackupEngine(client: client(server), ledger: ledger, secrets: secrets, isDemoProfile: isDemoProfile)
        let state = repository.state
        backupRunning = true
        if manual { errorMessage = nil }
        // Projection, sealing and uploads run off the main actor; payload reads need no actor.
        let task = Task.detached(priority: .utility) {
            try await engine.backUp(state: state, overrideConflict: overrideConflict) { try repository.verifiedPayloadData($0) }
        }
        backupTask = task
        defer { backupRunning = false; backupTask = nil }
        do {
            let result = try await task.value
            let status = result.upToDate ? "Up to date." : "Backed up \(result.uploadedPayloads) new transcript\(result.uploadedPayloads == 1 ? "" : "s")."
            try? ledger.setStatus(status)
        } catch is CancellationError {
            try? ledger.setStatus("Backup paused for a library transfer; it will run again.")
            reloadState()
            return
        } catch {
            try? ledger.setStatus("Last backup failed: \(error.localizedDescription)")
            if manual { errorMessage = error.localizedDescription }
        }
        reloadState()
        // Agent shares follow each backup run, under the same gate.
        if isSignedIn { await agentAccess.publishAll(manual: false) }
    }

    // MARK: Agent access support

    var workspaceModel: WorkspaceModel? { workspace }

    /// Publishing waits for the same things as backup: a restore, a capture or another transfer.
    var sharePublishingAllowed: Bool {
        !isDemoProfile && isSignedIn && !restoreRunning && (workspace?.syncBackupAllowed ?? false)
    }

    var thisDeviceID: String? { ledger?.deviceID }

    func makeAgentServices() throws -> (AgentAccessService, AgentSharePublisher) {
        guard !isDemoProfile else { throw SyncError.demoProfile }
        guard isSignedIn, let ledger else { throw SyncError.notSignedIn }
        let account = try accountService()
        let publisher = AgentSharePublisher(client: account.client, ledger: ledger, secrets: secrets, isDemoProfile: isDemoProfile)
        return (AgentAccessService(account: account, ledger: ledger, isDemoProfile: isDemoProfile), publisher)
    }

    // MARK: Restore into a new library

    func loadRestoreLibraries() {
        perform("Loading backups…") { _ in
            let service = try self.restoreService()
            self.restoreLibraries = try await service.libraries()
        }
    }

    func restore(libraryID: String) {
        guard let workspace else { return }
        let panel = NSSavePanel()
        panel.title = "Create a Library from LCP Sync"
        panel.nameFieldStringValue = "LCP Restored Library"
        panel.message = "Choose a new folder name. LCP verifies every transcript before opening the restored library. This library is not changed."
        guard panel.runModal() == .OK, let newRoot = panel.url?.standardizedFileURL else { return }
        guard !FileManager.default.fileExists(atPath: newRoot.path), newRoot != workspace.rootURL.standardizedFileURL else {
            errorMessage = "Choose a new folder name; existing folders are never replaced."
            return
        }
        restoreRunning = true
        scheduler?.stop()
        backupTask?.cancel()
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-Sync-Restore-\(UUID().uuidString)", isDirectory: true)
        perform("Downloading and verifying your backup…") { _ in
            do {
                let service = try self.restoreService()
                let plan = try await service.prepare(libraryID: libraryID, workDirectory: work)
                if plan.fitsLimit {
                    try self.install(plan, into: newRoot, currentRevisionsOnly: false)
                } else if plan.currentOnlyFitsLimit {
                    self.pendingRestoreChoice = PendingRestore(plan: plan, newRoot: newRoot)
                } else {
                    try? FileManager.default.removeItem(at: work)
                    throw SyncError.restoreTooLarge(estimatedBytes: plan.currentOnlyEstimatedBytes, limit: plan.stateLimit)
                }
            } catch {
                try? FileManager.default.removeItem(at: work)
                self.finishRestore()
                throw error
            }
        }
    }

    func resolveRestoreChoice(currentRevisionsOnly: Bool) {
        guard let pending = pendingRestoreChoice else { return }
        pendingRestoreChoice = nil
        guard currentRevisionsOnly else {
            try? FileManager.default.removeItem(at: pending.plan.payloadDirectory)
            finishRestore()
            notice = "Restore cancelled. Nothing was written."
            return
        }
        do { try install(pending.plan, into: pending.newRoot, currentRevisionsOnly: true) }
        catch { errorMessage = error.localizedDescription; finishRestore() }
    }

    private func install(_ plan: SyncRestorePlan, into newRoot: URL, currentRevisionsOnly: Bool) throws {
        guard let workspace, let sourceLedger = ledger else { throw SyncError.notSignedIn }
        try workspace.startSyncRestore { [weak self] verifyCanCommit in
            defer {
                try? FileManager.default.removeItem(at: plan.payloadDirectory)
                self?.finishRestore()
            }
            guard !FileManager.default.fileExists(atPath: newRoot.path) else {
                throw DesktopUIError.message("Choose a new folder name; existing folders are never replaced.")
            }
            let restored = try ContextRepository(rootURL: newRoot)
            try await SyncRestoreService.install(plan, into: restored, currentRevisionsOnly: currentRevisionsOnly,
                                                 beforeCommit: verifyCanCommit)
            // The restored library is bound to the same account under its own library ID and signs in
            // as its own device; no token or key is copied.
            try SyncAccountService.bindRestoredLibrary(from: sourceLedger, to: try SyncLedger(libraryRoot: newRoot))
            let oldRoot = workspace.rootURL
            let unavailable = plan.unavailable
            workspace.openRecoveredLibrary(restored)
            workspace.sync?.unavailableAfterRestore = unavailable
            let missing = unavailable.isEmpty ? "" : " \(unavailable.count) transcript\(unavailable.count == 1 ? " was" : "s were") unavailable; see \(SettingsSection.lcpSync.path)."
            workspace.notice = "Restored from LCP Sync into a new library. The previous library remains at \(oldRoot.path). Sign in to LCP Sync in \(SettingsSection.lcpSync.path) to back up the restored library.\(missing)"
        }
    }

    private func finishRestore() {
        restoreRunning = false
        activity = nil
        if isSignedIn { scheduler?.start() }
    }

    // MARK: Helpers

    private func perform(_ label: String?, _ work: @escaping @MainActor (SyncAccountService) async throws -> Void) {
        guard activity == nil else { return }
        errorMessage = nil
        notice = nil
        activity = label ?? ""
        Task { @MainActor in
            defer {
                activity = nil
                reloadState()
            }
            do { try await work(try accountService()) }
            catch { errorMessage = error.localizedDescription }
        }
    }

    private func accountService() throws -> SyncAccountService {
        guard !isDemoProfile else { throw SyncError.demoProfile }
        let server = try SyncServerURL(effectiveServerText)
        if ledger == nil { ledger = try SyncLedger(libraryRoot: root) }
        return SyncAccountService(client: client(server), ledger: ledger!, secrets: secrets, isDemoProfile: isDemoProfile,
                                  kdf: kdf, deviceName: (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac")
    }

    private func restoreService() throws -> SyncRestoreService {
        guard let ledger else { throw SyncError.notSignedIn }
        return SyncRestoreService(client: client(try SyncServerURL(effectiveServerText)), ledger: ledger, secrets: secrets)
    }

    private func client(_ server: SyncServerURL) -> SyncHTTPClient {
        SyncHTTPClient(server: server, configuration: configuration)
    }

    private func reloadState() {
        let wasSignedIn = isSignedIn
        binding = ledger?.binding
        if let binding { serverText = binding.serverURL }
        isSignedIn = !isDemoProfile && binding != nil && ((try? secrets.read(.deviceToken)) ?? nil) != nil
            && ((try? secrets.read(.dataKey)) ?? nil) != nil
        lastBackupAt = ledger?.lastBackupAt
        lastStatus = ledger?.lastStatus
        backupConflict = ledger?.backupConflictSeq != nil
        if isSignedIn && !wasSignedIn {
            scheduler?.start()
            scheduler?.revisionChanged()
        } else if !isSignedIn && wasSignedIn {
            scheduler?.stop()
        }
    }
}
