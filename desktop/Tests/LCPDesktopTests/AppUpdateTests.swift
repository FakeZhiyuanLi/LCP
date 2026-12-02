import Darwin
import Sparkle
import XCTest
@testable import LCPDesktop

/// A capture lease whose state the test sets directly; counts every probe.
private final class FakeLease: CaptureLeaseProbing {
    var held: Bool
    private(set) var probes = 0
    init(held: Bool) { self.held = held }
    func isHeld() -> Bool {
        probes += 1
        return held
    }
}

/// Stands in for the 3-second lease poll: the test fires ticks by hand.
@MainActor
private final class ManualScheduler {
    private var ticks: [UUID: () -> Void] = [:]
    private(set) var scheduled = 0
    var active: Int { ticks.count }

    var schedule: AppUpdater.PollScheduler {
        { [unowned self] _, tick in
            let id = UUID()
            self.ticks[id] = tick
            self.scheduled += 1
            return { [weak self] in self?.ticks[id] = nil }
        }
    }

    func fire() {
        for tick in Array(ticks.values) { tick() }
    }
}

@MainActor
private final class FakeUpdater: SoftwareUpdating {
    var canCheckForUpdates = true
    var automaticallyChecksForUpdates = false
    var lastUpdateCheckDate: Date?
    var checks = 0
    var backgroundChecks = 0
    func checkForUpdates() { checks += 1 }
    func checkForUpdatesInBackground() { backgroundChecks += 1 }
}

final class UpdateChannelTests: XCTestCase {
    func testTestingChannelOnlyWhileTheToggleIsOn() {
        XCTAssertEqual(UpdateChannels.allowed(receiveTestBuilds: true), ["testing"])
        XCTAssertEqual(UpdateChannels.allowed(receiveTestBuilds: false), [])
    }

    @MainActor
    func testToggleIsPersistedAndDrivesTheDelegate() throws {
        let suite = "lcp-update-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }

        let updater = AppUpdater(updater: FakeUpdater(), defaults: defaults,
                                 appVersion: AppVersionInfo(infoDictionary: nil, receipt: nil),
                                 lease: FakeLease(held: false))
        XCTAssertFalse(updater.receiveTestBuilds, "Stable is the default")
        XCTAssertEqual(updater.allowedChannels, [])
        updater.receiveTestBuilds = true
        XCTAssertEqual(updater.allowedChannels, ["testing"])
        XCTAssertTrue(defaults.bool(forKey: UpdateChannels.receiveTestBuildsKey))

        let coordinator = UpdateCoordinator(gate: UpdateGate(leaseHeld: { false }, localQueuedBuild: { nil }),
                                            resumeCheck: {})
        let delegate = SparkleUpdaterDelegate(coordinator: coordinator, defaults: defaults)
        let sparkle = SPUUpdater(hostBundle: .main, applicationBundle: .main,
                                 userDriver: SPUStandardUserDriver(hostBundle: .main, delegate: nil), delegate: nil)
        XCTAssertEqual(delegate.allowedChannels(for: sparkle), ["testing"])
        updater.receiveTestBuilds = false
        XCTAssertEqual(delegate.allowedChannels(for: sparkle), [])
    }
}

@MainActor
final class UpdateRecordingGuardTests: XCTestCase {
    private var lease: FakeLease!
    private var localBuild: Int?
    private var resumes = 0

    override func setUp() {
        lease = FakeLease(held: true)
        localBuild = nil
        resumes = 0
    }

    private func coordinator() -> UpdateCoordinator {
        UpdateCoordinator(gate: UpdateGate(leaseHeld: { [unowned self] in self.lease.held },
                                           localQueuedBuild: { [unowned self] in self.localBuild }),
                          resumeCheck: { [unowned self] in self.resumes += 1 })
    }

