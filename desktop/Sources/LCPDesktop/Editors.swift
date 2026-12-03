import SwiftUI
import LCPContextCore
import LCPContextServices

struct EditorFrame<Content: View>: View {
    let title: String
    let canSave: Bool
    let saveLabel: String
    let height: CGFloat
    let width: CGFloat
    let save: () -> Void
    @ViewBuilder var content: Content
    @Environment(\.dismiss) private var dismiss
    init(title: String, canSave: Bool = true, saveLabel: String = "Save", height: CGFloat = 580, width: CGFloat = 620, save: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.title = title; self.canSave = canSave; self.saveLabel = saveLabel; self.height = height; self.width = width; self.save = save; self.content = content()
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack { Text(title).font(.title2.weight(.semibold)).foregroundStyle(WorkspacePalette.ink).accessibilityAddTraits(.isHeader); Spacer() }.padding(24)
            content.frame(maxWidth: .infinity, maxHeight: .infinity).padding(.horizontal, 24)
            Divider()
            HStack { Spacer(); Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction); Button(saveLabel, action: save).keyboardShortcut(.defaultAction).buttonStyle(.accentProminent).disabled(!canSave) }.padding(20)
        }
        .frame(width: width, height: height)
        .background(WorkspacePalette.canvas)
        .tint(WorkspacePalette.accent)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(.isModal)
    }
}

struct TermEditor: View {
    @ObservedObject var model: WorkspaceModel
    var existing: AcademicTerm? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var timeZoneID = "America/Los_Angeles"
    @State private var hasDates = false
    @State private var archived = false
    @State private var starts = Date.now
    @State private var ends = Date.now.addingTimeInterval(86400 * 90)
    var body: some View {
        EditorFrame(title: existing == nil ? "New Academic Term" : "Edit Academic Term", canSave: !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && TimeZone(identifier: timeZoneID) != nil && (!hasDates || ends >= starts), save: save) {
            Form {
                TextField("Term Name", text: $name, prompt: Text("Autumn 2026"))
                TextField("University Time Zone", text: $timeZoneID)
                Text("Use an IANA identifier such as America/Los_Angeles. Class dates keep the university's timezone while you travel.").font(.caption).foregroundStyle(.secondary)
                Toggle("Add Term Dates", isOn: $hasDates)
                if hasDates { DatePicker("Starts", selection: $starts, displayedComponents: .date); DatePicker("Ends", selection: $ends, displayedComponents: .date) }
                Toggle("Archived Term", isOn: $archived)
            }.formStyle(.grouped)
        }.onAppear {
            if let existing {
                name = existing.name; timeZoneID = existing.timeZoneID; archived = existing.archived
                if let start = existing.startDate, let end = existing.endDate { hasDates = true; starts = start.date; ends = end.date }
            }
        }
    }
    private func save() {
        let term = AcademicTerm(id: existing?.id ?? UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines), startDate: hasDates ? starts.localDate : nil, endDate: hasDates ? ends.localDate : nil, timeZoneID: timeZoneID, archived: archived)
        model.mutate { state in
            if let index = state.terms.firstIndex(where: { $0.id == term.id }) {
                guard state.terms[index] == existing else { throw DesktopUIError.message("This term changed while the editor was open. Reopen it before applying these changes.") }
                state.terms[index] = term
            } else { state.terms.append(term) }
        }
        if model.errorMessage == nil { dismiss() }
    }
}

struct ClassEditor: View {
    @ObservedObject var model: WorkspaceModel
    let existing: ClassEnrollment?
    @Environment(\.dismiss) private var dismiss
    @State private var termID: UUID?
    @State private var code = ""
    @State private var title = ""
    @State private var section = ""
    @State private var instructor = ""
    @State private var credits = ""
    @State private var sessionDetails = ""
    @State private var location = ""
    @State private var archived = false
    @State private var showsDetails = false
    /// The chosen colour; nil keeps the default for the term.
    @State private var color: String?

