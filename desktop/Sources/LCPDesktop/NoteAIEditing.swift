import AppKit
import SwiftUI
import LCPContextCore
import LCPContextServices

// Build 132: AI in notes. ⌘J, the block menu and the selection toolbar open a prompt at a block;
// the student sees what will be sent, sends it to their chosen provider, and reviews the answer in a
// tinted pending block. The note changes only when they choose Insert below or Replace selection,
// as one undoable edit that then goes through the normal autosave and revision path.

/// What the editor needs for AI: the class, its providers and context, and where accepted
/// insertions are recorded (provenance).
@MainActor
final class NoteAIEnvironment {
    static var shared: [UUID: NoteAIEnvironment] = [:]
    let classID: UUID
    var noteTitle: () -> String = { "" }
    var providers: AgentProviders
    var rootURL: URL
    weak var repository: ContextRepository?
    /// Records an accepted insertion on the open note's next revision.
    var recordAssist: (NoteAIAssist) -> Void = { _ in }

    init(classID: UUID, providers: AgentProviders, rootURL: URL, repository: ContextRepository?) {
        self.classID = classID; self.providers = providers; self.rootURL = rootURL; self.repository = repository
    }

    /// The class context the Planner and Chat use, for a request (nil without a library).
    func classContext(for prompt: String) -> ClassPlannerContext? {
        guard let repository else { return nil }
        return try? ClassPlannerService(repository: repository, http: providers.http).previewChatContext(classIDs: [classID], message: prompt)
    }

    /// The class's transcribed recordings, newest first.
    func transcripts() -> [(recording: LectureRecording, transcript: TranscriptRevision, title: String)] {
        guard let state = repository?.state else { return [] }
        return state.recordings.filter { $0.classID == classID && !$0.retired && !$0.isRemovedByUser }
            .sorted { ($0.capturedAt ?? .distantPast) > ($1.capturedAt ?? .distantPast) }
            .compactMap { recording in
                guard let id = recording.currentTranscriptRevisionID,
                      let transcript = state.transcriptRevisions.first(where: { $0.id == id && $0.recordingID == recording.id }),
                      !transcript.cues.isEmpty else { return nil }
                return (recording, transcript, NoteMediaLibrary.title(recording))
            }
    }
}

/// The pending block's state, shown by `NoteAIBlockView`.
@MainActor
final class NoteAIBlockModel: ObservableObject {
    enum Phase: Equatable { case prompt, waiting, streaming, done, stopped, failed(String) }
    @Published var phase: Phase = .prompt
    @Published var action: NoteAIAction
    @Published var prompt = ""
    @Published var includeClassContext = false
    @Published var profiles: [AgentProviderProfile] = []
    @Published var profileID: UUID?
    /// The answer as it will be inserted (links limited to LCP's sources).
    @Published var text = ""
    @Published var disclosure: [NoteAIDisclosure] = []
    @Published var showsDisclosure = true
    @Published var errorDetails: String?
    @Published var progress = ""
    let hasSelection: Bool
    var send: () -> Void = {}
    var stop: () -> Void = {}
    var insertBelow: () -> Void = {}
    var replaceSelection: () -> Void = {}
    var retry: () -> Void = {}
    var discard: () -> Void = {}
    var refreshDisclosure: () -> Void = {}

    init(action: NoteAIAction, hasSelection: Bool) {
        self.action = action
        self.hasSelection = hasSelection
        if case .ask(let text) = action { prompt = text }
    }

