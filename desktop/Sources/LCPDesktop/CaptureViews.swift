import SwiftUI
import AppKit
import LCPClient
import LCPContextCore

struct ClassCaptureView: View {
    @ObservedObject var model: WorkspaceModel
    let enrollment: ClassEnrollment
    var allowsDestinationSelection = false
    var expandsMicrophoneOptions = false
    var onStarted: () -> Void = {}
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Record a lecture").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if let capture = model.capture {
                CaptureControls(model: model, capture: capture, enrollment: enrollment, allowsDestinationSelection: allowsDestinationSelection,
                                expandsMicrophoneOptions: expandsMicrophoneOptions, onStarted: onStarted)
            } else {
                Button("Initialize Local Capture") { model.initializeCapture() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { model.initializeCapture() }
    }
}

/// The recording guard and labels for one class, shared by the Capture page and the class
/// Lectures header so both enforce the same rules.
@MainActor struct ClassCaptureStatus {
    let model: WorkspaceModel
    let capture: CaptureCoordinator
    let enrollment: ClassEnrollment
    let allowsDestinationSelection: Bool
    // A nil selection records into the academic class on this Mac.
    let destinationID: String?

    var busy: Bool { [.requestingPermission, .recording, .finalizing, .awaitingDecision].contains(capture.state) }
    var awaitingDecision: Bool { capture.state == .awaitingDecision || capture.pendingDecision != nil }
    var busyInAnotherClass: Bool {
        busy && (capture.activeSession?.academicClassID ?? model.captureClassID) != enrollment.id
    }
    var ownerLabel: String {
        let ownerID = capture.activeSession?.academicClassID ?? model.captureClassID
        return model.state.classes.first { $0.id == ownerID }?.shortLabel ?? "another class"
    }
    var destination: CaptureDestination? { capture.destinations.first { $0.id == destinationID } }
    var selectedMapping: RecordingDestination? {
        guard let destination, let folder = destination.driveFolderID, !folder.isEmpty else { return nil }
        return RecordingDestination(driveFolderID: folder, exactCourseCode: destination.courseCode)
    }
    var mappingIssue: String? {
        guard allowsDestinationSelection, destinationID != nil else { return nil }
        guard capture.catalogIsUsable else { return capture.catalogIssue ?? "Refresh the recording catalog to use a synced destination." }
        guard let selectedMapping else { return "This synced destination is unavailable. Choose another destination or refresh the catalog." }
        if selectedMapping != enrollment.recordingDestination {
            return "Save this mapping to record to the selected synced folder."
        }
        return nil
    }
    var localCatalogBlock: Bool {
        (!allowsDestinationSelection || destinationID == nil) && capture.catalogIssue != nil
            && capture.statusMessage == capture.catalogIssue && capture.compatibilityIssue == nil
    }
    var canStart: Bool {
        !model.restorePending && !busy && capture.compatibilityIssue == nil && mappingIssue == nil
    }
    var classSaveLocation: String {
        if enrollment.availableCaptureMapping(in: capture) != nil { return "Lectures for \(enrollment.shortLabel) sync for transcription." }
        if enrollment.recordingDestination != nil { return "The synced folder is unavailable. Lectures for \(enrollment.shortLabel) will be saved on this Mac." }
        return "Saves to Lectures in \(enrollment.shortLabel) on this Mac."
    }
    var issue: String? {
        busy ? nil : capture.compatibilityIssue ?? mappingIssue ?? (localCatalogBlock ? nil : capture.statusMessage)
    }
    var stateLabel: String { localCatalogBlock && capture.state == .blocked ? "Idle" : capture.state.displayName }
    var route: LectureCaptureRoute? {
        if !allowsDestinationSelection { return .classDefault }
        if destinationID == nil { return .local }
        return selectedMapping.map { .synced($0) }
    }

