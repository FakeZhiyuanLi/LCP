import SwiftUI
import AppKit
import Combine
import Darwin
import Foundation
import LCPClient
import LCPContextCore
import LCPContextServices

struct UnsavedChatReply {
    let automaticallyFileUploads: Bool
    let question: String
    let result: ClassPlanResult
    let profile: AgentProviderProfile
    let diagnostics: AgentRequestDiagnostics
    let reason: String
    let errorDetails: String
}

@MainActor
final class WorkspaceModel: ObservableObject {
    @Published var state = ContextState()
    @Published var selectedClassSection: CourseSection = .materials
    @Published var selection: WorkspaceRoute? = .home {
        didSet {
            if selection != oldValue {
                searchText = ""; searchResults = []; searchOmissions = []; searchHasRun = false
                searchOffset = 0; searchNextOffset = nil; searchTotal = 0
                searchSelectedMaterialIDs = []; searchMaterialsOnly = false; searchTimeLimited = false
            }
            persistPresentation()
        }
    }
    /// The Chat page's saved-chats column (formerly the Chat History page).
    @Published var chatHistoryShown = false
    /// Where the Connections page scrolls when it opens (formerly separate pages).
    @Published var connectionsFocus: ConnectionsFocus?
    @Published var editingTermID: UUID?
    @Published var presentedEditor: WorkspaceEditor?
    @Published var presentedCitation: SourceCitation?
    @Published var errorMessage: String?
    @Published var notice: String?
    @Published var showArchived = false
    @Published var searchText = ""
    @Published var searchMaterialsOnly = false
    @Published var searchSelectedMaterialIDs: Set<UUID> = []
    @Published var searchTimeLimited = false
    @Published var searchEventFrom = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date()
    @Published var searchEventUntil = Date()
    @Published var presentedContextExportClassID: UUID?
    @Published var searchResults: [ContextSearchResult] = []
    @Published var searchHasRun = false
    @Published var searchOmissions: [String] = []
    @Published var searchOffset = 0
    @Published var searchNextOffset: Int?
    @Published var searchTotal = 0
    @Published var isReady = false
    @Published var missingPayloadCount = 0
    @Published var restoreURL: URL?
    @Published private(set) var libraryTransfer: LibraryTransfer?
    private var transferTask: Task<Void, Never>?
    private var quittingDuringTransfer = false
    @Published var captureIsRecording = false
    @Published var captureClassID: UUID?
    var driveFolderTask: Task<Void, Never>?
    var driveFolderRetryTask: Task<Void, Never>?
    @Published var driveFolderFeedback: [UUID: String] = [:]
    var driveFolderRetryAfter: [UUID: Date] = [:]
    @Published var capture: CaptureCoordinator?
    /// The recording shown in the confirmation sheet. Closing the sheet never discards it.
    @Published var captureConfirmation: PendingCapture?
    /// The Recording Options sheet (formerly the Capture page).
    @Published var recordingOptions: RecordingOptionsRequest?
    /// A confirmation that waits for the options sheet to finish closing.
    var queuedCaptureConfirmation: PendingCapture?
    var afterRecordingOptionsDismiss: [@MainActor () -> Void] = []
    @Published var captureDiscardConfirmationShown = false
    var captureDiscardArmedFor: UUID?
    /// Deferred recordings found at launch, waiting their turn for the sheet.
    @Published var recoveredCaptures: [PendingCapture] = []
    /// Whether the class search field has keyboard focus (⌘F sets it; Escape clears it).
    @Published var classSearchFocused = false
    /// The Refine Transcript Sections sheet over the workspace (from a lecture's ⋯ menu).
    @Published var transcriptRefineScope: TranscriptRefineScope?
    /// Quit was requested with a recording unconfirmed; quit continues after the decision.
    @Published var quitAfterCaptureDecision = false
    var quitConfirmedWithPendingCapture = false
    var captureConfiguration = CaptureConfiguration.live
    /// The Settings window's tab, and which part of Accounts it shows.
    @Published var settingsTab: SettingsTab = .general
    @Published var accountsPart: SettingsSection = .lcpSync
    /// Set by the workspace window to SwiftUI's `openSettings` action (macOS 14 opens
    /// Settings only through it); tests replace it.
    var showSettingsWindow: @MainActor () -> Void = {}
    /// Synthetic previews only: show the toolbar Record control in a fixed state.
    @Published var previewToolbarPhase: ToolbarRecordState.Phase?
    /// Synthetic previews only: open the toolbar Record popover.
    @Published var previewShowsRecordPopover = false
    var terminateApp: @MainActor () -> Void = { NSApp.terminate(nil) }
    var captureInProgress: Bool { captureIsRecording || capture?.state == .requestingPermission }
    @Published var canvasSyncInterval: CanvasSyncInterval = .hourly
    @Published private(set) var canvasSyncStatus = "Canvas coursework refresh is waiting for setup."
    @Published private(set) var canvasSyncLastRun: Date?
    @Published private(set) var canvasSyncPendingReviews: [CourseworkImportReview] = []
    @Published private(set) var canvasSyncInProgress = false
    @Published var presentedCanvasCourseworkReview: CourseworkImportReview?
    private var canvasSyncTask: Task<Void, Never>?
    private var canvasSyncLastAttempt: Date?
    private var localPollingTimer: DispatchSourceTimer?
    private var captureSubscriptions = Set<AnyCancellable>()
    @Published var rootURL: URL {
        didSet {
            if rootURL != oldValue {
                resetAgentSessions()
                cancelLocalTranscriptions()
                configureSync()
                autoTranscribeAfterSave = UserDefaults.standard.bool(forKey: Self.autoTranscribeKey(for: rootURL))
                lectureDurations = [:]
                recoverNoteDrafts()
            }
        }
    }
    private let usesPersistentProfilePreference: Bool
    /// The --demo profile holds fictional classes only and never syncs.
    let isDemoProfile: Bool
    /// Device preferences (collapsed terms). Tests inject their own suite.
    var devicePreferences: UserDefaults = .standard
    /// Collapsed terms for demo and temporary libraries, never written to defaults.
    var memoryCollapsedTerms: [String: Set<String>] = [:]
    /// The Appearance setting for demo and temporary libraries, never written to defaults.
    var memoryAppearance: AppAppearance?
    /// Synthetic previews fix their own colour scheme (set by the app for `--demo` captures).
    var previewOwnsAppearance = false
    /// Synthetic previews only: an insertion line to show in the sidebar.
    var previewDropGap: ClassDropGap?
    /// Reorders shown in the sidebar and waiting to save, oldest first (build 125).
    var pendingClassOrders: [PendingClassOrder] = []
    var classOrderSaveTask: Task<Void, Never>?
    /// A save is scheduled and hasn't started, so later reorders join it (build 127).
    var classOrderSaveQueued = false
    /// Class order saves made (tests and the demo timing check).
    var classOrderSaveCount = 0
    /// A dropped order waiting for the drag session to end (build 127).
    var queuedClassDrop: QueuedClassDrop?
    /// When the current class drag began, for the drag log.
    var classDragStartedAt: CFTimeInterval?
    /// How long the last order change took to draw: from the change to the end of that run-loop turn.
    var lastOrderRenderMilliseconds: Double?
    /// The main thread's CPU time over the same span.
    var lastOrderRenderCPUMilliseconds: Double?
    /// How long the last class order save took on the main actor.
    var lastOrderSaveMilliseconds: Double?
    /// Synthetic previews only: show the Notes list's Trash.
    var previewShowsNoteTrash = false
    /// Synthetic previews only: open the note History popover.
    var previewShowsNoteHistory = false
    /// Open notes, drafts and autosave (build 128).
    lazy var notes = NoteSessions(model: self)
    /// The revisions before and after the last class order save, when it saved order only.
    var lastClassOrderSaveRevisions: (before: UInt64, after: UInt64)?
    /// `allowsSyntheticDiagnostics` for the open library.
    private var syntheticDiagnosticsCache: (root: URL, allowed: Bool)?
    /// Tests only: makes the next class order save fail.
    var classOrderSaveFault: (() throws -> Void)?
    /// Synthetic previews only (`--preview-context-menu`): sidebar class row frames in window points.
    var previewRowFrames: [String: CGRect] = [:]
    var recordsPreviewRowFrames: Bool {
        allowsSyntheticDiagnostics && ProcessInfo.processInfo.arguments.contains("--preview-context-menu")
    }
    /// LCP Sync for the open library; replaced when another library opens.
    @Published var sync: SyncController?
    private var lastImportedFeedIndex: Data?
    private var lastAttemptedFeedIndex: Data?
    private var lastFeedError: String?
    private var automaticFeedSuspendedIndex: Data?
    private var lastRepositoryFingerprint: RepositoryFingerprint?
    private var queuedWorkspaceAction: String?
    private var runningWorkspaceAction: String?
    var repository: ContextRepository?

    private struct RepositoryFingerprint: Equatable {
        let store: FileStamp
        let wal: FileStamp
        let sharedMemory: FileStamp
        let schema: FileStamp
    }

    private struct FileStamp: Equatable {
        let exists: Bool
        let size: UInt64
        let modificationTime: TimeInterval
        let inode: UInt64
    }

    var selectedClassID: UUID? {
        if case .classDetail(let id) = selection { return id }
        return nil
    }
    var selectedClass: ClassEnrollment? { state.classes.first { $0.id == selectedClassID } }
    var visibleClasses: [ClassEnrollment] {
        state.sortedClasses(includingArchived: showArchived)
    }
    var activeClasses: [ClassEnrollment] {
        state.sortedClasses(includingArchived: false)
    }

    var visibleClassGroups: [WorkspaceClassGroup] {
        state.visibleClassGroups(includingArchived: showArchived)
    }