    init(model: WorkspaceModel, existing: ClassEnrollment?, editor: WorkspaceEditor = .newClass) {
        self.model = model
        self.existing = existing
        if let existing {
            _termID = State(initialValue: existing.termID)
        } else {
            _termID = State(initialValue: Self.initialTermID(for: editor, state: model.state))
            _showsDetails = State(initialValue: { if case .newClassInTerm = editor { return true }; return false }())
        }
    }

    /// A term header's New Class… uses that term; otherwise the latest open term.
    static func initialTermID(for editor: WorkspaceEditor, state: ContextState) -> UUID? {
        if case .newClassInTerm(let id) = editor, state.terms.contains(where: { $0.id == id }) { return id }
        return state.terms.last(where: { !$0.archived })?.id
    }

    private var name: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The colour this class gets when none is chosen: its default within the selected term.
    private var automaticColor: ClassColor {
        var draft = existing ?? ClassEnrollment(title: name.isEmpty ? "New class" : name)
        draft.termID = termID
        draft.color = nil
        var classes = model.state.classes.filter { $0.id != draft.id }
        let index = model.state.classes.firstIndex { $0.id == draft.id } ?? classes.count
        classes.insert(draft, at: min(index, classes.count))
        return ClassColor.assignments(for: classes)[draft.id] ?? .cobalt
    }
    private var creditText: String { credits.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var validCredits: Bool {
        if creditText.isEmpty { return true }
        guard let value = Double(creditText) else { return false }
        return value.isFinite && value >= 0
    }

    var body: some View {
        EditorFrame(title: existing == nil ? "Add a Class" : "Edit Class", canSave: !name.isEmpty && validCredits, height: showsDetails ? 680 : 380, width: 720, save: save) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(existing == nil
                         ? "Only the class name is required. You can add the rest whenever you are ready."
                         : "Keep the class details that help you find recordings, readings, and notes later.")
                        .font(.callout)
                        .foregroundStyle(WorkspacePalette.muted)
                        .fixedSize(horizontal: false, vertical: true)

                    ClassEditorCard(title: "Class identity", subtitle: "Only the name is required. The colour marks this class across LCP.") {
                        ClassEditorTextField("Class name", text: $title, prompt: "e.g. Fictional Logic", isRequired: true)
                        ClassColorPicker(selection: $color, automatic: automaticColor)
                    }

                    ClassEditorCard(title: "Optional details", subtitle: "Add a term, course information, or meeting details to make this class easier to recognize.") {
                        DisclosureGroup(isExpanded: $showsDetails) {
                            VStack(alignment: .leading, spacing: 14) {
                                if !model.state.terms.isEmpty {
                                    ClassEditorField("Term") {
                                        Picker("Term", selection: $termID) {
                                            Text("No term").tag(nil as UUID?)
                                            ForEach(model.state.terms) { Text($0.name).tag(Optional($0.id)) }
                                        }
                                        .labelsHidden()
                                        .pickerStyle(.menu)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }

                                HStack(alignment: .top, spacing: 14) {
                                    ClassEditorTextField("Course code", text: $code, prompt: "e.g. ICS 46")
                                    ClassEditorTextField("Section", text: $section, prompt: "e.g. A")
                                }

                                ClassEditorTextField("Instructor / office hours", text: $instructor, prompt: "Optional")
                                ClassEditorTextField("Meeting / session details", text: $sessionDetails, prompt: "e.g. Tue/Thu · 10:00 AM")
                                ClassEditorTextField("Location / online meeting", text: $location, prompt: "Optional")

                                ClassEditorTextField("Credits", text: $credits, prompt: "Optional")
                                if !validCredits {
                                    Label("Enter a nonnegative number or leave credits empty.", systemImage: "exclamationmark.triangle")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                }
                            }
                            .padding(.top, 12)
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(showsDetails ? "Hide optional details" : "Show optional details")
                                        .font(.headline)
                                    Text(showsDetails ? "Collapse these fields when you are finished" : "Term, course code, meeting details, and more")
                                        .font(.caption)
                                        .foregroundStyle(WorkspacePalette.muted)
                                }
                                Spacer()
                                if !showsDetails {
                                    Text("Optional")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(WorkspacePalette.accent)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 5)
                                        .background(WorkspacePalette.tintSurface, in: Capsule())
                                }
                            }
                        }
                        .tint(WorkspacePalette.accent)
                    }