    func start(onStarted: @escaping @MainActor () -> Void = {}) {
        guard canStart, let route else { return }
        let model = model, classID = enrollment.id
        Task { @MainActor in
            do {
                try await model.startLectureCapture(for: classID, route: route)
                onStarted()
            } catch { model.errorMessage = error.localizedDescription }
        }
    }

    func updateMapping(_ mapping: RecordingDestination?) {
        let expected = enrollment.recordingDestination, classID = enrollment.id
        model.mutate { state in
            guard let index = state.classes.firstIndex(where: { $0.id == classID }),
                  state.classes[index].recordingDestination == expected else {
                throw DesktopUIError.message("This class’s recording destination changed. Review its current mapping and try again.")
            }
            state.classes[index].recordingDestination = mapping
        }
    }
}

/// The Record control in a class's Lectures header (formerly the class Capture tab).
/// It always records to the class's saved default destination.
@MainActor struct ClassRecordControl {
    enum Phase: Equatable {
        case unavailable, idle, requestingPermission, recording, finalizing, awaitingDecision
        case inUseElsewhere(owner: String)
    }

    static let confirmFirstMessage = "Confirm the last recording first"

    let phase: Phase
    let canRecord: Bool
    let elapsedLabel: String
    let issue: String?
    let saveLocation: String?
    let stateLabel: String
    let recordAccessibilityLabel: String

    var inUseMessage: String? {
        if case .inUseElsewhere(let owner) = phase { return "Capture in use by \(owner)" }
        return nil
    }

    init(model: WorkspaceModel, enrollment: ClassEnrollment) {
        recordAccessibilityLabel = "Start recording for \(enrollment.shortLabel)"
        guard let capture = model.capture else {
            phase = .unavailable; canRecord = false; elapsedLabel = formatDuration(0)
            issue = nil; saveLocation = nil; stateLabel = "Capture is not set up"
            return
        }
        let status = ClassCaptureStatus(model: model, capture: capture, enrollment: enrollment,
                                        allowsDestinationSelection: false, destinationID: nil)
        if status.awaitingDecision {
            // A stopped recording waits for save or discard; it still holds the lease.
            phase = .awaitingDecision; canRecord = false; elapsedLabel = formatDuration(0)
            issue = Self.confirmFirstMessage; saveLocation = nil; stateLabel = capture.state.displayName
            return
        }
        if status.busyInAnotherClass {
            phase = .inUseElsewhere(owner: status.ownerLabel)
        } else {
            switch capture.state {
            case .requestingPermission: phase = .requestingPermission
            case .recording: phase = .recording
            case .finalizing: phase = .finalizing
            case .idle, .blocked: phase = .idle
            case .awaitingDecision: phase = .awaitingDecision
            }
        }
        canRecord = phase == .idle && status.canStart
        elapsedLabel = formatDuration(capture.state == .recording || capture.state == .finalizing ? capture.duration : 0)
        issue = status.issue
        saveLocation = status.busy ? nil : status.classSaveLocation
        stateLabel = status.stateLabel
    }
}

struct ClassRecordBar: View {
    @ObservedObject var model: WorkspaceModel
    let enrollment: ClassEnrollment

    var body: some View {
        Group {
            if let capture = model.capture {
                ClassRecordBarContent(model: model, capture: capture, enrollment: enrollment)
            } else {
                HStack(spacing: 10) {
                    Button("Initialize Local Capture", systemImage: "mic") { model.initializeCapture() }
                        .buttonStyle(.borderedProminent)
                    Text("Set up capture to record lectures for \(enrollment.shortLabel).")
                        .font(.callout).foregroundStyle(WorkspacePalette.muted)
                    Spacer(minLength: 0)
                }
            }
        }
        .onAppear { model.initializeCapture() }
    }
}

