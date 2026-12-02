import AppKit
import Combine
import SwiftUI

/// The production menu bar host for the LCP recorder.
///
/// The recorder deliberately owns all microphone and file-finalization work.
/// This app only provides the small menu bar surface used to start and stop a
/// local recording. Syncthing is responsible for transporting the resulting
/// files to the server.
@main
@MainActor
struct LCPRecorderApp: App {
    @NSApplicationDelegateAdaptor(RecorderApplicationDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            RecorderMenuView(model: appDelegate.model)
        } label: {
            if let recorder = appDelegate.model.recorder {
                RecorderMenuBarLabel(recorder: recorder)
            } else {
                Label("LCP", systemImage: "exclamationmark.triangle")
                    .help(appDelegate.model.initializationError ?? "The recorder could not initialize")
            }
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
private final class RecorderApplicationDelegate: NSObject, NSApplicationDelegate {
    /// `--preview-confirmation <png>`: render the confirmation window from fictional data and exit.
    /// It never creates the live capture coordinator, lease or staging folder.
    static let previewOutput: String? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "--preview-confirmation"), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }()

    let model = RecorderAppModel(preview: RecorderApplicationDelegate.previewOutput != nil)
    private let confirmation = RecorderConfirmationWindow()

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let output = Self.previewOutput {
            confirmation.renderPreview(to: URL(fileURLWithPath: output),
                                       dark: ProcessInfo.processInfo.arguments.contains("--preview-dark"))
            return
        }
        model.onPendingChanged = { [weak self] pending in self?.showConfirmation(pending) }
        model.recoverPendingRecordings()
    }

    func showConfirmation(_ pending: PendingCapture?) {
        guard let pending, let capture = model.capture else { confirmation.close(); return }
        confirmation.show(RecorderConfirmationView(
            summary: PendingCaptureSummary(pending: pending, destinations: capture.destinations),
            error: model.decisionError,
            save: { [weak self] in self?.model.decide(.save) },
            saveTo: { [weak self] destination in self?.model.decide(.saveTo(destination)) },
            discard: { [weak self] in self?.model.decide(.discard) },
            decideLater: { [weak self] in self?.confirmation.close() }))
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.capture?.needsDecisionBeforeQuit == true {
            // Never quit silently with a recording unconfirmed; deciding later keeps it for next launch.
            let alert = NSAlert()
            alert.messageText = "A recording is waiting for you to save or discard it."
            alert.informativeText = "If you quit now, LCP Recorder offers it again the next time it opens. Nothing is saved or discarded until you choose."
            alert.addButton(withTitle: "Review Recording…")
            alert.addButton(withTitle: "Quit and Decide Later")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                showConfirmation(model.capture?.pendingDecision)
                return .terminateCancel
            case .alertSecondButtonReturn:
                return .terminateNow
            default:
                return .terminateCancel
            }
        }
        return model.capture?.deferApplicationTermination() == true ? .terminateLater : .terminateNow
    }
}

@MainActor
private final class RecorderAppModel: ObservableObject {
    let capture: CaptureCoordinator?
    let recorder: AudioRecorder?
    let initializationError: String?

    @Published var isStarting = false
    @Published private(set) var availableClasses: [CaptureDestination]
    @Published private(set) var selectedCourse = ""
    @Published private(set) var manifestError: String?
    @Published private(set) var classesAreUsable = false
    private var subscriptions = Set<AnyCancellable>()

    var canStartRecording: Bool {
        guard classesAreUsable,
              capture?.state == .idle,
              let recorder,
              !recorder.isRecording,
              !recorder.isFinishing,
              !recorder.isMonitoring,
              !isStarting,
              recorder.courseCode == selectedCourse,
              IngestManager.isValidCourseCode(recorder.courseCode) else {
            return false
        }
        return availableClasses.contains { $0.courseCode == selectedCourse }
    }

    enum Decision { case save, saveTo(CaptureDestination), discard }
    /// The host shows or closes the confirmation window when a recording starts or stops waiting.
    var onPendingChanged: ((PendingCapture?) -> Void)?
    @Published private(set) var decisionError: String?
    private var recovered: [PendingCapture] = []