    func testLeaseHeldBlocksDownloadInstallAndRelaunchUntilItIsFree() {
        let updates = coordinator()
        XCTAssertEqual(updates.shouldProceed(candidateBuild: 99), .waitForRecording)

        var installs = 0
        XCTAssertTrue(updates.postponeRelaunch(candidateBuild: 99) { installs += 1 }, "no relaunch while recording")
        updates.didPrepareInstall(build: 99)
        XCTAssertEqual(updates.terminationDecision(), .waitForRecording, "no install on quit while recording")
        XCTAssertTrue(updates.isWaitingForRecording)

        updates.leaseMayHaveChanged()
        XCTAssertEqual(installs, 0, "still recording")
        XCTAssertEqual(resumes, 0)

        lease.held = false
        updates.leaseMayHaveChanged()
        XCTAssertEqual(installs, 1, "the postponed install resumes once the lease is free")
        XCTAssertEqual(resumes, 1, "the deferred check resumes once the lease is free")
        updates.leaseMayHaveChanged()
        XCTAssertEqual(installs, 1, "the install handler runs once")
        XCTAssertEqual(resumes, 1)
        XCTAssertFalse(updates.isWaitingForRecording)
        XCTAssertEqual(updates.terminationDecision(), .proceed)
    }

    func testFreeLeaseProceedsWithoutPostponing() {
        lease.held = false
        let updates = coordinator()
        XCTAssertEqual(updates.shouldProceed(candidateBuild: 99), .proceed)
        var installs = 0
        XCTAssertFalse(updates.postponeRelaunch(candidateBuild: 99) { installs += 1 })
        XCTAssertEqual(installs, 0, "Sparkle continues on its own when not postponed")
        updates.didPrepareInstall(build: 99)
        XCTAssertEqual(updates.terminationDecision(), .proceed)
        XCTAssertFalse(updates.isWaitingForRecording)
    }

    func testRecordingThatStartsAfterPreparationHoldsTheQuit() {
        lease.held = false
        let updates = coordinator()
        XCTAssertEqual(updates.terminationDecision(), .proceed, "nothing prepared")
        updates.didPrepareInstall(build: 99)
        lease.held = true
        XCTAssertEqual(updates.terminationDecision(), .waitForRecording)
        var quits = 0
        updates.quitWhenRecordingEnds { quits += 1 }
        updates.leaseMayHaveChanged()
        XCTAssertEqual(quits, 0)
        lease.held = false
        updates.leaseMayHaveChanged()
        XCTAssertEqual(quits, 1)
        updates.cancelQuitWhenRecordingEnds()
        updates.leaseMayHaveChanged()
        XCTAssertEqual(quits, 1)
    }

    func testCancelledQuitDoesNotQuitLater() {
        let updates = coordinator()
        updates.didPrepareInstall(build: 99)
        var quits = 0
        updates.quitWhenRecordingEnds { quits += 1 }
        updates.cancelQuitWhenRecordingEnds()
        lease.held = false
        updates.leaseMayHaveChanged()
        XCTAssertEqual(quits, 0)
    }

    func testDelegateRefusesToProceedWhileRecording() throws {
        let updates = coordinator()
        let suite = "lcp-update-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let delegate = SparkleUpdaterDelegate(coordinator: updates, defaults: defaults)
        let sparkle = SPUUpdater(hostBundle: .main, applicationBundle: .main,
                                 userDriver: SPUStandardUserDriver(hostBundle: .main, delegate: nil), delegate: nil)
        // The recording guard does not depend on the item's build number.
        let item = SUAppcastItem.empty()
        XCTAssertThrowsError(try delegate.updater(sparkle, shouldProceedWithUpdate: item, updateCheck: .updates)) { error in
            XCTAssertTrue(error.localizedDescription.contains("recording"), error.localizedDescription)
        }
        var installs = 0
        XCTAssertTrue(delegate.updater(sparkle, shouldPostponeRelaunchForUpdate: item) { installs += 1 })
        lease.held = false
        XCTAssertNoThrow(try delegate.updater(sparkle, shouldProceedWithUpdate: item, updateCheck: .updates))
        updates.leaseMayHaveChanged()
        XCTAssertEqual(installs, 1)
    }
}