    private static let canvasSyncIntervalKey = "LCPDesktop.canvasSyncInterval"
    private static func canvasSyncLastRunKey(for root: URL) -> String {
        "LCPDesktop.canvasSyncLastRun.\(root.standardizedFileURL.path)"
    }

    init(arguments: [String] = ProcessInfo.processInfo.arguments, agentProviders: AgentProviders = .init()) {
        self.agentProviders = agentProviders
        usesPersistentProfilePreference = !arguments.contains("--profile-root") && !arguments.contains("--demo") && ProcessInfo.processInfo.environment["LCP_DESKTOP_ROOT"] == nil
        isDemoProfile = arguments.contains("--demo")
        if let index = arguments.firstIndex(of: "--profile-root"), arguments.indices.contains(index + 1) {
            rootURL = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
        } else if let customRoot = ProcessInfo.processInfo.environment["LCP_DESKTOP_ROOT"], !customRoot.isEmpty {
            rootURL = URL(fileURLWithPath: customRoot, isDirectory: true)
        } else if arguments.contains("--demo") {
            rootURL = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-Desktop-Demo", isDirectory: true)
        } else if let preferred = UserDefaults.standard.string(forKey: "LCPDesktopLibraryRoot"), !preferred.isEmpty {
            rootURL = URL(fileURLWithPath: preferred, isDirectory: true)
        } else {
            rootURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("LCP Desktop", isDirectory: true)
        }
        if let raw = UserDefaults.standard.object(forKey: Self.canvasSyncIntervalKey) as? Int,
           let saved = CanvasSyncInterval(rawValue: raw) {
            canvasSyncInterval = saved
        }
        canvasSyncLastRun = UserDefaults.standard.object(forKey: Self.canvasSyncLastRunKey(for: rootURL)) as? Date
        autoTranscribeAfterSave = UserDefaults.standard.bool(forKey: Self.autoTranscribeKey(for: rootURL))
        do {
            repository = try ContextRepository(rootURL: rootURL)
            refresh()
            if arguments.contains("--demo") && state.classes.isEmpty { try seedDemo() }
            else { restorePresentation() }
            lastRepositoryFingerprint = repositoryFingerprint()
            isReady = true
            recoverNoteDrafts()
            canvasSyncStatus = canvasSyncInterval == .manual
                ? "Canvas coursework refresh is manual."
                : "Canvas coursework refresh is scheduled (\(canvasSyncInterval.label.lowercased()))."
            processPendingDriveFolders()
            refreshCanvasReviewQueue()
            configureSync()
            if allowsSyntheticDiagnostics, arguments.contains("--render-preview"), arguments.contains("--preview-overview") {
                selection = .home
            }
            if allowsSyntheticDiagnostics, let index = arguments.firstIndex(of: "--preview-class-section"), arguments.indices.contains(index + 1),
               let section = CourseSection(rawValue: arguments[index + 1]), let course = activeClasses.first {
                showClassSection(section, for: course.id)
                if let queryIndex = arguments.firstIndex(of: "--preview-class-search"), arguments.indices.contains(queryIndex + 1) {
                    searchText = arguments[queryIndex + 1]
                    runSearch()
                }
            }
            if allowsSyntheticDiagnostics, arguments.contains("--review-context-share"), let classID = selectedClassID {
                presentedContextExportClassID = classID
            }
        } catch { errorMessage = "The library could not be opened. Your files have been preserved. \(error.localizedDescription)" }
    }

    func refresh() {
        guard let repository else { return }
        do {
            try repository.refresh()
            let refreshed = applyingPendingClassOrders(to: repository.state)
            if state != refreshed { state = refreshed }
            let threads = state.chatThreads ?? []
            for session in chatSessions.values { session.initializeSelection(from: threads) }
            missingPayloadCount = repository.unavailablePayloads.count
            lastRepositoryFingerprint = repositoryFingerprint()
        } catch { errorMessage = "The library could not be refreshed. Current context is preserved. \(error.localizedDescription)" }
    }

    @discardableResult
    func refreshIfChanged() -> Bool {
        guard repository != nil else { return false }
        guard repositoryFingerprint() != lastRepositoryFingerprint else { return false }
        refresh()
        return true
    }
    /// Runs an operation, then reads the library back in full. For operations that only read, or
    /// whose writes don't go through `ContextRepository.update` (so the repository's state and
    /// availability may not be current), and to pick up changes made outside this workspace.
    func perform(_ operation: () throws -> Void) {
        do { try operation(); refresh() }
        catch { errorMessage = error.localizedDescription }
    }

    /// Runs an operation whose library writes all go through `ContextRepository.update` (with any
    /// `storePayload` it needs), then adopts the state `update` wrote instead of reading, validating
    /// and hashing it all again (build 126). If any step throws, the library is read back in full so
    /// the workspace shows exactly what is stored.
    func performSave(_ operation: () throws -> Void) {
        do {
            try operation()
            adoptRepositoryState()
        } catch {
            errorMessage = error.localizedDescription
            refresh()
        }
    }
    func mutate(_ operation: (inout ContextState) throws -> Void) {
        guard let repository else { return }
        do {
            try repository.update(operation)
            adoptRepositoryState()
        } catch { errorMessage = error.localizedDescription }
    }

    /// After a save: `update` just validated and wrote exactly `repository.state` under the exclusive
    /// lock, so the workspace adopts it instead of reading, validating and hashing it all again.
    /// Reorders still waiting to save are laid over it, so the sidebar never jumps back. Changes
    /// made outside this workspace are picked up by `refresh()` (launch, `refreshIfChanged`).
    /// Reopens notes left unsaved (a crash, a forced quit) from the library's draft store.
    func recoverNoteDrafts() {
        let count = notes.libraryOpened(root: rootURL)
        if count > 0 {
            notice = count == 1 ? "Recovered 1 unsaved note. It's open in its class's Notes; it saves when you leave it."
                : "Recovered \(count) unsaved notes. They're in their classes' Notes and save when you leave them."
        }
    }

    func adoptRepositoryState() {
        guard let repository else { return }
        let adopted = applyingPendingClassOrders(to: repository.state)
        if state != adopted { state = adopted }
        let threads = state.chatThreads ?? []
        for session in chatSessions.values { session.initializeSelection(from: threads) }
        missingPayloadCount = repository.unavailablePayloads.count
        lastRepositoryFingerprint = repositoryFingerprint()
    }

    func setCanvasSyncInterval(_ interval: CanvasSyncInterval) {
        canvasSyncInterval = interval
        UserDefaults.standard.set(interval.rawValue, forKey: Self.canvasSyncIntervalKey)
        canvasSyncLastAttempt = nil
        if interval == .manual {
            canvasSyncTask?.cancel()
            canvasSyncTask = nil
            canvasSyncStatus = "Canvas coursework refresh is manual."
        } else {
            canvasSyncStatus = "Canvas coursework refresh is scheduled (\(interval.label.lowercased()))."
            maybeSyncCanvas()
        }
    }

    func syncCanvasNow() {
        startCanvasSync(force: true)
    }

    func maybeSyncCanvas() {
        guard canvasSyncInterval != .manual,
              let lastAttempt = canvasSyncLastAttempt else {
            if canvasSyncInterval != .manual { startCanvasSync(force: false) }
            return
        }
        guard Date.now.timeIntervalSince(lastAttempt) >= canvasSyncInterval.seconds else { return }
        startCanvasSync(force: false)
    }

    func linkCanvasCourse(classID: UUID, courseID: String) {
        guard storeCanvasLink(classID: classID, courseID: courseID) else { return }
        notice = "Canvas course linked. Automatic refresh is now enabled for this class."
        syncCanvasNow()
    }

