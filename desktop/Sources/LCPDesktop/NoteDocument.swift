import AppKit
import Foundation
import LCPContextCore
import LCPContextServices

// Build 128: an open note. Edits go to a crash-safe draft as you type; one immutable revision is
// committed only when the title, body or citations (or the note's properties) changed: on leaving
// the note, after 30 s idle, on ⌘S, and when the window closes or LCP quits.

/// A note's unsaved state, written atomically to `<library>/Drafts/notes/<id>.json`. Drafts are
/// device-local scratch: they're not library state, so backups, sync and agent access never see them.
struct NoteDraft: Codable, Equatable {
    var draftID: UUID
    var classID: UUID
    /// Nil for a note not committed yet.
    var noteID: UUID?
    var baseVersion: UInt64?
    var baseRevisionID: UUID?
    var title: String
    var body: String
    var kind: String
    var eventAt: Date
    var agentIdentity: String
    var reviewedInputContext: Bool
    var inputContext: [SourceCitation]
    /// Sources attached before mentions existed that are still attached (nil in drafts from before this field).
    var attached: [SourceCitation]?
    /// Build 132: AI insertions accepted since the last save (optional in older drafts).
    var aiAssists: [NoteAIAssist]?
    var savedAt: Date
}

struct NoteDraftStore {
    let folder: URL

    init(libraryRoot: URL) {
        folder = libraryRoot.appendingPathComponent("Drafts", isDirectory: true).appendingPathComponent("notes", isDirectory: true)
    }

    func url(for id: UUID) -> URL { folder.appendingPathComponent(id.uuidString.lowercased() + ".json") }

    func write(_ draft: NoteDraft) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(draft).write(to: url(for: draft.draftID), options: [.atomic])
    }

    func remove(_ id: UUID) { try? FileManager.default.removeItem(at: url(for: id)) }

    func all() -> [NoteDraft] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { file in
            guard let data = try? Data(contentsOf: file), data.count < 8_000_000 else { return nil }
            return try? decoder.decode(NoteDraft.self, from: data)
        }.sorted { $0.savedAt < $1.savedAt }
    }
}

enum NoteCommitResult: Equatable {
    case unchanged
    case saved(UUID)
    /// The note changed underneath (an accepted agent proposal, another window): nothing was overwritten.
    case conflict
    case failed(String)
}

@MainActor
final class NoteDocument: ObservableObject, Identifiable {
    let id: UUID
    let classID: UUID
    @Published var noteID: UUID?
    @Published var title: String { didSet { edited() } }
    @Published var body: String { didSet { edited() } }
    @Published var kind: String { didSet { edited() } }
    @Published var eventAt: Date { didSet { edited() } }
    @Published var agentIdentity: String { didSet { edited() } }
    @Published var reviewedInputContext: Bool { didSet { edited() } }
    @Published var inputContext: [SourceCitation] { didSet { edited() } }
    /// Sources a note saved before build 128 carries without a mention in its body. They stay
    /// attached, carried into each new revision, until removed; new sources come only from mentions.
    @Published private(set) var attached: [SourceCitation] = [] { didSet { edited() } }
    /// Transcript citations to replace on the next save, by position in the saved citations.
    @Published var replacements: [Int: TranscriptCitationReplacement] = [:] { didSet { edited() } }
    /// Set when a save found the note changed underneath.
    @Published var conflict = false
    @Published private(set) var base: ActivityEntry?
    /// Changes the editor and title field focus on (a new note focuses its title).
    @Published var focusTitle: UUID?
    /// A heading to scroll to (the margin outline), as a character location.
    @Published var scrollTarget: Int?
    /// Build 132: AI-written text accepted since the last save; recorded on the next revision.
    private(set) var aiAssists: [NoteAIAssist] = []
    var lastEdit = Date.distantPast
    weak var sessions: NoteSessions?
    private var loading = false

    var hasAgentAttribution: Bool { kind == "agent_artifact" || base?.agentIdentity != nil }

    /// A new, untitled note.
    init(classID: UUID, kind: String = "note") {
        id = UUID(); self.classID = classID
        title = ""; body = ""; self.kind = kind; eventAt = Date(); agentIdentity = ""
        reviewedInputContext = false; inputContext = []
    }

    /// An existing note, opened as saved.
    init(entry: ActivityEntry) {
        id = entry.id; classID = entry.classID; noteID = entry.id
        title = entry.title; body = entry.body; kind = entry.kind; eventAt = entry.eventAt
        agentIdentity = entry.agentIdentity ?? ""
        reviewedInputContext = entry.inputContextManifest != nil; inputContext = entry.inputContextManifest ?? []
        base = entry
        attached = Self.attachedCitations(of: entry)
    }

