import AVFoundation
import Combine
import Foundation

public enum CaptureState: String, Codable, Sendable {
    /// `awaitingDecision`: a deferred recording is closed and waits for save or discard.
    case idle, requestingPermission, recording, finalizing, awaitingDecision, blocked
}

public struct CaptureDestination: Identifiable, Equatable, Codable, Sendable {
    public var id: String { courseCode }
    public let name: String
    public let courseCode: String
    public let driveFolderID: String?

    public init(name: String, courseCode: String, driveFolderID: String?) {
        self.name = name; self.courseCode = courseCode; self.driveFolderID = driveFolderID
    }
}

public struct CaptureSession: Identifiable, Equatable, Codable, Sendable {
    public let id: UUID
    public let academicClassID: UUID?
    public let destination: CaptureDestination
    public let startedAt: Date
    public let timeZoneIdentifier: String

    public init(id: UUID, academicClassID: UUID?, destination: CaptureDestination, startedAt: Date, timeZoneIdentifier: String) {
        self.id = id; self.academicClassID = academicClassID; self.destination = destination
        self.startedAt = startedAt; self.timeZoneIdentifier = timeZoneIdentifier
    }
}

public struct FinalizedCapture: Identifiable, Equatable, Codable, Sendable {
    public var id: UUID { session.id }
    public let session: CaptureSession
    public let filename: String
    public let sizeBytes: UInt64
    public let sha256: String
    public let audioURL: URL
    public let readyURL: URL
}

/// A closed, complete recording whose ready marker waits for the host's decision.
public struct PendingCapture: Identifiable, Equatable, Codable, Sendable {
    public var id: UUID { session.id }
    public let session: CaptureSession
    public let filename: String
    public let sizeBytes: UInt64
    public let sha256: String
    public let audioURL: URL
    public let duration: TimeInterval
    /// The loudest level the recorder measured, when it meters (the live microphone does).
    public let peakLevelDBFS: Float?
    /// The recording's mean level from the same meter, when at least two minutes were measured.
    /// Absent in records written by earlier versions.
    public let averageLevelDBFS: Float?
    public let finalizedAt: Date

    public init(session: CaptureSession, filename: String, sizeBytes: UInt64, sha256: String, audioURL: URL,
                duration: TimeInterval, peakLevelDBFS: Float?, averageLevelDBFS: Float? = nil, finalizedAt: Date) {
        self.session = session; self.filename = filename; self.sizeBytes = sizeBytes; self.sha256 = sha256
        self.audioURL = audioURL; self.duration = duration; self.peakLevelDBFS = peakLevelDBFS
        self.averageLevelDBFS = averageLevelDBFS; self.finalizedAt = finalizedAt
    }

    /// Quiet enough that transcripts may be less accurate (see `QuietRecordingDetector`).
    public var isVeryQuiet: Bool { averageLevelDBFS.map { $0 < QuietRecordingDetector.quietDBFS } ?? false }

    /// Shorter than this looks like an accidental start.
    public static let shortRecordingSeconds: TimeInterval = 60
    /// A loudest level below this means almost nothing was heard.
    public static let quietPeakDBFS: Float = -50

    /// What the save confirmation warns about, in both LCP Desktop and the standalone recorder.
    /// Uses only the levels the recorder already measured.
    public var warnings: [String] {
        var warnings: [String] = []
        if duration < Self.shortRecordingSeconds { warnings.append("This recording is shorter than a minute.") }
        if let peak = peakLevelDBFS, peak < Self.quietPeakDBFS {
            warnings.append("Almost no sound was detected.")
        } else if isVeryQuiet {
            warnings.append("Very quiet recording; transcripts may be less accurate.")
        }
        return warnings
    }
}

public struct CaptureConfiguration: Sendable {
    public let stagingDirectory: URL
    public let catalogURL: URL
    public let leaseURL: URL
    public let legacyBundleURLs: [URL]