    /// The save part of linking a Canvas course (no network).
    @discardableResult
    func storeCanvasLink(classID: UUID, courseID: String) -> Bool {
        guard Int64(courseID).map({ $0 > 0 }) == true, let repository else { return false }
        do {
            try repository.update { state in
                guard let index = state.classes.firstIndex(where: { $0.id == classID }) else {
                    throw DesktopUIError.message("This class is no longer in the library.")
                }
                state.classes[index].canvasCourseID = courseID
                state.classes[index].canvasAutoImportEnabled = true
            }
            adoptRepositoryState()
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func setCanvasAutoImport(classID: UUID, enabled: Bool) {
        guard let repository else { return }
        var hasLinkedCourse = false
        do {
            try repository.update { state in
                guard let index = state.classes.firstIndex(where: { $0.id == classID }) else {
                    throw DesktopUIError.message("This class is no longer in the library.")
                }
                state.classes[index].canvasAutoImportEnabled = enabled
                hasLinkedCourse = state.classes[index].canvasCourseID != nil
            }
            adoptRepositoryState()
            notice = enabled
                ? "Automatic Canvas import is enabled for this class."
                : "Automatic Canvas import is paused for this class."
            if enabled && hasLinkedCourse { syncCanvasNow() }
        } catch { errorMessage = error.localizedDescription }
    }

    func unlinkCanvasCourse(classID: UUID) {
        guard let repository else { return }
        do {
            try repository.update { state in
                guard let index = state.classes.firstIndex(where: { $0.id == classID }) else {
                    throw DesktopUIError.message("This class is no longer in the library.")
                }
                state.classes[index].canvasCourseID = nil
                state.classes[index].canvasAutoImportEnabled = nil
            }
            adoptRepositoryState()
            notice = "Automatic Canvas refresh is disabled for this class."
        } catch { errorMessage = error.localizedDescription }
    }

    /// `rereadingLibrary: false` right after this workspace's own save, whose state it has adopted.
    func refreshCanvasReviewQueue(rereadingLibrary: Bool = true) {
        guard let repository else {
            canvasSyncPendingReviews = []
            return
        }
        do {
            if rereadingLibrary { try repository.refresh() }
            adoptRepositoryState()
        } catch {
            canvasSyncPendingReviews = []
            return
        }
        let service = CourseworkService(repository: repository)
        var reviews: [CourseworkImportReview] = []
        for material in state.materials where material.kind == "uci-canvas" {
            do {
                let review = try service.reviewCanvasMaterial(material.id, refreshingRepository: false)
                if review.previous == nil || review.proposed != review.previous {
                    reviews.append(review)
                }
            } catch { continue }
        }
        canvasSyncPendingReviews = reviews.sorted { $0.proposed.title.localizedStandardCompare($1.proposed.title) == .orderedAscending }
    }

    func presentNextCanvasReview() {
        refreshCanvasReviewQueue()
        presentedCanvasCourseworkReview = canvasSyncPendingReviews.first
    }

    /// Applies a reviewed Canvas coursework proposal to the review's own class.
    /// The Settings queue covers every class, so this never depends on the
    /// class the workspace currently shows. CourseworkService rechecks the class,
    /// material revision, coursework snapshot and term time zone under its lock.
    func acceptCourseworkReview(_ review: CourseworkImportReview) throws {
        guard let repository else { throw DesktopUIError.message("The class library is unavailable.") }
        try repository.refresh()
        guard repository.state.classes.contains(where: { $0.id == review.proposed.classID }) else {
            refresh()
            refreshCanvasReviewQueue()
            throw DesktopUIError.message("This assignment's class is no longer in the library.")
        }
        _ = try CourseworkService(repository: repository).accept(review)
        refreshCanvasReviewQueue(rereadingLibrary: false)
    }

    private func startCanvasSync(force: Bool) {
        guard isReady, repository != nil, !restorePending, !canvasSyncInProgress else { return }
        if !force, canvasSyncInterval == .manual { return }
        let activeClasses = state.classes.filter { !$0.archived }
        guard !activeClasses.isEmpty else {
            canvasSyncStatus = "Add a class before enabling Canvas coursework refresh."
            canvasSyncLastAttempt = Date.now
            return
        }
        let linkedClasses = activeClasses.filter { $0.canvasCourseID != nil }
        guard !linkedClasses.isEmpty else {
            canvasSyncStatus = "Link a Canvas course to a class in University Services to enable automatic refresh."
            canvasSyncLastAttempt = Date.now
            return
        }
        let importingClasses = linkedClasses.filter { $0.canvasAutoImportEnabled != false }
        guard !importingClasses.isEmpty else {
            canvasSyncStatus = "Automatic Canvas import is paused for every linked class."
            canvasSyncLastAttempt = Date.now
            return
        }
        canvasSyncLastAttempt = Date.now
        canvasSyncInProgress = true
        canvasSyncStatus = "Checking the Canvas connection…"
        let credentials = UniversityCredentials.forLibrary(rootURL)
        canvasSyncTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.canvasSyncInProgress = false
                self.canvasSyncTask = nil
            }
            do {
                let token = try await credentials.canvasTokenAsync()
                try Task.checkCancellation()
                self.canvasSyncStatus = "Refreshing Canvas coursework…"
                let client = UciCanvasClient(token: token)
                let courses = try await client.allCourses()
                try Task.checkCancellation()
                let matching = CanvasCourseworkSyncService.match(classes: importingClasses, courses: courses)
                let batch = try await CanvasCourseworkSyncService().fetch(client: client, matches: matching.matches)
                try Task.checkCancellation()
                guard !self.restorePending else {
                    self.canvasSyncStatus = "Canvas refresh paused while the library is being restored."
                    return
                }
                guard let repository = self.repository else { return }
                var newMaterials = 0
                var revisedMaterials = 0
                var unchangedMaterials = 0
                var failures = batch.skipped
                for source in batch.sources {
                    try Task.checkCancellation()
                    guard !self.restorePending else {
                        self.canvasSyncStatus = "Canvas refresh paused while the library is being restored."
                        return
                    }
                    guard let remoteID = source.document.remoteID, !remoteID.isEmpty else {
                        failures.append("\(source.item.title): Canvas did not provide a stable source identity")
                        continue
                    }
                    let beforeMaterials = repository.state.materials.count
                    let beforeRevisions = repository.state.materialRevisions.count
                    do {
                        _ = try MaterialService(repository: repository).importUniversityDocument(
                            source.document, classID: source.match.classID, provider: "uci-canvas",
                            remoteID: remoteID, title: source.item.title)
                        let materialDelta = repository.state.materials.count - beforeMaterials
                        let revisionDelta = repository.state.materialRevisions.count - beforeRevisions
                        if materialDelta > 0 { newMaterials += materialDelta }
                        else if revisionDelta > 0 { revisedMaterials += revisionDelta }
                        else { unchangedMaterials += 1 }
                    } catch {
                        failures.append("\(source.item.title): \(error.localizedDescription)")
                    }
                }
                // Every import above saved through `update` (a failed item saved nothing).
                self.refreshCanvasReviewQueue(rereadingLibrary: false)
                let completedAt = Date.now
                self.canvasSyncLastRun = completedAt
                UserDefaults.standard.set(completedAt, forKey: Self.canvasSyncLastRunKey(for: self.rootURL))
                let pending = self.canvasSyncPendingReviews.count
                var message = "Canvas refreshed \(batch.sources.count) source(s). \(newMaterials) new, \(revisedMaterials) updated, \(unchangedMaterials) unchanged."
                if pending > 0 { message += " \(pending) coursework item(s) await review." }
                if !matching.unmatched.isEmpty { message += " \(matching.unmatched.count) linked class(es) need attention." }
                if !failures.isEmpty { message += " \(failures.count) item(s) were skipped." }
                self.canvasSyncStatus = message
            } catch is CancellationError {
                self.canvasSyncStatus = "Canvas refresh cancelled."
            } catch {
                self.canvasSyncStatus = "Canvas refresh failed. \(error.localizedDescription)"
            }
        }
    }

