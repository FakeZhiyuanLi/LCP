import AppKit
import SwiftUI
import Foundation
import os

/// A newer build that `desktop/scripts/local_updates.py` has queued for this installed app.
struct ReadyLocalUpdate: Equatable, Sendable {
    let build: Int
    let version: String
    let pendingURL: URL
}

enum LocalUpdateCheck: Equatable, Sendable {
    case ready(ReadyLocalUpdate)
    /// Nothing queued, updates disabled, another app selected, or not newer.
    case notReady
    /// A file exists but could not be read or failed validation.
    case unreadable(String)
}

/// Reads the local updater's `config.json` and `queue/pending.json` without
/// changing them. The updater owns both files; the app only decides whether to
/// offer "Restart to Update".
enum LocalUpdateDetector {
    /// Both files are a few hundred bytes; anything larger is not ours.
    static let maximumFileBytes = 64 * 1024
    static let maximumVersionLength = 64

    static func check(root: URL, bundleURL: URL, runningBuild: String?) -> LocalUpdateCheck {
        do {
            guard let config = try readObject(root.appendingPathComponent("config.json")) else { return .notReady }
            guard let enabled = config["enabled"] as? NSNumber, isBoolean(enabled) else {
                throw invalid("config.json \"enabled\" is not a boolean")
            }
            guard let app = config["app"] as? String, app.hasPrefix("/") else {
                throw invalid("config.json \"app\" is not an absolute path")
            }
            guard enabled.boolValue, canonicalPath(URL(fileURLWithPath: app)) == canonicalPath(bundleURL) else {
                return .notReady
            }
            let pendingURL = root.appendingPathComponent("queue/pending.json")
            guard let pending = try readObject(pendingURL) else { return .notReady }
            guard let number = pending["build"] as? NSNumber, !isBoolean(number),
                  !CFNumberIsFloatType(number), number.int64Value > 0, number.int64Value <= Int64(Int32.max) else {
                throw invalid("pending.json \"build\" is not a positive integer")
            }
            guard let version = pending["version"] as? String, !version.isEmpty,
                  version.count <= maximumVersionLength,
                  version.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
                throw invalid("pending.json \"version\" is not a short version string")
            }
            guard let running = runningBuild.flatMap({ Int($0) }), number.intValue > running else { return .notReady }
            return .ready(ReadyLocalUpdate(build: number.intValue, version: version, pendingURL: pendingURL))
        } catch let error as LocalUpdateFileError {
            return .unreadable(error.message)
        } catch {
            return .unreadable(error.localizedDescription)
        }
    }

    /// Returns nil when the file does not exist; throws for anything else unexpected.
    private static func readObject(_ url: URL) throws -> [String: Any]? {
        let values: URLResourceValues
        do {
            values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return nil
        }
        let name = url.lastPathComponent
        guard values.isSymbolicLink != true, values.isRegularFile == true else { throw invalid("\(name) is not a regular file") }
        guard (values.fileSize ?? 0) <= maximumFileBytes else { throw invalid("\(name) is larger than \(maximumFileBytes) bytes") }
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return nil  // Removed between the size check and the open: the update was applied.
        }
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: maximumFileBytes + 1), data.count <= maximumFileBytes else {
            throw invalid("\(name) is empty or larger than \(maximumFileBytes) bytes")
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw invalid("\(name) is not a JSON object")
        }
        return object
    }

    private static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// JSONSerialization returns JSON booleans as NSNumber; tell them apart from 0 and 1.
    private static func isBoolean(_ number: NSNumber) -> Bool {
        CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    private static func invalid(_ message: String) -> LocalUpdateFileError { LocalUpdateFileError(message: message) }
}

private struct LocalUpdateFileError: Error { let message: String }