    public init(stagingDirectory: URL, catalogURL: URL, leaseURL: URL, legacyBundleURLs: [URL]) {
        self.stagingDirectory = stagingDirectory
        self.catalogURL = catalogURL
        self.leaseURL = leaseURL
        self.legacyBundleURLs = legacyBundleURLs
    }

    /// Small records of deferred recordings, beside the lease. A record is written only
    /// after the audio is closed and hashed, so a half-written file is never claimed.
    public var pendingRecordsDirectory: URL {
        leaseURL.deletingLastPathComponent().appendingPathComponent("Pending Recordings", isDirectory: true)
    }

    public static var live: Self {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return Self(
            stagingDirectory: home.appendingPathComponent("Lectures/Incoming"),
            catalogURL: home.appendingPathComponent("Lectures/Classes/classes.json"),
            leaseURL: home.appendingPathComponent("Library/Application Support/LCP Capture/capture.lock"),
            legacyBundleURLs: [home.appendingPathComponent("Applications/LCP Recorder.app"), URL(fileURLWithPath: "/Applications/LCP Recorder.app")]
        )
    }

    /// Unlike a recording destination, the configured Drive root is an identity
    /// that can be revalidated on Drive even when the catalog is old.
    public func publishedDriveRootID() throws -> String? {
        let store = ClassManifestStore(manifestURL: catalogURL, maximumAge: .infinity)
        do { _ = try catalogURL.resourceValues(forKeys: [.isRegularFileKey]) }
        catch let error as CocoaError where [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) { return nil }
        let id = try store.load().rootFolderID
        guard id != "root" else { throw ClassManifestError.invalidMetadata }
        return id
    }
}

public enum CaptureError: LocalizedError, Equatable {
    case invalidConfiguration, captureInUse, leaseUnavailable, invalidDestination, destinationChanged, permissionDenied, cancelled
    case incompatibleRecorder(String)
    case noPendingRecording, recordingChanged
    case destinationOccupied(String)

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration: return "Capture requires local staging, catalog and lease paths."
        case .captureInUse: return "Another LCP recording or microphone check is active or still finalizing. Wait for it to finish."
        case .leaseUnavailable: return "The shared recording lease could not be opened. Check local capture storage permissions."
        case .invalidDestination: return "Choose a destination from the current synced class catalog. Organizer classes alone cannot authorize recording."
        case .destinationChanged: return "The synced Drive folder no longer matches this class mapping. Review and explicitly update the recording destination before starting."
        case .permissionDenied: return "Allow microphone access in System Settings > Privacy & Security > Microphone."
        case .cancelled: return "Recording start was cancelled."
        case .incompatibleRecorder(let reason): return reason
        case .noPendingRecording: return "There is no recording waiting to be saved or discarded."
        case .recordingChanged: return "The recording changed or moved after it was stopped. It was left as it is."
        case .destinationOccupied(let name): return "A recording named \(name) already exists at that destination."
        }
    }
}