private struct ClassRecordBarContent: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var capture: CaptureCoordinator
    let enrollment: ClassEnrollment
    @State private var showsOptions = false

    private var status: ClassCaptureStatus {
        ClassCaptureStatus(model: model, capture: capture, enrollment: enrollment, allowsDestinationSelection: false, destinationID: nil)
    }

    var body: some View {
        let control = ClassRecordControl(model: model, enrollment: enrollment)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                switch control.phase {
                case .recording:
                    Button("Stop and Finalize", systemImage: "stop.fill") { model.stopCapture() }
                        .buttonStyle(.borderedProminent).tint(.red)
                    Label(control.elapsedLabel, systemImage: "record.circle.fill")
                        .font(.headline.monospacedDigit()).foregroundStyle(.red)
                        .accessibilityLabel("Recording, \(control.elapsedLabel) elapsed")
                case .finalizing:
                    ProgressView().controlSize(.small)
                    Text("Saving recording… \(control.elapsedLabel)").font(.callout.monospacedDigit())
                case .inUseElsewhere:
                    recordButton(control)
                    Label(control.inUseMessage ?? "", systemImage: "mic.fill").font(.callout.weight(.medium))
                    Button("View active capture") { model.openCapture() }
                case .requestingPermission:
                    recordButton(control)
                    Text(control.stateLabel).font(.callout).foregroundStyle(WorkspacePalette.muted)
                case .awaitingDecision:
                    recordButton(control)
                    Text(ClassRecordControl.confirmFirstMessage).font(.callout.weight(.medium))
                    Button("Review Recording…") { model.reviewPendingCaptures() }
                case .idle, .unavailable:
                    recordButton(control)
                    if let location = control.saveLocation {
                        Text(location).font(.callout).foregroundStyle(WorkspacePalette.muted).lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
                if control.inUseMessage == nil && control.phase != .awaitingDecision {
                    Button { showsOptions.toggle() } label: {
                        Label("Recording Options", systemImage: "slider.horizontal.3")
                    }
                    .labelStyle(.iconOnly)
                    .help("Recording options: destination and microphone")
                    .accessibilityLabel("Recording options")
                    .popover(isPresented: $showsOptions, arrowEdge: .bottom) {
                        ClassRecordingOptions(model: model, capture: capture, enrollment: enrollment, busy: status.busy)
                    }
                }
            }
            if let issue = control.issue, control.phase != .awaitingDecision {
                Label(issue, systemImage: "exclamationmark.circle")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            QuietRecordingHint(model: model, capture: capture)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .workspacePanel()
        .onAppear { if capture.state == .idle || status.localCatalogBlock { capture.reloadDestinations() } }
    }

    private func recordButton(_ control: ClassRecordControl) -> some View {
        Button("Record", systemImage: "record.circle") { if control.canRecord { status.start() } }
            .buttonStyle(.borderedProminent).tint(.red)
            .disabled(!control.canRecord)
            .accessibilityLabel(control.recordAccessibilityLabel)
            .help(control.phase == .awaitingDecision ? ClassRecordControl.confirmFirstMessage
                  : control.inUseMessage ?? control.saveLocation ?? control.recordAccessibilityLabel)
    }
}

/// The Record control's options: the class's default destination and the microphone.
private struct ClassRecordingOptions: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var capture: CaptureCoordinator
    let enrollment: ClassEnrollment
    let busy: Bool
    @State private var destinationID: String?

    init(model: WorkspaceModel, capture: CaptureCoordinator, enrollment: ClassEnrollment, busy: Bool) {
        self.model = model
        self.capture = capture
        self.enrollment = enrollment
        self.busy = busy
        _destinationID = State(initialValue: enrollment.recordingDestination?.exactCourseCode)
    }

    var body: some View {
        let editing = ClassCaptureStatus(model: model, capture: capture, enrollment: enrollment,
                                         allowsDestinationSelection: true, destinationID: destinationID)
        let saved = ClassCaptureStatus(model: model, capture: capture, enrollment: enrollment,
                                       allowsDestinationSelection: false, destinationID: nil)
        VStack(alignment: .leading, spacing: 14) {
            Text("Recording options").font(.headline).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 8) {
                Text("Default destination").font(.subheadline.weight(.semibold))
                CaptureDestinationEditor(status: editing, destinationID: $destinationID, busy: busy)
                Text("Record uses the saved default. \(saved.classSaveLocation)")
                    .font(.caption).foregroundStyle(WorkspacePalette.muted).fixedSize(horizontal: false, vertical: true)
                if let issue = editing.mappingIssue {
                    Label(issue, systemImage: "exclamationmark.circle")
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text("Microphone").font(.subheadline.weight(.semibold))
                CaptureMicrophoneOptions(capture: capture, busy: busy)
            }
        }
        .padding(16)
        .frame(width: 400, alignment: .leading)
        .onChange(of: enrollment.recordingDestination) { _, saved in destinationID = saved?.exactCourseCode }
    }
}