                    if showsDetails {
                        ClassEditorCard(title: "Class status", subtitle: "Archived classes stay in your library and can be shown again from the sidebar.") {
                            Toggle(isOn: $archived) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Archived class").font(.headline)
                                    Text("Hide this class from the active class list")
                                        .font(.caption)
                                        .foregroundStyle(WorkspacePalette.muted)
                                }
                            }
                            .toggleStyle(.switch)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        }.onAppear {
            if let existing {
                code = existing.courseCode
                title = existing.title
                section = existing.section
                instructor = existing.instructor
                credits = existing.credits.map { String($0) } ?? ""
                archived = existing.archived
                sessionDetails = existing.sessionDetails ?? ""
                location = existing.location ?? ""
                color = existing.color.flatMap { ClassColor(rawValue: $0) != nil ? $0 : nil }
                showsDetails = true
            }
        }
    }

    private func save() {
        guard !name.isEmpty, validCredits else { return }
        var enrollment = existing ?? ClassEnrollment(termID: nil, courseCode: "", title: name)
        enrollment.termID = termID
        enrollment.courseCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        enrollment.title = name
        enrollment.section = section
        enrollment.instructor = instructor
        enrollment.credits = Double(creditText)
        enrollment.archived = archived
        enrollment.sessionDetails = sessionDetails.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : sessionDetails
        enrollment.location = location.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : location
        enrollment.color = color
        guard model.saveClass(enrollment, existing: existing) != nil else { return }
        model.selection = .classDetail(enrollment.id)
        dismiss()
    }
}

/// A row of class colour swatches. "Automatic" keeps the term's default (shown by its swatch).
struct ClassColorPicker: View {
    @Binding var selection: String?
    let automatic: ClassColor

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Colour").font(.subheadline.weight(.semibold))
            FlowLayout(spacing: 8, lineSpacing: 8) {
                swatch(nil, color: automatic, label: "Automatic (\(automatic.name))")
                ForEach(ClassColor.allCases, id: \.self) { colour in
                    swatch(colour.rawValue, color: colour, label: colour.name)
                }
            }
        }
    }

    private func swatch(_ value: String?, color: ClassColor, label: String) -> some View {
        let selected = selection == value
        return Button { selection = value } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(WorkspacePalette.classCover(color))
                    .frame(width: 22, height: 22)
                    .overlay {
                        if selected {
                            Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                        }
                    }
                if value == nil {
                    Text("Automatic").font(.callout).foregroundStyle(WorkspacePalette.ink)
                }
            }
            .padding(3)
            .padding(.trailing, value == nil ? 6 : 0)
            .overlay {
                Capsule().strokeBorder(selected ? WorkspacePalette.accent : .clear, lineWidth: 2)
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

private struct ClassEditorCard<Content: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let content: () -> Content

    init(title: String, subtitle: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.headline)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(WorkspacePalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            content()
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .workspacePanel()
    }
}