    /// Global commands share the workspace's presenter. Reserve the next turn
    /// and recheck after bringing it forward; AppKit panels run nested event loops.
    func inWorkspace(_ actionName: String, _ action: @escaping @MainActor @Sendable () -> Void) {
        guard let delegate = DesktopAppDelegate.active else {
            notice = "LCP is still opening its workspace. Try \(actionName) again when it is ready."
            return
        }
        delegate.showWorkspace()
        guard canBeginWorkspaceAction(actionName) else { return }
        queuedWorkspaceAction = actionName
        DispatchQueue.main.async { [self] in
            queuedWorkspaceAction = nil
            guard canBeginWorkspaceAction(actionName) else { return }
            runningWorkspaceAction = actionName
            defer { runningWorkspaceAction = nil }
            action()
        }
    }
    private func canBeginWorkspaceAction(_ actionName: String) -> Bool {
        let blocker: String?
        if libraryTransfer == .restore { blocker = "library restore" }
        else if let queuedWorkspaceAction { blocker = "the pending \(queuedWorkspaceAction) action" }
        else if let runningWorkspaceAction { blocker = "the \(runningWorkspaceAction) action" }
        else if presentedEditor != nil { blocker = "the current editor" }
        else if presentedCitation != nil { blocker = "the source reader" }
        else if presentedContextExportClassID != nil { blocker = "the context export review" }
        else if restoreURL != nil { blocker = "the restore confirmation" }
        else if errorMessage != nil { blocker = "the current error alert" }
        else if NSApp.modalWindow != nil || NSApp.windows.contains(where: { $0.attachedSheet != nil }) { blocker = "the open dialog" }
        else { blocker = nil }
        guard let blocker else { return true }
        notice = "Finish or cancel \(blocker) before choosing \(actionName). Your current work is preserved."
        return false
    }
    func importMaterials(for target: UUID? = nil) {
        guard let classID = target ?? selectedClassID else { return }
        inWorkspace("Import Material") { [self] in importMaterialsInWorkspace(for: classID) }
    }
    private func importMaterialsInWorkspace(for classID: UUID) {
        guard let course = state.classes.first(where: { $0.id == classID }), let repository else { return }
        let classLabel = course.shortLabel
        let panel = NSOpenPanel()
        panel.title = "Add Materials to \(classLabel)"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.message = "LCP keeps an immutable copy of each original. Text, Markdown, PDF, and RTF can be searched."
        guard panel.runModal() == .OK else { return }
        performSave {
            let service = MaterialService(repository: repository)
            for url in panel.urls { _ = try service.importMaterial(from: url, classID: classID) }
            notice = "Added \(panel.urls.count) material\(panel.urls.count == 1 ? "" : "s") to \(classLabel)."
        }
    }
    func runSearch(offset: Int = 0) {
        guard let classID = selectedClassID, let repository else { return }
        perform {
            let materials = searchMaterialsOnly ? searchSelectedMaterialIDs.sorted { $0.uuidString < $1.uuidString } : nil
            guard !searchMaterialsOnly || !searchSelectedMaterialIDs.isEmpty else { throw DesktopUIError.message("Choose at least one material, or select all class context.") }
            let page = try RetrievalService(repository: repository).search(ContextQuery(classIDs: [classID], text: searchText, limit: 40, offset: offset,
                materialIDs: materials, eventFrom: searchTimeLimited ? searchEventFrom : nil, eventUntil: searchTimeLimited ? searchEventUntil : nil))
            searchResults = page.results; searchOmissions = page.omissions; searchOffset = offset
            searchNextOffset = page.nextOffset; searchTotal = page.total; searchHasRun = true
        }
    }
    func openCitationURL(_ url: URL, delivery: String, onPresented: @escaping @MainActor @Sendable () -> Void) {
        inWorkspace("Open Citation") { [self] in
            if let citation = resolveAndPresentCitationURL(url) {
                recordCitationEvent(citation, delivery: delivery)
                onPresented()
            }
        }
    }
    private func resolveAndPresentCitationURL(_ url: URL) -> SourceCitation? {
        do {
            guard let repository else { throw DesktopUIError.message("Open a local library before resolving a citation.") }
            try repository.refresh(); state = repository.state
            let citation = try CitationLink.decode(url)
            guard state.classes.contains(where: { $0.id == citation.classID }) else {
                throw DesktopUIError.message("This citation belongs to another library or a class that is unavailable.")
            }
            _ = try RetrievalService(repository: repository).resolve(citation)
            selection = .classDetail(citation.classID)
            presentedCitation = citation
            return citation
        } catch { errorMessage = error.localizedDescription; return nil }
    }
    var allowsSyntheticDiagnostics: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("--profile-root"), arguments.contains("--demo") || arguments.contains("--synthetic-fixture") else { return false }
        // Resolving the paths touches the disk; views ask on every update (build 127).
        if let cached = syntheticDiagnosticsCache, cached.root == rootURL { return cached.allowed }
        let allowed = Self.isTemporaryLibrary(rootURL)
        syntheticDiagnosticsCache = (rootURL, allowed)
        return allowed
    }

    private static func isTemporaryLibrary(_ rootURL: URL) -> Bool {
        let path = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
        let allowedRoots = [URL(fileURLWithPath: "/tmp", isDirectory: true), URL(fileURLWithPath: "/private/tmp", isDirectory: true), FileManager.default.temporaryDirectory]
            .map { $0.resolvingSymlinksInPath().standardizedFileURL.path }
        return allowedRoots.contains { path.hasPrefix($0 + "/") }
    }
    func recordCitationEvent(_ citation: SourceCitation, delivery: String) {
        let arguments = ProcessInfo.processInfo.arguments
        guard allowsSyntheticDiagnostics, let index = arguments.firstIndex(of: "--event-receipt"), arguments.indices.contains(index + 1) else { return }
        struct Receipt: Encodable { var schemaVersion = 1; let delivery: String; let resolved = true; let classID: UUID; let sourceID: UUID; let revisionID: UUID; let payloadSHA256: String; let locator: SourceLocator; let receivedAt = Date() }
        do {
            let receipt = Receipt(delivery: delivery, classID: citation.classID, sourceID: citation.sourceID, revisionID: citation.revisionID, payloadSHA256: citation.payloadSHA256, locator: citation.locator)
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]; encoder.dateEncodingStrategy = .iso8601
            let destination = URL(fileURLWithPath: arguments[index + 1])
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(receipt).write(to: destination, options: .atomic)
        } catch { errorMessage = "Could not write the synthetic citation event receipt: \(error.localizedDescription)" }
    }
    func exportBackup() {
        inWorkspace("Back Up Library") { [self] in exportBackupInWorkspace() }
    }
    private func exportBackupInWorkspace() {
        guard let repository, libraryTransfer == nil else { return }
        let panel = NSSavePanel()
        panel.title = "Back Up LCP Library"
        panel.nameFieldStringValue = "LCP-Backup-\(Date.now.formatted(.iso8601.year().month().day().dateSeparator(.dash)))"
        panel.message = "Choose a new folder for your class notes, original materials, and saved citations."
        let audioOption = NSButton(checkboxWithTitle: "Include linked lecture audio", target: nil, action: nil)
        audioOption.state = .off
        audioOption.setAccessibilityHelp("Copies linked recordings into this backup for offline playback after restore.")
        audioOption.sizeToFit()
        panel.accessoryView = audioOption
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let includeAudio = audioOption.state == .on
        startTransfer(.backup) { [self] in
            try await repository.exportBackupInBackground(to: url, includingLinkedAudio: includeAudio)
            notice = "Backup saved to \(url.lastPathComponent)."
        }
    }
    func chooseRestore() {
        inWorkspace("Restore Verified Backup") { [self] in chooseRestoreInWorkspace() }
    }
    private func chooseRestoreInWorkspace() {
        guard libraryTransfer == nil else { return }
        do { try verifyRestoreCaptureIdle() } catch { notice = error.localizedDescription; return }
        let panel = NSOpenPanel()
        panel.title = "Choose LCP Backup"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if repository == nil { recoverToNewProfile(from: url) } else { restoreURL = url }
    }
    private func recoverToNewProfile(from backupURL: URL) {
        let panel = NSSavePanel()
        panel.title = "Create a Recovered LCP Library"
        panel.nameFieldStringValue = "LCP Recovered Library"
        panel.message = "Choose a new folder name. LCP validates the entire backup before opening it. The unreadable original library is preserved in place."
        guard panel.runModal() == .OK, let newRoot = panel.url else { return }
        do { try verifyRestoreCaptureIdle() } catch { notice = error.localizedDescription; return }
        startTransfer(.restore) { [self] in
            guard !FileManager.default.fileExists(atPath: newRoot.path), newRoot.standardizedFileURL != rootURL.standardizedFileURL else { throw DesktopUIError.message("Choose a new folder name; existing folders will not be replaced.") }
            let recovered = try ContextRepository(rootURL: newRoot)
            try await recovered.restoreBackupInBackground(from: backupURL, expectedRevision: recovered.state.revision) {
                try self.verifyRestoreCanCommit()
            }
            let oldRoot = rootURL
            openRecoveredLibrary(recovered)
            notice = "Verified backup opened in a new library. The original remains at \(oldRoot.path). Agent grants require renewed setup."
        }
    }

    /// Switches the workspace to a library that a verified restore just created in a new folder.
    func openRecoveredLibrary(_ recovered: ContextRepository) {
        let newRoot = recovered.rootURL
        repository = recovered; rootURL = newRoot; state = recovered.state; missingPayloadCount = recovered.unavailablePayloads.count
        isReady = true; selection = .home; errorMessage = nil
        lastImportedFeedIndex = nil; lastAttemptedFeedIndex = nil
        if usesPersistentProfilePreference { UserDefaults.standard.set(newRoot.path, forKey: "LCPDesktopLibraryRoot") }
    }

    /// An LCP Sync restore into a new library runs as a library restore transfer: capture must be
    /// idle, and other work pauses until it finishes.
    func startSyncRestore(_ operation: @escaping @MainActor (_ verifyCanCommit: @escaping @MainActor () throws -> Void) async throws -> Void) throws {
        guard libraryTransfer == nil else { throw DesktopUIError.message("Wait for the current backup or restore to finish.") }
        try verifyRestoreCaptureIdle()
        startTransfer(.restore) { [self] in
            try await operation { try self.verifyRestoreCanCommit() }
        }
    }
    func restoreBackup() {
        // Continue the restore confirmation; a second admission would block it.
        guard let repository, let url = restoreURL else { return }
        // A native confirmation sheet may still be dismissing when verification finishes.
        // Only this specific sheet may remain attached when the validated state is committed.
        let closingConfirmation = NSApp.keyWindow?.sheetParent != nil ? NSApp.keyWindow : NSApp.keyWindow?.attachedSheet
        let expectedRevision = state.revision
        restoreURL = nil
        do { try verifyRestoreCaptureIdle() } catch { notice = error.localizedDescription; return }
        startTransfer(.restore) { [self] in
            try await repository.restoreBackupInBackground(from: url, expectedRevision: expectedRevision) {
                try self.verifyRestoreCanCommit(dismissing: closingConfirmation)
            }
            resetAgentSessions()
            state = repository.state
            missingPayloadCount = repository.unavailablePayloads.count
            selection = .home
            lastImportedFeedIndex = nil
            lastAttemptedFeedIndex = nil
            notice = "Library restored after full payload validation. Agent grants require renewed setup."
        }
    }

    var restorePending: Bool {
        restoreURL != nil || libraryTransfer == .restore || queuedWorkspaceAction == "Restore Verified Backup"
            || runningWorkspaceAction == "Restore Verified Backup"
    }

    private func verifyRestoreCaptureIdle() throws {
        switch capture?.state {
        case .requestingPermission, .recording, .finalizing, .awaitingDecision:
            throw DesktopUIError.message("Finish the current recording or microphone request, and confirm any stopped recording, before restoring your library.")
        default: break
        }
    }

    private func verifyRestoreCanCommit(dismissing confirmation: NSWindow? = nil) throws {
        try verifyRestoreCaptureIdle()
        let activeDialog = NSApp.windows.contains { window in
            guard let sheet = window.attachedSheet else { return false }
            return sheet !== confirmation
        } || (NSApp.modalWindow != nil && NSApp.modalWindow !== confirmation)
        guard presentedEditor == nil, presentedCitation == nil, presentedContextExportClassID == nil,
              errorMessage == nil, !activeDialog else {
            throw DesktopUIError.message("Restore stopped because a dialog is open. Finish or cancel it before restoring again.")
        }
    }

    private func startTransfer(_ transfer: LibraryTransfer, operation: @escaping @MainActor () async throws -> Void) {
        guard libraryTransfer == nil else { return }
        sync?.cancelAutomaticBackup()
        if transfer == .restore {
            for session in chatSessions.values { session.stop() }
            for session in plannerSessions.values { session.cancel() }
            canvasSyncTask?.cancel()
            canvasSyncTask = nil
            canvasSyncInProgress = false
            canvasSyncStatus = "Canvas refresh paused while the library is being restored."
            resetDriveFolderWork()
        }
        libraryTransfer = transfer
        transferTask = Task { @MainActor [self] in
            defer {
                libraryTransfer = nil
                transferTask = nil
                if transfer == .restore { processPendingDriveFolders() }
            }
            do { try Task.checkCancellation(); try await operation() }
            catch is CancellationError { notice = transfer == .restore ? "Restore cancelled." : "Backup cancelled." }
            catch {
                // An export can finish while a class editor or other sheet is
                // active. Keep its draft and present the result in the workspace.
                notice = error.localizedDescription
            }
        }
    }

    func cancelLibraryTransfer() { transferTask?.cancel() }

    func exportContextBundle(for target: UUID? = nil) {
        guard let classID = target ?? selectedClassID else { return }
        inWorkspace("Export Class Context") { [self] in
            guard repository != nil, state.classes.contains(where: { $0.id == classID }) else { return }
            presentedContextExportClassID = classID
        }
    }

    func openPlanner(for classID: UUID? = nil) {
        let target = classID ?? selectedClassID
        inWorkspace(target == nil ? "Open Planner" : "Open Class Plan") { [self] in
            if let target {
                showClassSection(.planner, for: target)
            } else {
                selection = .planner
            }
        }
    }

    @Published private(set) var unsavedChatReplies: [UUID?: UnsavedChatReply] = [:]
    /// Replaced only by tests and `--demo` previews (fictional profiles that never send a request).
    var agentProviders: AgentProviders
    private var chatSessions: [UUID?: ChatSession] = [:]
    private var plannerSessions: [UUID?: PlannerSession] = [:]
    @Published private(set) var transcriptionStatuses: [UUID: String] = [:]
    /// Lectures being transcribed by Transcribe Missing (single ones use transcriptionTasks).
    @Published var transcribingIDs: Set<UUID> = []
    @Published var transcriptionFailures: Set<UUID> = []
    /// Lecture lengths, read from transcripts or local audio.
    @Published var lectureDurations: [UUID: TimeInterval] = [:]
    /// Moves a file to the macOS Trash; injectable for tests. Returns where it went.
    var trashItem: (URL) throws -> URL = { url in
        var result: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &result)
        return (result as URL?) ?? url
    }
    /// Transcribes one lecture and saves its transcript. Tests replace it with a fake service.
    var lectureTranscriber: (@MainActor (UUID, LectureTranscriptSource) async throws -> Void)?
    var makeTranscriptionClient: @MainActor (URL) async throws -> ElevenLabsTranscriptionClient = { root in
        let key = try await ElevenLabsCredentials.forLibrary(root).apiKeyAsync()
        return try ElevenLabsTranscriptionClient(apiKey: key)
    }
    /// Recordings a capture owns in previews and tests (otherwise the coordinator's session).
    var previewCaptureOwnerIDs: Set<UUID> = []
    /// "Transcribe with ElevenLabs after saving", remembered per library.
    @Published var autoTranscribeAfterSave = false {
        didSet { UserDefaults.standard.set(autoTranscribeAfterSave, forKey: Self.autoTranscribeKey(for: rootURL)) }
    }
    @Published var elevenLabsConnected = false
    /// Synthetic previews only: treat ElevenLabs as connected, and open a Remove confirmation.
    var previewElevenLabsConnected = false
    /// Synthetic previews only: show the "Very quiet" hint while recording.
    var previewQuietRecording = false
    @Published var previewRemoveRecordingID: UUID?
    /// Synthetic previews only: the lecture to open in the Lectures tab.
    var previewSelectedRecordingID: UUID?
    var previewScrollToTranscript = false
    /// Synthetic previews only: scroll the Planner to the plan card's top or bottom.
    var previewPlannerScroll: String?
    var autoTranscribeOverride: AutoTranscribeAvailability?
    /// The Transcribe Missing sheet for a class, and its run (which outlives the sheet).
    @Published var transcribeMissingClassID: UUID?
    @Published var transcribeMissingRun: TranscribeMissingRun?
    /// How much of each lecture would be sent (trailing silence left out), measured once.
    @Published var transcriptionPlans: [UUID: TrailingSilenceAnalysis] = [:]
    /// For long recordings with no clear end: what the user chose to send (else the default).
    @Published var sendChoices: [UUID: SendLimitChoice] = [:]
    static func autoTranscribeKey(for root: URL) -> String {
        "LCPDesktop.autoTranscribeAfterSave.\(root.standardizedFileURL.path)"
    }
    @Published private var transcriptionTasks: [UUID: (id: UUID, task: Task<Void, Never>)] = [:]

    func plannerSession(for classID: UUID?) -> PlannerSession {
        if let session = plannerSessions[classID] { return session }
        let session = PlannerSession(classID: classID)
        plannerSessions[classID] = session
        return session
    }

    func chatSession(for classID: UUID?) -> ChatSession {
        if let session = chatSessions[classID] { return session }
        let session = ChatSession(classID: classID)
        session.initializeSelection(from: state.chatThreads ?? [])
        chatSessions[classID] = session
        return session
    }

    private func resetAgentSessions() {
        for session in chatSessions.values { session.stop() }
        for session in plannerSessions.values { session.cancel() }
        chatSessions.removeAll()
        plannerSessions.removeAll()
        unsavedChatReplies.removeAll()
    }

    func transcriptionStatus(for recordingID: UUID) -> String? {
        transcriptionStatuses[recordingID]
    }

    func isTranscribing(_ recordingID: UUID) -> Bool {
        transcriptionTasks[recordingID] != nil || transcribingIDs.contains(recordingID)
    }

    func transcribeLectureLocally(_ recordingID: UUID, source: LectureTranscriptSource = .recording) {
        guard transcriptionTasks[recordingID] == nil, !transcribingIDs.contains(recordingID),
              let recording = state.recordings.first(where: { $0.id == recordingID }) else { return }
        guard recording.localAudioPath != nil else {
            errorMessage = "Link the finalized lecture audio before transcribing it."
            return
        }
        let root = rootURL
        let work = LocalLectureTranscription(library: root, recording: recording)
        let attempt = UUID()
        switch source {
        case .recording where work.hasSavedResponse, .transcriptionID, .jsonFile:
            transcriptionStatuses[recordingID] = "Recovering the transcript…"
        default:
            transcriptionStatuses[recordingID] = "Transcribing with ElevenLabs…"
        }
        transcriptionFailures.remove(recordingID)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if transcriptionTasks[recordingID]?.id == attempt { transcriptionTasks[recordingID] = nil }
            }
            do {
                try await runLectureTranscriber(recordingID, source)
                guard rootURL == root, transcriptionTasks[recordingID]?.id == attempt else { return }
                transcriptionStatuses[recordingID] = "Transcript saved locally."
            } catch {
                guard rootURL == root, transcriptionTasks[recordingID]?.id == attempt else { return }
                if Task.isCancelled || error is CancellationError {
                    transcriptionStatuses[recordingID] = "Transcription cancelled."
                } else {
                    var message = error.localizedDescription
                    if work.hasSavedResponse {
                        message += " Use Recover Saved Response to retry without uploading audio."
                    }
                    transcriptionFailures.insert(recordingID)
                    transcriptionStatuses[recordingID] = message
                    errorMessage = message
                }
            }
        }
        transcriptionTasks[recordingID] = (attempt, task)
    }

    /// The one transcription path: Transcribe Locally, Transcribe Missing and auto-transcribe.
    func runLectureTranscriber(_ recordingID: UUID, _ source: LectureTranscriptSource) async throws {
        if let lectureTranscriber {
            try await lectureTranscriber(recordingID, source)
        } else {
            try await performLocalTranscription(recordingID, source)
        }
    }

    /// Uploads (trimming long trailing silence) and saves the transcript in this library.
    private func performLocalTranscription(_ recordingID: UUID, _ source: LectureTranscriptSource) async throws {
        guard let repository, let recording = state.recordings.first(where: { $0.id == recordingID }),
              recording.localAudioPath != nil else {
            throw DesktopUIError.message("Link the finalized lecture audio before transcribing it.")
        }
        let root = rootURL
        let work = LocalLectureTranscription(library: root, recording: recording)
        let makeClient = makeTranscriptionClient
        var limit: TimeInterval?
        switch source {
        case .recording where !work.hasSavedResponse, .newSubmission:
            // A recorder left running gets the class-end (or chosen) limit, even when it was
            // started without opening the lecture (Transcribe Missing, auto-transcribe).
            await measureTranscriptionPlan(recording)
            limit = sendLimit(recordingID)
        default: break
        }
        let result = try await work.prepare(source: source, sendLimit: limit) { try await makeClient(root) }
        try Task.checkCancellation()
        guard rootURL == root else { throw CancellationError() }
        try work.save(result, in: repository)
        await Task.detached(priority: .utility) { work.finish(result) }.value
        guard rootURL == root else { return }
        // `save` stored the transcript and saved it through `update`.
        adoptRepositoryState()
    }

    func cancelLocalTranscription(_ recordingID: UUID) {
        transcriptionTasks[recordingID]?.task.cancel()
    }
    private func cancelLocalTranscriptions() {
        for entry in transcriptionTasks.values { entry.task.cancel() }
        transcriptionTasks.removeAll()
        transcriptionStatuses.removeAll()
    }

    func openClassChat(for classID: UUID) {
        guard state.classes.contains(where: { $0.id == classID }) else { return }
        inWorkspace("Open Class Chat") { [self] in
            showClassSection(.chat, for: classID)
        }
    }

    func openUniversityChat() {
        inWorkspace("Open University Chat") { [self] in
            showChat()
        }
    }

    /// All saved conversations across class and university scopes, newest first.
    /// Transient chats remain in their ChatSession until their first saved reply.
    var chatHistoryThreads: [ChatThread] {
        (state.chatThreads ?? []).sorted(by: Self.isNewerChatThread)
    }

    func chatScopeLabel(for thread: ChatThread) -> String {
        guard let classID = thread.classID else { return "University" }
        return state.classes.first(where: { $0.id == classID })?.displayLabel ?? "Class unavailable"
    }

    /// Formerly the Chat History page: the Chat page with its saved chats shown.
    func openChatHistory() {
        showChat(savedChats: true)
    }

    /// Opens a saved thread in the same scope where it was created.
    /// Returning false leaves the current chat in place when a generation,
    /// attachment load, or unsaved reply prevents switching.
    @discardableResult
    func openChatHistoryThread(_ thread: ChatThread) -> Bool {
        if let classID = thread.classID,
           !state.classes.contains(where: { $0.id == classID }) {
            notice = "This chat's class is no longer available in the library."
            return false
        }
        guard selectChat(classID: thread.classID, threadID: thread.id) else { return false }
        if let classID = thread.classID {
            showClassSection(.chat, for: classID)
        } else {
            selection = .chat
        }
        return true
    }

    func chatThreads(for classID: UUID?) -> [ChatThread] {
        (state.chatThreads ?? [])
            .filter { $0.classID == classID }
            .sorted(by: Self.isNewerChatThread)
    }

    private static func isNewerChatThread(_ lhs: ChatThread, _ rhs: ChatThread) -> Bool {
        if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
        return lhs.id.uuidString > rhs.id.uuidString
    }

    /// Compatibility lookup for older callers that did not select a thread.
    /// It deliberately returns the first stored conversation for the scope.
    func chatThread(classID: UUID?) -> ChatThread? {
        (state.chatThreads ?? []).first { $0.classID == classID }
    }

    func chatThread(classID: UUID?, threadID: UUID?) -> ChatThread? {
        guard let threadID else { return chatThread(classID: classID) }
        return (state.chatThreads ?? []).first { $0.id == threadID && $0.classID == classID }
    }

    @discardableResult
    func selectChat(classID: UUID?, threadID: UUID) -> Bool {
        guard chatThreads(for: classID).contains(where: { $0.id == threadID }) else { return false }
        let session = chatSession(for: classID)
        guard session.generation == nil, !session.loadingFiles, unsavedChatReplies[classID] == nil else {
            notice = "Finish or save the current reply before switching chats."
            return false
        }
        return session.selectExistingChat(threadID)
    }

    @discardableResult
    func startNewChat(classID: UUID?) -> Bool {
        let session = chatSession(for: classID)
        guard session.generation == nil, !session.loadingFiles, unsavedChatReplies[classID] == nil else {
            notice = "Finish or save the current reply before starting a new chat."
            return false
        }
        return session.startNewChat()
    }

    func discardUnsavedChatReply(classID: UUID?) {
        unsavedChatReplies.removeValue(forKey: classID)
    }

    func saveChatReply(classID: UUID?, question: String, result: ClassPlanResult, profile: AgentProviderProfile,
                       diagnostics: AgentRequestDiagnostics, threadID: UUID? = nil,
                       automaticallyFileUploads: Bool = false) -> Bool {
        diagnostics.chatStage(.save)
        do {
            try saveChatTurn(classID: classID, message: question, response: result.response.text, agentIdentity: result.isLocalReply ? "LCP" : profile.name,
                             context: result.context, usage: result.response.usage, replyID: diagnostics.id,
                             uploads: result.uploads, suggestions: result.response.filingSuggestions,
                             threadID: threadID, automaticallyFileUploads: automaticallyFileUploads)
            unsavedChatReplies.removeValue(forKey: classID)
            return true
        } catch {
            unsavedChatReplies[classID] = UnsavedChatReply(automaticallyFileUploads: automaticallyFileUploads, question: question, result: result, profile: profile,
                                                          diagnostics: diagnostics, reason: error.localizedDescription,
                                                          errorDetails: diagnostics.saveFailureDetails(error))
            return false
        }
    }

    private func saveChatTurn(classID: UUID?, message: String, response: String, agentIdentity: String,
                              context: ClassPlannerContext, usage: TokenUsage?, replyID: UUID,
                              uploads: [ChatUpload], suggestions: [ChatFilingSuggestion], threadID: UUID?,
                              automaticallyFileUploads: Bool) throws {
        guard let repository else { throw DesktopUIError.message("The library is unavailable.") }
        let request = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let reply = response.trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedIDs = Set(context.classIDs)
        guard !request.isEmpty || !uploads.isEmpty,
              request.rangeOfCharacter(from: .controlCharacters.subtracting(.newlines).subtracting(CharacterSet(charactersIn: "\t"))) == nil,
              !reply.isEmpty, reply.utf8.count <= 262_144,
              reply.rangeOfCharacter(from: .controlCharacters.subtracting(.newlines)) == nil,
              classID.map({ context.classIDs == [$0] }) ?? true,
              context.classIDs.count <= 32,
              Set(context.classIDs).count == context.classIDs.count,
              context.sourceCitations.allSatisfy({ selectedIDs.contains($0.classID) }),
              context.sourceCitations.count <= 128,
              usage.map({ [$0.inputTokens, $0.outputTokens, $0.totalTokens].compactMap { $0 }.allSatisfy { (0...100_000_000).contains($0) } }) ?? true else {
            throw DesktopUIError.message("The message or its class context is outside the library’s limits.")
        }
        let now = Date.now
        let citations = context.sourceCitations
        for upload in uploads { try upload.retain(in: repository) }
        let user = ChatMessage(role: .user, content: request, createdAt: now,
                               contextClassIDs: context.classIDs, contextRevision: context.repositoryRevision,
                               attachments: uploads.isEmpty ? nil : uploads.map(\.attachment))
        let assistant = ChatMessage(id: replyID, role: .assistant, content: reply, createdAt: now,
                                    agentIdentity: agentIdentity, citations: citations,
                                    contextClassIDs: context.classIDs, contextRevision: context.repositoryRevision,
                                    usage: usage)
        struct AlreadySaved: Error {}
        func appendTurn(to state: inout ContextState) throws {
            guard selectedIDs.isSubset(of: state.classes.map(\.id)) else {
                throw DesktopUIError.message("A class used for this reply is no longer in the library.")
            }
            var threads = state.chatThreads ?? []
            let index: Int
            if let threadID {
                if let existing = threads.firstIndex(where: { $0.id == threadID }) {
                    guard threads[existing].classID == classID else {
                        throw DesktopUIError.message("This chat belongs to a different class scope.")
                    }
                    index = existing
                    if threads[index].messages.contains(where: { $0.id == replyID && $0.role == .assistant }) {
                        throw AlreadySaved()
                    }
                } else {
                    let label = newChatTitle(for: request, classID: classID, state: state)
                    threads.append(ChatThread(id: threadID, classID: classID, title: label, createdAt: now, updatedAt: now))
                    index = threads.index(before: threads.endIndex)
                }
            } else if let existing = threads.firstIndex(where: { $0.classID == classID }) {
                index = existing
                if threads[index].messages.contains(where: { $0.id == replyID && $0.role == .assistant }) {
                    throw AlreadySaved()
                }
            } else {
                let label = newChatTitle(for: request, classID: classID, state: state)
                threads.append(ChatThread(classID: classID, title: label, createdAt: now, updatedAt: now))
                index = threads.index(before: threads.endIndex)
            }
            guard threads[index].messages.count <= 1_998 else {
                throw DesktopUIError.message("This chat has reached its message limit. Start a new library backup before continuing.")
            }
            threads[index].messages.append(contentsOf: [user, assistant])
            for suggestion in suggestions where selectedIDs.contains(suggestion.classID) {
                ChatFilingTool.suggest(suggestion, in: &threads[index])
            }
            threads[index].updatedAt = max(threads[index].updatedAt, now)
            state.chatThreads = threads
            if automaticallyFileUploads {
                let attachedNow = Set(uploads.map(\.id))
                for suggestion in suggestions where attachedNow.contains(suggestion.attachmentID) && selectedIDs.contains(suggestion.classID) {
                    try ChatFilingTool.file(suggestion.attachmentID, from: threads[index].id, to: suggestion.classID, in: &state)
                }
            }
        }
        do {
            try repository.update(appendTurn)
            adoptRepositoryState()
        } catch is AlreadySaved {
            // The same reply was committed on a previous attempt; read the library back in full.
            refresh()
        }
    }

    private func newChatTitle(for request: String, classID: UUID?, state: ContextState) -> String {
        let candidate = request.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        if !candidate.isEmpty {
            var bounded = ""
            for character in candidate {
                let next = bounded + String(character)
                guard next.utf8.count <= ChatThread.maximumTitleBytes else { break }
                bounded = next
            }
            if !bounded.isEmpty { return bounded }
        }
        if let classID {
            let courseLabel = state.classes.first(where: { $0.id == classID })?.shortLabel ?? "Class chat"
            return courseLabel.utf8.count <= ChatThread.maximumTitleBytes ? courseLabel : "Class chat"
        }
        return "University chat"
    }

    @discardableResult
    func saveAgentPlan(classIDs: [UUID], objective: String, plan: String, profile: AgentProviderProfile,
                       context: ClassPlannerContext, generatedLocally: Bool = false) -> Bool {
        guard !classIDs.isEmpty, classIDs.count <= 32, Set(classIDs).count == classIDs.count,
              context.classIDs == classIDs,
              classIDs.allSatisfy({ id in state.classes.contains(where: { $0.id == id }) }) else {
            errorMessage = "Save this plan from the same classes whose context was reviewed."
            return false
        }
        let trimmedPlan = plan.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPlan.isEmpty, trimmedPlan.utf8.count <= 262_144 else {
            errorMessage = "The generated plan is empty or exceeds the note size limit."
            return false
        }
        let request = objective.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !request.isEmpty,
              request.rangeOfCharacter(from: .controlCharacters.subtracting(.newlines).subtracting(CharacterSet(charactersIn: "\t"))) == nil else {
            errorMessage = "The planning request is empty or invalid."
            return false
        }
        let historyBody = "Request\n\(request)\n\nGenerated plan\n\(trimmedPlan)"
        guard historyBody.utf8.count <= 262_144 else {
            errorMessage = "The planning request and generated plan exceed the note size limit."
            return false
        }
        let selectedIDs = Set(classIDs)
        guard context.sourceCitations.allSatisfy({ selectedIDs.contains($0.classID) }),
              context.sourceCitations.count <= 128 else {
            errorMessage = "The reviewed planner context contains an invalid source manifest. Refresh it and try again."
            return false
        }
        let citationsByClass = Dictionary(grouping: context.sourceCitations, by: \.classID)
        let timestamp = Date.now
        let entries: [(classID: UUID, label: String, citations: [SourceCitation])] = classIDs.map { id in
            let label = state.classes.first(where: { $0.id == id })?.shortLabel ?? "Class"
            return (id, label, citationsByClass[id] ?? [])
        }
        let revisionBeforeSave = state.revision
        mutate { state in
            for entry in entries {
                let title = "Agent plan · \(entry.label) · \(timestamp.formatted(date: .abbreviated, time: .shortened))"
                state.activities.append(ActivityEntry(classID: entry.classID, kind: "agent_plan", title: title,
                                                      body: historyBody, citations: entry.citations,
                                                      agentIdentity: generatedLocally ? "LCP study planner" : profile.name,
                                                      inputContextManifest: entry.citations))
            }
        }
        if state.revision != revisionBeforeSave {
            let labels = entries.map(\.label)
            let destination = labels.count == 1 ? "\(labels[0])'s notes" : "the notes of \(labels.count) classes"
            notice = "Saved the reviewed plan to \(destination)."
            return true
        }
        return false
    }
    @discardableResult
    func exportSelectedContext(classID: UUID, materialIDs: [UUID]?, eventFrom: Date?, eventUntil: Date?) -> Bool {
        // The scope review already owns the presenter. Its save panel is a
        // continuation, while new commands remain blocked by that review.
        guard let repository, let enrollment = state.classes.first(where: { $0.id == classID }) else { return false }
        let panel = NSSavePanel()
        panel.title = "Export Selected Class Context"
        panel.nameFieldStringValue = "\(enrollment.shortLabel.replacingOccurrences(of: "/", with: "-"))-Context"
        panel.message = "A snapshot of the scope you reviewed. Choose a new folder name. Review its manifest and omissions before sending it to an agent."
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        var saved = false
        perform {
            let manifest = try RetrievalService(repository: repository).buildContextBundle(classIDs: [classID], to: url,
                materialIDs: materialIDs, eventFrom: eventFrom, eventUntil: eventUntil)
            NSWorkspace.shared.activateFileViewerSelecting([url])
            notice = "Exported \(manifest.sources.count) source(s) in the reviewed scope. Sending the snapshot to an agent is a separate step."
            saved = true
        }
        return saved
    }
    func openOriginal(_ revision: MaterialRevision) {
        guard let repository else { return }
        perform {
            let url = try MaterialService(repository: repository).originalForOpening(revision)
            guard NSWorkspace.shared.open(url) else {
                NSWorkspace.shared.activateFileViewerSelecting([url])
                notice = "Choose an application in Finder to open this material."
                return
            }
        }
    }
    func acceptProposal(_ id: UUID) {
        guard let repository else { return }
        performSave { _ = try ProposalService(repository: repository).accept(id); notice = "Reviewed proposal saved to class notes." }
    }
    func rejectProposal(_ id: UUID) {
        guard let repository else { return }
        performSave { try ProposalService(repository: repository).reject(id) }
    }
    func initializeCapture(makeCoordinator: (@MainActor () throws -> CaptureCoordinator)? = nil) {
        guard capture == nil else { return }
        perform {
            let coordinator = try makeCoordinator?() ?? CaptureCoordinator(configuration: captureConfiguration)
            // Every stop waits for the user's save-or-discard decision before publishing.
            coordinator.defersPublication = true
            coordinator.$state.sink { [weak self] state in self?.captureIsRecording = state == .recording || state == .finalizing }.store(in: &captureSubscriptions)
            coordinator.$lastFinalized.compactMap { $0 }.sink { [weak self] finalized in self?.saveFinalizedCapture(finalized) }.store(in: &captureSubscriptions)
            coordinator.$pendingDecision.dropFirst().sink { [weak self] pending in self?.pendingCaptureChanged(pending) }.store(in: &captureSubscriptions)
            capture = coordinator
        }
    }
    /// Every former Capture-page entry point: opens Recording Options over the current page.
    func openCapture() {
        inWorkspace("Recording Options") { self.showRecordingOptions() }
    }
    func startLectureCapture(for classID: UUID, route: LectureCaptureRoute) async throws {
        guard !restorePending, !captureInProgress, let capture else { throw CaptureError.captureInUse }
        guard capture.pendingDecision == nil else { throw DesktopUIError.message("Confirm the last recording first.") }
        guard let course = state.classes.first(where: { $0.id == classID }) else {
            throw DesktopUIError.message("This class is no longer in your library.")
        }
        let mapping: RecordingDestination?
        switch route {
        case .classDefault:
            if course.recordingDestination != nil { capture.reloadDestinations() }
            mapping = course.availableCaptureMapping(in: capture)
        case .local:
            mapping = nil
        case .synced(let selected):
            guard course.recordingDestination == selected else { throw CaptureError.destinationChanged }
            mapping = selected
        }
        captureClassID = course.id
        if let mapping {
            try await capture.start(destinationID: mapping.exactCourseCode, academicClassID: course.id,
                                    expectedDriveFolderID: mapping.driveFolderID)
        } else {
            try await capture.startLocal(academicClassID: course.id, className: course.shortLabel,
                                         recordingsDirectory: rootURL.appendingPathComponent("Recordings", isDirectory: true))
        }
    }
    private func saveFinalizedCapture(_ finalized: FinalizedCapture) {
        let session = finalized.session
        let recording = LectureRecording(id: session.id, classID: session.academicClassID, filename: finalized.filename,
            sizeBytes: finalized.sizeBytes, sha256: finalized.sha256, capturedAt: session.startedAt,
            timeZoneID: session.timeZoneIdentifier, status: LectureStatusFacts(finalizedLocally: "yes"), localAudioPath: finalized.audioURL.path)
        var associationConflict = false
        mutate { state in
            if let index = state.recordings.firstIndex(where: { $0.id == recording.id || ($0.filename == recording.filename && $0.sha256 == recording.sha256 && $0.sizeBytes == recording.sizeBytes) }) {
                if let confirmedClassID = state.recordings[index].classID, let capturedClassID = recording.classID, confirmedClassID != capturedClassID { associationConflict = true }
                else if state.recordings[index].classID == nil { state.recordings[index].classID = recording.classID }
                state.recordings[index].capturedAt = recording.capturedAt
                state.recordings[index].timeZoneID = recording.timeZoneID
                state.recordings[index].localAudioPath = recording.localAudioPath
                state.recordings[index].status.finalizedLocally = "yes"
            } else { state.recordings.append(recording) }
        }
        if associationConflict { notice = "Recording finalized and local audio facts retained. Its existing class association differs from the capture session; review the lecture association before changing it." }
    }
    func prepareToTerminate() -> Bool {
        stopLocalPolling()
        if quittingDuringTransfer { return true }
        guard let transferTask else { return capture?.deferApplicationTermination() ?? false }
        quittingDuringTransfer = true
        transferTask.cancel()
        if capture?.state == .recording { capture?.stop() }
        Task { @MainActor [self] in
            await transferTask.value
            if capture?.deferApplicationTermination() != true {
                NSApp.reply(toApplicationShouldTerminate: true)
            }
            quittingDuringTransfer = false
        }
        return true
    }

    /// Keep ownership of the local change poller in the model. SwiftUI may
    /// recompute `WorkspaceView.body` many times, so a view-owned publisher or
    /// task can be recreated while an earlier poll is still alive. A single
    /// dispatch timer stays attached to the model until app termination.
    func startLocalPolling() {
        guard localPollingTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .seconds(5), leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated { self.pollLocalChanges() }
        }
        localPollingTimer = timer
        timer.resume()
    }

    func stopLocalPolling() {
        guard let timer = localPollingTimer else { return }
        localPollingTimer = nil
        timer.setEventHandler {}
        timer.cancel()
    }

    func pollLocalChanges() {
        // This method is called by the five-second workspace timer. Feed
        // validation and repository refresh use Foundation file/JSON APIs that
        // may autorelease their `Data` buffers. Bound the whole polling turn so
        // repeated feed generations do not accumulate one turn's buffers on
        // the main run loop.
        autoreleasepool {
            pollLocalChangesWithoutAutoreleasePool()
        }
    }

    private func pollLocalChangesWithoutAutoreleasePool() {
        guard !restorePending else { return }
        refreshIfChanged()
        processPendingDriveFolders()
        maybeSyncCanvas()
        guard let repository else { return }
        let feed = rootURL.appendingPathComponent("Feed", isDirectory: true)
        let index = feed.appendingPathComponent("index.json")
        guard let bytes = readFeedIndexHint(index), bytes != lastImportedFeedIndex, bytes != automaticFeedSuspendedIndex else { return }
        do {
            _ = try FeedImporter(repository: repository).importGeneration(from: feed)
            lastImportedFeedIndex = bytes; lastAttemptedFeedIndex = bytes; lastFeedError = nil
            adoptRepositoryState()
        } catch {
            let message = error.localizedDescription
            if bytes != lastAttemptedFeedIndex || message != lastFeedError {
                notice = "The latest lecture feed is incomplete or invalid. The previous verified generation remains available. \(message)"
            }
            lastAttemptedFeedIndex = bytes; lastFeedError = message
        }
    }
    func confirmUnpinnedCacheCleanup() {
        inWorkspace("Clear Unpinned Transcript Cache") { [self] in
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Clear disposable transcript caches?"
            alert.informativeText = "Authored notes, bookmarks, original materials, and pinned source revisions remain. You can explicitly import the same feed later to recover available current transcript content."
            alert.addButton(withTitle: "Cancel")
            let clear = alert.addButton(withTitle: "Clear Unpinned Cache")
            clear.hasDestructiveAction = true
            guard alert.runModal() == .alertSecondButtonReturn else { return }
            purgeUnpinnedTranscriptCaches()
        }
    }
    private func purgeUnpinnedTranscriptCaches() {
        guard let repository else { return }
        performSave {
            _ = try repository.purgeUnpinnedTranscriptCaches()
            lastImportedFeedIndex = nil; lastAttemptedFeedIndex = nil
            automaticFeedSuspendedIndex = readFeedIndexHint(rootURL.appendingPathComponent("Feed/index.json"))
            notice = "Disposable transcript caches cleared. Authored context and pinned citations remain. A later feed import can restore available current content."
        }
    }
    func importFeed(from url: URL) {
        guard let repository else { return }
        performSave {
            let result = try FeedImporter(repository: repository).importGeneration(from: url)
            if url.standardizedFileURL == rootURL.appendingPathComponent("Feed", isDirectory: true).standardizedFileURL {
                lastImportedFeedIndex = readFeedIndexHint(url.appendingPathComponent("index.json")); automaticFeedSuspendedIndex = nil
            }
            notice = result.isDuplicate ? "This generation is already imported." : "Imported a complete verified generation: \(result.importedRecordings) recordings, \(result.importedTranscripts) transcript revisions."
        }
    }
    private func readFeedIndexHint(_ url: URL) -> Data? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 0, info.st_size <= 8_388_608,
              let bytes = try? handle.read(upToCount: 8_388_609), bytes.count <= 8_388_608 else { return nil }
        return bytes
    }

    private func repositoryFingerprint() -> RepositoryFingerprint? {
        guard repository != nil else { return nil }
        let root = rootURL.standardizedFileURL
        return RepositoryFingerprint(
            store: fileStamp(root.appendingPathComponent("Library.store")),
            wal: fileStamp(root.appendingPathComponent("Library.store-wal")),
            sharedMemory: fileStamp(root.appendingPathComponent("Library.store-shm")),
            schema: fileStamp(root.appendingPathComponent("schema-version.json"))
        )
    }

    private func fileStamp(_ url: URL) -> FileStamp {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return FileStamp(exists: false, size: 0, modificationTime: 0, inode: 0)
        }
        return FileStamp(
            exists: true,
            size: (attributes[.size] as? NSNumber)?.uint64Value ?? 0,
            modificationTime: (attributes[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0,
            inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        )
    }
    private func persistPresentation() {
        guard repository != nil, let selection, let bytes = try? JSONEncoder().encode(selection) else { return }
        try? bytes.write(to: rootURL.appendingPathComponent("window-context.json"), options: .atomic)
    }
    private func restorePresentation() {
        let url = rootURL.appendingPathComponent("window-context.json")
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path), attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, size.uint64Value <= 4096,
              let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode(SavedWorkspaceRoute.self, from: data) else { return }
        if case .classDetail(let id) = saved.route, !state.classes.contains(where: { $0.id == id }) { return }
        // Routes saved before the four-row sidebar open on their merged page.
        switch saved.focus {
        case .savedChats: chatHistoryShown = true
        case .proposals: connectionsFocus = .proposals
        case nil: break
        }
        selection = saved.route
        persistPresentation() // rewrite an old value in the new form
    }

    private func seedDemo() throws {
        guard let repository else { return }
        let term = AcademicTerm(name: "Fictional Autumn Term", timeZoneID: "America/Los_Angeles")
        let earlier = AcademicTerm(name: "Fictional Previous Term", timeZoneID: "America/Los_Angeles", archived: true)
        let classes = [
            ClassEnrollment(termID: term.id, courseCode: "CS 201", title: "Data Structures", instructor: "Dr. Example"),
            ClassEnrollment(termID: term.id, courseCode: "PHIL 104", title: "Ethics and Technology", instructor: "Dr. Fiction"),
            ClassEnrollment(termID: term.id, courseCode: "LIT 109", title: "World Literature", instructor: "Prof. Sample"),
            ClassEnrollment(termID: earlier.id, courseCode: "CS 201", title: "Data Structures · Previous Offering", archived: true)
        ]
        try repository.update { state in
            state.terms.append(contentsOf: [term, earlier]); state.classes.append(contentsOf: classes)
        }
        let demoTexts = [
            "# Fictional CS 201 — Hash Tables\n\nHash tables associate keys with values. A hash function chooses a bucket. Collisions can be handled with chaining or open addressing.\n\nThe load factor is the number of entries divided by the number of buckets. Under uniform hashing, lookup has expected constant time. This fictional handout recommends rehashing at a load factor of 0.75.\n\nPractice: compare a chaining table and a linear probing table for the same key sequence.",
            "# Fictional PHIL 104 — Technology and Responsibility\n\nThis sample reading distinguishes intended outcomes from foreseeable consequences. A strong ethical argument states its assumptions and considers a concrete counterexample.\n\nDiscussion: who is responsible when a tool changes how people make decisions?",
            "# Fictional LIT 109 — Reading Journal\n\nThis sample course compares narrative voice across short stories. Keep quotations linked to the precise source passage and distinguish a narrator's claims from the author's position.",
            "# Fictional CS 201 — Prior Offering\n\nThis is a different enrollment in an earlier term. Its context must stay distinct from the current CS 201 class even though the code repeats."
        ]
        let fixtureFolder = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-Demo-Materials-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: fixtureFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixtureFolder) }
        for (index, enrollment) in classes.enumerated() {
            let file = fixtureFolder.appendingPathComponent(enrollment.courseCode.replacingOccurrences(of: " ", with: "-") + "-Handout-\(index + 1).md")
            try Data(demoTexts[index].utf8).write(to: file)
            _ = try MaterialService(repository: repository).importMaterial(from: file, classID: enrollment.id)
        }
        // Three more fictional classes in the same term, so class colours show.
        let more = [
            ClassEnrollment(termID: term.id, courseCode: "MATH 120", title: "Linear Algebra", instructor: "Dr. Placeholder"),
            ClassEnrollment(termID: term.id, courseCode: "BIO 140", title: "Cell Biology", instructor: "Dr. Specimen"),
            ClassEnrollment(termID: term.id, courseCode: "MUS 30", title: "Music Theory", instructor: "Prof. Example"),
        ]
        // A second, upcoming term (build 123), so terms can be collapsed.
        let winter = AcademicTerm(name: "Fictional Winter Term", timeZoneID: "America/Los_Angeles")
        let upcoming = [
            ClassEnrollment(termID: winter.id, courseCode: "ART 12", title: "Drawing Studio", instructor: "Prof. Sketch"),
            ClassEnrollment(termID: winter.id, courseCode: "CHEM 8", title: "Lab Safety", instructor: "Dr. Beaker"),
        ]
        try repository.update { state in
            state.classes.append(contentsOf: more)
            state.terms.append(winter)
            state.classes.append(contentsOf: upcoming)
        }
        try repository.update { state in
            state.activities.append(ActivityEntry(classID: classes[0].id, kind: "study_log", title: "Review collision strategies", body: "Compared chaining and open addressing. Open question: how does clustering affect expected lookup time?"))
            state.coursework.append(CourseworkItem(classID: classes[0].id, title: "Hash Table Practice", kind: "assignment", due: .dateOnly(LocalDate(year: 2026, month: 11, day: 24)), status: "in_progress"))
        }
        adoptRepositoryState(); selection = .classDetail(classes[0].id)
        notice = "Demo profile: fictional classes only. Your personal library and recorder are unchanged."
    }
}