/// The destination picker with Save Mapping, Make Local Recording the Default, and Refresh Catalog.
private struct CaptureDestinationEditor: View {
    let status: ClassCaptureStatus
    @Binding var destinationID: String?
    let busy: Bool

    var body: some View {
        let enrollment = status.enrollment, capture = status.capture
        Picker("Recording Destination", selection: $destinationID) {
            Text("\(enrollment.shortLabel) · On this Mac").tag(nil as String?)
            if let destinationID, status.destination == nil {
                Text("\(destinationID) · Unavailable").tag(Optional(destinationID))
            }
            if !capture.destinations.isEmpty {
                Section("Synced folders") {
                    ForEach(capture.destinations) { destination in
                        Text(destination.name).tag(Optional(destination.id))
                    }
                }
            }
        }
        .disabled(busy)
        Text(destinationID == nil
             ? "Save audio on this Mac in this class’s Lectures. Choose a synced folder to send recordings for transcription."
             : "Send recordings to the lecture server using this synced folder.")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

        HStack {
            if destinationID != nil && status.selectedMapping != enrollment.recordingDestination {
                Button("Save Mapping") { status.updateMapping(status.selectedMapping) }
                    .disabled(busy || !capture.catalogIsUsable || status.selectedMapping == nil)
                    .accessibilityLabel("Save recording destination mapping for \(enrollment.shortLabel)")
            } else if destinationID == nil && enrollment.recordingDestination != nil {
                Button("Make Local Recording the Default") { status.updateMapping(nil) }.disabled(busy)
            }
            Spacer()
            Button("Refresh Catalog") { capture.reloadDestinations() }.disabled(busy)
        }
    }
}