final class CaptureLeaseProbeTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("lcp-lease-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testProbeSeesAnotherHoldersFlockWithoutCreatingTheFile() throws {
        let url = folder.appendingPathComponent("capture.lock")
        let probe = CaptureLeaseProbe(url: url)
        XCTAssertFalse(probe.isHeld(), "no recorder has created the lease yet")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "probing never creates the lease")

        // Another recorder (here, another open file description) takes the lease.
        let holder = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        XCTAssertGreaterThanOrEqual(holder, 0)
        defer { close(holder) }
        XCTAssertFalse(probe.isHeld(), "an unlocked lease file is free")
        XCTAssertEqual(flock(holder, LOCK_EX | LOCK_NB), 0)
        XCTAssertTrue(probe.isHeld())
        XCTAssertEqual(flock(holder, LOCK_EX | LOCK_NB), 0, "the probe never takes the lease from its holder")
        XCTAssertEqual(flock(holder, LOCK_UN), 0)
        XCTAssertFalse(probe.isHeld())
    }

    func testUnexpectedLeaseFilesCountAsHeld() throws {
        let target = folder.appendingPathComponent("elsewhere")
        try Data().write(to: target)
        let link = folder.appendingPathComponent("capture.lock")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertTrue(CaptureLeaseProbe(url: link).isHeld(), "a symlinked lease is not trusted")
        XCTAssertTrue(CaptureLeaseProbe(url: folder).isHeld(), "a directory is not a lease")
    }
}

final class UpdateCoexistenceTests: XCTestCase {
    private func gate(local: Int?, held: Bool = false) -> UpdateGate {
        UpdateGate(leaseHeld: { held }, localQueuedBuild: { local })
    }

    func testSparkleStandsDownForAnEqualOrNewerLocalBuild() {
        XCTAssertEqual(gate(local: 100).beforeUpdate(candidateBuild: 99), .deferToLocalUpdate(build: 100))
        XCTAssertEqual(gate(local: 99).beforeUpdate(candidateBuild: 99), .deferToLocalUpdate(build: 99))
        XCTAssertEqual(gate(local: 99).beforeUpdate(candidateBuild: nil), .deferToLocalUpdate(build: 99),
                       "an unreadable candidate build never outranks a queued one")
    }

    func testSparkleProceedsPastAnOlderLocalBuildOrAnEmptyQueue() {
        XCTAssertEqual(gate(local: 98).beforeUpdate(candidateBuild: 99), .proceed)
        XCTAssertEqual(gate(local: nil).beforeUpdate(candidateBuild: 99), .proceed)
    }

    func testRecordingTakesPrecedence() {
        XCTAssertEqual(gate(local: 100, held: true).beforeUpdate(candidateBuild: 99), .waitForRecording)
    }

    /// Sparkle can't un-prepare an update, so the queue is checked before it downloads one.
    /// A build the local updater queued later waits for Sparkle's installer (local_updates.py).
    @MainActor
    func testLocalQueueStopsNewSparkleUpdatesButNotAPreparedOne() {
        var local: Int? = nil
        let updates = UpdateCoordinator(gate: UpdateGate(leaseHeld: { false }, localQueuedBuild: { local }),
                                        resumeCheck: {})
        XCTAssertEqual(updates.shouldProceed(candidateBuild: 99), .proceed)
        updates.didPrepareInstall(build: 99)
        local = 99
        XCTAssertEqual(updates.shouldProceed(candidateBuild: 99), .deferToLocalUpdate(build: 99))
        var installs = 0
        XCTAssertFalse(updates.postponeRelaunch(candidateBuild: 99) { installs += 1 })
        XCTAssertEqual(updates.terminationDecision(), .proceed)
    }

    func testQueuedBuildIsReadFromTheLocalUpdaterFiles() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("lcp-coexist-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Updates")
        let bundle = base.appendingPathComponent("Applications/LCP Desktop.app")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("queue"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        XCTAssertNil(LocalUpdateQueue.queuedBuild(root: root, bundleURL: bundle, runningBuild: "98"))
        try JSONSerialization.data(withJSONObject: ["enabled": true, "app": bundle.path])
            .write(to: root.appendingPathComponent("config.json"))
        try JSONSerialization.data(withJSONObject: ["build": 99, "version": "0.4.69"])
            .write(to: root.appendingPathComponent("queue/pending.json"))
        XCTAssertEqual(LocalUpdateQueue.queuedBuild(root: root, bundleURL: bundle, runningBuild: "98"), 99)
        XCTAssertNil(LocalUpdateQueue.queuedBuild(root: root, bundleURL: bundle, runningBuild: "99"),
                     "a build that is already running is not queued")
    }
}

