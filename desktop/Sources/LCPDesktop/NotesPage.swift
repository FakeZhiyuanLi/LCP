import AppKit
import SwiftUI
import LCPContextCore
import LCPContextServices

// Build 128: the Notes tab as a full page — a note list on the left and the open note on the right.

enum NoteKinds {
    static let all: [(id: String, title: String)] = [("note", "Student Note"), ("study_log", "Study Session"), ("class_activity", "Class Activity"),
                                                     ("question", "Question"), ("agent_artifact", "Selected Agent Answer")]
    /// Kinds LCP saves itself; shown in the Type menu only for notes that already have them.
    static let saved: [(id: String, title: String)] = [("agent_plan", "Saved Plan"), ("bookmark", "Lecture Bookmark")]
    static func choices(for kind: String) -> [(id: String, title: String)] {
        all + saved.filter { $0.id == kind } + (all.contains { $0.id == kind } || saved.contains { $0.id == kind } ? [] : [(kind, title(kind))])
    }
    static func title(_ kind: String) -> String { (all + saved).first { $0.id == kind }?.title ?? kind.replacingOccurrences(of: "_", with: " ").capitalized }
}

/// The sources this class's notes can cite with @: materials, lecture transcripts and Canvas
/// coursework, each pinned to its current revision, and matching passages (pages, transcript moments).
@MainActor
enum NoteSourceCatalog {
    static func items(in model: WorkspaceModel, classID: UUID, query: String, limit: Int = 30) -> [NoteSourceItem] {
        let state = model.state
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        func matches(_ text: String) -> Bool { q.isEmpty || text.lowercased().contains(q) }
        var items: [NoteSourceItem] = []
        let revisions = Dictionary(uniqueKeysWithValues: state.materialRevisions.map { ($0.id, $0) })
        for material in state.materials where material.classID == classID && matches(material.title) {
            guard let revision = material.currentRevisionID.flatMap({ revisions[$0] }) else { continue }
            let citation = SourceCitation(classID: classID, sourceKind: "material", sourceID: material.id, revisionID: revision.id,
                                          payloadSHA256: revision.text?.sha256 ?? revision.original.sha256, label: material.title)
            items.append(NoteSourceItem(id: "m-\(material.id)", title: material.title, subtitle: "Material · revision \(revision.sequence)",
                                        symbol: material.kind == MaterialService.webLinkKind ? "link" : "doc.text", citation: citation))
        }
        for recording in state.recordings where recording.classID == classID && !recording.retired && !recording.isRemovedByUser {
            guard let revisionID = recording.currentTranscriptRevisionID,
                  let transcript = state.transcriptRevisions.first(where: { $0.id == revisionID }) else { continue }
            let name = (recording.filename as NSString).deletingPathExtension
            guard matches(name) else { continue }
            let citation = SourceCitation(classID: classID, sourceKind: "transcript", sourceID: recording.id, revisionID: transcript.id,
                                          payloadSHA256: transcript.content.sha256, label: name)
            items.append(NoteSourceItem(id: "t-\(recording.id)", title: name, subtitle: "Lecture transcript", symbol: "waveform", citation: citation))
        }
        // Build 131: "@" on a recording embeds it by reference (a player card), with or without a transcript.
        for recording in state.recordings where recording.classID == classID && !recording.retired && !recording.isRemovedByUser {
            let title = NoteMediaLibrary.title(recording)
            guard matches(title) || matches((recording.filename as NSString).deletingPathExtension) else { continue }
            let reference = SourceCitation(classID: classID, sourceKind: "recording", sourceID: recording.id, revisionID: recording.id,
                                           payloadSHA256: recording.sha256, label: title)
            items.append(NoteSourceItem(id: "l-\(recording.id)", title: title, subtitle: "Embed this lecture's player", symbol: "play.rectangle",
                                        citation: reference, lectureID: recording.id))
        }
        for item in state.coursework where item.classID == classID && matches(item.title) {
            guard var citation = item.sourceCitation, citation.classID == classID else { continue }
            let label = "\(item.title) · Canvas \(item.kind)"
            citation.label = label
            items.append(NoteSourceItem(id: "c-\(item.id)", title: item.title, subtitle: "Canvas \(item.kind)", symbol: "checklist", citation: citation))
        }
        // Passages with an exact locator: a page of a handout, a moment in a lecture.
        if q.count >= 2, let repository = model.repository,
           let page = try? RetrievalService(repository: repository).search(ContextQuery(classIDs: [classID], text: query, limit: 8)) {
            for result in page.results where result.citation.classID == classID && result.citation.locator != .whole {
                var citation = result.citation
                if citation.label.isEmpty { citation.label = result.title }
                let excerpt = result.excerpt.replacingOccurrences(of: "\n", with: " ")
                items.append(NoteSourceItem(id: "p-\(result.citation.id)", title: citation.label, subtitle: String(excerpt.prefix(80)),
                                            symbol: result.sourceKind == "transcript" ? "quote.bubble" : "text.quote", citation: citation))
            }
        }
        return Array(items.prefix(limit))
    }