private struct ClassEditorField<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.callout.weight(.semibold))
                .foregroundStyle(WorkspacePalette.ink)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ClassEditorTextField: View {
    let title: String
    @Binding var text: String
    let prompt: String
    let isRequired: Bool

    init(_ title: String, text: Binding<String>, prompt: String, isRequired: Bool = false) {
        self.title = title
        self._text = text
        self.prompt = prompt
        self.isRequired = isRequired
    }

    var body: some View {
        ClassEditorField(title) {
            HStack(spacing: 6) {
                TextField("", text: $text, prompt: Text(prompt))
                    .textFieldStyle(.roundedBorder)
                if isRequired {
                    Text("Required")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(WorkspacePalette.accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(WorkspacePalette.tintSurface, in: Capsule())
                }
            }
        }
    }
}

struct ActivityEditor: View {
    @ObservedObject var model: WorkspaceModel
    let existing: ActivityEntry?
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var bodyText = ""
    @State private var kind = "note"
    @State private var eventAt = Date.now
    @State private var agentIdentity = ""
    @State private var citationText = ""
    @State private var citations: [SourceCitation] = []
    @State private var transcriptReview: TranscriptCitationReview?
    @State private var replacements: [Int: TranscriptCitationReplacement] = [:]
    @State private var inputCitationText = ""
    @State private var reviewedInputContext = false
    @State private var inputContextCitations: [SourceCitation] = []
    @State private var editingClassID: UUID?
    private var hasAgentAttribution: Bool { kind == "agent_artifact" || existing?.agentIdentity != nil }
    var body: some View {
        EditorFrame(title: existing == nil ? "New Note" : "Correct Note", canSave: !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, save: save) {
            ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                TextField("Title", text: $title).textFieldStyle(.roundedBorder)
                HStack {
                    Picker("Type", selection: $kind) { Text("Student Note").tag("note"); Text("Study Session").tag("study_log"); Text("Class Activity").tag("class_activity"); Text("Question").tag("question"); Text("Selected Agent Answer").tag("agent_artifact") }
                    DatePicker("Happened", selection: $eventAt)
                }
                if hasAgentAttribution { TextField("Agent Identity", text: $agentIdentity).textFieldStyle(.roundedBorder) }
                TextEditor(text: $bodyText).font(.body).border(.quaternary).accessibilityLabel("Entry text").frame(minHeight: 180)
                HStack {
                    TextField("Paste an lcp:// citation link", text: $citationText).textFieldStyle(.roundedBorder)
                    Button("Attach") {
                        model.perform {
                            guard let url = URL(string: citationText) else { throw DesktopUIError.message("Enter a valid LCP citation URL.") }
                            let citation = try CitationLink.decode(url)
                            guard citation.classID == editingClassID else { throw DesktopUIError.message("Attach a source from this class.") }
                            guard let repository = model.repository else { throw DesktopUIError.message("Open the local library before attaching a source.") }
                            _ = try RetrievalService(repository: repository).resolve(citation)
                            citations.append(citation); citationText = ""
                        }
                    }.disabled(citationText.isEmpty)
                }
                if !citations.isEmpty { Text("\(citations.count) exact source citation(s) will be retained with this entry.").font(.caption).foregroundStyle(.secondary) }
                if let existing {
                    ForEach(existing.citations.indices, id: \.self) { index in
                        let citation = existing.citations[index]
                        if let replacement = replacements[index] {
                            HStack {
                                Text("On save, \(citation.label) will cite \(replacement.citation.label).")
                                    .font(.callout)
                                Button("Undo Replacement") { replacements[index] = nil }
                            }
                        } else if let recording = model.state.recordings.first(where: { $0.id == citation.sourceID }),
                                  citation.sourceKind == "transcript", recording.classID == existing.classID,
                                  !recording.retired, let currentID = recording.currentTranscriptRevisionID, currentID != citation.revisionID {
                            HStack {
                                Text("A newer transcript is available for \(citation.label).").font(.callout)
                                Button("Review Replacement…") {
                                    guard let repo = model.repository else { return }
                                    model.perform {
                                        transcriptReview = try RetrievalService(repository: repo).reviewTranscriptCitation(in: existing, at: index)
                                    }
                                }
                                .accessibilityLabel("Review replacement for \(citation.label)")
                            }
                        }
                    }
                }
                if hasAgentAttribution {
                    GroupBox("Agent Input Context") {
                        VStack(alignment: .leading, spacing: 10) {
                            Toggle("I reviewed which LCP sources were supplied", isOn: $reviewedInputContext)
                            if reviewedInputContext {
                                Text("Record the actual source inputs separately from citations in the answer. An empty list records your review that no LCP sources were supplied.").font(.caption).foregroundStyle(.secondary)
                                HStack {
                                    TextField("Paste an input source's lcp:// citation", text: $inputCitationText).textFieldStyle(.roundedBorder)
                                    Button("Add Input", action: attachInputCitation).disabled(inputCitationText.isEmpty || inputContextCitations.count >= 128)
                                }
                                ForEach(inputContextCitations) { citation in
                                    HStack {
                                        Text(citation.label.isEmpty ? "Exact \(citation.sourceKind) source" : citation.label).font(.caption).lineLimit(2)
                                        Spacer()
                                        Button("Remove") { inputContextCitations.removeAll { $0.id == citation.id } }.font(.caption)
                                    }
                                }
                                Text("\(inputContextCitations.count) reviewed input source(s). Exact revisions are retained in backups.").font(.caption).foregroundStyle(.secondary)
                            } else {
                                Text("Input context is unknown. Answer citations do not prove which sources the agent received.").font(.caption).foregroundStyle(.secondary)
                            }
                        }.padding(6)
                    }
                }
                Text(existing == nil ? "Event time records when it happened. Recorded time is saved separately." : "Saving creates a new immutable revision; previous text and cited sources remain available.").font(.caption).foregroundStyle(.secondary)
            }.padding(.bottom, 16)
            }
        }.sheet(item: $transcriptReview) { review in
            TranscriptCitationCorrectionView(review: review) { replacement in
                replacements[review.citationIndex] = replacement
                transcriptReview = nil
            }
        }.onAppear {
            guard editingClassID == nil else { return }
            editingClassID = existing?.classID ?? model.selectedClassID
            if let existing { title = existing.title; bodyText = existing.body; kind = existing.kind; eventAt = existing.eventAt; agentIdentity = existing.agentIdentity ?? ""; citations = existing.citations; reviewedInputContext = existing.inputContextManifest != nil; inputContextCitations = existing.inputContextManifest ?? [] }
        }
    }
    private func attachInputCitation() {
        model.perform {
            guard let url = URL(string: inputCitationText) else { throw DesktopUIError.message("Enter a valid LCP citation URL.") }
            let citation = try CitationLink.decode(url)
            guard citation.classID == editingClassID else { throw DesktopUIError.message("Choose an input source from this class.") }
            guard let repository = model.repository else { throw DesktopUIError.message("Open the local library before recording input sources.") }
            _ = try RetrievalService(repository: repository).resolve(citation)
            if !inputContextCitations.contains(citation) { inputContextCitations.append(citation) }
            inputCitationText = ""
        }
    }
    private func save() {
        guard let classID = editingClassID else { return }
        var entry = existing ?? ActivityEntry(classID: classID, title: title)
        entry.title = title; entry.body = bodyText; entry.kind = kind; entry.eventAt = eventAt
        entry.agentIdentity = hasAgentAttribution ? (agentIdentity.isEmpty ? "Unspecified external agent (manual save)" : agentIdentity) : nil
        entry.citations = citations
        entry.inputContextManifest = hasAgentAttribution && reviewedInputContext ? inputContextCitations : nil
        if existing != nil { entry.version += 1; entry.revisionID = UUID(); entry.recordedAt = Date(); entry.content = nil }
        model.mutate { state in
            if let index = state.activities.firstIndex(where: { $0.id == entry.id }) {
                guard state.activities[index].version == existing?.version,
                      state.activities[index].revisionID == existing?.revisionID else { throw DesktopUIError.message("This entry changed while the editor was open. Review its current revision before saving a correction.") }
                for position in replacements.keys.sorted() {
                    try replacements[position]?.apply(to: &entry, in: state)
                }
                state.activities[index] = entry
            }
            else {
                guard existing == nil else { throw DesktopUIError.message("The original entry is unavailable. Reopen the class’s Notes.") }
                state.activities.append(entry)
            }
        }
        if model.errorMessage == nil { dismiss() }
    }
}

