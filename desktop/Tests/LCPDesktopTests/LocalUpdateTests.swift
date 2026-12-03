import XCTest
@testable import LCPDesktop

final class LocalUpdateDetectorTests: XCTestCase {
    private var root: URL!
    private var bundle: URL!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("lcp-local-update-\(UUID().uuidString)", isDirectory: true)
        root = base.appendingPathComponent("Updates", isDirectory: true)
        bundle = base.appendingPathComponent("Applications/LCP Desktop.app", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("queue"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }

    private var pendingURL: URL { root.appendingPathComponent("queue/pending.json") }

    private func write(_ object: Any, to url: URL) throws {
        try JSONSerialization.data(withJSONObject: object).write(to: url)
    }

    private func writeConfig(enabled: Any = true, app: Any? = nil) throws {
        try write(["enabled": enabled, "app": app ?? bundle.path, "scripts": "/fictional/checkout/desktop/scripts"],
                  to: root.appendingPathComponent("config.json"))
    }

    private func writePending(build: Any = 95, version: Any = "0.4.69") throws {
        try write(["build": build, "version": version, "sha256": String(repeating: "a", count: 64),
                   "cdhash": String(repeating: "b", count: 64)], to: pendingURL)
    }

    private func check(runningBuild: String? = "94", bundleURL: URL? = nil) -> LocalUpdateCheck {
        LocalUpdateDetector.check(root: root, bundleURL: bundleURL ?? bundle, runningBuild: runningBuild)
    }

    func testNewerQueuedBuildIsReady() throws {
        try writeConfig()
        try writePending()
        XCTAssertEqual(check(), .ready(ReadyLocalUpdate(build: 95, version: "0.4.69", pendingURL: pendingURL)))
    }

    func testConfiguredPathMatchesThroughSymlinksAndTrailingSlash() throws {
        let link = root.deletingLastPathComponent().appendingPathComponent("Linked.app")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: bundle)
        try writeConfig(app: link.path + "/")
        try writePending()
        XCTAssertEqual(check(), .ready(ReadyLocalUpdate(build: 95, version: "0.4.69", pendingURL: pendingURL)))
    }

    func testSameOrOlderBuildIsNotReady() throws {
        try writeConfig()
        try writePending(build: 94)
        XCTAssertEqual(check(), .notReady)
        try writePending(build: 93)
        XCTAssertEqual(check(), .notReady)
    }

    func testUnknownRunningBuildIsNotReady() throws {
        try writeConfig()
        try writePending()
        XCTAssertEqual(check(runningBuild: nil), .notReady)
        XCTAssertEqual(check(runningBuild: "dev"), .notReady)
    }

    func testDisabledUpdatesAreNotReady() throws {
        try writeConfig(enabled: false)
        try writePending()
        XCTAssertEqual(check(), .notReady)
    }