/// A detached `/bin/sh` helper that outlives the app: it waits for LCP to quit,
/// runs the installed updater until the queue clears, and reopens the installed app.
/// Every value is a positional argument; the script text is constant.
///
/// The helper runs the updater itself, once a second, instead of only asking launchd.
/// While a build is queued, launchd already runs the updater job every 10 seconds and
/// throttles it to that pace, so a `kickstart` right after quitting is often ignored:
/// LCP then stayed closed for up to 10 seconds with no sign of progress, and reopening
/// it in that gap postponed the update. Without an installed updater (synthetic runs),
/// the helper falls back to kickstarting the job.
enum LocalUpdateRestartHelper {
    static let script = #"""
    pid=$1 pending=$2 app=$3 service=$4 worker=$5 quit_wait=$6 install_wait=$7
    shift 7
    ticks=$((quit_wait * 5))
    while kill -0 "$pid" 2>/dev/null; do
      [ "$ticks" -gt 0 ] || exit 0
      ticks=$((ticks - 1))
      sleep 0.2
    done
    ticks=$((install_wait * 5))
    while [ -e "$pending" ] && [ "$ticks" -gt 0 ]; do
      if [ $((ticks % 5)) -eq 0 ]; then
        if [ -n "$worker" ] && [ -f "$worker" ]; then
          /usr/bin/python3 -I "$worker" apply >/dev/null 2>&1 || :
        else
          /bin/launchctl kickstart "$service" >/dev/null 2>&1 || :
        fi
      fi
      ticks=$((ticks - 1))
      sleep 0.2
    done
    exec "$@" "$app"
    """#

    /// - Parameters:
    ///   - workerURL: the installed `local_updates.py` to run with `apply`; nil, or a missing file, kickstarts `serviceTarget` instead.
    ///   - quitTimeout: seconds to wait for `pid` to exit; if it is still running, the helper exits without reopening.
    ///   - installTimeout: seconds to wait for `pendingURL` to disappear before reopening anyway.
    ///   - opener: the command that reopens the app; the app path is appended as its last argument.
    static func launch(pid: Int32, pendingURL: URL, appPath: String, serviceTarget: String, workerURL: URL?,
                       quitTimeout: Int, installTimeout: Int, opener: [String]) throws -> Process {
        precondition(!opener.isEmpty && quitTimeout >= 0 && installTimeout >= 0)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "lcp-restart-to-update", String(pid), pendingURL.path, appPath,
                             serviceTarget, workerURL?.path ?? "", String(quitTimeout), String(installTimeout)] + opener
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }
}

/// Offers "Restart to Update" when the local updater has a newer build queued for this app.
@MainActor
final class LocalUpdateMonitor: ObservableObject {
    struct Configuration {
        let root: URL
        let bundleURL: URL
        let runningBuild: String?
        let serviceTarget: String
        var opener = ["/usr/bin/open"]
        /// The updater's installed copy; nil for synthetic runs, which only kickstart a stub job.
        var workerURL: URL? = nil
        let quitTimeout = 60
        let installTimeout = 120
    }

    static let shared = LocalUpdateMonitor(configuration: .live())
    static let refreshInterval: TimeInterval = 60

    @Published private(set) var ready: ReadyLocalUpdate?
    let configuration: Configuration?
    private var timer: Timer?
    private var activation: NSObjectProtocol?
    private var helper: Process?
    private var lastLoggedProblem: String?
    private let logger = Logger(subsystem: "org.lcp.Desktop", category: "LocalUpdates")

    init(configuration: Configuration?) {
        self.configuration = configuration
    }

    /// Checks now, whenever the app becomes active, and every minute.
    func start() {
        guard configuration != nil, timer == nil else { return }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: Self.refreshInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        timer?.tolerance = 5
        activation = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                            object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func refresh() {
        guard let configuration else { return }
        let result = LocalUpdateDetector.check(root: configuration.root, bundleURL: configuration.bundleURL,
                                               runningBuild: configuration.runningBuild)
        switch result {
        case .ready(let update):
            lastLoggedProblem = nil
            if ready != update { ready = update }
        case .notReady:
            lastLoggedProblem = nil
            if ready != nil { ready = nil }
        case .unreadable(let problem):
            if problem != lastLoggedProblem {
                logger.error("Ignoring the local update queue: \(problem, privacy: .public)")
                lastLoggedProblem = problem
            }
            if ready != nil { ready = nil }
        }
    }

    /// Starts the detached helper, then asks AppKit to quit through the normal path,
    /// which may still delay or refuse termination (for example during a recording).
    func restartToUpdate() throws {
        refresh()
        guard let configuration, let ready else {
            throw DesktopUIError.message("No newer LCP build is ready to install. Check the local updater status.")
        }
        if helper?.isRunning != true {
            helper = try LocalUpdateRestartHelper.launch(
                pid: ProcessInfo.processInfo.processIdentifier, pendingURL: ready.pendingURL,
                appPath: configuration.bundleURL.path, serviceTarget: configuration.serviceTarget,
                workerURL: configuration.workerURL, quitTimeout: configuration.quitTimeout, installTimeout: configuration.installTimeout,
                opener: configuration.opener)
            logger.notice("Restarting to install queued build \(ready.build, privacy: .public)")
        }
        NSApp.terminate(nil)
    }
}

extension LocalUpdateMonitor.Configuration {
    static let label = "org.lcp.desktop.local-updates"

    /// The installed updater's root and launchd job. Synthetic runs (a temporary
    /// `--profile-root` with `--demo` or `--synthetic-fixture`) may point
    /// `--local-updates-root` at a temporary folder; they then kickstart a job
    /// label that does not exist, so a test never triggers the real updater, and
    /// record the reopen in `<root>/reopened.txt` instead of launching the app
    /// without its synthetic profile.
    static func live(arguments: [String] = ProcessInfo.processInfo.arguments,
                     bundle: Bundle = .main) -> Self? {
        guard bundle.bundleURL.pathExtension == "app" else { return nil }
        let build = AppVersionInfo(infoDictionary: bundle.infoDictionary, receipt: nil).build
        let domain = "gui/\(getuid())/"
        if let index = arguments.firstIndex(of: "--local-updates-root") {
            guard arguments.indices.contains(index + 1), isSynthetic(arguments) else { return nil }
            let root = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
            guard isTemporary(root) else { return nil }
            let receipt = root.appendingPathComponent("reopened.txt").path
            return Self(root: root, bundleURL: bundle.bundleURL, runningBuild: build,
                        serviceTarget: domain + label + ".synthetic",
                        opener: ["/bin/sh", "-c", #"printf '%s\n' "$1" >> "$0""#, receipt])
        }
        let support = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/LCP Desktop Updates", isDirectory: true)
        return Self(root: support, bundleURL: bundle.bundleURL, runningBuild: build, serviceTarget: domain + label,
                    workerURL: support.appendingPathComponent("local_updates.py"))
    }

    private static func isSynthetic(_ arguments: [String]) -> Bool {
        arguments.contains("--profile-root") && (arguments.contains("--demo") || arguments.contains("--synthetic-fixture"))
    }

    private static func isTemporary(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        return [URL(fileURLWithPath: "/private/tmp"), FileManager.default.temporaryDirectory]
            .map { $0.resolvingSymlinksInPath().standardizedFileURL.path }
            .contains { path.hasPrefix($0 + "/") }
    }
}

extension WorkspaceModel {
    /// Shared by the sidebar button and the app menu command.
    func restartToUpdate() {
        guard !holdsCaptureLease else {
            errorMessage = "Restart to Update is available after the recording finishes and is saved or discarded."
            return
        }
        do { try LocalUpdateMonitor.shared.restartToUpdate() } catch { errorMessage = error.localizedDescription }
    }
}

/// The sidebar footer: the running version, plus a compact restart offer when a newer build is queued.
struct SidebarVersionFooter: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var updates: LocalUpdateMonitor
    let appVersion: AppVersionInfo

    /// The running build's details don't change, so they're formatted once, not on every update (build 127).
    @MainActor private static var tooltips: [String: String] = [:]
    @MainActor static func tooltip(for version: AppVersionInfo) -> String {
        if let cached = tooltips[version.label] { return cached }
        let text = version.tooltip()
        tooltips[version.label] = text
        return text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let ready = updates.ready {
                HStack(spacing: 6) {
                    Text(model.captureInProgress ? "Build \(ready.build) ready after recording" : "Build \(ready.build) ready")
                        .font(.caption2.weight(.semibold)).monospacedDigit()
                        .foregroundStyle(WorkspacePalette.accent)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Button("Restart to Update") { model.restartToUpdate() }
                        .buttonStyle(.link).font(.caption2.weight(.semibold))
                        .disabled(model.captureInProgress)
                        .accessibilityIdentifier("workspace-restart-to-update")
                }
                .help(model.captureInProgress
                      ? "LCP \(ready.version) (\(ready.build)) is ready. Restart to Update is available after the recording finishes."
                      : "LCP \(ready.version) (\(ready.build)) is ready. LCP quits, installs it and reopens.")
                .accessibilityElement(children: .combine)
                .accessibilityLabel(model.captureInProgress
                                    ? "LCP Desktop build \(ready.build) is ready to install after the recording finishes"
                                    : "LCP Desktop build \(ready.build) is ready to install")
            }
            Text(appVersion.label)
                .font(.caption2).monospacedDigit()
                .foregroundStyle(WorkspacePalette.muted)
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(Self.tooltip(for: appVersion))
                .accessibilityLabel(appVersion.accessibilityLabel)
                .accessibilityIdentifier("workspace-version")
        }
        .padding(.horizontal, 17).padding(.bottom, 10)
    }
}
