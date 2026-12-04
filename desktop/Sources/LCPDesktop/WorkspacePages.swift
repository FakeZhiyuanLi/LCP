import SwiftUI
import LCPClient
import LCPContextCore

/// University chat with its saved chats (formerly the Chat History page) in a side column.
struct ChatPage: View {
    @ObservedObject var model: WorkspaceModel

    var body: some View {
        HStack(spacing: 0) {
            ClassChatView(model: model)
            if model.chatHistoryShown {
                Divider()
                ChatHistoryView(model: model, compact: true)
                    .frame(width: 290)
                    .transition(.move(edge: .trailing))
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// One page for every connection: proposals waiting for review (only while any are),
/// university accounts, lecture transcription, class resources, and agents.
struct ConnectionsPage: View {
    @ObservedObject var model: WorkspaceModel
    @State private var includeReviewed = false

    var body: some View {
        let showsProposals = ConnectionsPageContent.showsProposals(state: model.state, showingReviewed: includeReviewed)
        let reviewed = model.state.proposals.filter { $0.state != "pending" }.count
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Connections").workspacePageTitle()
                        Text("University accounts, lecture transcription, class resources, and agents.")
                            .font(.callout).foregroundStyle(WorkspacePalette.muted)
                    }
                    if showsProposals {
                        ProposalReviewView(model: model, includeReviewed: $includeReviewed)
                            .id(ConnectionsFocus.proposals)
                        Divider()
                    }
                    ConnectionsOverview(model: model)
                        .id(ConnectionsFocus.university)
                    Divider()
                    AgentConnectionsView(model: model)
                        .id(ConnectionsFocus.agents)
                    if !showsProposals && reviewed > 0 {
                        Button("Show Reviewed Proposals (\(reviewed))") {
                            includeReviewed = true
                            model.connectionsFocus = .proposals
                        }
                        .buttonStyle(.link)
                    }
                }
                .workspacePage()
            }
            .onAppear { scrollToFocus(proxy) }
            .onChange(of: model.connectionsFocus) { _, _ in scrollToFocus(proxy) }
        }
        .navigationTitle("Connections")
    }

    private func scrollToFocus(_ proxy: ScrollViewProxy) {
        guard let focus = model.connectionsFocus else { return }
        DispatchQueue.main.async {
            withAnimation { proxy.scrollTo(focus, anchor: .top) }
            model.connectionsFocus = nil
        }
    }
}

// MARK: Toolbar Record

/// The window toolbar's Record control (formerly the sidebar's Capture row). It uses
/// the class tab's recording guard exactly; this only decides what it shows.
@MainActor struct ToolbarRecordState {
    enum Phase: Equatable { case unavailable, idle, starting, recording, finalizing, pendingDecision, blocked }

    let phase: Phase
    /// The popover's class: the class on screen, else the last class recorded.
    let classID: UUID?
    let title: String
    let issue: String?
    private let model: WorkspaceModel

    var showsRecordingDot: Bool { phase == .recording }

    /// While recording, the elapsed time is drawn over this fixed template so the toolbar
    /// button keeps its width as the seconds change.
    var widthTemplate: String? {
        phase == .recording ? Self.widthTemplate(forElapsed: elapsed) : nil
    }

    static func widthTemplate(forElapsed seconds: TimeInterval) -> String {
        seconds >= 3_600 ? "0:00:00" : "00:00"
    }

    private var elapsed: TimeInterval {
        model.previewToolbarPhase == nil ? (model.capture?.duration ?? 0) : 754
    }

    init(model: WorkspaceModel) {
        self.model = model
        let active = Set(model.activeClasses.map(\.id))
        let lastRecorded = model.state.recordings.filter { $0.classID.map(active.contains) == true }
            .max { ($0.capturedAt ?? .distantPast) < ($1.capturedAt ?? .distantPast) }?.classID
        classID = [model.selectedClassID, model.captureClassID, lastRecorded, model.activeClasses.first?.id]
            .compactMap { $0 }.first(where: active.contains)
        if let preview = model.previewToolbarPhase {
            // Synthetic previews only (`--preview-toolbar-state`): no capture is involved.
            phase = preview
            title = switch preview {
            case .recording: formatDuration(754)
            case .pendingDecision: "1 recording to confirm"
            case .starting: "Starting…"
            case .finalizing: "Saving…"
            default: "Record"
            }
            issue = preview == .blocked ? "Fictional incompatible recorder" : nil
            return
        }
        guard let capture = model.capture else {
            phase = .unavailable; title = "Record"; issue = nil
            return
        }
        if let banner = model.pendingCaptureBanner {
            phase = .pendingDecision; title = banner; issue = nil
            return
        }
        switch capture.state {
        case .requestingPermission:
            phase = .starting; title = "Starting…"; issue = nil
        case .recording:
            phase = .recording; title = formatDuration(capture.duration); issue = nil
        case .finalizing:
            phase = .finalizing; title = "Saving…"; issue = nil
        case .awaitingDecision:
            phase = .pendingDecision; title = "1 recording to confirm"; issue = nil
        case .idle, .blocked:
            if let incompatible = capture.compatibilityIssue {
                phase = .blocked; title = "Record"; issue = incompatible
            } else if model.restorePending {
                phase = .blocked; title = "Record"; issue = "Recording is unavailable while the library is being restored."
            } else {
                // Per-class issues (a synced catalog problem, for example) follow the class tab's
                // rules; the popover shows them for the chosen class.
                phase = .idle; title = "Record"; issue = nil
            }
        }
    }

