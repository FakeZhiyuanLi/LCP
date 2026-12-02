import AppKit
import Darwin
import Foundation
import Sparkle

/// Over-the-air updates with Sparkle 2. Stable appcast items carry no channel;
/// test builds carry `<sparkle:channel>testing</sparkle:channel>`.
enum UpdateChannels {
    static let testing = "testing"
    static let receiveTestBuildsKey = "LCPReceiveTestBuilds"

    /// Sparkle always includes the default (stable) channel.
    static func allowed(receiveTestBuilds: Bool) -> Set<String> {
        receiveTestBuilds ? [testing] : []
    }
}

protocol CaptureLeaseProbing {
    /// Whether any process (LCP or the standalone recorder) holds the shared capture lease.
    func isHeld() -> Bool
}

/// Reads the shared capture lease (`flock` on `capture.lock`, see the client's
/// `CaptureLease`) without creating or keeping it. A free lease is locked and
/// unlocked within microseconds, so a recorder starting at that instant fails;
/// callers probe only when a decision needs it. A missing file means no recorder has run yet.
/// Anything unexpected, such as a symlink, a directory or an unreadable file,
/// counts as held so that an update never replaces the app by mistake.
struct CaptureLeaseProbe: CaptureLeaseProbing {
    static let defaultURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/LCP Capture/capture.lock")

    let url: URL

    func isHeld() -> Bool {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if descriptor < 0 { return errno != ENOENT }
        defer { close(descriptor) }
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG else { return true }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { return true }
        _ = flock(descriptor, LOCK_UN)
        return false
    }
}

/// The build the local updater (`local_updates.py`) has queued for this app, if it is newer than the running one.
enum LocalUpdateQueue {
    static func queuedBuild(root: URL, bundleURL: URL, runningBuild: String?) -> Int? {
        if case .ready(let update) = LocalUpdateDetector.check(root: root, bundleURL: bundleURL, runningBuild: runningBuild) {
            return update.build
        }
        return nil
    }
}

enum UpdateGateDecision: Equatable {
    case proceed
    /// The shared capture lease is held: no download, install or relaunch until it is free.
    case waitForRecording
    /// The local updater has this build queued, equal to or newer than Sparkle's candidate.
    case deferToLocalUpdate(build: Int)
}

/// The rules Sparkle's delegate hooks apply.
///
/// Recording: nothing is downloaded to install, installed on quit or relaunched while the
/// capture lease is held. Coexistence (one installer per quit, never older over newer):
/// Sparkle doesn't start an update while the local updater has an equal or newer build
/// queued for this app, and `local_updates.py apply` waits while Sparkle's installer runs.
struct UpdateGate {
    var leaseHeld: () -> Bool
    var localQueuedBuild: () -> Int?

    func beforeUpdate(candidateBuild: Int?) -> UpdateGateDecision {
        if leaseHeld() { return .waitForRecording }
        // An unreadable candidate build never outranks a queued one.
        if let local = localQueuedBuild(), candidateBuild.map({ local >= $0 }) ?? true {
            return .deferToLocalUpdate(build: local)
        }
        return .proceed
    }

    /// Sparkle installs a prepared update when LCP quits.
    func beforeQuit(installPrepared: Bool) -> UpdateGateDecision {
        installPrepared && leaseHeld() ? .waitForRecording : .proceed
    }
}

/// Holds what Sparkle postponed for a recording and resumes it once the lease is free.
@MainActor
final class UpdateCoordinator {
    private let gate: UpdateGate
    var resumeCheck: () -> Void
    /// Called whenever `isWaitingForRecording` changes, so the owner polls the lease only while it is true.
    var waitingChanged: (Bool) -> Void = { _ in }
    private var postponedInstall: (() -> Void)?
    private var checkDeferred = false
    private var quitRequest: (() -> Void)?
    private(set) var installPrepared = false

    init(gate: UpdateGate, resumeCheck: @escaping () -> Void) {
        self.gate = gate
        self.resumeCheck = resumeCheck
    }

    var isWaitingForRecording: Bool { postponedInstall != nil || checkDeferred || quitRequest != nil }

    private func changing(_ change: () -> Void) {
        let before = isWaitingForRecording
        change()
        if isWaitingForRecording != before { waitingChanged(isWaitingForRecording) }
    }

