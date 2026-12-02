import SwiftUI
import AppKit
import LCPClient
import LCPContextCore

/// What the stop confirmation shows about a recording that waits for a decision.
struct CaptureConfirmationContent: Equatable {
    enum Action: Equatable { case save, saveToAnotherClass, discard, decideLater, quitAndDecideLater }

    static let shortRecordingSeconds: TimeInterval = 60
    /// Uses the levels the recorder already measured; no extra analysis.
    static let quietPeakDBFS: Float = -50

    let classLabel: String
    let destination: String
    let startedAt: Date
    let durationLabel: String
    let warnings: [String]
    let saveTitle: String
    let filename: String

    /// Return saves to the recording's class; Escape leaves the decision for later.
    var defaultAction: Action { .save }
    var cancelAction: Action { .decideLater }

    init(pending: PendingCapture, classes: [ClassEnrollment]) {
        let session = pending.session
        let course = classes.first { $0.id == session.academicClassID }
        if let course {
            classLabel = course.displayLabel == course.title ? course.title : "\(course.courseCode) · \(course.title)"
        } else {
            classLabel = session.destination.name
        }
        saveTitle = "Save to \(course?.shortLabel ?? session.destination.name)"
        destination = session.destination.driveFolderID == nil ? "On this Mac" : "\(session.destination.name) (synced inbox)"
        startedAt = session.startedAt
        filename = pending.filename
        let seconds = Int(max(0, pending.duration.isFinite ? pending.duration : 0))
        durationLabel = seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
        var warnings: [String] = []
        if pending.duration < Self.shortRecordingSeconds { warnings.append("This recording is shorter than a minute.") }
        if let peak = pending.peakLevelDBFS, peak < Self.quietPeakDBFS {
            warnings.append("Almost no sound was detected.")
        } else if pending.isVeryQuiet {
            warnings.append(QuietRecordingNotice.saveWarning)
        }
        self.warnings = warnings
    }
}

extension WorkspaceModel {
    var pendingCaptureCount: Int { (capture?.pendingDecision == nil ? 0 : 1) + recoveredCaptures.count }

    var pendingCaptureBanner: String? {
        switch pendingCaptureCount {
        case 0: nil
        case 1: "1 recording to confirm"
        case let count: "\(count) recordings to confirm"
        }
    }

    /// Every stop path ends here or at the coordinator; either way the sheet follows.
    func stopCapture() { capture?.stop() }

    func pendingCaptureChanged(_ pending: PendingCapture?) {
        captureDiscardConfirmationShown = false
        captureDiscardArmedFor = nil
        if let pending, recordingOptions != nil {
            // Stopped while Recording Options is open: close it first; its dismissal shows this.
            queuedCaptureConfirmation = pending
            recordingOptions = nil
            return
        }
        if pending == nil { queuedCaptureConfirmation = nil }
        captureConfirmation = pending
        if pending != nil { DesktopAppDelegate.active?.showWorkspace() }
    }

    /// Reopens the sheet (the "recordings to confirm" banner).
    func reviewPendingCaptures() {
        if let pending = capture?.pendingDecision, recordingOptions != nil {
            // From inside Recording Options: close it first; its dismissal shows the confirmation.
            queuedCaptureConfirmation = pending
            recordingOptions = nil
        } else if let pending = capture?.pendingDecision {
            captureConfirmation = pending
            DesktopAppDelegate.active?.showWorkspace()
        } else {
            offerNextRecoveredCapture()
        }
    }

    /// Escape or closing the sheet: the recording stays pending and the lease stays held.
    func deferCaptureConfirmation() {
        captureConfirmation = nil
        captureDiscardConfirmationShown = false
        captureDiscardArmedFor = nil
        quitAfterCaptureDecision = false
    }

    func savePendingCapture() throws {
        guard let capture else { throw CaptureError.noPendingRecording }
        let pending = capture.pendingDecision
        try capture.savePendingCapture()
        afterCaptureDecision()
        if let pending { autoTranscribeIfRequested(pending) }
    }

    /// Moves the recording to another class's default destination, validated as a start would be.
    func savePendingCapture(toClass classID: UUID) throws {
        guard let capture, capture.pendingDecision != nil else { throw CaptureError.noPendingRecording }
        guard let course = state.classes.first(where: { $0.id == classID }) else {
            throw DesktopUIError.message("This class is no longer in your library.")
        }
        if course.recordingDestination != nil { capture.reloadDestinations() }
        let pending = capture.pendingDecision
        defer { if let pending, capture.pendingDecision == nil { autoTranscribeIfRequested(pending) } }
        if let mapping = course.availableCaptureMapping(in: capture) {
            try capture.savePendingCapture(toDestinationID: mapping.exactCourseCode, academicClassID: course.id,
                                           expectedDriveFolderID: mapping.driveFolderID)
        } else {
            try capture.savePendingCaptureLocally(academicClassID: course.id, className: course.shortLabel,
                                                  recordingsDirectory: rootURL.appendingPathComponent("Recordings", isDirectory: true))
        }
        afterCaptureDecision()
    }