    /// The class tab's guard for this class's default destination.
    func canRecord(for classID: UUID?) -> Bool {
        guard phase == .idle, let capture = model.capture, let classID,
              let course = model.state.classes.first(where: { $0.id == classID }) else { return false }
        return ClassCaptureStatus(model: model, capture: capture, enrollment: course,
                                  allowsDestinationSelection: false, destinationID: nil).canStart
    }

    /// A click while a decision is pending reopens the confirmation sheet.
    func activate(_ model: WorkspaceModel) {
        if phase == .pendingDecision { model.reviewPendingCaptures() }
    }
}

/// The toolbar's Record control (build 128 fix): one button with one identity whether or not
/// capture is set up yet, so its popover always has an anchor. Before, the first click set up
/// capture, which swapped the button for another view while the popover was opening, so it
/// never appeared and a second click was needed. Capture is still set up lazily, on this first
/// click: opening LCP never starts recording, asks for the microphone or touches the network.
struct ToolbarRecordButton: View {
    @ObservedObject var model: WorkspaceModel
    @State private var showsPopover = false

    var body: some View {
        Button {
            ToolbarRecordAction.activate(model, showsPopover: $showsPopover)
        } label: {
            ToolbarRecordLabelContent(model: model)
        }
        .modifier(ToolbarRecordButtonStyle(recording: ToolbarRecordState(model: model).phase == .recording))
        .help(ToolbarRecordAction.help(ToolbarRecordState(model: model)))
        .accessibilityLabel(ToolbarRecordAction.accessibility(ToolbarRecordState(model: model)))
        .onChange(of: model.previewShowsRecordPopover) { _, show in
            if show { model.initializeCapture(); showsPopover = model.capture != nil }
        }
        .popover(isPresented: $showsPopover, arrowEdge: .bottom) {
            if let capture = model.capture {
                ToolbarRecordPopover(model: model, capture: capture) { showsPopover = false }
            }
        }
    }
}

/// What a click on Record does.
@MainActor
enum ToolbarRecordAction {
    /// First click: set up capture, then open the popover on the next run-loop turn, once the
    /// button's label has settled. Later clicks toggle the popover; while a recording is waiting
    /// for its save-or-discard decision, a click reopens that decision instead.
    static func activate(_ model: WorkspaceModel, showsPopover: Binding<Bool>) {
        if model.capture == nil {
            model.initializeCapture()
            guard model.capture != nil else { return }
            let state = ToolbarRecordState(model: model)
            if state.phase == .pendingDecision { state.activate(model); return }
            DispatchQueue.main.async { showsPopover.wrappedValue = true }
            return
        }
        let state = ToolbarRecordState(model: model)
        if state.phase == .pendingDecision { state.activate(model) } else { showsPopover.wrappedValue.toggle() }
    }

    static func help(_ state: ToolbarRecordState) -> String {
        switch state.phase {
        case .recording: "Recording. Click to stop and finalize."
        case .pendingDecision: "A stopped recording is waiting for you to save or discard it."
        default: "Record a lecture"
        }
    }

    static func accessibility(_ state: ToolbarRecordState) -> String {
        switch state.phase {
        case .recording: "Recording, \(state.title) elapsed"
        case .pendingDecision: state.title
        default: "Record"
        }
    }
}

/// The button's label: it follows the capture coordinator once there is one (elapsed time,
/// pending decision) without changing the button's identity.
private struct ToolbarRecordLabelContent: View {
    @ObservedObject var model: WorkspaceModel

    var body: some View {
        if let capture = model.capture {
            ToolbarRecordLiveTitle(model: model, capture: capture)
        } else {
            ToolbarRecordTitle(state: ToolbarRecordState(model: model))
        }
    }
}

private struct ToolbarRecordLiveTitle: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var capture: CaptureCoordinator

    var body: some View { ToolbarRecordTitle(state: ToolbarRecordState(model: model)) }
}

private struct ToolbarRecordButtonStyle: ViewModifier {
    let recording: Bool

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            if recording {
                content.buttonStyle(.glass).tint(.red).controlSize(.large)
            } else {
                // Neutral glass, not the workspace's accent: Record shouldn't read as a call to action.
                content.buttonStyle(.glass).tint(nil).controlSize(.large)
            }
        } else {
            content
        }
    }
}