    /// Before Sparkle shows or downloads an update. Probes the lease once.
    func shouldProceed(candidateBuild: Int?) -> UpdateGateDecision {
        let decision = gate.beforeUpdate(candidateBuild: candidateBuild)
        if decision == .waitForRecording { changing { checkDeferred = true } }
        return decision
    }

    /// Before Sparkle installs and relaunches. Returns true to hold `install` until the recording ends.
    func postponeRelaunch(candidateBuild: Int?, install: @escaping () -> Void) -> Bool {
        guard gate.leaseHeld() else { return false }
        changing { postponedInstall = install }
        return true
    }

    /// Sparkle has extracted an update; its installer now installs it when LCP quits.
    func didPrepareInstall(build: Int?) {
        installPrepared = true
    }

    /// Probes the lease only when an update is prepared.
    func terminationDecision() -> UpdateGateDecision {
        gate.beforeQuit(installPrepared: installPrepared)
    }

    func quitWhenRecordingEnds(_ quit: @escaping () -> Void) {
        changing { quitRequest = quit }
    }

    func cancelQuitWhenRecordingEnds() {
        changing { quitRequest = nil }
    }

    /// One poll tick: resumes everything that waited for the recording once the lease is free.
    func leaseMayHaveChanged() {
        guard isWaitingForRecording, !gate.leaseHeld() else { return }
        let install = postponedInstall, resume = checkDeferred, quit = quitRequest
        changing {
            postponedInstall = nil
            checkDeferred = false
            quitRequest = nil
        }
        install?()
        if resume { resumeCheck() }
        quit?()
    }
}

/// Why Sparkle did not proceed; Sparkle shows this for a check the user started.
enum UpdateDeferral: LocalizedError, Equatable {
    case recording
    case localUpdate(build: Int)

    var errorDescription: String? {
        switch self {
        case .recording:
            return "LCP Desktop installs updates after the recording finishes. It checks again when the recording ends."
        case .localUpdate(let build):
            return "Build \(build) is ready from local updates. Use Restart to Update to install it."
        }
    }
}

/// Sparkle's delegate. Sparkle calls it on the main thread.
final class SparkleUpdaterDelegate: NSObject, SPUUpdaterDelegate {
    private let coordinator: UpdateCoordinator
    private let defaults: UserDefaults
    var cycleFinished: () -> Void = {}

    init(coordinator: UpdateCoordinator, defaults: UserDefaults) {
        self.coordinator = coordinator
        self.defaults = defaults
    }

    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        UpdateChannels.allowed(receiveTestBuilds: defaults.bool(forKey: UpdateChannels.receiveTestBuildsKey))
    }

    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate updateItem: SUAppcastItem,
                 updateCheck: SPUUpdateCheck) throws {
        let build = Int(updateItem.versionString)
        let decision = MainActor.assumeIsolated { coordinator.shouldProceed(candidateBuild: build) }
        switch decision {
        case .proceed: return
        case .waitForRecording: throw UpdateDeferral.recording
        case .deferToLocalUpdate(let local): throw UpdateDeferral.localUpdate(build: local)
        }
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        let build = Int(item.versionString)
        return MainActor.assumeIsolated { coordinator.postponeRelaunch(candidateBuild: build, install: installHandler) }
    }

    func updater(_ updater: SPUUpdater, didExtractUpdate item: SUAppcastItem) {
        let build = Int(item.versionString)
        MainActor.assumeIsolated { coordinator.didPrepareInstall(build: build) }
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        let build = Int(item.versionString)
        MainActor.assumeIsolated { coordinator.didPrepareInstall(build: build) }
        return false  // Sparkle keeps scheduling; the quit guard covers the install.
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        MainActor.assumeIsolated { cycleFinished() }
    }
}

/// The parts of `SPUUpdater` the app uses, so tests can substitute a fake.
@MainActor
protocol SoftwareUpdating: AnyObject {
    var canCheckForUpdates: Bool { get }
    var automaticallyChecksForUpdates: Bool { get set }
    var lastUpdateCheckDate: Date? { get }
    func checkForUpdates()
    func checkForUpdatesInBackground()
}

extension SPUUpdater: SoftwareUpdating {}

/// What the Updates settings tab shows.
struct UpdateSettingsState: Equatable {
    var version: String
    var receiveTestBuilds: Bool
    var checksAutomatically: Bool
    var lastCheck: String
    var canCheckNow: Bool
    var note: String?
}