    /// A citation pasted or typed into a note: it must be this class's and resolve to its exact revision.
    static func validate(_ citation: SourceCitation, classID: UUID, in model: WorkspaceModel) throws {
        guard citation.classID == classID else { throw DesktopUIError.message("That source belongs to another class. Notes cite sources from their own class.") }
        guard let repository = model.repository else { throw DesktopUIError.message("Open the local library before citing sources.") }
        _ = try RetrievalService(repository: repository).resolve(citation)
    }
}

struct NotesPage: View {
    @ObservedObject var model: WorkspaceModel
    let classID: UUID
    @ObservedObject var sessions: NoteSessions
    @State private var search = ""

    init(model: WorkspaceModel, classID: UUID) {
        self.model = model
        self.classID = classID
        self.sessions = model.notes
    }

    @State private var showsTrash = false

    private var entries: [ActivityEntry] {
        model.notesInClass(classID)
            .filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) || $0.body.localizedCaseInsensitiveContains(search) }
            .sorted { $0.recordedAt == $1.recordedAt ? $0.id.uuidString < $1.id.uuidString : $0.recordedAt > $1.recordedAt }
    }

    var body: some View {
        let open = sessions.current[classID]
        HStack(spacing: 0) {
            list(open: open)
                .frame(width: 250)
            Divider()
            Group {
                if let open {
                    NotePageView(model: model, document: open).id(open.id)
                } else {
                    ContentUnavailableView {
                        Label(entries.isEmpty ? "No Notes Yet" : "No Note Open", systemImage: "note.text")
                    } description: {
                        Text("Write down a lecture topic, study session, open question, or saved agent answer. Sources and authorship stay visible.")
                    } actions: {
                        Button("New Note") { sessions.newNote(classID: classID) }.keyboardShortcut("j", modifiers: .command)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(WorkspacePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(WorkspacePalette.line).allowsHitTesting(false) }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onAppear {
            if model.previewShowsNoteTrash { model.previewShowsNoteTrash = false; showsTrash = true }
            consumeNewNoteRequest()
            if sessions.current[classID] == nil, let recovered = sessions.document(for: classID) { _ = recovered }
            else if sessions.current[classID] == nil, let first = entries.first { sessions.open(first) }
        }
        .onChange(of: model.presentedEditor) { _, _ in consumeNewNoteRequest() }
        .onDisappear { sessions.leave(classID: classID) }
    }

    /// ⌘J and the class menu's New Note ask for a new note (`.newActivity`); the page answers it.
    private func consumeNewNoteRequest() {
        guard model.presentedEditor == .newActivity else { return }
        model.presentedEditor = nil
        sessions.newNote(classID: classID)
    }

    private func list(open: NoteDocument?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("Search notes", text: $search).textFieldStyle(.roundedBorder)
                Button { sessions.newNote(classID: classID) } label: { Image(systemName: "square.and.pencil") }
                    .buttonStyle(.borderless).help("New Note (⌘J)").accessibilityLabel("New Note")
            }
            .padding([.horizontal, .top], 10)
            if showsTrash { trashList } else {
            List {
                let drafts = sessions.recoveredDrafts(for: classID)
                if let open, open.noteID == nil {
                    row(title: open.title.isEmpty ? "Untitled" : open.title, kind: open.kind, date: open.lastEdit == .distantPast ? Date() : open.lastEdit,
                        detail: "Not saved yet", selected: true) {}
                }
                ForEach(drafts) { draft in
                    row(title: draft.title.isEmpty ? "Untitled" : draft.title, kind: draft.kind, date: Date(), detail: "Recovered draft", selected: false) {
                        sessions.open(draft: draft)
                    }
                }
                ForEach(entries) { entry in
                    let isOpen = open?.noteID == entry.id
                    row(title: isOpen ? (open!.title.isEmpty ? "Untitled" : open!.title) : entry.title, kind: entry.kind,
                        date: isOpen && open!.isDirty ? open!.lastEdit : entry.recordedAt,
                        detail: isOpen && open!.isDirty ? "Edited" : nil, selected: isOpen) {
                        sessions.open(entry)
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .accessibilityLabel("Notes in this class")
            }
            let trashCount = model.trashedNotes(in: classID).count
            Button { showsTrash.toggle() } label: {
                Label(showsTrash ? "Back to Notes" : "Trash (\(trashCount))", systemImage: showsTrash ? "chevron.left" : "trash")
                    .font(.callout).frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.borderless).padding(.horizontal, 12).padding(.bottom, 10)
            .disabled(!showsTrash && trashCount == 0)
            .accessibilityLabel(showsTrash ? "Back to notes" : "Trash, \(trashCount) notes")
        }
    }

    /// Trash: soft-deleted notes, each with Restore. Nothing is deleted permanently.
    private var trashList: some View {
        List {
            Text("Notes in Trash keep their history, so citations to them still work. Restore puts a note back.")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(model.trashedNotes(in: classID)) { entry in
                let shown = NotePageText.listTitle(entry.title)
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(shown.text).font(.callout.weight(.semibold)).foregroundStyle(shown.placeholder ? .tertiary : .primary).lineLimit(2)
                        Text(entry.recordedAt, format: .dateTime.month(.abbreviated).day().hour().minute()).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Restore") { model.restoreNote(entry.id); sessions.open(model.state.activities.first { $0.id == entry.id } ?? entry) }
                        .accessibilityLabel("Restore \(shown.text)")
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .accessibilityLabel("Trash")
    }

    private func row(title: String, kind: String, date: Date, detail: String?, selected: Bool, open: @escaping () -> Void) -> some View {
        let shown = NotePageText.listTitle(title)
        let icon = NotePageText.split(title).icon
        return Button(action: open) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    if let icon { Text(icon) }
                    // An untitled note shows a grey placeholder, not a title.
                    Text(shown.text).font(.callout.weight(.semibold)).lineLimit(2).foregroundStyle(shown.placeholder ? .tertiary : .primary)
                }
                HStack(spacing: 4) {
                    Text(NoteKinds.title(kind))
                    Text("·")
                    Text(date, format: .dateTime.month(.abbreviated).day().hour().minute())
                    if let detail { Text("·"); Text(detail).foregroundStyle(WorkspacePalette.accent) }
                }
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4).padding(.horizontal, 6)
            .background(selected ? WorkspacePalette.tintSurface : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// One note as a page: title, properties, the body editor, and its sources.
struct NotePageView: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var document: NoteDocument
    @FocusState private var titleFocused: Bool
    @State private var bodyFocus: UUID?
    @State private var transcriptReview: TranscriptCitationReview?
    @State private var inputCitationText = ""
    @State private var historyRevision: ActivityRevision?
    @State private var notice: String?
    @State private var showsHistory = false

    private var revisions: [ActivityRevision] {
        guard let id = document.noteID else { return [] }
        return model.state.activityRevisions.filter { $0.activityID == id }.sorted { $0.version > $1.version }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                pageIcon
                TextField("Untitled", text: Binding(get: { NotePageText.split(document.title).text },
                                                    set: { document.title = NotePageText.join(icon: NotePageText.split(document.title).icon, text: $0) }), axis: .vertical)
                    .font(.system(size: 28, weight: .bold))
                    .textFieldStyle(.plain)
                    .focused($titleFocused)
                    .onSubmit { bodyFocus = UUID() }
                    .accessibilityLabel("Note title")
                Spacer(minLength: 8)
                status
                toolbar
            }
            properties
            if let notice {
                Label(notice, systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
                    .task(id: notice) { try? await Task.sleep(for: .seconds(6)); self.notice = nil }
            }
            NoteEditorView(text: $document.body, media: model.noteMedia(for: document.classID), ai: model.noteAI(for: document), focusToken: bodyFocus, scrollTarget: document.scrollTarget,
                           noteTargets: { model.notesInClass(document.classID).filter { $0.id != document.noteID }.map { ($0.id, NotePageText.listTitle($0.title).text) } },
                           moveBlockToNote: { markdown, id in moveBlock(markdown, to: id) },
                           dateItems: { dateItems },
                           onSave: { save() },
                           openCitation: { model.presentedCitation = $0 },
                           notice: { notice = $0 },
                           sources: { NoteSourceCatalog.items(in: model, classID: document.classID, query: $0) },
                           validateCitation: { try NoteSourceCatalog.validate($0, classID: document.classID, in: model) })
                .frame(minHeight: 240, maxHeight: .infinity)
                .overlay(alignment: .topTrailing) { NoteOutlineView(entries: NoteTOCEntry.entries(in: document.body)) { document.scrollTarget = $0 } }
            sources
        }
        .padding(.horizontal, 22).padding(.vertical, 16)
        .onAppear {
            if document.focusTitle != nil { titleFocused = true; document.focusTitle = nil }
            if model.previewShowsNoteHistory { model.previewShowsNoteHistory = false; DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { showsHistory = true } }
        }
        .onChange(of: document.focusTitle) { _, token in if token != nil { titleFocused = true; document.focusTitle = nil } }
        .sheet(item: $transcriptReview) { review in
            TranscriptCitationCorrectionView(review: review) { replacement in
                document.replacements[review.citationIndex] = replacement
                transcriptReview = nil
            }
        }
        .sheet(item: $historyRevision) { revision in NoteRevisionView(model: model, revision: revision, kind: document.kind) }
        .alert("This note changed somewhere else", isPresented: Binding(get: { document.conflict }, set: { _ in })) {
            Button("Keep Mine as a New Note") { model.notes.keepMineAsNewNote(document) }
            Button("Reload Theirs", role: .destructive) { model.notes.reloadTheirs(document) }
        } message: {
            Text("A newer revision of this note was saved (for example an accepted agent proposal) while you were editing. Nothing was overwritten.")
        }
    }

    private func save() {
        if case .saved = model.notes.commit(document) { notice = "Saved revision \(document.base?.version ?? 1)." }
    }

    private var status: some View {
        Group {
            if document.conflict { Label("Conflict", systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            else if document.isDirty { Text(document.noteID == nil ? "Not saved yet" : "Edited") }
            else if let base = document.base { Text("Revision \(base.version)") }
        }
        .font(.caption).foregroundStyle(.secondary)
        .accessibilityLabel(document.isDirty ? "Unsaved changes; saved when you leave the note, after 30 seconds idle, or with Command-S" : "Saved")
    }

    private var toolbar: some View {
        HStack(spacing: 6) {
            Button { showsHistory.toggle() } label: { Label("History", systemImage: "clock.arrow.circlepath") }
                .buttonStyle(.borderless)
                .accessibilityLabel("History: \(revisions.count) revisions")
                .popover(isPresented: $showsHistory, arrowEdge: .bottom) { history }
            pageMenu
            Button { save() } label: { Label("Save", systemImage: "square.and.arrow.down") }
                .buttonStyle(.borderless).labelStyle(.iconOnly).help("Save now (⌘S)").disabled(!document.isDirty)
        }
    }

    /// The page icon (an emoji at the start of the title), or a faint "Add icon".
    private var pageIcon: some View {
        let icon = NotePageText.split(document.title).icon
        return Menu {
            ForEach(["📝", "📘", "🧪", "📐", "🧮", "💡", "⭐️", "📅", "🎯", "🧠", "🔬", "🎨"], id: \.self) { emoji in
                Button(emoji) { document.title = NotePageText.join(icon: emoji, text: NotePageText.split(document.title).text) }
            }
            Divider()
            Button("More Emoji…") { NSApp.orderFrontCharacterPalette(nil) }
            if icon != nil { Button("Remove Icon") { document.title = NotePageText.split(document.title).text } }
        } label: {
            if let icon { Text(icon).font(.system(size: 28)) } else { Image(systemName: "face.smiling").font(.title3).foregroundStyle(.tertiary) }
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .help(icon == nil ? "Add icon" : "Change icon")
        .accessibilityLabel(icon.map { "Page icon \($0)" } ?? "Add page icon")
    }

    /// Word and character counts, History, Duplicate, Move, Trash and Export.
    private var pageMenu: some View {
        let counts = NotePageText.counts(document.body)
        let otherClasses = model.activeClasses.filter { $0.id != document.classID }
        return Menu {
            Text("\(counts.words) words · \(counts.characters) characters")
            Divider()
            Button("History…") { showsHistory = true }.disabled(revisions.isEmpty)
            Button("Duplicate") { if let id = commitAndID(), let copy = model.duplicateNote(id), let entry = model.state.activities.first(where: { $0.id == copy }) { model.notes.open(entry) } }
                .disabled(document.noteID == nil && !document.isDirty)
            Menu("Move to Another Class") {
                ForEach(otherClasses) { course in
                    Button(course.displayLabel) {
                        guard let id = commitAndID() else { return }
                        do {
                            let moved = try model.moveNote(id, to: course.id)
                            notice = "Moved to \(course.displayLabel)."
                            _ = moved
                        } catch { model.errorMessage = error.localizedDescription }
                    }
                }
            }
            .disabled(otherClasses.isEmpty)
            Divider()
            Button("Export as PDF…") { model.exportNotePDF(document) }
            Divider()
            Button("Move to Trash") { if let id = commitAndID() { model.trashNote(id) } }.disabled(document.noteID == nil && !document.isDirty)
        } label: { Label("Page", systemImage: "ellipsis.circle") }
            .menuStyle(.borderlessButton).labelStyle(.iconOnly).fixedSize()
            .help("Page: counts, history, duplicate, move, trash and export")
            .accessibilityLabel("Page menu")
    }

    /// Saves the open note (if needed) and returns its id.
    private func commitAndID() -> UUID? {
        if document.isDirty { _ = model.notes.commit(document) }
        return document.noteID
    }

    /// "Move to another note": appends the block to that note as a new revision.
    private func moveBlock(_ markdown: String, to id: UUID) -> Bool {
        guard let entry = model.state.activities.first(where: { $0.id == id }) else { return false }
        let target = NoteDocument(entry: entry)
        target.body += (entry.body.isEmpty || entry.body.hasSuffix("\n\n") ? "" : entry.body.hasSuffix("\n") ? "\n" : "\n\n") + markdown
        guard case .saved = target.commit(in: model) else { model.errorMessage = "The block couldn't be added to that note."; return false }
        notice = "Moved the block to “\(NotePageText.listTitle(entry.title).text)”."
        return true
    }

    /// "/" Date: today, tomorrow, next week, then the class's coursework with due dates.
    private var dateItems: [NoteDateItem] {
        var items = NoteDateItem.defaults()
        for item in model.state.coursework where item.classID == document.classID {
            let due: Date
            switch item.due {
            case .timed(let instant, _): due = instant
            case .dateOnly(let day): guard let date = Calendar.current.date(from: DateComponents(year: day.year, month: day.month, day: day.day)) else { continue }; due = date
            case nil: continue
            }
            let label = "\(item.title) · due \(NoteDateItem.formatted(due))"
            let markdown = item.sourceCitation.map { NoteCitations.link(for: $0, label: label) } ?? label
            items.append(NoteDateItem(id: "c-\(item.id)", title: item.title, detail: "Due " + NoteDateItem.formatted(due), symbol: "checklist", markdown: markdown))
        }
        return items
    }

    /// The note's saved revisions, newest first; each opens read-only.
    private var history: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("History").font(.headline)
            if revisions.isEmpty {
                Text("No saved revisions yet. Saving creates the first.").font(.callout).foregroundStyle(.secondary)
            } else {
                List(revisions) { revision in
                    Button { showsHistory = false; historyRevision = revision } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Revision \(revision.version)\(revision.id == document.base?.revisionID ? " · current" : "")").font(.callout.weight(.semibold))
                            Text("\(revision.recordedAt.formatted(date: .abbreviated, time: .shortened)) · \(revision.title)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            if let assists = revision.aiAssists, !assists.isEmpty {
                                Label("Includes AI-written text", systemImage: "sparkles").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Revision \(revision.version), \(revision.recordedAt.formatted(date: .abbreviated, time: .shortened)); opens read-only")
                }
                .listStyle(.plain)
                .frame(height: min(260, CGFloat(revisions.count) * 46 + 8))
            }
        }
        .padding(12)
        .frame(width: 300)
    }

    private var properties: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                Picker("Type", selection: $document.kind) { ForEach(NoteKinds.choices(for: document.kind), id: \.id) { Text($0.title).tag($0.id) } }
                    .fixedSize()
                DatePicker("Happened", selection: $document.eventAt).fixedSize()
                Spacer()
            }
            .font(.callout)
            if document.hasAgentAttribution {
                TextField("Agent Identity", text: $document.agentIdentity).textFieldStyle(.roundedBorder).frame(maxWidth: 360)
                DisclosureGroup("Agent Input Context") {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("I reviewed which LCP sources were supplied", isOn: $document.reviewedInputContext)
                        if document.reviewedInputContext {
                            Text("Record the actual source inputs separately from citations in the answer. An empty list records your review that no LCP sources were supplied.").font(.caption).foregroundStyle(.secondary)
                            HStack {
                                TextField("Paste an input source's lcp:// citation", text: $inputCitationText).textFieldStyle(.roundedBorder)
                                Button("Add Input", action: addInput).disabled(inputCitationText.isEmpty || document.inputContext.count >= 128)
                            }
                            ForEach(document.inputContext) { citation in
                                HStack {
                                    Text(citation.label.isEmpty ? "Exact \(citation.sourceKind) source" : citation.label).font(.caption).lineLimit(2)
                                    Spacer()
                                    Button("Remove") { document.inputContext.removeAll { $0.id == citation.id } }.font(.caption)
                                }
                            }
                        } else {
                            Text("Input context is unknown. Answer citations do not prove which sources the agent received.").font(.caption).foregroundStyle(.secondary)
                        }
                    }.padding(.top, 4)
                }
                .font(.callout)
            }
        }
    }

    private func addInput() {
        do {
            guard let url = URL(string: inputCitationText) else { throw DesktopUIError.message("Enter a valid LCP citation URL.") }
            let citation = try CitationLink.decode(url)
            try NoteSourceCatalog.validate(citation, classID: document.classID, in: model)
            if !document.inputContext.contains(citation) { document.inputContext.append(citation) }
            inputCitationText = ""
        } catch { model.errorMessage = error.localizedDescription }
    }

    @ViewBuilder private var sources: some View {
        let citations = document.mentionedCitations
        let attached = document.attached
        let reviews = transcriptRows
        if !citations.isEmpty || !attached.isEmpty || !reviews.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Sources").font(.headline).accessibilityAddTraits(.isHeader)
                if !citations.isEmpty {
                    FlowCitationLinks(citations: citations, open: { model.presentedCitation = $0 })
                }
                if !attached.isEmpty {
                    Text("Attached sources (saved with this note before mentions; kept in each revision until removed)")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(attached) { citation in
                        HStack(spacing: 8) {
                            Button { model.presentedCitation = citation } label: {
                                Label(citation.label.isEmpty ? "Exact \(citation.sourceKind) source" : citation.label, systemImage: "paperclip")
                                    .lineLimit(1)
                            }
                            .buttonStyle(.link)
                            Spacer(minLength: 4)
                            Button("Remove") { document.removeAttached(citation.id) }
                                .font(.caption)
                                .accessibilityLabel("Remove attached source \(citation.label)")
                        }
                    }
                }
                ForEach(reviews, id: \.index) { item in
                    HStack {
                        if let replacement = document.replacements[item.index] {
                            Text("On save, \(item.citation.label) will cite \(replacement.citation.label).").font(.callout)
                            Button("Undo Replacement") { document.replacements[item.index] = nil }
                        } else {
                            Text("A newer transcript is available for \(item.citation.label).").font(.callout)
                            Button("Review Replacement…") {
                                guard let repository = model.repository, let base = document.base else { return }
                                do { transcriptReview = try RetrievalService(repository: repository).reviewTranscriptCitation(in: base, at: item.index) }
                                catch { model.errorMessage = error.localizedDescription }
                            }
                            .accessibilityLabel("Review replacement for \(item.citation.label)")
                        }
                    }
                }
                Text(document.noteID == nil ? "Saved when you leave the note, after 30 seconds without typing, or with ⌘S."
                     : "Each save creates a new immutable revision; earlier text and cited sources stay in History.")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    /// Saved transcript citations with a newer accepted transcript (today's replacement review).
    private var transcriptRows: [(index: Int, citation: SourceCitation)] {
        guard let base = document.base else { return [] }
        return base.citations.enumerated().compactMap { index, citation in
            guard citation.sourceKind == "transcript",
                  let recording = model.state.recordings.first(where: { $0.id == citation.sourceID }), recording.classID == base.classID,
                  !recording.retired, let currentID = recording.currentTranscriptRevisionID,
                  currentID != citation.revisionID || document.replacements[index] != nil else { return nil }
            return (index, citation)
        }
    }
}

/// A past revision, read-only.
struct NoteRevisionView: View {
    @ObservedObject var model: WorkspaceModel
    let revision: ActivityRevision
    let kind: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(revision.title).font(.title2.bold())
                    Text("Revision \(revision.version) · \(revision.recordedAt.formatted(date: .abbreviated, time: .shortened)) · read-only")
                        .font(.caption).foregroundStyle(.secondary)
                    if let assists = revision.aiAssists, !assists.isEmpty {
                        Label(NoteAIProvenance.summary(assists), systemImage: "sparkles").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).buttonStyle(.accentProminent)
            }
            ScrollView {
                NoteMarkdownView(source: revision.body, baseSize: 14, openCitation: { model.presentedCitation = $0 })
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !revision.citations.isEmpty {
                    Text("Sources cited in revision \(revision.version)").font(.caption.bold()).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                    FlowCitationLinks(citations: revision.citations, open: { model.presentedCitation = $0 })
                }
                if revision.agentIdentity != nil || kind == "agent_artifact" {
                    InputContextManifestView(manifest: revision.inputContextManifest, open: { model.presentedCitation = $0 })
                }
            }
        }
        .padding(20)
        .frame(minWidth: 560, minHeight: 460)
    }
}

/// A slim outline of the note's headings in the page margin, like Notion's (build 130).
struct NoteOutlineView: View {
    let entries: [NoteTOCEntry]
    let go: (Int) -> Void
    @State private var expanded = false

    var body: some View {
        if entries.count >= 2 {
            VStack(alignment: .trailing, spacing: 6) {
                ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                    Button { go(entry.location) } label: {
                        if expanded {
                            Text(entry.title).font(.caption).lineLimit(1).foregroundStyle(.secondary)
                                .padding(.leading, CGFloat(entry.level - 1) * 8)
                        } else {
                            Capsule().fill(Color.secondary.opacity(0.45)).frame(width: CGFloat(max(6, 18 - entry.level * 3)), height: 2.5)
                        }
                    }
                    .buttonStyle(.plain)
                    .help(entry.title)
                    .accessibilityLabel("Go to heading \(entry.title)")
                }
            }
            .padding(8)
            .frame(maxWidth: expanded ? 200 : 30, alignment: .trailing)
            .background(expanded ? AnyShapeStyle(.regularMaterial) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 8))
            .onHover { expanded = $0 }
            .padding(.top, 24).padding(.trailing, 14)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Outline")
        }
    }
}

/// Build 132: how a revision's AI insertions read in History.
enum NoteAIProvenance {
    static func summary(_ assists: [NoteAIAssist]) -> String {
        let actions = assists.map { NoteAIProvenance.title($0.action) }
        let unique = actions.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        let providers = assists.map(\.provider).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        return "Includes AI-written text (\(unique.joined(separator: ", "))) from \(providers.joined(separator: ", "))"
    }

    static func title(_ action: String) -> String {
        ["ask": "Ask AI", "explain": "Explain", "summarize": "Summarize", "improve-writing": "Improve writing", "proofread": "Proofread",
         "make-shorter": "Make shorter", "translate": "Translate", "convert-to-latex": "Convert to LaTeX", "flashcards": "Flashcards",
         "quiz": "Quiz", "lecture-notes": "Lecture notes"][action] ?? action
    }
}