/// The only supported recording entry point for the desktop and compatible
/// recorder hosts. It has no network, provider or organizer persistence code.
@MainActor
public final class CaptureCoordinator: ObservableObject {
    @Published public private(set) var state: CaptureState = .idle
    @Published public private(set) var statusMessage: String?
    @Published public private(set) var duration: TimeInterval = 0
    @Published public private(set) var levels: CaptureLevels?
    /// While recording: the level has stayed very low for a sustained stretch. A hint only;
    /// the recording continues.
    @Published public private(set) var quietWarning = false
    @Published public private(set) var microphoneDevices: [MicrophoneDevice] = []
    @Published public private(set) var selectedMicrophoneID = ""
    @Published public private(set) var defaultMicrophoneName: String?
    @Published public private(set) var activeMicrophoneName: String?
    @Published public private(set) var isMonitoring = false
    @Published public private(set) var destinations: [CaptureDestination] = []
    @Published public private(set) var catalogIsUsable = false
    @Published public private(set) var catalogIssue: String?
    @Published public private(set) var compatibilityIssue: String?
    @Published public private(set) var activeSession: CaptureSession?
    @Published public private(set) var lastFinalized: FinalizedCapture?
    /// Set while a deferred recording waits for save or discard. The lease stays held.
    @Published public private(set) var pendingDecision: PendingCapture?
    /// Opt-in: stop closes the audio but writes no ready marker until the host saves.
    /// Read at start. Both LCP Desktop and the standalone recorder opt in.
    public var defersPublication = false
    /// The app that creates this coordinator's pending records. Each app offers only its own.
    public var pendingOwner = CaptureCoordinator.defaultOwner
    nonisolated public static let desktopOwner = "org.lcp.Desktop"
    nonisolated public static let recorderOwner = "dev.lcp.Recorder"
    /// This process's owner identity; anything other than the standalone recorder counts as LCP Desktop.
    nonisolated public static var defaultOwner: String {
        Bundle.main.bundleIdentifier == recorderOwner ? recorderOwner : desktopOwner
    }
    /// A recording waits for save or discard: the host should ask before quitting.
    public var needsDecisionBeforeQuit: Bool { pendingDecision != nil }
    /// Discard moves audio to the Trash; injectable for tests. Never a hard delete.
    var trashItem: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    private var sessionPeakDBFS: Float?
    private var quietDetector = QuietRecordingDetector()
    /// Seconds on a monotonic clock for level readings; injectable for tests.
    var levelClock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    // Keep the coordinator/lease alive through asynchronous encoder closure,
    // including when a window closes. Hosts must use deferred termination.
    private static var retainedSessions: [UUID: CaptureCoordinator] = [:]
    let engine: AudioRecorder
    private let configuration: CaptureConfiguration
    private let catalog: ClassManifestStore
    private let compatibilityCheck: () throws -> Void
    private let now: () -> Date
    private var lease: CaptureLease?
    private var monitoringLease: CaptureLease?
    private var monitoringID: UUID?
    private var pendingMicrophoneCheck: UUID?
    private var subscriptions = Set<AnyCancellable>()
    private var levelTimer: Timer?
    private var startPending = false

    public convenience init(configuration: CaptureConfiguration = .live) throws {
        guard configuration.stagingDirectory.isFileURL, configuration.catalogURL.isFileURL,
              configuration.leaseURL.isFileURL else { throw CaptureError.invalidConfiguration }
        let engine = try AudioRecorder(ingestManager: IngestManager(stagingDirectory: configuration.stagingDirectory,
                                                                    createDirectory: false))
        self.init(engine: engine, configuration: configuration, compatibilityCheck: { try CaptureCompatibility.check(configuration: configuration) })
    }

    init(engine: AudioRecorder, configuration: CaptureConfiguration,
         compatibilityCheck: @escaping () throws -> Void, now: @escaping () -> Date = Date.init) {
        self.engine = engine
        self.configuration = configuration
        self.catalog = ClassManifestStore(manifestURL: configuration.catalogURL)
        self.compatibilityCheck = compatibilityCheck
        self.now = now
        engine.onSessionEnded = { [weak self] url, published in self?.sessionEnded(url: url, published: published) }
        engine.onMonitoringEnded = { [weak self] failure in
            self?.releaseMonitoringLease()
            if let failure { self?.statusMessage = failure }
        }
        engine.$microphoneDevices.assign(to: &$microphoneDevices)
        engine.$selectedMicrophoneID.assign(to: &$selectedMicrophoneID)
        engine.$defaultMicrophoneName.assign(to: &$defaultMicrophoneName)
        engine.$activeMicrophoneName.assign(to: &$activeMicrophoneName)
        engine.$isMonitoring.assign(to: &$isMonitoring)
        engine.$duration.sink { [weak self] in self?.duration = $0 }.store(in: &subscriptions)
        engine.$isFinishing.sink { [weak self] finishing in
            if finishing { self?.state = .finalizing }
        }.store(in: &subscriptions)
        reloadDestinations()
    }