/// Owns Sparkle's standard updater controller and the update settings.
@MainActor
final class AppUpdater: ObservableObject {
    static let shared = AppUpdater.live()
    static let leasePollInterval: TimeInterval = 3
    static let recordingNotice = "Updates wait until the recording finishes."

    /// Repeats `tick` every interval until the returned closure cancels it.
    typealias PollScheduler = @MainActor (_ interval: TimeInterval, _ tick: @escaping @MainActor () -> Void) -> () -> Void

    @Published var receiveTestBuilds: Bool {
        didSet { defaults.set(receiveTestBuilds, forKey: UpdateChannels.receiveTestBuildsKey) }
    }
    /// The capture lease as last probed (when the Updates tab appears, on a click or
    /// while polling). LCP's own recording is reported by the workspace.
    @Published private(set) var leaseHeld = false

    let updater: SoftwareUpdating?
    let coordinator: UpdateCoordinator?
    private let defaults: UserDefaults
    private let appVersion: AppVersionInfo
    private let lease: CaptureLeaseProbing
    private let scheduler: PollScheduler
    private let notify: @MainActor (String) -> Void
    private var controller: SPUStandardUpdaterController?
    private var sparkleDelegate: SparkleUpdaterDelegate?
    private var cancelPoll: (() -> Void)?

    /// Probing takes the lease for an instant when it is free, and a recorder that starts
    /// at that instant would fail. So the lease is probed only when a decision needs it,
    /// and polled only while something waits for a recording to end.
    init(updater: SoftwareUpdating?, defaults: UserDefaults, appVersion: AppVersionInfo, lease: CaptureLeaseProbing,
         coordinator: UpdateCoordinator? = nil, scheduler: @escaping PollScheduler = AppUpdater.dispatchScheduler,
         notify: @escaping @MainActor (String) -> Void = AppUpdater.showNotice) {
        self.updater = updater
        self.defaults = defaults
        self.appVersion = appVersion
        self.lease = lease
        self.coordinator = coordinator
        self.scheduler = scheduler
        self.notify = notify
        receiveTestBuilds = defaults.bool(forKey: UpdateChannels.receiveTestBuildsKey)
        coordinator?.resumeCheck = { [weak self] in self?.updater?.checkForUpdatesInBackground() }
        coordinator?.waitingChanged = { [weak self] waiting in self?.setPolling(waiting) }
    }

    var allowedChannels: Set<String> { UpdateChannels.allowed(receiveTestBuilds: receiveTestBuilds) }

    /// Whether the lease poll is running.
    var isPolling: Bool { cancelPoll != nil }

    /// Sparkle's own setting; Sparkle asks for permission before the first automatic check.
    var checksAutomatically: Bool {
        get { updater?.automaticallyChecksForUpdates ?? false }
        set {
            objectWillChange.send()
            updater?.automaticallyChecksForUpdates = newValue
        }
    }

    func refreshRecordingState() {
        let held = lease.isHeld()
        if held != leaseHeld { leaseHeld = held }
    }

    func updatesTabAppeared() {
        refreshRecordingState()
    }

    /// Enables the menu command and the Settings button. LCP's own recording disables
    /// them; another recorder's is found when clicked.
    func canCheckNow(recording: Bool) -> Bool {
        guard let updater else { return false }
        return updater.canCheckForUpdates && !recording
    }

    /// The menu command and the Settings button. During a recording, explains why nothing happens.
    func checkNow(recording: Bool = false) {
        guard let updater, updater.canCheckForUpdates else { return }
        if !recording { refreshRecordingState() }
        guard !recording, !leaseHeld else {
            notify(Self.recordingNotice)
            return
        }
        updater.checkForUpdates()
    }

    func settingsState(recording: Bool, timeZone: TimeZone = .current, locale: Locale = .current) -> UpdateSettingsState {
        let lastCheck = updater?.lastUpdateCheckDate.map { date -> String in
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.timeZone = timeZone
            formatter.dateFormat = "d MMM yyyy, HH:mm"
            return formatter.string(from: date)
        } ?? "Never"
        let note: String?
        if updater == nil {
            note = "Updates are available in the installed LCP Desktop app."
        } else if recording || leaseHeld {
            note = Self.recordingNotice
        } else if updater?.canCheckForUpdates == false {
            note = "An update check is in progress."
        } else {
            note = nil
        }
        return UpdateSettingsState(version: appVersion.label, receiveTestBuilds: receiveTestBuilds,
                                   checksAutomatically: checksAutomatically, lastCheck: lastCheck,
                                   canCheckNow: canCheckNow(recording: recording), note: note)
    }