extension ContextState {
    /// Every list of classes uses this order (build 123): terms in order, then each term's saved
    /// order with unpositioned classes A to Z after it. See `ClassOrder`.
    func sortedClasses(includingArchived: Bool) -> [ClassEnrollment] {
        ClassOrder.sorted(classes.filter { includingArchived || !$0.archived }, terms: terms)
    }

    func visibleClassGroups(includingArchived: Bool) -> [WorkspaceClassGroup] {
        let classesByTerm = Dictionary(grouping: sortedClasses(includingArchived: includingArchived), by: \.termID)
        var groups = terms.filter { includingArchived || !$0.archived }.map { term in
            WorkspaceClassGroup(term: term, classes: classesByTerm[term.id] ?? [])
        }
        if let ungrouped = classesByTerm[nil] {
            groups.append(WorkspaceClassGroup(term: nil, classes: ungrouped))
        }
        return groups
    }
}

struct WorkspaceClassGroup: Identifiable {
    let term: AcademicTerm?
    let classes: [ClassEnrollment]

    var id: UUID? { term?.id }
    var title: String {
        guard let term else { return "No term" }
        return term.archived ? "\(term.name) · Archived" : term.name
    }
}

enum LibraryTransfer { case backup, restore }
enum LectureCaptureRoute { case classDefault, local, synced(RecordingDestination) }

extension ClassEnrollment {
    @MainActor func availableCaptureMapping(in capture: CaptureCoordinator) -> RecordingDestination? {
        guard let mapping = recordingDestination, !mapping.driveFolderID.isEmpty, capture.catalogIsUsable,
              capture.destinations.contains(where: { $0.courseCode == mapping.exactCourseCode && $0.driveFolderID == mapping.driveFolderID })
        else { return nil }
        return mapping
    }
}

enum WorkspaceEditor: Hashable, Identifiable {
    case newTerm, editTerm, newClass, newActivity, newCoursework, newAgentGrant, newBYOKProvider
    /// Synthetic previews only (`--demo`): the class colour swatch sheet.
    case classPalettePreview
    case editClass(UUID)
    /// New Class… from a term header in the sidebar.
    case newClassInTerm(UUID)
    case webLink(classID: UUID, revisionID: UUID?)
    case universityServices(classID: UUID, source: UniversitySource = .canvas)

    var id: Self { self }
}
enum DesktopUIError: LocalizedError { case message(String); var errorDescription: String? { if case .message(let message) = self { return message }; return nil } }