@MainActor
final class UpdateSettingsStateTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!
    private let posix = Locale(identifier: "en_US_POSIX")
    private let version = AppVersionInfo(infoDictionary: ["CFBundleShortVersionString": "0.4.68",
                                                          "CFBundleVersion": "99"], receipt: nil)

    private func makeUpdater(_ fake: FakeUpdater?, lease: FakeLease = FakeLease(held: false)) throws -> AppUpdater {
        let suite = "lcp-update-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return AppUpdater(updater: fake, defaults: defaults, appVersion: version, lease: lease, notify: { _ in })
    }

    func testIdleStateShowsVersionSettingsAndNoCheckYet() throws {
        let fake = FakeUpdater()
        let updater = try makeUpdater(fake)
        let state = updater.settingsState(recording: false, timeZone: utc, locale: posix)
        XCTAssertEqual(state, UpdateSettingsState(version: "Version 0.4.68 (99)", receiveTestBuilds: false,
                                                  checksAutomatically: false, lastCheck: "Never",
                                                  canCheckNow: true, note: nil))
        updater.checkNow()
        XCTAssertEqual(fake.checks, 1)
    }

    func testToggleAutomaticChecksAndLastCheckTime() throws {
        let fake = FakeUpdater()
        let updater = try makeUpdater(fake)
        updater.checksAutomatically = true
        XCTAssertTrue(fake.automaticallyChecksForUpdates)
        updater.receiveTestBuilds = true
        fake.lastUpdateCheckDate = Date(timeIntervalSince1970: 1_796_000_000)  // 2026-11-30 00:53 UTC
        let state = updater.settingsState(recording: false, timeZone: utc, locale: posix)
        XCTAssertTrue(state.checksAutomatically)
        XCTAssertTrue(state.receiveTestBuilds)
        XCTAssertEqual(state.lastCheck, "30 Nov 2026, 00:53")
    }

    func testRecordingDisablesCheckNow() throws {
        let fake = FakeUpdater()
        let lease = FakeLease(held: false)
        let updater = try makeUpdater(fake, lease: lease)
        var state = updater.settingsState(recording: true, timeZone: utc, locale: posix)
        XCTAssertFalse(state.canCheckNow, "LCP's own recording disables the button")
        XCTAssertEqual(state.note, "Updates wait until the recording finishes.")
        XCTAssertEqual(lease.probes, 0, "LCP's own recording needs no lease probe")

        // The standalone recorder holds the lease; LCP itself is not recording. The tab
        // probes when it appears; the button stays clickable and reports the wait.
        lease.held = true
        updater.updatesTabAppeared()
        XCTAssertEqual(lease.probes, 1)
        state = updater.settingsState(recording: false, timeZone: utc, locale: posix)
        XCTAssertEqual(state.note, "Updates wait until the recording finishes.")
        XCTAssertEqual(fake.checks, 0)
    }

    func testBusyOrUnavailableUpdaterDisablesCheckNow() throws {
        let fake = FakeUpdater()
        fake.canCheckForUpdates = false
        XCTAssertFalse(try makeUpdater(fake).settingsState(recording: false, timeZone: utc, locale: posix).canCheckNow)

        let unavailable = try makeUpdater(nil).settingsState(recording: false, timeZone: utc, locale: posix)
        XCTAssertFalse(unavailable.canCheckNow)
        XCTAssertEqual(unavailable.note, "Updates are available in the installed LCP Desktop app.")
    }
}

/// The capture lease is probed only when a decision needs it; the 3-second poll runs
/// only while something waits for a recording to end.
@MainActor
final class UpdateLeasePollingTests: XCTestCase {
    private var lease: FakeLease!
    private var fake: FakeUpdater!
    private var scheduler: ManualScheduler!
    private var coordinator: UpdateCoordinator!
    private var notices: [String] = []
    private var updater: AppUpdater!