private struct CaptureControls: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var capture: CaptureCoordinator
    let enrollment: ClassEnrollment
    let allowsDestinationSelection: Bool
    let onStarted: () -> Void
    // A nil selection records into the academic class on this Mac.
    @State private var destinationID: String?
    @State private var showsOptions: Bool

    init(model: WorkspaceModel, capture: CaptureCoordinator, enrollment: ClassEnrollment, allowsDestinationSelection: Bool,
         expandsMicrophoneOptions: Bool = false, onStarted: @escaping () -> Void = {}) {
        self.model = model
        self.capture = capture
        self.enrollment = enrollment
        self.allowsDestinationSelection = allowsDestinationSelection
        self.onStarted = onStarted
        _destinationID = State(initialValue: enrollment.recordingDestination?.exactCourseCode)
        _showsOptions = State(initialValue: expandsMicrophoneOptions)
    }

    private var status: ClassCaptureStatus {
        ClassCaptureStatus(model: model, capture: capture, enrollment: enrollment,
                           allowsDestinationSelection: allowsDestinationSelection, destinationID: destinationID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if status.awaitingDecision {
                Label(ClassRecordControl.confirmFirstMessage, systemImage: "exclamationmark.bubble").font(.headline)
                Button("Review Recording…") { model.reviewPendingCaptures() }
            } else if status.busyInAnotherClass {
                Label("Capture in use by \(status.ownerLabel)", systemImage: "mic.fill").font(.headline)
                Button("View active capture") { model.openCapture() }
            } else {
                controls
            }
        }
        .padding(16).workspacePanel()
        .onAppear { if capture.state == .idle || status.localCatalogBlock { capture.reloadDestinations() } }
        .onChange(of: enrollment.recordingDestination) { _, saved in destinationID = saved?.exactCourseCode }
    }

    @ViewBuilder private var controls: some View {
        let status = status
        HStack {
            Label(status.stateLabel,
                  systemImage: capture.state == .recording ? "record.circle.fill" : "mic")
                .font(.headline).foregroundStyle(capture.state == .recording ? Color.red : Color.primary)
            Spacer()
            Text(formatDuration(capture.state == .recording || capture.state == .finalizing ? capture.duration : 0))
                .monospacedDigit().font(.title2)
        }
        if allowsDestinationSelection {
            if let session = capture.activeSession {
                LabeledContent("Recording Destination", value: session.destination.name)
            } else {
                CaptureDestinationEditor(status: status, destinationID: $destinationID, busy: status.busy)
            }
        } else if !status.busy {
            Text(status.classSaveLocation)
                .font(.callout).foregroundStyle(WorkspacePalette.muted)
        }
        if let issue = status.issue {
            Label(issue, systemImage: "exclamationmark.circle")
                .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
        QuietRecordingHint(model: model, capture: capture)
        if capture.state == .recording {
            Button("Stop and Finalize", systemImage: "stop.fill") { model.stopCapture() }.buttonStyle(.borderedProminent).tint(.red)
        } else if capture.state == .finalizing {
            ProgressView("Saving recording…")
        } else {
            Button("Start Recording", systemImage: "record.circle") { status.start(onStarted: onStarted) }
                .buttonStyle(.borderedProminent).tint(RecordingColors.startRecording).disabled(!status.canStart)
                .accessibilityLabel("Start recording for \(enrollment.shortLabel)")
        }
        Divider()
        DisclosureGroup(isExpanded: $showsOptions) {
            if showsOptions {
                CaptureMicrophoneOptions(capture: capture, busy: status.busy)
                    .padding(.top, 10)
            }
        } label: {
            Label("Recording options", systemImage: "slider.horizontal.3").font(.callout.weight(.medium))
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { showsOptions.toggle() }
                .accessibilityAddTraits(.isButton)
        }
    }
}