    /// The first step of Discard: asks the second confirmation.
    func requestDiscardPendingCapture() {
        guard let pending = capture?.pendingDecision else { return }
        captureDiscardArmedFor = pending.id
        captureDiscardConfirmationShown = true
    }

    func cancelDiscardPendingCapture() {
        captureDiscardArmedFor = nil
        captureDiscardConfirmationShown = false
    }

    /// The second step: only after requestDiscardPendingCapture for this recording.
    func confirmDiscardPendingCapture() {
        guard let capture, let pending = capture.pendingDecision, captureDiscardArmedFor == pending.id else { return }
        captureDiscardArmedFor = nil
        captureDiscardConfirmationShown = false
        do {
            let filename = try capture.discardPendingCapture()
            notice = "Moved to Trash: \(filename)"
            afterCaptureDecision()
        } catch {
            errorMessage = "The recording was kept. \(error.localizedDescription)"
        }
    }

    private func afterCaptureDecision() {
        captureConfirmation = nil
        if !recoveredCaptures.isEmpty {
            offerNextRecoveredCapture()
        } else if quitAfterCaptureDecision {
            quitAfterCaptureDecision = false
            terminateApp()
        }
    }

    // MARK: Launch recovery

    /// Finds recordings an earlier session stopped but never confirmed, and asks about each.
    /// Local recordings belong to this library's Recordings folder; synced ones to the inbox.
    func recoverPendingCaptures(makeCoordinator: (@MainActor () throws -> CaptureCoordinator)? = nil) {
        let recordings = rootURL.appendingPathComponent("Recordings", isDirectory: true).standardizedFileURL.path + "/"
        let found = CaptureCoordinator.recoverablePendingCaptures(configuration: captureConfiguration).filter {
            $0.session.destination.driveFolderID != nil || $0.audioURL.standardizedFileURL.path.hasPrefix(recordings)
        }
        guard !found.isEmpty else { return }
        initializeCapture(makeCoordinator: makeCoordinator)
        recoveredCaptures = found.filter { $0.id != capture?.pendingDecision?.id }
        offerNextRecoveredCapture()
    }

    private func offerNextRecoveredCapture() {
        guard let capture, capture.pendingDecision == nil, !recoveredCaptures.isEmpty else { return }
        let next = recoveredCaptures.removeFirst()
        do {
            try capture.resumePendingCapture(next)
        } catch CaptureError.noPendingRecording {
            offerNextRecoveredCapture()
        } catch {
            recoveredCaptures.insert(next, at: 0)
            notice = "A stopped recording is waiting for confirmation. \(error.localizedDescription)"
        }
    }

    // MARK: Quit

    /// Returns true when quitting must wait: a recording is stopped and shown for a decision,
    /// or one already waits. Never quits silently with audio unconfirmed.
    func interceptQuitForPendingRecording() -> Bool {
        guard !quitConfirmedWithPendingCapture, let capture else { return false }
        switch capture.state {
        case .recording:
            quitAfterCaptureDecision = true
            notice = "Confirm this recording before LCP quits."
            stopCapture()
            return true
        case .finalizing:
            quitAfterCaptureDecision = true
            return true
        default:
            guard capture.pendingDecision != nil || !recoveredCaptures.isEmpty else { return false }
            quitAfterCaptureDecision = true
            reviewPendingCaptures()
            return true
        }
    }

    /// Quits with the recording still pending. It is offered again at the next launch.
    func quitAndDecideLater() {
        quitConfirmedWithPendingCapture = true
        quitAfterCaptureDecision = false
        captureConfirmation = nil
        terminateApp()
    }
}

struct CaptureConfirmationSheet: View {
    @ObservedObject var model: WorkspaceModel
    let pending: PendingCapture
    @State private var choosingClass = false
    @State private var targetClassID: UUID?
    @State private var failure: String?

    private var otherClasses: [ClassEnrollment] {
        model.activeClasses.filter { $0.id != pending.session.academicClassID }
    }