    override func setUpWithError() throws {
        lease = FakeLease(held: false)
        fake = FakeUpdater()
        scheduler = ManualScheduler()
        notices = []
        let probe = lease!
        coordinator = UpdateCoordinator(gate: UpdateGate(leaseHeld: { probe.isHeld() }, localQueuedBuild: { nil }),
                                        resumeCheck: {})
        let suite = "lcp-update-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        updater = AppUpdater(updater: fake, defaults: defaults,
                             appVersion: AppVersionInfo(infoDictionary: nil, receipt: nil), lease: lease,
                             coordinator: coordinator, scheduler: scheduler.schedule,
                             notify: { [unowned self] in self.notices.append($0) })
    }

    func testNoProbeRunsOnATimerWhileNothingWaits() {
        updater.start()
        XCTAssertEqual(scheduler.scheduled, 0, "no poll is scheduled while nothing waits")
        scheduler.fire()
        XCTAssertEqual(lease.probes, 0, "starting the updater never probes the lease")
        XCTAssertEqual(coordinator.shouldProceed(candidateBuild: 99), .proceed)
        XCTAssertEqual(lease.probes, 1, "a decision probes once")
        XCTAssertEqual(scheduler.active, 0)
    }

    func testPollStartsOnADeferralAndStopsAfterResuming() {
        updater.start()
        lease.held = true
        XCTAssertEqual(coordinator.shouldProceed(candidateBuild: 99), .waitForRecording)
        XCTAssertEqual(scheduler.active, 1, "the deferral starts the poll")
        let probes = lease.probes
        scheduler.fire()
        XCTAssertEqual(lease.probes, probes + 1, "one probe per tick while waiting")
        XCTAssertEqual(scheduler.active, 1)
        XCTAssertEqual(fake.backgroundChecks, 0)

        lease.held = false
        scheduler.fire()
        XCTAssertEqual(fake.backgroundChecks, 1, "the deferred check resumes")
        XCTAssertEqual(scheduler.active, 0, "the poll stops as soon as nothing waits")
        let after = lease.probes
        scheduler.fire()
        XCTAssertEqual(lease.probes, after)

        // A quit that waits for the recording polls until it is cancelled.
        lease.held = true
        coordinator.didPrepareInstall(build: 99)
        coordinator.quitWhenRecordingEnds {}
        XCTAssertEqual(scheduler.active, 1)
        coordinator.cancelQuitWhenRecordingEnds()
        XCTAssertEqual(scheduler.active, 0)
    }

    func testClickDuringARecordingReportsTheDeferral() {
        // Another recorder holds the lease: the click probes and explains.
        lease.held = true
        updater.checkNow(recording: false)
        XCTAssertEqual(notices, ["Updates wait until the recording finishes."])
        XCTAssertEqual(fake.checks, 0)
        XCTAssertEqual(lease.probes, 1)

        // LCP's own recording: no probe needed, same explanation.
        lease.held = false
        updater.checkNow(recording: true)
        XCTAssertEqual(notices.count, 2)
        XCTAssertEqual(notices.last, "Updates wait until the recording finishes.")
        XCTAssertEqual(lease.probes, 1)

        updater.checkNow(recording: false)
        XCTAssertEqual(fake.checks, 1)
        XCTAssertEqual(notices.count, 2)
        XCTAssertEqual(scheduler.active, 0, "a click never starts the poll")
    }
}

/// The checked-in Info.plist carries the feed, key and privacy settings Sparkle reads.
final class UpdateInfoPlistTests: XCTestCase {
    func testFeedKeyAndPrivacySettings() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Resources/Info.plist").standardizedFileURL
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
                                  as? [String: Any])
        XCTAssertEqual(plist["SUFeedURL"] as? String, "https://lcp.betanine.dev/updates/appcast.xml")
        XCTAssertEqual(plist["SUEnableSystemProfiling"] as? Bool, false)
        XCTAssertEqual(plist["SUAllowsAutomaticUpdates"] as? Bool, false, "installing always needs a click")
        XCTAssertNil(plist["SUEnableAutomaticChecks"], "Sparkle asks before checking automatically")
        let key = try XCTUnwrap(plist["SUPublicEDKey"] as? String)
        XCTAssertEqual(Data(base64Encoded: key)?.count, 32, "SUPublicEDKey is a base64 Ed25519 public key")
    }
}