    var profile: AgentProviderProfile? { profiles.first { $0.id == profileID } ?? profiles.first }
    var isAsk: Bool { if case .ask = action { return true }; return false }
    var canSend: Bool { profile != nil && (!isAsk || !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
}

/// The tinted pending block: the prompt and what will be sent, then the streamed answer and its actions.
struct NoteAIBlockView: View {
    @ObservedObject var model: NoteAIBlockModel
    @FocusState private var promptFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            switch model.phase {
            case .prompt: promptArea
            default: answerArea
            }
        }
        .padding(12)
        .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
        .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(Color.accentColor.opacity(0.35)) }
        .onExitCommand { model.phase == .streaming || model.phase == .waiting ? model.stop() : model.discard() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("AI block")
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "sparkles").foregroundStyle(Color.accentColor)
            Text(model.isAsk ? "Ask AI" : model.action.title).font(.callout.weight(.semibold))
            if let profile = model.profile, model.phase != .prompt {
                Text("· \(profile.name)").font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            switch model.phase {
            case .waiting: ProgressView().controlSize(.small); Text("Sending…").font(.caption).foregroundStyle(.secondary)
            case .streaming: ProgressView().controlSize(.small); Text(model.progress.isEmpty ? "Writing…" : model.progress).font(.caption).foregroundStyle(.secondary)
            case .done: Text("Not in your note yet").font(.caption).foregroundStyle(.secondary)
            case .stopped: Text("Stopped").font(.caption).foregroundStyle(.secondary)
            default: EmptyView()
            }
        }
    }

    @ViewBuilder private var promptArea: some View {
        if model.isAsk {
            TextField("Ask AI to write, explain or edit…", text: $model.prompt, axis: .vertical)
                .textFieldStyle(.plain).font(.body).lineLimit(1...4).focused($promptFocused)
                .onSubmit { if model.canSend { model.send() } }
                .onChange(of: model.prompt) { _, _ in model.refreshDisclosure() }
                .onAppear { promptFocused = true }
                .accessibilityLabel("Ask AI")
        }
        disclosure
        HStack(spacing: 8) {
            if model.action.allowsClassContext {
                Toggle("Include class context", isOn: $model.includeClassContext)
                    .toggleStyle(.checkbox).controlSize(.small)
                    .onChange(of: model.includeClassContext) { _, _ in model.refreshDisclosure() }
            }
            Spacer()
            if model.profiles.count > 1 {
                Picker("Provider", selection: $model.profileID) {
                    ForEach(model.profiles) { Text($0.name).tag(Optional($0.id)) }
                }.labelsHidden().controlSize(.small).fixedSize()
            } else if let profile = model.profile {
                Text(profile.name).font(.caption).foregroundStyle(.secondary)
            }
            Button("Cancel") { model.discard() }.controlSize(.small).keyboardShortcut(.cancelAction)
            Button("Send") { model.send() }.controlSize(.small).keyboardShortcut(.defaultAction).buttonStyle(.accentProminent).disabled(!model.canSend)
        }
        if model.profiles.isEmpty {
            Text("Add an AI service in Connections to use AI in notes.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var disclosure: some View {
        DisclosureGroup(isExpanded: $model.showsDisclosure) {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(model.disclosure.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(item.title).font(.caption.weight(.semibold)).frame(width: 96, alignment: .leading)
                        Text(item.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }.padding(.top, 2)
        } label: {
            Text("What's sent to \(model.profile?.name ?? "the AI service")").font(.caption.weight(.medium))
        }
    }

    @ViewBuilder private var answerArea: some View {
        if !model.text.isEmpty {
            NoteMarkdownView(source: model.text, baseSize: 14)
                .accessibilityLabel("AI answer")
        } else if model.phase == .waiting || model.phase == .streaming {
            Text("Waiting for the answer…").font(.callout).foregroundStyle(.secondary)
        }
        if case .failed(let message) = model.phase {
            AgentErrorRow(message: message, details: model.errorDetails)
        }
        HStack(spacing: 8) {
            switch model.phase {
            case .waiting, .streaming:
                Button("Stop") { model.stop() }.controlSize(.small).keyboardShortcut(.cancelAction)
                Text("Esc stops. Your note isn't changed.").font(.caption).foregroundStyle(.secondary)
            case .done:
                Button("Insert below") { model.insertBelow() }.controlSize(.small).keyboardShortcut(.defaultAction).buttonStyle(.accentProminent)
                if model.hasSelection { Button("Replace selection") { model.replaceSelection() }.controlSize(.small) }
                Button("Try again") { model.retry() }.controlSize(.small)
                Button("Discard") { model.discard() }.controlSize(.small).keyboardShortcut(.cancelAction)
            default:
                Button("Try again") { model.retry() }.controlSize(.small)
                Button("Discard") { model.discard() }.controlSize(.small).keyboardShortcut(.cancelAction)
                Text("Your note wasn't changed.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
    }
}

/// One AI request at a block: its state, its live panel, and what happens on each action.
@MainActor
final class NoteAISession {
    let model: NoteAIBlockModel
    let hosting: NSHostingView<NoteAIBlockView>
    weak var editor: NoteTextView?
    let environment: NoteAIEnvironment
    /// The block the panel sits under (its first character), and the selection it acts on.
    var anchor: Int
    var selection: NSRange?
    let selectedText: String?
    var lecture: (recording: LectureRecording, transcript: TranscriptRevision, title: String)?
    private(set) var classContext: ClassPlannerContext?
    private(set) var lastRequests: [NoteAIRequest] = []
    private var task: Task<Void, Never>?
    /// Tests: every request sent, in order.
    private(set) var sent: [NoteAIRequest] = []

    init(action: NoteAIAction, anchor: Int, selection: NSRange?, editor: NoteTextView, environment: NoteAIEnvironment) {
        let ns = editor.string as NSString
        let selected = selection.flatMap { $0.length > 0 && NSMaxRange($0) <= ns.length ? ns.substring(with: $0) : nil }
        self.selectedText = selected
        self.model = NoteAIBlockModel(action: action, hasSelection: selected != nil)
        self.hosting = NSHostingView(rootView: NoteAIBlockView(model: model))
        self.editor = editor
        self.environment = environment
        self.anchor = anchor
        self.selection = selected == nil ? nil : selection
        model.send = { [weak self] in self?.send() }
        model.stop = { [weak self] in self?.stop() }
        model.insertBelow = { [weak self] in self?.insert(replacing: false) }
        model.replaceSelection = { [weak self] in self?.insert(replacing: true) }
        model.retry = { [weak self] in self?.send() }
        model.discard = { [weak self] in self?.close() }
        model.refreshDisclosure = { [weak self] in self?.refreshDisclosure() }
    }

    func loadProfiles() async {
        do {
            let values = try await environment.providers.profiles(environment.rootURL).filter(\.enabled)
            model.profiles = values
            if model.profileID == nil || !values.contains(where: { $0.id == model.profileID }) {
                model.profileID = values.first { $0.id == NoteAISession.lastProfileID }?.id ?? values.first?.id
            }
        } catch { model.profiles = [] }
        refreshDisclosure()
    }

    static var lastProfileID: UUID?

    /// The requests this session would send now: one, or one per transcript part for lecture notes.
    func requests() -> [NoteAIRequest] {
        if let lecture {
            let chunks = NoteAILectureNotes.chunks(lecture.transcript.cues)
            let label = environment.repository?.state.classes.first { $0.id == environment.classID }?.displayLabel ?? "Class"
            return chunks.enumerated().map { index, chunk in
                NoteAILectureNotes.request(lectureTitle: lecture.title, classLabel: label, chunk: chunk, part: index + 1, of: chunks.count)
            }
        }
        var action = model.action
        if model.isAsk { action = .ask(model.prompt.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let note = editor?.string ?? ""
        let context = model.includeClassContext && action.allowsClassContext ? classContext : nil
        return [NoteAIRequests.make(action, noteTitle: environment.noteTitle(), note: note, selection: selectedText, classContext: context)]
    }

    func refreshDisclosure() {
        if model.includeClassContext, model.action.allowsClassContext {
            let prompt = model.isAsk ? model.prompt : (selectedText ?? model.action.title)
            classContext = environment.classContext(for: prompt)
        } else { classContext = nil }
        let all = requests()
        if lecture != nil, let first = all.first {
            var items = first.disclosure
            if let index = items.firstIndex(where: { $0.title == "Transcript" }) {
                items[index].detail = "\(lecture!.title): \(lecture!.transcript.cues.count) moments in \(all.count) part\(all.count == 1 ? "" : "s"), sent one part per request (up to \(NoteAILectureNotes.chunkBytes / 1_024) KB each)"
            }
            model.disclosure = items
        } else {
            model.disclosure = all.first?.disclosure ?? []
        }
        editor?.layoutAIPanel()
    }

    func send() {
        guard let profile = model.profile, model.canSend, task == nil else { return }
        NoteAISession.lastProfileID = profile.id
        refreshDisclosure()
        let requests = requests()
        lastRequests = requests
        model.text = ""
        model.errorDetails = nil
        model.phase = .waiting
        editor?.layoutAIPanel()
        let environment = environment
        let lecture = lecture
        let diagnostics = AgentRequestDiagnostics()
        task = Task { [weak self] in
            var answer = lecture.map { "## Notes: \($0.title)\n" + NoteMedia.markdown(.lecture($0.recording.id, title: $0.title)) + "\n\n" } ?? ""
            do {
                let key = try await environment.providers.apiKey(environment.rootURL, profile)
                let chunks = lecture.map { NoteAILectureNotes.chunks($0.transcript.cues) } ?? []
                for (index, request) in requests.enumerated() {
                    try Task.checkCancellation()
                    self?.sent.append(request)
                    if requests.count > 1 { self?.model.progress = "Part \(index + 1) of \(requests.count)…" }
                    let prefix = answer
                    let render: @MainActor (String) -> String = { partial in
                        if let lecture, chunks.indices.contains(index) {
                            return prefix + NoteAILectureNotes.linkTimestamps(partial, chunk: chunks[index], recording: lecture.recording, transcript: lecture.transcript)
                        }
                        return NoteAIText.noteMarkdown(for: request.action, answer: partial, allowed: request.allowedCitations)
                    }
                    let final = try await NoteAIService.stream(request, profile: profile, apiKey: key, http: environment.providers.http) { partial in
                        Task { @MainActor [weak self] in
                            guard let self, self.task != nil, !Task.isCancelled else { return }
                            if self.model.phase == .waiting { self.model.phase = .streaming }
                            self.model.text = render(partial)
                            self.editor?.layoutAIPanel()
                        }
                    }
                    answer = render(final) + (lecture != nil && index < requests.count - 1 ? "\n\n" : "")
                    self?.model.text = answer
                }
                guard let self else { return }
                self.task = nil
                self.model.text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
                self.model.progress = ""
                self.model.phase = self.model.text.isEmpty ? .failed("The AI service finished without an answer.") : .done
            } catch {
                guard let self else { return }
                self.task = nil
                self.model.progress = ""
                if error is CancellationError || Task.isCancelled {
                    self.model.phase = .stopped
                } else {
                    let providerError = error as? AgentProviderError
                    diagnostics.chatStage(.generation, failed: true, error: providerError)
                    self.model.errorDetails = diagnostics.supportDetails(stage: .generation, error: providerError)
                    self.model.phase = .failed(error.localizedDescription)
                }
            }
            self?.editor?.layoutAIPanel()
        }
    }

    /// Stop: the request is cancelled and the note is left as it was.
    func stop() {
        guard let task else { return }
        task.cancel()
        self.task = nil
        model.phase = .stopped
        editor?.layoutAIPanel()
    }

    var isRunning: Bool { task != nil }

    /// Insert below the block, or replace the selection, as one undoable edit; records provenance.
    func insert(replacing: Bool) {
        guard model.phase == .done, let editor, let profile = model.profile else { return }
        let markdown = model.text
        let ns = editor.string as NSString
        if replacing, let selection, NSMaxRange(selection) <= ns.length, ns.substring(with: selection) == selectedText {
            editor.apply(NoteEdit(range: selection, replacement: markdown, selection: NSRange(location: selection.location + (markdown as NSString).length, length: 0)))
        } else {
            let end = editor.blocks.first { $0.range.location == anchor }.map { NSMaxRange($0.range) } ?? ns.length
            let insert = (end == 0 ? "" : "\n\n") + markdown
            editor.apply(NoteEdit(range: NSRange(location: end, length: 0), replacement: insert, selection: NSRange(location: end + (insert as NSString).length, length: 0)))
        }
        environment.recordAssist(NoteAIAssist(action: model.action.id, provider: profile.name, model: profile.model, characters: markdown.count))
        close()
    }

    func close() {
        task?.cancel()
        task = nil
        hosting.removeFromSuperview()
        editor?.closeAISession(self)
    }
}

extension NoteTextView {
    /// Opens a prompt at a block: ⌘J, the block menu's Ask AI, or a selection action.
    @discardableResult
    func openAI(_ action: NoteAIAction, selection: NSRange? = nil, block: NoteBlock? = nil) -> NoteAISession? {
        guard isEditable, let environment = aiEnvironment else {
            onNotice?("Open a note in a class to use AI.")
            return nil
        }
        aiSession?.close()
        let caret = selectedRange()
        let range = selection ?? (caret.length > 0 ? caret : nil)
        // Under the block the selection ends in (or the caret's block).
        let point = range.map { max($0.location, NSMaxRange($0) - 1) } ?? caret.location
        let target = block ?? blocks.last(where: { $0.range.location <= point }) ?? blocks.first
        let session = NoteAISession(action: action, anchor: target?.range.location ?? 0, selection: range, editor: self, environment: environment)
        aiSession = session
        selectionToolbar.hide()
        addSubview(session.hosting)
        restyle(force: true)
        Task { @MainActor [weak self, weak session] in
            await session?.loadProfiles()
            self?.layoutAIPanel()
        }
        return session
    }

    /// "/" Lecture notes: a transcribed recording from this class.
    func openLectureNotesPicker(at location: Int) {
        let lectures = aiEnvironment?.transcripts() ?? []
        guard !lectures.isEmpty else { onNotice?("This class has no transcribed recordings yet."); return }
        let anchor = firstRect(forCharacterRange: NSRange(location: max(0, location - 1), length: 1), actualRange: nil)
        popup.show(items: lectures.map { NotePopupItem(id: $0.recording.id.uuidString, title: $0.title, detail: "\($0.transcript.cues.count) transcript moments",
                                                       symbol: "text.quote", accessibilityLabel: $0.title) },
                   title: "Notes from a lecture", below: anchor, in: window) { [weak self] item in
            guard let self, let lecture = lectures.first(where: { $0.recording.id.uuidString == item.id }) else { return }
            self.popup.hide()
            self.openLectureNotes(lecture, at: location)
        }
    }

    @discardableResult
    func openLectureNotes(_ lecture: (recording: LectureRecording, transcript: TranscriptRevision, title: String), at location: Int) -> NoteAISession? {
        let block = blocks.last { $0.range.location <= location }
        guard let session = openAI(.lectureNotes, block: block) else { return nil }
        session.lecture = lecture
        session.refreshDisclosure()
        return session
    }

    func closeAISession(_ session: NoteAISession) {
        guard aiSession === session else { return }
        aiSession = nil
        restyle(force: true)
        window?.makeFirstResponder(self)
    }

    /// The panel's height for the column (reserved below its block so nothing is covered).
    func aiPanelHeight() -> CGFloat {
        guard let session = aiSession else { return 0 }
        let width = max(200, (textContainer?.size.width ?? 500) - 12)
        return ceil(session.hosting.fittingSizeFor(width: width).height) + 12
    }

    /// After the panel's content changes: reserve its new height (a restyle), then place it.
    func layoutAIPanel() {
        guard let session = aiSession else { return }
        if abs((styler.aiPanel?.height ?? 0) - aiPanelHeight()) > 0.5 || styler.aiPanel?.anchorEnd != aiAnchorEnd(session) {
            restyle(force: true)
        } else {
            positionAIPanel()
        }
    }

    /// Sets the room to reserve below the panel's block (called by restyle before styling).
    func reserveAIPanel() {
        if let session = aiSession { styler.aiPanel = (aiAnchorEnd(session), aiPanelHeight()) } else { styler.aiPanel = nil }
    }

    /// Places the panel under its block, in the room the layout reserved.
    func positionAIPanel() {
        guard let session = aiSession else { return }
        let height = styler.aiPanel?.height ?? aiPanelHeight()
        let width = max(200, (textContainer?.size.width ?? 500) - 12)
        var y = textContainerOrigin.y
        let end = aiAnchorEnd(session)
        if end >= 0, end < (string as NSString).length || (string as NSString).length > 0 {
            let character = max(0, min(end, (string as NSString).length - 1))
            let glyph = noteLayout.glyphIndexForCharacter(at: character)
            if glyph < noteLayout.numberOfGlyphs {
                let line = noteLayout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                y = textContainerOrigin.y + line.maxY - height + 6
            }
        }
        let frame = NSRect(x: textContainerOrigin.x + (textContainer?.lineFragmentPadding ?? 0), y: y, width: width, height: height - 12)
        if session.hosting.frame != frame { session.hosting.frame = frame }
    }

    /// The last character of the panel's block (where its room is reserved).
    func aiAnchorEnd(_ session: NoteAISession) -> Int {
        let length = (string as NSString).length
        guard length > 0 else { return -1 }
        let end = blocks.first { $0.range.location == session.anchor }.map { NSMaxRange($0.range) } ?? length
        return max(0, min(length - 1, end - 1))
    }

    /// Esc: stop a running request, or close the panel. Either way the note is unchanged.
    func cancelAI() -> Bool {
        guard let session = aiSession else { return false }
        if session.isRunning { session.stop() } else { session.close() }
        return true
    }
}

extension NSHostingView {
    func fittingSizeFor(width: CGFloat) -> CGSize {
        let controller = NSHostingController(rootView: rootView)
        return controller.sizeThatFits(in: CGSize(width: width, height: 10_000))
    }
}

extension NoteTextView {
    /// The AI actions for a selection (or a block's text): Ask AI…, the rewrites, Translate… and study aids.
    func aiActionsMenu(selection: NSRange?, block: NoteBlock? = nil, includesAsk: Bool = true) -> NSMenu {
        let menu = NSMenu(title: "Ask AI")
        func item(_ action: NoteAIAction) -> NSMenuItem {
            ClosureMenuItem(action.title) { [weak self] in self?.openAI(action, selection: selection, block: block) }
        }
        if includesAsk {
            let ask = ClosureMenuItem("Ask AI…") { [weak self] in self?.openAI(.ask(""), selection: selection, block: block) }
            ask.keyEquivalent = "j"; ask.keyEquivalentModifierMask = .command
            menu.addItem(ask)
            menu.addItem(.separator())
        }
        for action in NoteAIAction.selectionActions.prefix(5) { menu.addItem(item(action)) }
        let translate = NSMenuItem(title: "Translate…", action: nil, keyEquivalent: "")
        let languages = NSMenu()
        for language in NoteAIAction.languages { languages.addItem(item(.translate(language))) }
        translate.submenu = languages
        menu.addItem(translate)
        menu.addItem(.separator())
        for action in NoteAIAction.selectionActions.dropFirst(5) { menu.addItem(item(action)) }
        return menu
    }

    /// The selection toolbar's "Ask AI" menu, under the selection.
    func showAIMenu(for selection: NSRange) {
        let menu = aiActionsMenu(selection: selection.length > 0 ? selection : nil)
        let screen = firstRect(forCharacterRange: NSRange(location: selection.location, length: min(1, selection.length)), actualRange: nil)
        let local = window.map { convert($0.convertFromScreen(screen), from: nil) } ?? .zero
        menu.popUp(positioning: nil, at: NSPoint(x: local.minX, y: local.maxY + 4), in: self)
    }
}