private struct CaptureMicrophoneOptions: View {
    @ObservedObject var capture: CaptureCoordinator
    let busy: Bool
    @State private var checkID: UUID?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let name = capture.activeMicrophoneName, busy {
                LabeledContent("Microphone", value: name)
            } else {
                Picker("Microphone", selection: Binding(get: { capture.selectedMicrophoneID }, set: capture.selectMicrophone)) {
                    Text(capture.defaultMicrophoneName.map { "System default (\($0))" } ?? "System default").tag("")
                    if !capture.selectedMicrophoneID.isEmpty && !capture.microphoneDevices.contains(where: { $0.id == capture.selectedMicrophoneID }) {
                        Text("Unavailable microphone").tag(capture.selectedMicrophoneID)
                    }
                    ForEach(capture.microphoneDevices) { Text($0.name).tag($0.id) }
                }
                .pickerStyle(.menu)
                .disabled(busy || checkID != nil || capture.isMonitoring)
            }
            AudioLevelMeter(levels: capture.levels)
                .tint(RecordingColors.levelMeter)
            if !busy {
                HStack {
                    if checkID != nil {
                        Button(capture.isMonitoring ? "End mic test" : "Cancel mic test") { endCheck() }
                        Text(capture.isMonitoring ? "Listening only" : "Waiting for microphone access…")
                            .font(.callout).foregroundStyle(WorkspacePalette.muted)
                    } else {
                        Button("Test microphone") { error = nil; checkID = UUID() }
                            .disabled(capture.isMonitoring)
                    }
                }
            }
            if let error, error != capture.statusMessage { Text(error).font(.callout).foregroundStyle(.orange) }
        }
        .frame(maxWidth: 500, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task {
            while !Task.isCancelled {
                capture.refreshMicrophones()
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
        .task(id: checkID) {
            guard let id = checkID else { return }
            do { try await capture.beginMicrophoneCheck(id: id) }
            catch {
                guard checkID == id, !Task.isCancelled else { return }
                if !(error is CancellationError) { self.error = error.localizedDescription }
                checkID = nil
            }
        }
        .onChange(of: busy) { _, busy in if busy { endCheck(); error = nil } }
        .onChange(of: capture.isMonitoring) { wasMonitoring, monitoring in
            if wasMonitoring && !monitoring { endCheck() }
        }
        .onDisappear { endCheck() }
    }

    private func endCheck() {
        if let checkID { capture.endMicrophoneCheck(id: checkID) }
        checkID = nil
    }
}

struct DesktopMenuBarView: View {
    static let newNoteMenuTitle = "New Note"
    /// Formerly "Open Capture": opens the Recording Options sheet.
    static let recordingOptionsTitle = "Recording Options…"
    static func newNoteTitle(for classLabel: String) -> String { "New Note for \(classLabel)…" }
    @ObservedObject var model: WorkspaceModel
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Open LCP", systemImage: "macwindow") { if let delegate = DesktopAppDelegate.active { delegate.showWorkspace() } else { openWindow(id: "workspace"); NSApp.activate(ignoringOtherApps: true) } }
        Divider()
        if let enrollment = model.selectedClass {
            Button(Self.newNoteTitle(for: enrollment.shortLabel), systemImage: "square.and.pencil") { showLog(for: enrollment.id) }
        } else {
            Menu(Self.newNoteMenuTitle, systemImage: "square.and.pencil") {
                ForEach(model.visibleClasses) { enrollment in
                    Button(enrollment.displayLabel) { showLog(for: enrollment.id) }
                }
            }.disabled(model.visibleClasses.isEmpty)
        }
        Button(Self.recordingOptionsTitle, systemImage: "mic") { model.openCapture() }
        if let banner = model.pendingCaptureBanner {
            Button(banner, systemImage: "exclamationmark.bubble") { model.reviewPendingCaptures() }
        }
        if let capture = model.capture { CaptureMenuItems(model: model, capture: capture) }
        Divider()
        SettingsLink { Label("Settings…", systemImage: "gearshape") }
        Button("Back Up Library…", systemImage: "externaldrive") { model.exportBackup() }
        Divider()
        Button("Quit LCP") { NSApp.terminate(nil) }.keyboardShortcut("q")
    }
    private func showLog(for classID: UUID) {
        // Same as the class menu's New Note…: opens the class's Notes tab with the editor.
        model.inWorkspace("New Note") { model.newNote(for: classID) }
    }
}
struct CaptureMenuItems: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var capture: CaptureCoordinator
    var body: some View {
        if capture.state == .recording {
            Text("Recording · \(formatDuration(capture.duration))")
            Button("Stop and Finalize Recording", systemImage: "stop.fill") { model.stopCapture() }
        } else {
            Text(capture.state.displayName)
        }
        if let message = capture.statusMessage { Text(message) }
    }
}
private extension CaptureState {
    var displayName: String {
        switch self {
        case .idle: "Idle"
        case .requestingPermission: "Waiting for microphone access"
        case .recording: "Recording"
        case .finalizing: "Saving recording…"
        case .awaitingDecision: "Waiting for your confirmation"
        case .blocked: "Capture needs attention"
        }
    }
}
func formatDuration(_ time: TimeInterval) -> String {
    guard time.isFinite, time < Double(Int.max) else { return "Unknown time" }
    let seconds = Int(max(0, time))
    return String(format: "%02lld:%02lld", Int64(seconds / 60), Int64(seconds % 60))
}