    init(classManifestStore: ClassManifestStore = ClassManifestStore(), preview: Bool = false) {
        availableClasses = []
        guard !preview else {
            capture = nil
            recorder = nil
            initializationError = "Preview"
            return
        }

        do {
            let live = CaptureConfiguration.live
            let capture = try CaptureCoordinator(configuration: CaptureConfiguration(
                stagingDirectory: live.stagingDirectory, catalogURL: classManifestStore.manifestURL,
                leaseURL: live.leaseURL, legacyBundleURLs: live.legacyBundleURLs
            ))
            // Stop closes the audio; the ready marker waits for Save, as in LCP Desktop.
            capture.defersPublication = true
            capture.pendingOwner = CaptureCoordinator.recorderOwner
            self.capture = capture
            self.recorder = capture.engine
            initializationError = nil
        } catch {
            capture = nil
            recorder = nil
            initializationError = error.localizedDescription
        }

        refreshClasses()
        capture?.$statusMessage.sink { [weak self] in self?.manifestError = $0 }.store(in: &subscriptions)
        capture?.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &subscriptions)
        capture?.$pendingDecision.removeDuplicates().dropFirst().sink { [weak self] pending in
            guard let self else { return }
            self.decisionError = nil
            self.onPendingChanged?(pending)
            if pending == nil { self.offerNextRecovered() }
        }.store(in: &subscriptions)
    }

    /// Recordings this app stopped but never saved or discarded (it quit or crashed). Only the
    /// recorder's own pending records: LCP Desktop offers its own.
    func recoverPendingRecordings() {
        guard let capture else { return }
        recovered = capture.recoverablePendingCaptures()
        offerNextRecovered()
    }

    private func offerNextRecovered() {
        guard let capture, capture.pendingDecision == nil, capture.activeSession == nil, !recovered.isEmpty else { return }
        let next = recovered.removeFirst()
        do { try capture.resumePendingCapture(next) } catch { manifestError = error.localizedDescription }
    }

    func reviewPending() { onPendingChanged?(capture?.pendingDecision) }

    func decide(_ decision: Decision) {
        guard let capture else { return }
        do {
            switch decision {
            case .save: try capture.savePendingCapture()
            case .saveTo(let destination):
                try capture.savePendingCapture(toDestinationID: destination.courseCode, academicClassID: nil,
                                               expectedDriveFolderID: destination.driveFolderID)
            case .discard: _ = try capture.discardPendingCapture()
            }
        } catch {
            decisionError = error.localizedDescription
            onPendingChanged?(capture.pendingDecision)
        }
    }

    func start() {
        guard canStartRecording, let capture else { return }

        isStarting = true
        Task { @MainActor [weak self, weak capture] in
            guard let self, let capture else { return }
            defer { self.isStarting = false }
            do {
                try await capture.start(destinationID: self.selectedCourse)
            } catch {
                // AudioRecorder publishes the localized error for the view.
                // Keep the catch so the task always clears its busy state.
            }
        }
    }

    func stop() {
        capture?.stop()
    }

    func startMonitoring() throws { try capture?.startMonitoring() }
    func stopMonitoring() { capture?.stopMonitoring() }

    /// Reloads the server-published local snapshot. This intentionally reads
    /// only a local file; Google Drive access belongs to the server/sync side.
    func refreshClasses() {
        if let capture {
            capture.reloadDestinations()
            let classes = capture.destinations
            availableClasses = classes
            manifestError = capture.statusMessage
            classesAreUsable = capture.catalogIsUsable

            let stillSelected = classes.contains { $0.courseCode == selectedCourse }
            // Never alter the course attached to an active recording.
            // If Drive removes that class during a recording, canStartRecording
            // remains false after stop until the user selects a current entry.
            // When the previous selection is absent (including first launch),
            // leave the picker empty so a keyboard shortcut cannot silently
            // file a lecture under the first alphabetical class.
            if recorder?.isRecording != true {
                let course = stillSelected ? selectedCourse : ""
                selectCourse(course)
            }
        }
    }

    func selectCourse(_ selection: String) {
        guard recorder?.isRecording != true, recorder?.isFinishing != true, !isStarting,
              selection.isEmpty || availableClasses.contains(where: { $0.courseCode == selection }) else {
            return
        }
        selectedCourse = selection
        recorder?.courseCode = selection
    }
}

@MainActor
private struct RecorderMenuBarLabel: View {
    @ObservedObject var recorder: AudioRecorder