    public func reloadDestinations() {
        _ = try? refreshCatalog()
        guard activeSession == nil, !startPending else { return }
        try? checkCompatibility()
        statusMessage = compatibilityIssue ?? catalogIssue
        state = statusMessage == nil ? .idle : .blocked
    }

    public func start(destinationID: String, academicClassID: UUID? = nil, expectedDriveFolderID: String? = nil) async throws {
        try await start(academicClassID: academicClassID, resolve: {
            try currentDestination(id: destinationID, expectedDriveFolderID: expectedDriveFolderID)
        })
    }

    public func startLocal(academicClassID: UUID, className: String, recordingsDirectory: URL) async throws {
        let destination = CaptureDestination(name: className, courseCode: className, driveFolderID: nil)
        try await start(academicClassID: academicClassID, resolve: { destination }) { session in
            try IngestManager.localRecordingURL(in: recordingsDirectory, excluding: self.configuration.stagingDirectory,
                                                academicClassID: academicClassID, session: session)
        }
    }

    private func start(academicClassID: UUID?, resolve: () throws -> CaptureDestination,
                       localOutput: ((CaptureSession) throws -> URL)? = nil) async throws {
        guard activeSession == nil, !startPending else { throw CaptureError.captureInUse }
        startPending = true
        defer { startPending = false }
        do {
            try checkCompatibility()
            _ = try resolve()
            stopMonitoring()
            state = .requestingPermission
            statusMessage = nil
            guard await engine.requestPermission() else { throw CaptureError.permissionDenied }
            guard !Task.isCancelled else { throw CaptureError.cancelled }
            // Permission is an asynchronous UI boundary. Revalidate both the
            // installed/running versions and the catalog immediately afterward.
            let sessionID = UUID()
            lease = try CaptureLease.acquire(at: configuration.leaseURL, sessionID: sessionID)
            try checkCompatibility()
            let destination = try resolve()
            let session = CaptureSession(id: sessionID, academicClassID: academicClassID, destination: destination,
                                         startedAt: now(), timeZoneIdentifier: TimeZone.current.identifier)
            activeSession = session
            Self.retainedSessions[sessionID] = self
            sessionPeakDBFS = nil
            quietDetector = QuietRecordingDetector()
            quietWarning = false
            engine.writesManifestOnFinish = !defersPublication
            engine.courseCode = destination.courseCode
            try engine.startRecording(at: try localOutput?(session))
            state = .recording
            startLevelTimer()
        } catch {
            releaseSession()
            state = .blocked
            statusMessage = error.localizedDescription
            throw error
        }
    }

    public func stop() {
        stopMonitoring()
        engine.stopRecording()
    }

    public func deferApplicationTermination() -> Bool { engine.deferApplicationTermination() }

    public func refreshLevels() {
        let sample = engine.sampleAudioLevels()
        if state == .recording, activeSession != nil, let sample {
            sessionPeakDBFS = max(sessionPeakDBFS ?? -.infinity, sample.peakDBFS)
            quietDetector.add(averageDBFS: sample.averageDBFS, at: levelClock())
            if quietWarning != quietDetector.isQuiet { quietWarning = quietDetector.isQuiet }
        }
        if levels != sample { levels = sample }
    }