/// The toolbar item's label: a standard Label, so the toolbar's own button styling gives it
/// the system's padding and height in every state (a custom HStack label got none).
private struct ToolbarRecordTitle: View {
    let state: ToolbarRecordState

    var body: some View {
        Label {
            ZStack(alignment: .leading) {
                if let template = state.widthTemplate {
                    Text(template).monospacedDigit().hidden().accessibilityHidden(true)
                }
                Text(state.title).monospacedDigit()
            }
        } icon: {
            switch state.phase {
            case .recording:
                // White on the red glass (macOS 26 and later); red on the plain button before that.
                if #available(macOS 26.0, *) {
                    Image(systemName: "record.circle.fill").foregroundStyle(.white)
                } else {
                    Image(systemName: "record.circle.fill").foregroundStyle(.red)
                }
            case .pendingDecision:
                Image(systemName: "exclamationmark.bubble.fill").foregroundStyle(.orange)
            default:
                Image(systemName: "record.circle")
            }
        }
        .labelStyle(.titleAndIcon)
    }
}

private struct ToolbarRecordPopover: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var capture: CaptureCoordinator
    let dismiss: () -> Void
    @State private var classID: UUID?

    var body: some View {
        let state = ToolbarRecordState(model: model)
        VStack(alignment: .leading, spacing: 12) {
            switch state.phase {
            case .starting, .recording, .finalizing:
                let owner = model.state.classes.first { $0.id == (capture.activeSession?.academicClassID ?? model.captureClassID) }
                Text(state.phase == .finalizing ? "Saving recording…" : "Recording").font(.headline)
                if let owner { Text(owner.displayLabel).foregroundStyle(WorkspacePalette.muted) }
                Text(formatDuration(capture.duration)).font(.title.monospacedDigit())
                QuietRecordingHint(model: model, capture: capture, compact: true)
                    .frame(maxWidth: 260, alignment: .leading)
                Button("Stop and Finalize", systemImage: "stop.fill") {
                    model.stopCapture()
                    dismiss()
                }
                .buttonStyle(.borderedProminent).tint(.red)
                .keyboardShortcut(.defaultAction)
                .disabled(state.phase != .recording)
            case .pendingDecision:
                Text(state.title).font(.headline)
                Button("Review…") { state.activate(model); dismiss() }
            case .idle, .blocked, .unavailable:
                Text("Record a lecture").font(.headline)
                if model.activeClasses.isEmpty {
                    Text("Add a class to record a lecture.").foregroundStyle(WorkspacePalette.muted)
                    Button("New Class…") { model.presentedEditor = .newClass; dismiss() }
                } else {
                    Picker("Class", selection: $classID) {
                        ForEach(model.visibleClassGroups.filter { !$0.classes.isEmpty }) { group in
                            Section(group.title) {
                                ForEach(group.classes) { course in
                                    Text(course.displayLabel).tag(Optional(course.id))
                                }
                            }
                        }
                    }
                    if let course = model.state.classes.first(where: { $0.id == classID }) {
                        let status = ClassCaptureStatus(model: model, capture: capture, enrollment: course,
                                                        allowsDestinationSelection: false, destinationID: nil)
                        Label(status.classSaveLocation, systemImage: "folder")
                            .font(.callout).foregroundStyle(WorkspacePalette.muted)
                            .fixedSize(horizontal: false, vertical: true)
                        if state.issue == nil, let issue = status.issue {
                            Label(issue, systemImage: "exclamationmark.circle")
                                .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                if let issue = state.issue {
                    Label(issue, systemImage: "exclamationmark.circle")
                        .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("More Recording Options…") {
                        // Close the popover, then open the sheet over the current page.
                        let chosen = classID
                        dismiss()
                        DispatchQueue.main.async { model.showRecordingOptions(classID: chosen) }
                    }
                        .buttonStyle(.link)
                        .tint(WorkspacePalette.accent)
                        .foregroundStyle(WorkspacePalette.accent)
                    Spacer()
                    Button("Record", systemImage: "record.circle") { record() }
                        .buttonStyle(.borderedProminent).tint(.red)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!state.canRecord(for: classID))
                        .accessibilityLabel(model.state.classes.first { $0.id == classID }.map { "Start recording for \($0.shortLabel)" } ?? "Record")
                }
            }
        }
        .padding(16)
        .frame(width: 340, alignment: .leading)
        .onAppear {
            if classID == nil { classID = state.classID }
            if capture.state == .idle || capture.state == .blocked { capture.reloadDestinations() }
        }
    }

    private func record() {
        guard let classID, let course = model.state.classes.first(where: { $0.id == classID }) else { return }
        ClassCaptureStatus(model: model, capture: capture, enrollment: course,
                           allowsDestinationSelection: false, destinationID: nil).start()
    }
}