    /// A saved note's citations that its body doesn't mention.
    static func attachedCitations(of entry: ActivityEntry) -> [SourceCitation] {
        let mentioned = Set(NoteCitations.citations(in: entry.body).map(\.id))
        return entry.citations.filter { !mentioned.contains($0.id) }
    }

    /// A recovered draft, on top of the saved note it started from (if any).
    init(draft: NoteDraft, base: ActivityEntry?) {
        id = draft.draftID; classID = draft.classID; noteID = draft.noteID
        title = draft.title; body = draft.body; kind = draft.kind; eventAt = draft.eventAt
        agentIdentity = draft.agentIdentity; reviewedInputContext = draft.reviewedInputContext; inputContext = draft.inputContext
        attached = draft.attached ?? base.map(Self.attachedCitations(of:)) ?? []
        aiAssists = draft.aiAssists ?? []
        if let base, base.version == draft.baseVersion, base.revisionID == draft.baseRevisionID {
            self.base = base
        } else if let base {
            // The note changed since the draft was written: saving it is a conflict.
            self.base = base
            conflict = true
        }
    }

    private func edited() {
        guard !loading else { return }
        lastEdit = Date()
        sessions?.documentEdited(self)
    }

    var draft: NoteDraft {
        NoteDraft(draftID: id, classID: classID, noteID: noteID, baseVersion: base?.version, baseRevisionID: base?.revisionID,
                  title: title, body: body, kind: kind, eventAt: eventAt, agentIdentity: agentIdentity,
                  reviewedInputContext: reviewedInputContext, inputContext: inputContext, attached: attached,
                  aiAssists: aiAssists.isEmpty ? nil : aiAssists, savedAt: Date())
    }

    /// The citations the note will carry: the mentions in its body, then the still-attached older sources.
    var citations: [SourceCitation] {
        let mentions = NoteCitations.citations(in: body)
        let mentioned = Set(mentions.map(\.id))
        return mentions + attached.filter { !mentioned.contains($0.id) }
    }

    /// The mentions in the body.
    var mentionedCitations: [SourceCitation] { NoteCitations.citations(in: body) }

    /// Build 132: an accepted AI insertion, recorded on the next saved revision.
    func recordAIAssist(_ assist: NoteAIAssist) {
        aiAssists.append(assist)
        edited()
    }

    /// Removes an older attached source; the next revision no longer carries it.
    func removeAttached(_ id: UUID) { attached.removeAll { $0.id == id } }

    /// Whether saving would change anything.
    var isDirty: Bool {
        guard let base else { return !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !body.isEmpty }
        return base.title != title || base.body != body || base.kind != kind || base.eventAt != eventAt
            || (base.agentIdentity ?? "") != (hasAgentAttribution ? agentIdentity : "")
            || base.inputContextManifest != (hasAgentAttribution && reviewedInputContext ? inputContext : nil)
            || !replacements.isEmpty
            || attached != Self.attachedCitations(of: base)
    }

    /// Replaces the open text with the saved note (after a commit, or "Reload Theirs").
    func reload(from entry: ActivityEntry) {
        loading = true
        defer { loading = false }
        noteID = entry.id
        title = entry.title; body = entry.body; kind = entry.kind; eventAt = entry.eventAt
        agentIdentity = entry.agentIdentity ?? ""
        reviewedInputContext = entry.inputContextManifest != nil; inputContext = entry.inputContextManifest ?? []
        replacements = [:]
        base = entry
        attached = Self.attachedCitations(of: entry)
        conflict = false
    }

    /// Detaches the open text from the saved note, so the next save creates a new note ("Keep Mine").
    func detachAsNewNote() {
        loading = true
        defer { loading = false }
        noteID = nil
        base = nil
        replacements = [:]
        conflict = false
        if !title.hasSuffix(" (my version)") { title += title.isEmpty ? "Untitled (my version)" : " (my version)" }
    }

    // MARK: Commit