    private func startLevelTimer() {
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshLevels() }
        }
        levelTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopLevelTimer() {
        levelTimer?.invalidate()
        levelTimer = nil
        levels = nil
        quietWarning = false
    }

    public func refreshMicrophones() { engine.refreshMicrophones() }

    public func selectMicrophone(_ id: String) {
        guard activeSession == nil, !startPending, pendingMicrophoneCheck == nil else { return }
        engine.selectMicrophone(id)
    }

    /// The view owns its check, including time spent waiting in the macOS permission dialog.
    public func beginMicrophoneCheck(id: UUID) async throws {
        try Task.checkCancellation()
        guard activeSession == nil, !startPending, monitoringID == nil, pendingMicrophoneCheck == nil else {
            throw CaptureError.captureInUse
        }
        try checkCompatibility()
        pendingMicrophoneCheck = id
        defer { if pendingMicrophoneCheck == id { pendingMicrophoneCheck = nil } }
        let allowed = await engine.requestPermission()
        try Task.checkCancellation()
        guard pendingMicrophoneCheck == id else { throw CancellationError() }
        guard allowed else { throw CaptureError.permissionDenied }
        try startMonitoring(id: id)
    }

    public func endMicrophoneCheck(id: UUID) {
        if pendingMicrophoneCheck == id { pendingMicrophoneCheck = nil }
        if monitoringID == id { stopMonitoring() }
    }

    func startMonitoring(id: UUID = UUID()) throws {
        guard activeSession == nil, !startPending else { throw CaptureError.captureInUse }
        guard !engine.isMonitoring else { return }
        do {
            try compatibilityCheck()
            monitoringLease = try CaptureLease.acquire(at: configuration.leaseURL, sessionID: id)
            monitoringID = id
            Self.retainedSessions[id] = self
            try engine.startMonitoring()
            startLevelTimer()
        } catch {
            releaseMonitoringLease()
            statusMessage = error.localizedDescription
            throw error
        }
    }

    func stopMonitoring() {
        pendingMicrophoneCheck = nil
        engine.stopMonitoring()
    }

    private func releaseMonitoringLease() {
        stopLevelTimer()
        monitoringLease?.release()
        monitoringLease = nil
        if let id = monitoringID { Self.retainedSessions.removeValue(forKey: id) }
        monitoringID = nil
    }

    private func eligibleDestinations() throws -> [CaptureDestination] {
        try catalog.loadClasses(now: now()).filter {
            $0.name.compare("LCP Test", options: [.caseInsensitive, .diacriticInsensitive]) != .orderedSame
                && $0.courseCode.compare("LCP Test", options: [.caseInsensitive, .diacriticInsensitive]) != .orderedSame
        }.map { CaptureDestination(name: $0.name, courseCode: $0.courseCode, driveFolderID: $0.driveFolderID) }
    }

    private func checkCompatibility() throws {
        do {
            try compatibilityCheck()
            compatibilityIssue = nil
        } catch {
            compatibilityIssue = error.localizedDescription
            throw error
        }
    }

    private func refreshCatalog() throws {
        do {
            destinations = try eligibleDestinations()
            catalogIsUsable = true
            catalogIssue = nil
        } catch {
            destinations = []
            catalogIsUsable = false
            catalogIssue = error.localizedDescription
            throw error
        }
    }

    private func currentDestination(id: String, expectedDriveFolderID: String?) throws -> CaptureDestination {
        try refreshCatalog()
        guard let destination = destinations.first(where: { $0.id == id }) else { throw CaptureError.invalidDestination }
        if let expectedDriveFolderID, destination.driveFolderID != expectedDriveFolderID {
            throw CaptureError.destinationChanged
        }
        return destination
    }

    private func sessionEnded(url: URL, published: Bool) {
        if published, let session = activeSession, !engine.writesManifestOnFinish {
            do {
                let identity = try RecordingManifest.identity(of: url)
                let pending = PendingCapture(session: session, filename: url.lastPathComponent, sizeBytes: identity.sizeBytes,
                                             sha256: identity.sha256, audioURL: url, duration: duration,
                                             peakLevelDBFS: sessionPeakDBFS,
                                             averageLevelDBFS: quietDetector.recordingAverageDBFS, finalizedAt: now())
                pendingDecision = pending
                if monitoringID == nil { stopLevelTimer() }
                do {
                    try writeRecord(pending)
                    statusMessage = nil
                } catch {
                    statusMessage = "The recording is waiting for your decision, but its recovery record could not be saved: \(error.localizedDescription)"
                }
                state = .awaitingDecision
                // The lease stays held: the decision is part of finalization.
                return
            } catch {
                statusMessage = "Audio was closed, but it could not be read: \(error.localizedDescription)"
                state = .blocked
                releaseSession()
                return
            }
        }
        if published, let session = activeSession {
            do {
                let ready = RecordingManifest.readyURL(for: url)
                let marker = try JSONDecoder().decode(RecordingManifest.self, from: Data(contentsOf: ready))
                guard marker.version == 1, marker.filename == url.lastPathComponent, marker.sizeBytes > 0,
                      marker.sha256.count == 64 else { throw CaptureError.invalidConfiguration }
                lastFinalized = FinalizedCapture(session: session, filename: marker.filename, sizeBytes: marker.sizeBytes,
                                                sha256: marker.sha256, audioURL: url, readyURL: ready)
                statusMessage = nil
                state = .idle
            } catch {
                statusMessage = "Audio finalized, but its identity could not be read: \(error.localizedDescription)"
                state = .blocked
            }
        } else {
            statusMessage = engine.errorMessage ?? "Recording was not finalized successfully; no completion marker was published."
            state = .blocked
        }
        // Release only after marker creation and finalized identity delivery.
        releaseSession()
    }

    // MARK: Deferred decision

    /// Writes the ready marker where the recording is and continues as an immediate stop would.
    public func savePendingCapture() throws {
        guard let pending = pendingDecision else { throw CaptureError.noPendingRecording }
        try publish(pending)
    }

    /// Moves the recording to another class's synced inbox, validated exactly as a start
    /// (current catalog, 24-hour freshness, exact Drive folder), then writes its marker there.
    public func savePendingCapture(toDestinationID destinationID: String, academicClassID: UUID?,
                                   expectedDriveFolderID: String? = nil) throws {
        try relocatePending(academicClassID: academicClassID, resolve: {
            try currentDestination(id: destinationID, expectedDriveFolderID: expectedDriveFolderID)
        }, output: { session in
            let ingest = try IngestManager(stagingDirectory: self.configuration.stagingDirectory)
            return ingest.makeOutputFileURL(courseCode: session.destination.courseCode, startedAt: session.startedAt)
        })
    }

    /// Moves the recording into another class's local Recordings folder, then writes its marker there.
    public func savePendingCaptureLocally(academicClassID: UUID, className: String, recordingsDirectory: URL) throws {
        let destination = CaptureDestination(name: className, courseCode: className, driveFolderID: nil)
        try relocatePending(academicClassID: academicClassID, resolve: { destination }, output: { session in
            try IngestManager.localRecordingURL(in: recordingsDirectory, excluding: self.configuration.stagingDirectory,
                                                academicClassID: academicClassID, session: session)
        })
    }

    /// Moves the audio to the Trash and writes no marker. Returns the recording's filename.
    @discardableResult
    public func discardPendingCapture() throws -> String {
        guard let pending = pendingDecision else { throw CaptureError.noPendingRecording }
        try trashItem(pending.audioURL)
        finishDecision(pending)
        return pending.filename
    }

    /// Deferred recordings left by an earlier process: a record whose closed audio is still
    /// complete and unpublished. Files without a record are never claimed.
    ///
    /// Records name the app that created them; an app is offered only its own. Records written
    /// by LCP Desktop before owners existed have none and stay LCP Desktop's. Desktop records stay
    /// version 1; the recorder's are version 2, which Desktop builds before 111 never read.
    public static func recoverablePendingCaptures(configuration: CaptureConfiguration,
                                                  owner: String = CaptureCoordinator.defaultOwner) -> [PendingCapture] {
        let directory = configuration.pendingRecordsDirectory
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        var found: [PendingCapture] = []
        for name in names where name.hasSuffix(".json") {
            let url = directory.appendingPathComponent(name)
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  ((attributes[.size] as? NSNumber)?.intValue ?? .max) <= 65_536,
                  let record = try? JSONDecoder().decode(PendingCaptureRecord.self, from: Data(contentsOf: url)),
                  record.version == 1 || (record.version == 2 && record.owner != nil),
                  (record.owner ?? desktopOwner) == owner,
                  name == record.pending.id.uuidString + ".json" else { continue }
            if let candidate = [record.pending, record.relocation].compactMap({ $0 }).first(where: isIntact) {
                found.append(candidate)
            }
        }
        return found.sorted { ($0.session.startedAt, $0.id.uuidString) < ($1.session.startedAt, $1.id.uuidString) }
    }

    /// This coordinator's own recoverable recordings (its configuration and owner).
    public func recoverablePendingCaptures() -> [PendingCapture] {
        Self.recoverablePendingCaptures(configuration: configuration, owner: pendingOwner)
    }

    /// Takes the lease for a recovered recording so the user can decide about it.
    public func resumePendingCapture(_ pending: PendingCapture) throws {
        guard activeSession == nil, !startPending, pendingDecision == nil else { throw CaptureError.captureInUse }
        guard Self.recoverablePendingCaptures(configuration: configuration, owner: pendingOwner).contains(pending) else {
            throw CaptureError.noPendingRecording
        }
        stopMonitoring()
        lease = try CaptureLease.acquire(at: configuration.leaseURL, sessionID: pending.session.id)
        activeSession = pending.session
        Self.retainedSessions[pending.session.id] = self
        pendingDecision = pending
        try? writeRecord(pending)
        statusMessage = nil
        state = .awaitingDecision
    }

    /// Test hook: drop the lease as process exit would, leaving the pending record behind.
    func releaseLeaseAsIfTheProcessExited() {
        lease?.release()
        lease = nil
    }

    private func relocatePending(academicClassID: UUID?, resolve: () throws -> CaptureDestination,
                                 output: (CaptureSession) throws -> URL) throws {
        guard let pending = pendingDecision else { throw CaptureError.noPendingRecording }
        try checkCompatibility()
        let destination = try resolve()
        let session = CaptureSession(id: pending.session.id, academicClassID: academicClassID, destination: destination,
                                     startedAt: pending.session.startedAt, timeZoneIdentifier: pending.session.timeZoneIdentifier)
        let target = try output(session)
        guard Self.isIntact(pending) else { throw CaptureError.recordingChanged }
        let moved = PendingCapture(session: session, filename: target.lastPathComponent, sizeBytes: pending.sizeBytes,
                                   sha256: pending.sha256, audioURL: target, duration: pending.duration,
                                   peakLevelDBFS: pending.peakLevelDBFS, averageLevelDBFS: pending.averageLevelDBFS,
                                   finalizedAt: pending.finalizedAt)
        if target.standardizedFileURL.path != pending.audioURL.standardizedFileURL.path {
            guard !FileManager.default.fileExists(atPath: target.path),
                  !FileManager.default.fileExists(atPath: RecordingManifest.readyURL(for: target).path) else {
                throw CaptureError.destinationOccupied(target.lastPathComponent)
            }
            // Record the move first, so recovery finds the audio at either path.
            try writeRecord(pending, relocation: moved)
            do { try FileManager.default.moveItem(at: pending.audioURL, to: target) }
            catch { try? writeRecord(pending); throw error }
        }
        pendingDecision = moved
        try? writeRecord(moved)
        try publish(moved)
    }

    private func publish(_ pending: PendingCapture) throws {
        let identity = try RecordingManifest.identity(of: pending.audioURL)
        guard identity.sizeBytes == pending.sizeBytes, identity.sha256 == pending.sha256 else { throw CaptureError.recordingChanged }
        try engine.writeDeferredManifest(for: pending.audioURL)
        let ready = RecordingManifest.readyURL(for: pending.audioURL)
        let marker = try JSONDecoder().decode(RecordingManifest.self, from: Data(contentsOf: ready))
        guard marker == RecordingManifest(version: 1, filename: pending.filename, sizeBytes: pending.sizeBytes, sha256: pending.sha256) else {
            try? FileManager.default.removeItem(at: ready)
            throw CaptureError.recordingChanged
        }
        lastFinalized = FinalizedCapture(session: pending.session, filename: pending.filename, sizeBytes: pending.sizeBytes,
                                         sha256: pending.sha256, audioURL: pending.audioURL, readyURL: ready)
        finishDecision(pending)
    }

    private func finishDecision(_ pending: PendingCapture) {
        try? FileManager.default.removeItem(at: recordURL(for: pending.id))
        pendingDecision = nil
        statusMessage = nil
        state = .idle
        // Release only after the decision: it is part of finalization.
        releaseSession()
    }

    private static func isIntact(_ pending: PendingCapture) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: pending.audioURL.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.size] as? NSNumber)?.uint64Value == pending.sizeBytes else { return false }
        return !FileManager.default.fileExists(atPath: RecordingManifest.readyURL(for: pending.audioURL).path)
    }

    private func recordURL(for id: UUID) -> URL {
        configuration.pendingRecordsDirectory.appendingPathComponent(id.uuidString + ".json")
    }

    private func writeRecord(_ pending: PendingCapture, relocation: PendingCapture? = nil) throws {
        let directory = configuration.pendingRecordsDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let record = PendingCaptureRecord(version: pendingOwner == Self.desktopOwner ? 1 : 2, owner: pendingOwner,
                                          pending: pending, relocation: relocation)
        try JSONEncoder().encode(record).write(to: recordURL(for: pending.id), options: .atomic)
    }

    private func releaseSession() {
        // A configuration error can happen before start() ends an existing mic check.
        if monitoringID == nil { stopLevelTimer() }
        lease?.release()
        lease = nil
        if let id = activeSession?.id { Self.retainedSessions.removeValue(forKey: id) }
        activeSession = nil
    }
}