    var body: some View {
        Label {
            Text(recorder.isFinishing ? "Saving…" : (recorder.isRecording ? elapsedTime(recorder.duration) : "LCP"))
                .monospacedDigit()
        } icon: {
            Image(systemName: recorder.isFinishing ? "hourglass" : (recorder.isRecording ? "record.circle.fill" : "mic.fill"))
        }
        .help(recorder.isFinishing ? "Saving lecture recording" : (recorder.isRecording ? "Lecture recording in progress" : "Open Lecture Capture"))
    }
}

@MainActor
private struct RecorderMenuView: View {
    @ObservedObject var model: RecorderAppModel

    var body: some View {
        if let recorder = model.recorder {
            RecorderControls(
                recorder: recorder,
                model: model,
                isStarting: $model.isStarting,
                onStart: model.start,
                onStop: model.stop
            )
        } else {
            VStack(alignment: .leading, spacing: 12) {
                Label("LCP Recorder", systemImage: "exclamationmark.triangle")
                    .font(.headline)
                Text(model.initializationError ?? "The recorder could not initialize.")
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                Text("Quit and relaunch after fixing the configuration.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Divider()
                QuitButton()
            }
            .padding()
            .frame(width: 340)
        }
    }
}

@MainActor
private struct RecorderControls: View {
    @ObservedObject var recorder: AudioRecorder
    @ObservedObject var model: RecorderAppModel
    @Binding var isStarting: Bool

    let onStart: () -> Void
    let onStop: () -> Void

    @State private var panel: Panel = .recorder
    @State private var pendingMicCheck: UUID?

    private enum Panel {
        case recorder, diagnostics
    }

    private var microphoneIsAvailable: Bool {
        if recorder.selectedMicrophoneID.isEmpty { return recorder.defaultMicrophoneName != nil }
        return recorder.microphoneDevices.contains { $0.id == recorder.selectedMicrophoneID }
    }

    private var selectedMicrophoneName: String {
        if recorder.selectedMicrophoneID.isEmpty {
            return recorder.defaultMicrophoneName ?? "No system input"
        }
        return recorder.microphoneDevices.first { $0.id == recorder.selectedMicrophoneID }?.name
            ?? "Selected microphone unavailable"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: recorder.isFinishing ? "hourglass" : (recorder.isRecording ? "record.circle.fill" : "mic.fill"))
                    .foregroundStyle(recorder.isRecording ? .red : .primary)
                Text("Lecture Capture")
                    .font(.headline)
                Spacer(minLength: 8)
                if recorder.isFinishing {
                    Text("Saving…").foregroundStyle(.secondary)
                } else if recorder.isRecording {
                    Text(elapsedTime(recorder.duration))
                        .monospacedDigit()
                        .foregroundStyle(.red)
                }
            }