    /// Starts Sparkle. Call once the app has finished launching. Probes nothing.
    func start() {
        controller?.startUpdater()
    }

    /// Sparkle installs a prepared update after LCP quits. While another recorder holds
    /// the capture lease, LCP offers to quit once that recording ends instead.
    func mayQuitNow() -> Bool {
        guard let coordinator, coordinator.terminationDecision() == .waitForRecording else { return true }
        let alert = NSAlert()
        alert.messageText = "LCP Desktop will quit after the recording"
        alert.informativeText = "A downloaded update installs when LCP Desktop quits, and a recording is in progress. To keep the recording safe, LCP Desktop can stay open until the recording finishes and then quit."
        alert.addButton(withTitle: "Quit When Recording Ends")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            coordinator.quitWhenRecordingEnds { NSApp.terminate(nil) }
        } else {
            coordinator.cancelQuitWhenRecordingEnds()
        }
        return false
    }

    private func setPolling(_ waiting: Bool) {
        if waiting, cancelPoll == nil {
            cancelPoll = scheduler(Self.leasePollInterval) { [weak self] in self?.pollTick() }
        } else if !waiting, let cancel = cancelPoll {
            cancelPoll = nil
            cancel()
        }
    }

    /// One probe per tick, through the coordinator.
    private func pollTick() {
        guard let coordinator else { return }
        coordinator.leaseMayHaveChanged()
        if !coordinator.isWaitingForRecording, leaseHeld { leaseHeld = false }
    }

    /// A dispatch timer on the main queue, which also fires while a quit alert runs modally.
    static func dispatchScheduler(_ interval: TimeInterval, _ tick: @escaping @MainActor () -> Void) -> () -> Void {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .seconds(1))
        timer.setEventHandler { MainActor.assumeIsolated { tick() } }
        timer.resume()
        return { timer.cancel() }
    }

    static func showNotice(_ message: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = "LCP Desktop doesn't download, install or relaunch for an update while a lecture is recording, in LCP or in the standalone recorder. Check again when the recording ends."
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private static func isSynthetic(_ arguments: [String]) -> Bool {
        arguments.contains("--profile-root") || arguments.contains("--demo") || arguments.contains("--synthetic-fixture")
    }

    /// Sparkle runs only in an installed app bundle with a feed, never in package or synthetic runs.
    static func live(bundle: Bundle = .main, arguments: [String] = ProcessInfo.processInfo.arguments) -> AppUpdater {
        let defaults = UserDefaults.standard
        let version = AppVersionInfo(infoDictionary: bundle.infoDictionary, receipt: nil)
        let lease = CaptureLeaseProbe(url: CaptureLeaseProbe.defaultURL)
        guard bundle.bundleURL.pathExtension == "app", !isSynthetic(arguments),
              bundle.object(forInfoDictionaryKey: "SUFeedURL") is String else {
            return AppUpdater(updater: nil, defaults: defaults, appVersion: version, lease: lease)
        }
        let local = LocalUpdateMonitor.Configuration.live(arguments: arguments, bundle: bundle)
        let gate = UpdateGate(leaseHeld: { lease.isHeld() }, localQueuedBuild: {
            local.flatMap { LocalUpdateQueue.queuedBuild(root: $0.root, bundleURL: $0.bundleURL, runningBuild: $0.runningBuild) }
        })
        let coordinator = UpdateCoordinator(gate: gate, resumeCheck: {})
        let delegate = SparkleUpdaterDelegate(coordinator: coordinator, defaults: defaults)
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: delegate,
                                                      userDriverDelegate: nil)
        let updater = AppUpdater(updater: controller.updater, defaults: defaults, appVersion: version, lease: lease,
                                 coordinator: coordinator)
        updater.controller = controller
        updater.sparkleDelegate = delegate
        delegate.cycleFinished = { [weak updater] in updater?.objectWillChange.send() }
        return updater
    }
}

extension WorkspaceModel {
    /// LCP's own capture holds the shared lease: recording, finalizing, waiting for the user's
    /// save-or-discard decision, or checking the microphone.
    var holdsCaptureLease: Bool {
        captureInProgress || capture?.state == .finalizing || capture?.pendingDecision != nil || capture?.isMonitoring == true
    }
}