    /// Commits one immutable revision if anything changed. Keeps every safeguard the old editor had:
    /// a title, attributed agent answers, the reviewed input manifest, the version precondition,
    /// citations from this class that resolve to their exact revision, and reviewed transcript
    /// replacements.
    func commit(in model: WorkspaceModel) -> NoteCommitResult {
        guard isDirty else { return .unchanged }
        guard let repository = model.repository else { return .failed("Open the local library before saving notes.") }
        if conflict { return .conflict }
        let state = repository.state
        if let base {
            guard let current = state.activities.first(where: { $0.id == base.id }) else {
                return .failed("The original note is unavailable. Your text is kept in this draft; use Keep Mine to save it as a new note.")
            }
            guard current.version == base.version, current.revisionID == base.revisionID else { conflict = true; return .conflict }
        }
        var entry = base ?? ActivityEntry(classID: classID, title: title)
        var finalBody = body
        do {
            // Reviewed transcript replacements apply to the saved citations by position. A mentioned
            // cue's link in the body points at the new cue; an attached one is replaced in place.
            var replaced: [(SourceCitation, SourceCitation)] = []
            if let base, !replacements.isEmpty {
                var draft = base
                for position in replacements.keys.sorted() {
                    let old = draft.citations[position]
                    try replacements[position]?.apply(to: &draft, in: state)
                    replaced.append((old, draft.citations[position]))
                }
            }
            var carried = attached
            for (old, new) in replaced {
                finalBody = NoteCitations.replacingMentions(in: finalBody) { mention in
                    NoteCitations.link(for: mention.citation.id == old.id ? new : mention.citation, label: mention.label)
                }
                carried = carried.map { $0.id == old.id ? new : $0 }
            }
            // Citations = the mentions in the body + the still-attached older sources. The body is
            // never rewritten to hold them. Only new mentions are checked here; attached sources
            // were checked when they were attached.
            let mentions = NoteCitations.citations(in: finalBody)
            let mentioned = Set(mentions.map(\.id))
            let retrieval = RetrievalService(repository: repository)
            for citation in mentions where !(base?.citations.contains(citation) ?? false) {
                guard citation.classID == classID else { throw DesktopUIError.message("“\(citation.label)” is a source from another class. Notes cite sources from their own class.") }
                _ = try retrieval.resolve(citation)
            }
            let citations = mentions + carried.filter { !mentioned.contains($0.id) }
            let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            entry.title = trimmedTitle.isEmpty ? "Untitled" : title
            entry.body = finalBody
            entry.kind = kind
            entry.eventAt = eventAt
            entry.citations = citations
            entry.agentIdentity = hasAgentAttribution ? (agentIdentity.isEmpty ? "Unspecified external agent (manual save)" : agentIdentity) : nil
            entry.inputContextManifest = hasAgentAttribution && reviewedInputContext ? inputContext : nil
            entry.aiAssists = aiAssists.isEmpty ? nil : Array(aiAssists.suffix(64))
            if base != nil { entry.version += 1; entry.revisionID = UUID(); entry.recordedAt = Date(); entry.content = nil }
            let expected = base
            let saved = entry
            try repository.update { state in
                if let index = state.activities.firstIndex(where: { $0.id == saved.id }) {
                    guard let expected, state.activities[index].version == expected.version,
                          state.activities[index].revisionID == expected.revisionID else {
                        throw DesktopUIError.message("This note changed while it was open.")
                    }
                    state.activities[index] = saved
                } else {
                    guard expected == nil else { throw DesktopUIError.message("The original note is unavailable.") }
                    state.activities.append(saved)
                }
            }
            model.adoptRepositoryState()
            guard let committed = model.state.activities.first(where: { $0.id == saved.id }) else { return .failed("The note wasn't saved.") }
            reload(from: committed)
            aiAssists = []
            return .saved(committed.id)
        } catch {
            if let base, let current = model.repository?.state.activities.first(where: { $0.id == base.id }),
               current.revisionID != base.revisionID {
                conflict = true
                return .conflict
            }
            return .failed(error.localizedDescription)
        }
    }
}

/// The notes open in a library: one current note per class, drafts and autosave.
@MainActor
final class NoteSessions: ObservableObject {
    weak var model: WorkspaceModel?
    /// The open note for each class.
    @Published private(set) var current: [UUID: NoteDocument] = [:]
    /// Recovered drafts not opened yet, by class.
    @Published private(set) var recovered: [UUID: [NoteDocument]] = [:]
    /// Seconds without edits before an automatic save (30 in the app; tests shorten it).
    var idleInterval: TimeInterval = 30
    private var draftWrites: [UUID: DispatchWorkItem] = [:]
    private var idleTimer: Timer?
    private(set) var store: NoteDraftStore?

    init(model: WorkspaceModel) {
        self.model = model
    }

    /// The library changed (or opened): forget open notes and recover drafts written there.
    func libraryOpened(root: URL) -> Int {
        current = [:]; recovered = [:]
        store = NoteDraftStore(libraryRoot: root)
        guard let store, let model else { return 0 }
        var count = 0
        for draft in store.all() where model.state.classes.contains(where: { $0.id == draft.classID }) {
            let base = draft.noteID.flatMap { id in model.state.activities.first { $0.id == id } }
            let document = NoteDocument(draft: draft, base: base)
            document.sessions = self
            guard document.isDirty || document.conflict else { store.remove(draft.draftID); continue }
            recovered[draft.classID, default: []].append(document)
            count += 1
        }
        return count
    }