    func testDifferentConfiguredAppIsNotReady() throws {
        let other = root.deletingLastPathComponent().appendingPathComponent("Other/LCP Desktop.app", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try writeConfig(app: other.path)
        try writePending()
        XCTAssertEqual(check(), .notReady)
    }

    func testMissingFilesAreQuietlyNotReady() throws {
        XCTAssertEqual(check(), .notReady)
        try writeConfig()
        XCTAssertEqual(check(), .notReady)
        try FileManager.default.removeItem(at: root.appendingPathComponent("config.json"))
        try writePending()
        XCTAssertEqual(check(), .notReady)
    }

    func testMalformedJSONIsUnreadable() throws {
        try writeConfig()
        try Data("{\"build\": 95, ".utf8).write(to: pendingURL)
        XCTAssertUnreadable(check())
        try Data("[95]".utf8).write(to: pendingURL)
        XCTAssertUnreadable(check())
        try writePending()
        try Data("not json".utf8).write(to: root.appendingPathComponent("config.json"))
        XCTAssertUnreadable(check())
    }

    func testWrongTypesAreUnreadable() throws {
        try writeConfig()
        for build: Any in ["95", 95.5, true, -1, 0] {
            try writePending(build: build)
            XCTAssertUnreadable(check(), "build \(build)")
        }
        for version: Any in [95, "", NSNull()] {
            try writePending(version: version)
            XCTAssertUnreadable(check(), "version \(version)")
        }
        try writePending()
        try writeConfig(enabled: 1)
        XCTAssertUnreadable(check())
        try writeConfig(enabled: "true")
        XCTAssertUnreadable(check())
        try writeConfig(app: 7)
        XCTAssertUnreadable(check())
        try writeConfig(app: "Applications/LCP Desktop.app")
        XCTAssertUnreadable(check())
    }

    func testOversizedFileIsRejected() throws {
        try writeConfig()
        try write(["build": 95, "version": "0.4.69",
                   "padding": String(repeating: "x", count: LocalUpdateDetector.maximumFileBytes)], to: pendingURL)
        XCTAssertUnreadable(check())
    }

    func testSymlinkedQueueFileIsRejected() throws {
        try writeConfig()
        let elsewhere = root.appendingPathComponent("elsewhere.json")
        try write(["build": 95, "version": "0.4.69"], to: elsewhere)
        try FileManager.default.createSymbolicLink(at: pendingURL, withDestinationURL: elsewhere)
        XCTAssertUnreadable(check())
    }

    private func XCTAssertUnreadable(_ result: LocalUpdateCheck, _ message: String = "",
                                     file: StaticString = #filePath, line: UInt = #line) {
        guard case .unreadable = result else {
            return XCTFail("Expected unreadable, got \(result). \(message)", file: file, line: line)
        }
    }
}

final class LocalUpdateRestartHelperTests: XCTestCase {
    private var folder: URL!
    private var pending: URL!
    private var marker: URL!
    private let app = "/Applications/Fictional LCP $(touch pwned) `id`.app"

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("lcp-restart-helper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        pending = folder.appendingPathComponent("pending.json")
        marker = folder.appendingPathComponent("opened.txt")
        try Data("{}".utf8).write(to: pending)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Records each call's last argument (the app path) on its own line.
    private var stubOpener: [String] {
        ["/bin/sh", "-c", #"printf '%s\n' "$1" >> "$0""#, marker.path]
    }

    private var stubService: String { "gui/\(getuid())/org.lcp.desktop.local-updates.test-\(UUID().uuidString)" }

    private func exitedPID() throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()
        return process.processIdentifier
    }

    private func launch(pid: Int32, worker: URL? = nil, quitTimeout: Int = 5, installTimeout: Int = 10) throws -> Process {
        try LocalUpdateRestartHelper.launch(pid: pid, pendingURL: pending, appPath: app, serviceTarget: stubService,
                                            workerURL: worker, quitTimeout: quitTimeout, installTimeout: installTimeout,
                                            opener: stubOpener)
    }

    /// A stand-in for local_updates.py: records its arguments, then clears the queue on
    /// its `installOnRun`-th run, like an updater that first sees the app still exiting.
    private func stubWorker(installOnRun: Int) throws -> URL {
        let worker = folder.appendingPathComponent("worker dir $(id)/local_updates.py")
        try FileManager.default.createDirectory(at: worker.deletingLastPathComponent(), withIntermediateDirectories: true)
        let script = """
        import pathlib, sys
        here = pathlib.Path(sys.argv[0]).parent
        log = here / "runs.txt"
        runs = (log.read_text().count("\\n") if log.exists() else 0) + 1
        with log.open("a") as f: f.write(" ".join(sys.argv[1:]) + "\\n")
        if runs >= \(installOnRun): pathlib.Path(\(String(reflecting: pending.path))).unlink()
        """
        try Data(script.utf8).write(to: worker)
        return worker
    }

    private func workerRuns(_ worker: URL) -> [String] {
        let log = worker.deletingLastPathComponent().appendingPathComponent("runs.txt")
        return ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private func wait(for process: Process, seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while process.isRunning && Date() < deadline { usleep(50_000) }
        XCTAssertFalse(process.isRunning, "helper still running after \(seconds) s")
        if process.isRunning { process.terminate() }
    }

    private func openedPaths() -> [String] {
        ((try? String(contentsOf: marker, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    func testReopensInstalledAppOnceAfterQueueClears() throws {
        let helper = try launch(pid: try exitedPID())
        usleep(800_000)
        XCTAssertTrue(helper.isRunning, "helper must wait while pending.json exists")
        XCTAssertEqual(openedPaths(), [])
        try FileManager.default.removeItem(at: pending)
        wait(for: helper, seconds: 5)
        XCTAssertEqual(openedPaths(), [app])
    }

    func testReopensAppWhenInstallTimesOut() throws {
        let helper = try launch(pid: try exitedPID(), installTimeout: 1)
        wait(for: helper, seconds: 5)
        XCTAssertEqual(openedPaths(), [app])
        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.path))
    }

    func testDoesNothingWhenAppDoesNotQuit() throws {
        let helper = try launch(pid: ProcessInfo.processInfo.processIdentifier, quitTimeout: 1, installTimeout: 1)
        try FileManager.default.removeItem(at: pending)
        wait(for: helper, seconds: 5)
        XCTAssertEqual(helper.terminationStatus, 0)
        XCTAssertEqual(openedPaths(), [])
    }

    /// The fix for Restart to Update leaving LCP closed: the helper runs the updater itself
    /// right after LCP quits, instead of waiting on launchd's 10-second throttle.
    func testRunsTheInstalledUpdaterRightAfterQuitAndReopens() throws {
        let worker = try stubWorker(installOnRun: 1)
        let started = Date()
        let helper = try launch(pid: try exitedPID(), worker: worker)
        wait(for: helper, seconds: 5)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3, "installs without waiting for launchd")
        XCTAssertEqual(workerRuns(worker), ["apply"])
        XCTAssertEqual(openedPaths(), [app])
    }

    /// An updater run that still sees the app exiting returns "waiting"; the helper tries again.
    func testRetriesTheUpdaterUntilTheQueueClears() throws {
        let worker = try stubWorker(installOnRun: 3)
        let helper = try launch(pid: try exitedPID(), worker: worker)
        wait(for: helper, seconds: 8)
        XCTAssertEqual(workerRuns(worker), ["apply", "apply", "apply"])
        XCTAssertEqual(openedPaths(), [app])
    }

    func testMissingUpdaterFallsBackToLaunchd() throws {
        let missing = folder.appendingPathComponent("absent/local_updates.py")
        let helper = try launch(pid: try exitedPID(), worker: missing, installTimeout: 1)
        wait(for: helper, seconds: 5)
        XCTAssertEqual(openedPaths(), [app], "still reopens LCP")
        XCTAssertTrue(FileManager.default.fileExists(atPath: pending.path))
    }

    func testLiveConfigurationRunsTheInstalledUpdater() {
        let bundle = Bundle(path: "/System/Applications/Calculator.app")!
        let live = LocalUpdateMonitor.Configuration.live(arguments: ["LCPDesktop"], bundle: bundle)
        XCTAssertEqual(live?.workerURL?.lastPathComponent, "local_updates.py")
        XCTAssertEqual(live?.workerURL?.deletingLastPathComponent(), live?.root)
    }

    func testScriptTextNeverContainsArguments() {
        XCTAssertFalse(LocalUpdateRestartHelper.script.contains("Applications"))
        XCTAssertFalse(LocalUpdateRestartHelper.script.contains("pending.json"))
    }
}