private struct PendingCaptureRecord: Codable {
    let version: Int
    /// The app that created the record; absent in records from LCP Desktop builds 102–110.
    let owner: String?
    let pending: PendingCapture
    /// Set while the audio moves to another destination.
    let relocation: PendingCapture?
}

extension CaptureCoordinator {
    /// Synthetic previews only. A coordinator rooted in `root` (staging, catalog and lease) whose
    /// recorder never opens a microphone: "recording" writes a small placeholder file and reports a
    /// fixed elapsed time and level. `catalogClasses` become fictional synced destinations.
    public static func syntheticPreview(root: URL, catalogClasses: [String], elapsed: TimeInterval) throws -> CaptureCoordinator {
        let configuration = CaptureConfiguration(stagingDirectory: root.appendingPathComponent("Incoming", isDirectory: true),
            catalogURL: root.appendingPathComponent("classes.json"), leaseURL: root.appendingPathComponent("capture.lock"),
            legacyBundleURLs: [])
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let classes = try catalogClasses.map { try LectureClass(name: $0, driveFolderID: "fictional-\($0.filter(\.isLetter).lowercased())") }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(try LectureClassManifest(generatedAt: Date(), rootFolderID: "fictional-root", classes: classes))
            .write(to: configuration.catalogURL, options: .atomic)
        let engine = try AudioRecorder(ingestManager: IngestManager(stagingDirectory: configuration.stagingDirectory), dependencies: .init(
            hasMicrophoneUsageDescription: { true }, authorizationStatus: { .authorized }, requestAccess: { true },
            makeRecorder: { url, _ in
                try Data("Synthetic preview recording".utf8).write(to: url)
                return SyntheticPreviewRecording(elapsed: elapsed)
            }))
        return CaptureCoordinator(engine: engine, configuration: configuration, compatibilityCheck: {})
    }
}

private final class SyntheticPreviewRecording: MeteredAudioRecording {
    weak var delegate: (any AVAudioRecorderDelegate)?
    let currentTime: TimeInterval
    init(elapsed: TimeInterval) { currentTime = elapsed }
    func sampleAudioLevels() -> CaptureLevels? { CaptureLevels(averageDBFS: -24, peakDBFS: -9) }
    func prepareToRecord() -> Bool { true }
    func record() -> Bool { true }
    func stop() {}
    func deleteRecording() -> Bool { true }
}