private struct TranscriptCitationCorrectionView: View {
    let review: TranscriptCitationReview
    let choose: (TranscriptCitationReplacement) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selection: Int?
    @State private var search = ""
    @State private var failure: String?

    private var matchingCues: [Int] {
        review.current.cues.indices.filter { index in
            let cue = review.current.cues[index]
            return search.isEmpty || cue.text.localizedCaseInsensitiveContains(search)
                || formatDuration(cue.start).contains(search)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose a Replacement Cue").font(.title2.bold())
            Text(review.recordingName).foregroundStyle(.secondary)
            TextField("Find words or a start time in the current transcript", text: $search)
                .textFieldStyle(.roundedBorder)
            List(matchingCues, id: \.self, selection: $selection) { index in
                let cue = review.current.cues[index]
                HStack(alignment: .top) {
                    Text(formatDuration(cue.start)).monospacedDigit()
                    Text(cue.text).lineLimit(2)
                }.tag(index)
            }
            .accessibilityLabel("Current transcript cues")
            HStack(alignment: .top, spacing: 18) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Saved passage").font(.headline)
                    ScrollView {
                        Text(review.original.text + (review.original.isTruncated ? "…" : ""))
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    Text("Selected replacement").font(.headline)
                    if let selection {
                        let cue = review.current.cues[selection]
                        Text("\(formatDuration(cue.start))–\(formatDuration(cue.end))").monospacedDigit()
                        ScrollView {
                            Text(cue.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else {
                        Text("Select a cue above.").foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 160)
            if let failure { Text(failure).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Use Selected Cue") {
                    guard let selection else { return }
                    do { choose(try review.choose(cueIndex: selection)) }
                    catch { failure = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).buttonStyle(.accentProminent).disabled(selection == nil)
            }
        }.padding(20).frame(minWidth: 640, minHeight: 460)
    }
}

struct CourseworkEditor: View {
    @ObservedObject var model: WorkspaceModel
    let existing: CourseworkItem?
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var kind = "assignment"
    @State private var deadlineMode = "none"
    @State private var due = Date.now
    @State private var zone = "America/Los_Angeles"
    @State private var status = "not_started"
    @State private var link = ""
    @State private var editingClassID: UUID?
    @State private var selectedMaterials: Set<UUID> = []
    @State private var readingSource: SourceCitation?
    @State private var feedback: String?
    var body: some View {
        EditorFrame(title: existing == nil ? "Add Coursework Context" : "Edit Coursework", canSave: !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (deadlineMode != "timed" || TimeZone(identifier: zone) != nil), save: save) {
            Form {
                TextField("Title", text: $title)
                Picker("Kind", selection: $kind) { Text("Assignment").tag("assignment"); Text("Reading").tag("reading"); Text("Quiz").tag("quiz"); Text("Project").tag("project"); Text("Exam").tag("exam") }
                Picker("Deadline", selection: $deadlineMode) { Text("Unknown / None").tag("none"); Text("Date Only").tag("date"); Text("Exact Time").tag("timed") }
                if deadlineMode == "date" { DatePicker("Due Date", selection: $due, displayedComponents: .date); Text("Date only. LCP will not invent an 11:59 p.m. deadline.").font(.caption).foregroundStyle(.secondary) }
                if deadlineMode == "timed" { DatePicker("Due", selection: $due).environment(\.timeZone, TimeZone(identifier: zone) ?? .current); TextField("Deadline Time Zone", text: $zone) }
                Picker("Progress", selection: $status) { Text("Not Started").tag("not_started"); Text("In Progress").tag("in_progress"); Text("Completed").tag("completed"); Text("Submitted").tag("submitted"); Text("Graded").tag("graded") }
                TextField("Submission Link", text: $link)
                if let source = existing?.sourceCitation {
                    Button("Read Reviewed Canvas Source") { readingSource = source }
                    Text("This is saved source evidence. Changes you make here are local; reimport Canvas and review its facts to update from the source.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Related class materials") {
                    Text("Attach saved Drive files, Gmail messages, Gradescope feedback, UCI references, or local readings. Each selection keeps its exact revision offline.")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(model.state.materials.filter { $0.classID == editingClassID && $0.id != existing?.sourceCitation?.sourceID }) { material in
                        Toggle(isOn: Binding(get: { selectedMaterials.contains(material.id) }, set: {
                            if $0 { selectedMaterials.insert(material.id) } else { selectedMaterials.remove(material.id) }
                        })) {
                            Text(material.title)
                            Text(material.kind).font(.caption).foregroundStyle(.secondary)
                        }.toggleStyle(.checkbox)
                    }
                }
                Text("Official deadline context is separate from a personal work plan. No grade calculation or reminders are scheduled.").font(.caption).foregroundStyle(.secondary)
                if let feedback { Text(feedback).foregroundStyle(.orange) }
            }.formStyle(.grouped)
        }.onAppear {
            editingClassID = existing?.classID ?? model.selectedClassID
            selectedMaterials = Set((existing?.relatedCitations ?? []).map(\.sourceID))
            if let existing { title = existing.title; kind = existing.kind; status = existing.status; link = existing.submissionURL ?? ""; switch existing.due { case .dateOnly(let day): deadlineMode = "date"; due = day.date; case .timed(let instant, let tz): deadlineMode = "timed"; due = instant; zone = tz; default: break } }
            else if let selected = model.selectedClass, let term = model.state.terms.first(where: { $0.id == selected.termID }) { zone = term.timeZoneID }
        }.sheet(item: $readingSource) { CitationReaderView(model: model, citation: $0) }
    }
    private func save() {
        guard let classID = editingClassID else { return }
        var item = existing ?? CourseworkItem(classID: classID, title: title)
        item.title = title; item.kind = kind; item.status = status; item.submissionURL = link.isEmpty ? nil : link
        item.due = deadlineMode == "date" ? .dateOnly(due.localDate) : (deadlineMode == "timed" ? .timed(instant: due, timeZoneID: zone) : nil)
        guard let repository = model.repository else { return }
        do {
            let service = CourseworkService(repository: repository)
            if !selectedMaterials.isEmpty || existing?.relatedCitations != nil {
                item.relatedCitations = try service.evidence(materialIDs: selectedMaterials, classID: classID,
                    preserving: existing?.relatedCitations ?? [])
            }
            _ = try service.save(item, expectedVersion: existing?.version)
            model.adoptRepositoryState()
            dismiss()
        } catch { feedback = error.localizedDescription }
    }
}

extension Date {
    var localDate: LocalDate { let c = Calendar.current.dateComponents([.year,.month,.day], from: self); return LocalDate(year: c.year ?? 2000, month: c.month ?? 1, day: c.day ?? 1) }
}
extension LocalDate {
    var date: Date { Calendar.current.date(from: DateComponents(year: year, month: month, day: day)) ?? .distantPast }
    var label: String { String(format: "%04d-%02d-%02d", year, month, day) }
}
extension AcademicDeadline {
    var label: String { switch self { case .dateOnly(let day): return "\(day.label) · date only"; case .timed(let date, let zone): let formatter = DateFormatter(); formatter.dateStyle = .medium; formatter.timeStyle = .short; formatter.timeZone = TimeZone(identifier: zone); return "\(formatter.string(from: date)) · \(zone)" } }
}