    /// The note shown for a class: the open one, a recovered draft, or the most recently edited note.
    func document(for classID: UUID) -> NoteDocument? {
        if let open = current[classID] { return open }
        if let draft = recovered[classID]?.first {
            recovered[classID]?.removeFirst()
            current[classID] = draft
            return draft
        }
        return nil
    }

    func recoveredDrafts(for classID: UUID) -> [NoteDocument] { recovered[classID] ?? [] }

    /// Opens a saved note, committing the one being left.
    @discardableResult
    func open(_ entry: ActivityEntry) -> NoteDocument {
        if let open = current[entry.classID], open.noteID == entry.id { return open }
        leave(classID: entry.classID)
        if let index = recovered[entry.classID]?.firstIndex(where: { $0.noteID == entry.id }), let draft = recovered[entry.classID]?.remove(at: index) {
            current[entry.classID] = draft
            return draft
        }
        let document = NoteDocument(entry: entry)
        document.sessions = self
        current[entry.classID] = document
        return document
    }

    /// Closes the class's open note without saving (after it has been left, trashed or moved).
    func close(classID: UUID) { current[classID] = nil }

    /// Opens a recovered draft.
    func open(draft: NoteDocument) {
        leave(classID: draft.classID)
        recovered[draft.classID]?.removeAll { $0.id == draft.id }
        current[draft.classID] = draft
    }

    /// New Note: an untitled note with the title focused.
    @discardableResult
    func newNote(classID: UUID) -> NoteDocument {
        leave(classID: classID)
        let document = NoteDocument(classID: classID)
        document.sessions = self
        document.focusTitle = UUID()
        current[classID] = document
        return document
    }

    /// Leaving a note (another note, page or class): commit it.
    func leave(classID: UUID) {
        guard let document = current[classID] else { return }
        commit(document)
        if document.noteID == nil && !document.isDirty { current[classID] = nil }
    }

    @discardableResult
    func commit(_ document: NoteDocument) -> NoteCommitResult {
        guard let model else { return .failed("The library is closed.") }
        flushDraft(document)
        let result = document.commit(in: model)
        switch result {
        case .saved, .unchanged:
            if !document.isDirty { store?.remove(document.id) }
        case .conflict, .failed:
            break
        }
        if case .failed(let message) = result { model.errorMessage = message }
        return result
    }

    /// Commits every open note (⌘Q, window close, library change).
    func commitAll() {
        for document in Array(current.values) { commit(document) }
    }

    // MARK: Drafts and idle saves

    func documentEdited(_ document: NoteDocument) {
        draftWrites[document.id]?.cancel()
        let work = DispatchWorkItem { [weak self, weak document] in
            MainActor.assumeIsolated { if let document { self?.flushDraft(document) } }
        }
        draftWrites[document.id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
        scheduleIdleSave()
    }

    /// Writes the draft now (crash safety), or removes it when nothing is unsaved.
    func flushDraft(_ document: NoteDocument) {
        draftWrites[document.id]?.cancel()
        draftWrites[document.id] = nil
        guard let store else { return }
        if document.isDirty || document.conflict { try? store.write(document.draft) } else { store.remove(document.id) }
    }

    private func scheduleIdleSave() {
        idleTimer?.invalidate()
        let timer = Timer(timeInterval: idleInterval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveIdleNotes() }
        }
        RunLoop.main.add(timer, forMode: .common)
        idleTimer = timer
    }

    /// Saves notes that have had no edits for the idle interval.
    func saveIdleNotes(now: Date = Date()) {
        for document in current.values where document.isDirty && !document.conflict && now.timeIntervalSince(document.lastEdit) >= idleInterval - 0.05 {
            commit(document)
        }
    }

    // MARK: Conflicts

    /// Keep Mine: save the open text as a new note; the changed original stays as it is.
    func keepMineAsNewNote(_ document: NoteDocument) {
        store?.remove(document.id)
        document.detachAsNewNote()
        commit(document)
    }

    /// Reload Theirs: discard the open text and show the saved note.
    func reloadTheirs(_ document: NoteDocument) {
        guard let model, let noteID = document.noteID ?? document.base?.id,
              let current = model.state.activities.first(where: { $0.id == noteID }) else { return }
        store?.remove(document.id)
        document.reload(from: current)
    }
}
