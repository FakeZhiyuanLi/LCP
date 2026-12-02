import SwiftUI
import LCPClient
import LCPContextCore

/// A request to show the Recording Options sheet (formerly the Capture page).
struct RecordingOptionsRequest: Identifiable, Equatable {
    let id = UUID()
    let classID: UUID?
}

/// The former Capture page's controls and where each one is in the Recording Options sheet.
enum RecordingOptionsContent {
    static let placement: [(control: String, place: String)] = [
        ("Capture (page title)", "Sheet title: Recording Options"),
        ("Recordings to confirm banner", "Top of the sheet"),
        ("Class picker", "Class"),
        ("Class (while recording)", "Class"),
        ("Record a lecture", "Recording"),
        ("Initialize Local Capture", "Recording"),
        ("State", "Recording"),
        ("Timer", "Recording"),
        ("Recording Destination", "Destination"),
        ("Destination explanation", "Destination"),
        ("Recording Destination (while recording)", "Destination"),
        ("Save Mapping", "Destination"),
        ("Make Local Recording the Default", "Destination"),
        ("Refresh Catalog", "Destination"),
        ("Issue message", "Recording"),
        ("Start Recording", "Primary action"),
        ("Stop and Finalize", "Primary action"),
        ("Saving recording…", "Primary action"),
        ("Recording options", "Microphone"),
        ("Microphone", "Microphone"),
        ("Level meter", "Microphone"),
        ("Test microphone", "Microphone"),
        ("End mic test", "Microphone"),
        ("Capture in use by …", "Recording"),
        ("View active capture", "Recording"),
        ("Confirm the last recording first", "Recording"),
        ("Review Recording…", "Recording"),
        ("Recording status (no class shown)", "Recording"),
        ("No classes to record", "Class"),
        ("New Class…", "Class"),
    ]

    static var formerCapturePageControls: [String] { placement.map(\.control) }

    static func place(of control: String) -> String? {
        placement.first { $0.control == control }?.place
    }
}

extension WorkspaceModel {
    /// Opens Recording Options over the current page. The class defaults to the one passed
    /// (the toolbar popover's), else the class on screen; while recording, the recording's class.
    func showRecordingOptions(classID: UUID? = nil) {
        let shown: UUID?
        if captureInProgress {
            shown = capture?.activeSession?.academicClassID ?? captureClassID
        } else {
            shown = classID ?? selectedClassID ?? captureClassID
            if let shown { captureClassID = shown }
        }
        recordingOptions = RecordingOptionsRequest(classID: shown)
        DesktopAppDelegate.active?.showWorkspace()
    }

    /// Done or Escape: nothing starts.
    func closeRecordingOptions() { recordingOptions = nil }

    /// Start Recording succeeded: the sheet closes and the toolbar shows the timer.
    func recordingOptionsStarted() { recordingOptions = nil }

    /// The options sheet finished closing; a stop that happened while it was open now shows
    /// its confirmation, so the two sheets never compete.
    func recordingOptionsDismissed() {
        if let pending = queuedCaptureConfirmation, capture?.pendingDecision?.id == pending.id {
            captureConfirmation = pending
            DesktopAppDelegate.active?.showWorkspace()
        }
        queuedCaptureConfirmation = nil
        let actions = afterRecordingOptionsDismiss
        afterRecordingOptionsDismiss = []
        actions.forEach { $0() }
    }
}

/// Recording Options (formerly the Capture page): everything needed to choose a class, its
/// destination and microphone, test the microphone and start or stop a recording.
struct RecordingOptionsSheet: View {
    @ObservedObject var model: WorkspaceModel

    var body: some View {
        let groups = model.visibleClassGroups.filter { !$0.classes.isEmpty }
        let classes = groups.flatMap(\.classes)
        let activeClassID = model.capture?.activeSession?.academicClassID ?? model.captureClassID
        let selected = model.captureInProgress
            ? model.state.classes.first { $0.id == activeClassID }
            : classes.first { $0.id == model.captureClassID } ?? (classes.count == 1 ? classes.first : nil)

        VStack(spacing: 0) {
            HStack {
                Label("Recording Options", systemImage: "mic")
                    .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { model.closeRecordingOptions() }
                    .keyboardShortcut(.cancelAction)
                    .help("Close without starting a recording")
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    PendingCaptureBanner(model: model)
                    if model.captureInProgress {
                        if let selected {
                            LabeledContent("Class", value: selected.displayLabel)
                        }
                    } else if !classes.isEmpty {
                        Picker("Class", selection: Binding(get: { selected?.id }, set: { model.captureClassID = $0 })) {
                            if classes.count > 1 { Text("Choose a class").tag(nil as UUID?) }
                            ForEach(groups) { group in
                                Section(group.title) {
                                    ForEach(group.classes) { course in
                                        Text([course.displayLabel, course.section].filter { !$0.isEmpty }.joined(separator: " · "))
                                            .tag(Optional(course.id))
                                    }
                                }
                            }
                        }
                        .pickerStyle(.menu)
                        .frame(maxWidth: 420, alignment: .leading)
                    }
                    if let selected {
                        ClassCaptureView(model: model, enrollment: selected, allowsDestinationSelection: true,
                                         expandsMicrophoneOptions: true,
                                         onStarted: { model.recordingOptionsStarted() })
                            .id(selected.id)
                    } else if model.captureInProgress, let capture = model.capture {
                        CaptureMenuItems(model: model, capture: capture)
                    } else if classes.isEmpty {
                        ContentUnavailableView {
                            Label("No classes to record", systemImage: "mic")
                        } description: {
                            Text("Add a class to record a lecture.")
                        } actions: {
                            Button("New Class…") {
                                // Opens after this sheet has closed, so the two never compete.
                                model.afterRecordingOptionsDismiss.append { model.presentedEditor = .newClass }
                                model.closeRecordingOptions()
                            }
                        }
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(width: 580, height: 620)
        .background(WorkspacePalette.canvas)
    }
}