            Picker("View", selection: $panel) {
                Text("Recorder").tag(Panel.recorder)
                Text("Diagnostics").tag(Panel.diagnostics)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if panel == .recorder {
                recorderPanel
            } else {
                diagnosticsPanel
            }

            HStack {
                Button(action: onStart) {
                    Label(isStarting ? "Requesting access…" : "Start recording", systemImage: "record.circle")
                }
                .keyboardShortcut(.return, modifiers: [])
                .disabled(
                    recorder.isRecording
                        || recorder.isFinishing
                        || recorder.isMonitoring
                        || isStarting
                        || pendingMicCheck != nil
                        || !microphoneIsAvailable
                        || !model.canStartRecording
                )

                Button(action: onStop) {
                    Label(recorder.isFinishing ? "Saving…" : "Stop", systemImage: "stop.fill")
                }
                .keyboardShortcut(".", modifiers: [.command])
                .disabled(!recorder.isRecording || recorder.isFinishing)
            }

            if model.capture?.pendingDecision != nil {
                HStack {
                    Label("A recording is waiting to be saved", systemImage: "exclamationmark.bubble.fill")
                        .font(.callout).foregroundStyle(.orange)
                    Spacer(minLength: 4)
                    Button("Review…", action: model.reviewPending)
                }
            }

            if let error = recorder.errorMessage ?? (panel == .recorder ? model.manifestError : nil) {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            Divider()
            QuitButton()
                .disabled(isStarting || pendingMicCheck != nil)
        }
        .padding()
        .frame(width: 360)
        .onAppear {
            model.refreshClasses()
            recorder.refreshMicrophones()
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard !Task.isCancelled else { return }
                model.refreshClasses()
            }
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard !Task.isCancelled else { return }
                recorder.refreshMicrophones()
            }
        }
    }

    private var recorderPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Class", selection: Binding(
                get: { model.selectedCourse },
                set: { model.selectCourse($0) }
            )) {
                Text(model.availableClasses.isEmpty ? "No classes available…" : "Choose a class…")
                    .tag("")
                ForEach(model.availableClasses) { entry in
                    Text(entry.name).tag(entry.courseCode)
                }
            }
            .pickerStyle(.menu)
            .disabled(recorder.isRecording || recorder.isFinishing || isStarting || !model.classesAreUsable)

            HStack {
                Text("Classes sync from Google Drive")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Refresh", action: model.refreshClasses)
                    .buttonStyle(.borderless)
                    .disabled(recorder.isRecording || isStarting)
            }

            Picker("Microphone", selection: Binding(
                get: { recorder.selectedMicrophoneID },
                set: { recorder.selectMicrophone($0) }
            )) {
                Text(recorder.defaultMicrophoneName.map { "System Default (\($0))" } ?? "System Default").tag("")
                if !recorder.selectedMicrophoneID.isEmpty && !microphoneIsAvailable {
                    Text("Selected microphone unavailable").tag(recorder.selectedMicrophoneID)
                }
                ForEach(recorder.microphoneDevices) { device in
                    Text(device.name).tag(device.id)
                }
            }
            .pickerStyle(.menu)
            .disabled(recorder.isRecording || recorder.isFinishing || recorder.isMonitoring || isStarting || pendingMicCheck != nil)

            if !microphoneIsAvailable && !recorder.isRecording {
                Label("Reconnect the microphone or choose another input.", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if recorder.isRecording {
                Text("Recording \(recorder.courseCode) · \(recorder.activeMicrophoneName ?? selectedMicrophoneName)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                Text(!model.classesAreUsable
                    ? "Waiting for the synced Google Drive class list."
                    : (model.selectedCourse.isEmpty
                        ? "Choose a class before recording."
                        : "Files: ~/Lectures/Incoming"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

        }
    }

    private var diagnosticsPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            LabeledContent {
                Text(recorder.activeMicrophoneName ?? selectedMicrophoneName)
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
            } label: {
                Label("Microphone", systemImage: "mic")
            }
            .font(.subheadline)

            if !recorder.isFinishing && (recorder.isRecording || recorder.isMonitoring) {
                TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                    AudioLevelMeter(levels: recorder.sampleAudioLevels())
                }
            } else {
                AudioLevelMeter(levels: nil)
            }

            if recorder.isFinishing {
                Text("Finishing the recording…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if recorder.isRecording {
                Label("Live · \(recorder.courseCode)", systemImage: "record.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if recorder.isMonitoring {
                HStack {
                    Label("Mic check · audio isn’t saved", systemImage: "waveform")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button("End mic check", action: model.stopMonitoring)
                }
            } else {
                HStack {
                    Text(microphoneIsAvailable ? "Check your levels before recording." : "Choose an available mic in Recorder.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button(pendingMicCheck == nil ? "Start mic check" : "Requesting access…") {
                        pendingMicCheck = UUID()
                    }
                    .disabled(isStarting || pendingMicCheck != nil || !microphoneIsAvailable)
                }
            }
        }
        .task(id: pendingMicCheck) {
            guard let request = pendingMicCheck else { return }
            defer {
                if pendingMicCheck == request { pendingMicCheck = nil }
            }
            guard await recorder.requestPermission(),
                  !Task.isCancelled,
                  pendingMicCheck == request,
                  panel == .diagnostics,
                  !recorder.isRecording,
                  !recorder.isFinishing,
                  !isStarting else { return }
            do {
                try model.startMonitoring()
            } catch {
                // AudioRecorder publishes a localized error.
            }
        }
        .onDisappear {
            pendingMicCheck = nil
            model.stopMonitoring()
        }
    }
}

@MainActor
private struct QuitButton: View {
    var body: some View {
        Button("Quit LCP Recorder") {
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q", modifiers: [.command])
    }
}

private func elapsedTime(_ duration: TimeInterval) -> String {
    let seconds = Int(max(0, duration))
    return String(format: "%02d:%02d", seconds / 60, seconds % 60)
}

/// The stop confirmation, matching LCP Desktop's sheet as far as a menu bar app can.
@MainActor
private struct RecorderConfirmationView: View {
    let summary: PendingCaptureSummary
    let error: String?
    let save: () -> Void
    let saveTo: (CaptureDestination) -> Void
    let discard: () -> Void
    let decideLater: () -> Void
    @State private var confirmDiscard = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "waveform.circle.fill").font(.system(size: 34)).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Save this recording?").font(.title3.weight(.semibold))
                    Text("Check where it goes. Nothing is published until you choose.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 7) {
                GridRow { Text("Class").foregroundStyle(.secondary); Text(summary.destination).fontWeight(.medium) }
                GridRow { Text("Started").foregroundStyle(.secondary); Text(summary.startedAt.formatted(date: .abbreviated, time: .shortened)) }
                GridRow { Text("Length").foregroundStyle(.secondary); Text(summary.lengthLabel).monospacedDigit() }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            if !summary.warnings.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(summary.warnings, id: \.self) { warning in
                        Label(warning, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                    Text("If it was started by accident, discard it.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let error {
                Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red).font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack(spacing: 8) {
                Menu("Save to Another Destination…") {
                    ForEach(summary.otherDestinations) { destination in
                        Button(destination.name) { saveTo(destination) }
                    }
                }
                .disabled(summary.otherDestinations.isEmpty)
                .fixedSize()
                Spacer(minLength: 8)
                Button("Save to \(summary.destination)", action: save)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .fixedSize()
            }
            HStack(spacing: 8) {
                Button("Discard Recording…", role: .destructive) { confirmDiscard = true }.fixedSize()
                Spacer(minLength: 8)
                Button("Decide Later", action: decideLater).keyboardShortcut(.cancelAction).fixedSize()
            }
        }
        .padding(20)
        .frame(width: 560)
        .confirmationDialog("Discard this recording?", isPresented: $confirmDiscard) {
            Button("Move to Trash", role: .destructive, action: discard)
            Button("Keep Recording", role: .cancel) {}
        } message: {
            Text("\(summary.filename) moves to the macOS Trash and is not published.")
        }
    }
}

/// The confirmation's own small window (the recorder has no Dock icon or main window).
@MainActor
private final class RecorderConfirmationWindow {
    private var window: NSWindow?

    func show(_ view: RecorderConfirmationView) {
        let controller = NSHostingController(rootView: view)
        if let window {
            window.contentViewController = controller
        } else {
            let window = NSWindow(contentViewController: controller)
            window.title = "LCP Recorder"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.level = .floating
            window.center()
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func close() { window?.orderOut(nil) }

    /// Fictional data only: a 52-minute recording that was very quiet, for review screenshots.
    func renderPreview(to output: URL, dark: Bool) {
        NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let session = CaptureSession(id: UUID(), academicClassID: nil,
                                     destination: CaptureDestination(name: "FICT 46", courseCode: "FICT 46", driveFolderID: "fictional-folder"),
                                     startedAt: Date().addingTimeInterval(-3_400), timeZoneIdentifier: TimeZone.current.identifier)
        let pending = PendingCapture(session: session, filename: "FICT-46_fictional.m4a", sizeBytes: 1, sha256: String(repeating: "0", count: 64),
                                     audioURL: URL(fileURLWithPath: "/dev/null"), duration: 3_172, peakLevelDBFS: -22,
                                     averageLevelDBFS: -44, finalizedAt: Date())
        let destinations = ["FICT 46", "FICT 52", "FICT 61"].map { CaptureDestination(name: $0, courseCode: $0, driveFolderID: "fictional") }
        show(RecorderConfirmationView(summary: PendingCaptureSummary(pending: pending, destinations: destinations), error: nil,
                                      save: {}, saveTo: { _ in }, discard: {}, decideLater: {}))
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            defer { NSApp.terminate(nil) }
            guard let view = self?.window?.contentView?.superview ?? self?.window?.contentView,
                  let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try? bitmap.representation(using: .png, properties: [:])?.write(to: output, options: .atomic)
            FileHandle.standardOutput.write(Data("LCP Recorder confirmation preview: \(output.path)\n".utf8))
        }
    }
}