    var body: some View {
        let content = CaptureConfirmationContent(pending: pending, classes: model.state.classes)
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "waveform.circle.fill")
                    .font(.system(size: 30)).foregroundStyle(WorkspacePalette.accent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Save this recording?").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    Text("Check where it goes before LCP saves it. Nothing is sent until you choose.")
                        .font(.callout).foregroundStyle(WorkspacePalette.muted)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                row("Class", content.classLabel)
                row("Destination", content.destination)
                row("Started", content.startedAt.formatted(date: .abbreviated, time: .shortened))
                row("Length", content.durationLabel)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(WorkspacePalette.surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(WorkspacePalette.line).allowsHitTesting(false) }
            if !content.warnings.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(content.warnings, id: \.self) { warning in
                        Label(warning, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                    Text("If it was started by accident, discard it.").font(.caption).foregroundStyle(WorkspacePalette.muted)
                }
                .font(.callout.weight(.medium))
            }
            autoTranscribeRow
            if choosingClass {
                VStack(alignment: .leading, spacing: 8) {
                    Picker("Save to", selection: $targetClassID) {
                        Text("Choose a class").tag(nil as UUID?)
                        ForEach(otherClasses) { course in
                            Text(course.displayLabel == course.title ? course.title : "\(course.courseCode) · \(course.title)").tag(Optional(course.id))
                        }
                    }
                    Text("LCP moves the recording to that class’s default destination, checked as if you started recording there.")
                        .font(.caption).foregroundStyle(WorkspacePalette.muted).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let failure {
                Label(failure, systemImage: "xmark.octagon").font(.callout).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack(spacing: 8) {
                Button("Discard Recording…", role: .destructive) { model.requestDiscardPendingCapture() }
                Spacer(minLength: 8)
                if model.quitAfterCaptureDecision {
                    Button("Quit and Decide Later") { model.quitAndDecideLater() }
                }
                Button("Decide Later") { model.deferCaptureConfirmation() }
                    .keyboardShortcut(.cancelAction)
                    .help("Keep the recording waiting. Nothing is saved or discarded.")
                if choosingClass {
                    Button("Back") { choosingClass = false; failure = nil }
                    Button("Move and Save") { moveAndSave() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(targetClassID == nil)
                } else {
                    Button("Save to Another Class…") { choosingClass = true; failure = nil }
                        .disabled(otherClasses.isEmpty)
                    Button(content.saveTitle) { save() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(24)
        .frame(minWidth: 640)
        .tint(WorkspacePalette.accent) // LCP's teal for the default button, as elsewhere
        .confirmationDialog("Move this recording to the Trash?", isPresented: Binding(
            get: { model.captureDiscardConfirmationShown },
            set: { if !$0 { model.captureDiscardConfirmationShown = false } }), titleVisibility: .visible) {
            Button("Move to Trash", role: .destructive) { model.confirmDiscardPendingCapture() }
            Button("Keep Recording", role: .cancel) { model.cancelDiscardPendingCapture() }
        } message: {
            Text("\(content.filename) moves to the macOS Trash and is not saved to \(content.classLabel). You can restore it from the Trash in Finder.")
        }
    }

    /// "Transcribe with ElevenLabs after saving": off until turned on, remembered per library.
    private var autoTranscribeRow: some View {
        let availability = model.autoTranscribeAvailability(for: pending)
        return VStack(alignment: .leading, spacing: 4) {
            Toggle("Transcribe with ElevenLabs after saving", isOn: $model.autoTranscribeAfterSave)
                .toggleStyle(.checkbox)
                .disabled({ if case .disabled = availability { return true }; return false }())
            switch availability {
            case .available:
                Text("The audio is sent to ElevenLabs once it is saved. Long silence at the end is left out.")
                    .font(.caption).foregroundStyle(WorkspacePalette.muted)
            case .disabled(let reason), .ignored(let reason):
                Text(reason).font(.caption).foregroundStyle(WorkspacePalette.muted)
            }
        }
        .task { await model.refreshElevenLabsConnection() }
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(WorkspacePalette.muted)
            Text(value).fontWeight(.medium).textSelection(.enabled)
        }
        .font(.callout)
    }

    private func save() {
        do { try model.savePendingCapture() } catch { failure = error.localizedDescription }
    }

    private func moveAndSave() {
        guard let targetClassID else { return }
        do { try model.savePendingCapture(toClass: targetClassID) }
        catch { failure = "Not moved: \(error.localizedDescription) The recording is still waiting." }
    }
}

/// "1 recording to confirm": reopens the confirmation after Escape or a relaunch.
struct PendingCaptureBanner: View {
    @ObservedObject var model: WorkspaceModel

    var body: some View {
        if let banner = model.pendingCaptureBanner, model.captureConfirmation == nil {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.bubble.fill").foregroundStyle(.orange).accessibilityHidden(true)
                Text(banner).font(.callout.weight(.semibold))
                Text("Nothing is saved or discarded until you choose.").font(.callout).foregroundStyle(WorkspacePalette.muted)
                Spacer(minLength: 8)
                Button("Review…") { model.reviewPendingCaptures() }
                    .accessibilityLabel("Review \(banner)")
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.orange.opacity(0.35)).allowsHitTesting(false) }
        }
    }
}
