import SwiftUI
import AppKit
import LCPContextCore
import LCPContextServices

struct ClassDriveFolderActions: View {
    @ObservedObject var model: WorkspaceModel
    let course: ClassEnrollment

    var body: some View {
        if let id = course.driveFolder?.folderID {
            if let url = ClassDriveFolderLine.folderURL(id) {
                Link(destination: url) { Label("Open Google Drive Folder", systemImage: "arrow.up.right.square") }
            }
        } else if course.driveFolder != nil {
            Button("Retry Folder Setup") { model.requestDriveFolder(for: course.id) }
            Button("Manage Connections") { model.showConnections(.university) }
        } else {
            Button("Set Up Google Drive Folder", systemImage: "folder.badge.plus") {
                model.requestDriveFolder(for: course.id)
            }
        }
    }
}

struct MaterialLibraryView: View {
    @ObservedObject var model: WorkspaceModel
    let classID: UUID
    @Binding var expandedMaterial: UUID?
    @State private var courseworkReview: CourseworkImportReview?

    static func readLabel(for title: String) -> String { "Read \(title)" }

    private var materials: [SourceMaterial] {
        model.state.materials.filter { $0.classID == classID }.sorted { $0.createdAt > $1.createdAt }
    }

    var body: some View {
        let sources = materials
        let revisions = Dictionary(uniqueKeysWithValues: model.state.materialRevisions.map { ($0.id, $0) })
        // Finding a material by title or filename is class search's job (⌘F).
        let matches = sources
        VStack(alignment: .leading, spacing: 14) {
            let course = model.state.classes.first(where: { $0.id == classID })
            HStack(spacing: 12) {
                Spacer(minLength: 4)
                if let course { addMenu(for: course) }
            }
            if let course, let line = ClassDriveFolderLine(course: course, status: model.driveFolderStatus(for: course)) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        folderStatus(line)
                        Spacer(minLength: 8)
                        ClassDriveFolderActions(model: model, course: course)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        folderStatus(line)
                        HStack { ClassDriveFolderActions(model: model, course: course) }
                    }
                }
                .controlSize(.small)
            }
            if sources.isEmpty {
                ContentUnavailableView("Add your first material", systemImage: "tray",
                                       description: Text("Import a class file, save a web link, or choose a source from University Services."))
            } else {
                List {
                    ForEach(Array(matches.enumerated()), id: \.element.id) { index, material in
                        let expanded = expandedMaterial == material.id
                        MaterialLibraryRow(
                            model: model, classID: classID, material: material,
                            current: material.currentRevisionID.flatMap { revisions[$0] },
                            history: expanded ? model.state.materialRevisions.filter { $0.materialID == material.id }.sorted { $0.sequence > $1.sequence } : [],
                            isExpanded: expanded, showsDivider: index < matches.count - 1,
                            actions: MaterialLibraryRow.Actions(
                                toggleHistory: { expandedMaterial = expandedMaterial == material.id ? nil : material.id },
                                reviewCoursework: reviewCoursework, revise: revise, relink: relink))
                            .equatable()
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                            .listRowInsets(EdgeInsets())
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(WorkspacePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(WorkspacePalette.line)
                        .allowsHitTesting(false)
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
        .sheet(item: $courseworkReview) { CourseworkReviewView(model: model, review: $0) }
    }

    private func folderStatus(_ line: ClassDriveFolderLine) -> some View {
        Group {
            switch line {
            case .linked(let name, _):
                Label(name, systemImage: "folder").foregroundStyle(WorkspacePalette.muted)
            case .needsAttention(let status):
                Label(status, systemImage: "folder.badge.questionmark").foregroundStyle(.orange)
            }
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityLabel(Text("Google Drive folder: ") + Text({
            switch line { case .linked(let name, _): name; case .needsAttention(let status): status }
        }()))
    }

    /// One menu for every way to add material, including the class's Drive folder setup.
    private func addMenu(for course: ClassEnrollment) -> some View {
        Menu {
            ForEach(MaterialAddAction.actions(for: course), id: \.title) { action in
                if action == .setUpDriveFolder || action == .retryDriveFolder { Divider() }
                Button(action.title, systemImage: action.symbol) { perform(action) }
            }
        } label: {
            Label("Add", systemImage: "plus")
        }
        .fixedSize()
        .accessibilityLabel("Add material")
        .help("Import files, add a web link, choose from University Services, or set up Google Drive")
    }

    private func perform(_ action: MaterialAddAction) {
        switch action {
        case .importFiles: model.importMaterials(for: classID)
        case .addWebLink: model.presentedEditor = .webLink(classID: classID, revisionID: nil)
        case .universityServices: model.presentedEditor = .universityServices(classID: classID)
        case .setUpDriveFolder, .retryDriveFolder: model.requestDriveFolder(for: classID)
        }
    }

    private func reviewCoursework(_ materialID: UUID) {
        guard let repository = model.repository else { return }
        do { courseworkReview = try CourseworkService(repository: repository).reviewCanvasMaterial(materialID) }
        catch { model.errorMessage = error.localizedDescription }
    }
    static func citation(classID: UUID, _ material: SourceMaterial, _ revision: MaterialRevision) -> SourceCitation {
        SourceCitation(classID: classID, sourceKind: "material", sourceID: material.id, revisionID: revision.id, payloadSHA256: revision.text?.sha256 ?? revision.original.sha256, label: "\(material.title) · revision \(revision.sequence)")
    }
    private func revise(_ material: SourceMaterial) {
        guard let repository = model.repository else { return }; let panel = NSOpenPanel(); panel.title = "Add Revised Material"; panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.performSave { _ = try MaterialService(repository: repository).reviseMaterial(materialID: material.id, from: url) }
    }
    private func relink(_ revision: MaterialRevision) {
        guard let repository = model.repository else { return }; let panel = NSOpenPanel(); panel.title = "Relink Exact Original"; panel.message = "The selected file must match this revision's original digest. A changed document belongs in a new revision."; panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.perform { try MaterialService(repository: repository).relinkOriginal(revisionID: revision.id, from: url) }
    }
}

/// One material in the Materials list (build 127). Equatable on its data, so a change elsewhere in
/// the library (a class reorder, say) doesn't rebuild every row. It holds the model only for
/// actions and doesn't observe it.
struct MaterialLibraryRow: View, Equatable {
    struct Actions {
        let toggleHistory: () -> Void
        let reviewCoursework: (UUID) -> Void
        let revise: (SourceMaterial) -> Void
        let relink: (MaterialRevision) -> Void
    }

    let model: WorkspaceModel
    let classID: UUID
    let material: SourceMaterial
    let current: MaterialRevision?
    /// The material's revisions, newest first, while its history is shown; otherwise empty.
    let history: [MaterialRevision]
    let isExpanded: Bool
    let showsDivider: Bool
    let actions: Actions
    @State private var hovered = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.classID == rhs.classID && lhs.material == rhs.material && lhs.current == rhs.current
            && lhs.history == rhs.history && lhs.isExpanded == rhs.isExpanded && lhs.showsDivider == rhs.showsDivider
            && lhs.model === rhs.model
    }

    var body: some View {
        let isWebLink = material.kind == MaterialService.webLinkKind
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 13) {
                // Clicking the row reads the current revision (formerly the Read button).
                Button {
                    if let current { model.presentedCitation = MaterialLibraryView.citation(classID: classID, material, current) }
                } label: {
                    HStack(spacing: 13) {
                        Image(systemName: isWebLink ? "link" : "doc.text")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(WorkspacePalette.accent)
                            .frame(width: 36, height: 40)
                            .background(WorkspacePalette.tintSurface, in: RoundedRectangle(cornerRadius: 9))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(material.title)
                                .font(.system(.body, weight: .semibold))
                                .foregroundStyle(hovered && current != nil ? WorkspacePalette.accent : WorkspacePalette.ink)
                                .lineLimit(2)
                            Text(sourceDetails(material, revision: current))
                                .font(.caption)
                                .foregroundStyle(WorkspacePalette.muted)
                        }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(current == nil)
                .onHover { inside in
                    hovered = inside
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(MaterialLibraryView.readLabel(for: material.title))
                .accessibilityValue(sourceDetails(material, revision: current))
                .accessibilityAddTraits(.isButton)
                .help(current.map { "Read \(material.title), revision \($0.sequence)" } ?? "No readable revision")
                MoreActionsMenu(title: "Actions for material \(material.title)") {
                    if let current {
                        if isWebLink {
                            OpenWebsiteButton(model: model, revision: current, title: material.title)
                        } else {
                            Button("Open Original") { model.openOriginal(current) }
                                .accessibilityLabel("Open original of \(material.title), revision \(current.sequence)")
                        }
                        if current.courseworkContext != nil {
                            Button("Review Coursework…") { actions.reviewCoursework(material.id) }
                        }
                        Divider()
                    }
                    if isWebLink {
                        if let revisionID = material.currentRevisionID {
                            Button("Edit Web Link…") { model.presentedEditor = .webLink(classID: classID, revisionID: revisionID) }
                        }
                    } else if MaterialService.isUniversityMaterial(material) {
                        Button("Reimport from University Services…") { model.presentedEditor = .universityServices(classID: classID) }
                    } else {
                        Button("Add Revised File…") { actions.revise(material) }
                            .accessibilityLabel("Add revised file for \(material.title)")
                    }
                    Button(isExpanded ? "Hide Revision History" : "Show Revision History") { actions.toggleHistory() }
                }
            }
            if isExpanded {
                Divider()
                ForEach(history) { revision in
                    ViewThatFits(in: .horizontal) {
                        HStack { revisionLabel(revision); Spacer(); revisionActions(material, revision) }
                        VStack(alignment: .leading, spacing: 6) { revisionLabel(revision); revisionActions(material, revision) }
                    }
                }
            }
            if showsDivider {
                Divider().padding(.leading, 68)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func sourceDetails(_ material: SourceMaterial, revision: MaterialRevision?) -> String {
        let isWebLink = material.kind == MaterialService.webLinkKind
        let suffix = ((revision?.originalFilename ?? "") as NSString).pathExtension.uppercased()
        let type = isWebLink ? "Web link" : (suffix.isEmpty ? material.kind.capitalized : suffix)
        var details = [type]
        if let revision {
            if let provider = revision.importedSource?.provider { details.append(provider) }
            details.append("Revision \(revision.sequence)")
            if revision.extractionState != "ready" {
                details.append(revision.extractionState.replacingOccurrences(of: "_", with: " "))
            }
        }
        return details.joined(separator: "  ·  ")
    }

    private func revisionLabel(_ revision: MaterialRevision) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Revision \(revision.sequence) · \(revision.createdAt.formatted(date: .abbreviated, time: .shortened))")
                .font(.caption.weight(.medium))
            Text(String(revision.original.sha256.prefix(12)))
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(WorkspacePalette.muted)
        }
    }

    private func revisionActions(_ material: SourceMaterial, _ revision: MaterialRevision) -> some View {
        HStack {
            Button("Read Exact Revision") { model.presentedCitation = MaterialLibraryView.citation(classID: classID, material, revision) }
                .accessibilityLabel("Read \(material.title), exact revision \(revision.sequence), digest \(revision.original.sha256.prefix(12))")
            if material.kind != MaterialService.webLinkKind {
                Button("Relink Original…") { actions.relink(revision) }
                    .accessibilityLabel("Relink original of \(material.title), revision \(revision.sequence)")
            }
        }
        .controlSize(.small)
    }
}

struct OpenWebsiteButton: View {
    /// Used for the action only, so a library change doesn't rebuild the button.
    let model: WorkspaceModel
    let revision: MaterialRevision
    let title: String
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button("Open Website") {
            guard let repository = model.repository else { return }
            do {
                guard let url = try MaterialService(repository: repository).webURL(for: revision) else {
                    throw DesktopUIError.message("This revision has no saved website.")
                }
                openURL(url) { accepted in
                    if !accepted { model.errorMessage = "macOS could not open the saved website." }
                }
            } catch { model.errorMessage = error.localizedDescription }
        }
        .accessibilityLabel("Open website for \(title), revision \(revision.sequence)")
    }
}

struct WebLinkEditor: View {
    @ObservedObject var model: WorkspaceModel
    let classID: UUID
    let revisionID: UUID?
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var address = ""
    @State private var failure: String?
    @State private var loaded = false

    var body: some View {
        let validAddress = (try? MaterialService.validatedWebURL(address)) != nil
        EditorFrame(title: revisionID == nil ? "Add Web Link" : "Edit Web Link",
                    canSave: !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && validAddress,
                    save: save) {
            Form {
                TextField("Title", text: $title, prompt: Text("Course syllabus"))
                TextField("Website URL", text: $address, prompt: Text("https://"))
                    .disableAutocorrection(true)
                if !address.isEmpty && !validAddress {
                    Text("Enter a full http:// or https:// website address.").foregroundStyle(.secondary)
                }
                if let failure { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
            }.formStyle(.grouped)
        }
        .onAppear {
            guard !loaded, let revisionID else { return }
            loaded = true
            do {
                let revision = try sourceRevision(revisionID)
                guard let repository = model.repository,
                      let url = try MaterialService(repository: repository).webURL(for: revision),
                      let material = model.state.materials.first(where: { $0.id == revision.materialID }) else {
                    throw DesktopUIError.message("The saved web link is unavailable.")
                }
                title = material.title
                address = url.absoluteString
            } catch { failure = error.localizedDescription }
        }
    }

    private func sourceRevision(_ id: UUID) throws -> MaterialRevision {
        guard let revision = model.state.materialRevisions.first(where: { $0.id == id }),
              model.state.materials.contains(where: {
                  $0.id == revision.materialID && $0.currentRevisionID == id && $0.classID == classID
              }) else {
            throw DesktopUIError.message("This web link changed. Reopen the editor to see its current revision.")
        }
        return revision
    }

    private func save() {
        guard let repository = model.repository else { failure = "The library is unavailable."; return }
        do {
            let service = MaterialService(repository: repository)
            if let revisionID {
                let revision = try sourceRevision(revisionID)
                _ = try service.reviseWebLink(materialID: revision.materialID, title: title, urlString: address, expectedRevisionID: revisionID)
            } else {
                _ = try service.addWebLink(classID: classID, title: title, urlString: address)
            }
            model.adoptRepositoryState()
            dismiss()
        } catch { failure = error.localizedDescription }
    }
}

struct ActivityHistoryView: View {
    @ObservedObject var model: WorkspaceModel
    let classID: UUID
    @State private var editing: ActivityEntry?
    @State private var showHistory: UUID?
    var entries: [ActivityEntry] { model.state.activities.filter { $0.classID == classID }.sorted { $0.eventAt == $1.eventAt ? $0.id.uuidString < $1.id.uuidString : $0.eventAt > $1.eventAt } }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text(entries.count == 1 ? "1 note" : "\(entries.count) notes").font(.callout).foregroundStyle(WorkspacePalette.muted); Spacer(); Button("New Note…", systemImage: "square.and.pencil") { model.presentedEditor = .newActivity } }
            if entries.isEmpty { ContentUnavailableView("No Notes Yet", systemImage: "note.text", description: Text("Write down a lecture topic, study session, open question, or saved agent answer. Sources and authorship stay visible.")) }
            else {
                List(entries) { entry in
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label(entry.kind.replacingOccurrences(of: "_", with: " ").capitalized, systemImage: entry.agentIdentity == nil ? "person.crop.circle" : "sparkles").font(.caption).foregroundStyle(entry.agentIdentity == nil ? WorkspacePalette.muted : WorkspacePalette.accent)
                            if let agent = entry.agentIdentity { Text(agent).font(.caption).foregroundStyle(.secondary) }
                            Spacer()
                            Text(entry.eventAt.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                            Button("Correct") { editing = entry }.accessibilityLabel("Correct note \(entry.title), revision \(entry.version)")
                        }
                        Text(entry.title).font(.headline)
                        if entry.agentIdentity != nil || entry.kind == "agent_artifact" {
                            AgentOutputView(source: entry.body)
                        } else { Text(verbatim: entry.body).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                        if !entry.citations.isEmpty {
                            FlowCitationLinks(citations: entry.citations, open: { model.presentedCitation = $0 })
                        }
                        if entry.agentIdentity != nil || entry.kind == "agent_artifact" {
                            InputContextManifestView(manifest: entry.inputContextManifest, open: { model.presentedCitation = $0 })
                        }
                        HStack {
                            Text("Recorded \(entry.recordedAt.formatted(date: .abbreviated, time: .shortened)) · revision \(entry.version)").font(.caption2).foregroundStyle(.tertiary)
                            Spacer()
                            Button(showHistory == entry.id ? "Hide Corrections" : "Correction History") { showHistory = showHistory == entry.id ? nil : entry.id }.font(.caption)
                                .accessibilityLabel("\(showHistory == entry.id ? "Hide" : "Show") correction history for \(entry.title)")
                        }
                        if showHistory == entry.id {
                            ForEach(model.state.activityRevisions.filter { $0.activityID == entry.id }.sorted { $0.version > $1.version }) { revision in
                                VStack(alignment: .leading, spacing: 5) {
                                    Text("Revision \(revision.version) · \(revision.recordedAt.formatted())").font(.caption.bold())
                                    Text(revision.title).font(.subheadline)
                                    if revision.agentIdentity != nil || entry.kind == "agent_artifact" {
                                        AgentOutputView(source: revision.body).font(.caption)
                                    } else { Text(verbatim: revision.body).font(.caption).textSelection(.enabled) }
                                    if !revision.citations.isEmpty {
                                        Text("Sources cited in revision \(revision.version)").font(.caption.bold())
                                        FlowCitationLinks(citations: revision.citations, open: { model.presentedCitation = $0 })
                                    }
                                    if revision.agentIdentity != nil || entry.agentIdentity != nil {
                                        InputContextManifestView(manifest: revision.inputContextManifest, open: { model.presentedCitation = $0 })
                                    }
                                }.padding(10).frame(maxWidth: .infinity, alignment: .leading).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                            }
                        }
                    }.workspaceListRow()
                }.listStyle(.plain).scrollContentBackground(.hidden)
            }
        }.sheet(item: $editing) { ActivityEditor(model: model, existing: $0) }
    }
}

/// The class Plan tab's coursework (formerly the Coursework tab). Each item appears once:
/// what the planner focuses on first, then the rest of the class's coursework.
struct ClassCourseworkPanel: View {
    @ObservedObject var model: WorkspaceModel
    let classID: UUID
    let focus: [PlannerSource]
    let refreshFocus: () -> Void
    @State private var editing: CourseworkItem?
    @State private var sourceReview: CourseworkImportReview?

    private var items: [CourseworkItem] {
        model.state.coursework.filter { $0.classID == classID }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        let items = items
        let list = ClassCourseworkList(items: items, focus: focus)
        let pendingReviews = model.canvasSyncPendingReviews.filter { $0.proposed.classID == classID }
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) { title(count: items.count); Spacer(); actions }
                VStack(alignment: .leading, spacing: 8) { title(count: items.count); HStack { actions } }
            }
            canvasStatus(pendingReviews)
            if items.isEmpty && list.focused.isEmpty {
                Text("Keep coursework in context: save official dates, submission links, and progress. Date-only deadlines stay date-only. You can still plan a review using your readings, notes, and lectures.")
                    .font(.callout).foregroundStyle(WorkspacePalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                if list.focused.isEmpty {
                    Text("Nothing due right now. You can still plan a review from your readings, notes and lectures.")
                        .font(.callout).foregroundStyle(WorkspacePalette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    group("Up next in your plan", rows: list.focused)
                }
                if !list.others.isEmpty {
                    group(list.focused.isEmpty ? "All coursework" : "Other coursework", rows: list.others)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .workspacePanel()
        .sheet(item: $editing) { CourseworkEditor(model: model, existing: $0) }
        .sheet(item: $sourceReview) { CourseworkReviewView(model: model, review: $0) }
    }

    private func title(count: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Label("Coursework", systemImage: "checklist").font(.headline).accessibilityAddTraits(.isHeader)
            Text(count == 1 ? "1 item" : "\(count) items").font(.callout).foregroundStyle(WorkspacePalette.muted)
        }
    }

    @ViewBuilder private var actions: some View {
        ForEach(ClassCourseworkAction.allCases, id: \.self) { action in
            switch action {
            case .refreshCanvas:
                Button(action.title, systemImage: action.symbol) {
                    model.refreshIfChanged()
                    refreshFocus()
                    model.syncCanvasNow()
                }
                .disabled(model.canvasSyncInProgress)
            case .addCoursework:
                Button(action.title, systemImage: action.symbol) { model.presentedEditor = .newCoursework }
            case .universityServices:
                Button(action.title, systemImage: action.symbol) { model.presentedEditor = .universityServices(classID: classID) }
            }
        }
    }

    private func canvasStatus(_ pendingReviews: [CourseworkImportReview]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: model.canvasSyncInProgress ? "arrow.triangle.2.circlepath" : "graduationcap")
                    .foregroundStyle(WorkspacePalette.accent)
                    .accessibilityHidden(true)
                Text(model.canvasSyncStatus).font(.callout).foregroundStyle(.secondary)
                Spacer()
                if model.canvasSyncInProgress { ProgressView().controlSize(.small) }
            }
            if let lastRun = model.canvasSyncLastRun {
                Text("Last successful Canvas refresh \(lastRun.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.tertiary)
            }
            if !pendingReviews.isEmpty {
                HStack {
                    Text("\(pendingReviews.count) Canvas item(s) are ready for review.")
                        .font(.callout)
                    Spacer()
                    Button("Review next") {
                        model.presentedCanvasCourseworkReview = pendingReviews.first
                    }
                }
            }
        }
        .padding(12)
        .background(WorkspacePalette.canvas, in: RoundedRectangle(cornerRadius: WorkspaceLayout.cornerRadius, style: .continuous))
    }

    private func group(_ heading: String, rows: [ClassCourseworkList.Row]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(heading).font(.subheadline.weight(.semibold)).foregroundStyle(WorkspacePalette.muted)
                .padding(.bottom, 6)
                .accessibilityAddTraits(.isHeader)
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                if index > 0 { Divider() }
                self.row(row).padding(.vertical, 9)
            }
        }
    }

    private func row(_ row: ClassCourseworkList.Row) -> some View {
        HStack(alignment: .top, spacing: 12) {
            if let entry = row.item {
                let done = ["completed", "submitted", "graded"].contains(entry.status)
                Image(systemName: done ? "checkmark.circle.fill" : "circle").foregroundStyle(done ? Color.green : Color.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text(entry.title).font(.headline)
                    Text("\(entry.kind.capitalized) · \(entry.status.replacingOccurrences(of: "_", with: " "))").font(.caption).foregroundStyle(.secondary)
                    Text(entry.due?.label ?? "No official deadline recorded").font(.callout)
                    if let focus = row.focus { focusLine(focus) }
                    if let citation = entry.sourceCitation {
                        Text("Reviewed Canvas source").font(.caption).foregroundStyle(.secondary)
                        FlowCitationLinks(citations: [citation], open: { model.presentedCitation = $0 })
                        Button("Check Canvas Details…") { reviewSource(citation.sourceID) }
                            .font(.caption)
                            .accessibilityLabel("Review saved Canvas facts for \(entry.title)")
                    }
                    if let related = entry.relatedCitations, !related.isEmpty {
                        Text("Related class materials").font(.caption).foregroundStyle(.secondary)
                        FlowCitationLinks(citations: related, open: { model.presentedCitation = $0 })
                    }
                    if let text = entry.submissionURL, let url = URL(string: text), ["https", "http"].contains(url.scheme?.lowercased() ?? "") { Link("Submission Link", destination: url).font(.caption).accessibilityLabel("Submission link for \(entry.title)") }
                }
                Spacer()
                Button("Edit") { editing = entry }.accessibilityLabel("Edit coursework \(entry.title)")
            } else if let focus = row.focus {
                Image(systemName: "graduationcap").foregroundStyle(WorkspacePalette.accent).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: focus.title).font(.headline)
                    Text("From Canvas (not in your coursework list yet)").font(.caption).foregroundStyle(.secondary)
                    focusLine(focus)
                }
                Spacer()
                if let citation = focus.citation {
                    Button("View source") { model.presentedCitation = citation }
                        .accessibilityLabel("View source for \(focus.title)")
                }
            }
        }
    }

    private func focusLine(_ focus: PlannerSource) -> some View {
        Label([focus.timing, focus.progress].compactMap { $0 }.joined(separator: " · "), systemImage: "scope")
            .font(.caption.weight(.medium)).foregroundStyle(WorkspacePalette.accent)
    }

    private func reviewSource(_ materialID: UUID) {
        guard let repository = model.repository else { return }
        do { sourceReview = try CourseworkService(repository: repository).reviewCanvasMaterial(materialID) }
        catch { model.errorMessage = error.localizedDescription }
    }
}

/// Results for the class search field above the tabs (formerly the Search Sources tab).
struct ClassSearchView: View {
    @ObservedObject var model: WorkspaceModel
    let classID: UUID
    @State private var showScope = false
    private var materials: [SourceMaterial] {
        model.state.materials.filter { $0.classID == classID }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
    private var scopeIsValid: Bool { !model.searchMaterialsOnly || !model.searchSelectedMaterialIDs.isEmpty }
    private struct SearchKey: Equatable {
        let text: String; let materialsOnly: Bool; let materials: Set<UUID>
        let timeLimited: Bool; let from: Date; let until: Date
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Searching materials, lectures, and notes for “\(model.searchText.trimmingCharacters(in: .whitespacesAndNewlines))”")
                    .font(.headline).lineLimit(1).truncationMode(.middle)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { model.clearClassSearch() }
                    .accessibilityLabel("Close class search")
                    .help("Clear the search and return to \(model.selectedClassSection.rawValue)")
            }
            DisclosureGroup(isExpanded: $showScope) {
                SourceScopeControls(state: model.state, materials: materials, materialsOnly: $model.searchMaterialsOnly, selectedMaterialIDs: $model.searchSelectedMaterialIDs,
                    timeLimited: $model.searchTimeLimited, eventFrom: $model.searchEventFrom, eventUntil: $model.searchEventUntil)
                    .padding(.vertical, 8)
            } label: {
                Text("Scope: \(model.selectedClass?.shortLabel ?? "selected class") · " + (model.searchMaterialsOnly ? "\(model.searchSelectedMaterialIDs.count) selected material(s)" : "all source types") + (model.searchTimeLimited ? " · time limited" : " · all times")).font(.caption)
            }
            if !model.searchOmissions.isEmpty {
                DisclosureGroup("\(model.searchOmissions.count) source omission(s)") { ForEach(Array(model.searchOmissions.enumerated()), id: \.offset) { _, omission in Text(omission).font(.caption).foregroundStyle(.secondary) } }
            }
            if model.searchHasRun && model.searchTotal > 0 {
                HStack {
                    Text("Results \(model.searchOffset + 1)–\(model.searchOffset + model.searchResults.count) of \(model.searchTotal)").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Previous") { model.runSearch(offset: max(0, model.searchOffset - 40)) }.disabled(model.searchOffset == 0)
                    Button("Next") { if let offset = model.searchNextOffset { model.runSearch(offset: offset) } }.disabled(model.searchNextOffset == nil)
                }
            }
            let nameMatches = model.materialNameMatches(classID: classID, query: model.searchText)
            if model.searchHasRun && model.searchResults.isEmpty && nameMatches.isEmpty {
                ContentUnavailableView.search(text: model.searchText)
            } else if model.searchResults.isEmpty && nameMatches.isEmpty {
                if scopeIsValid {
                    ProgressView("Searching this class’s sources…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView("Choose a Material", systemImage: "text.magnifyingglass", description: Text("Select at least one material in Scope, or search all class context."))
                }
            } else {
                List {
                    // Title and filename matches first (including files without readable text), then text matches.
                    if !nameMatches.isEmpty && model.searchOffset == 0 {
                        Section("Materials by name") {
                            ForEach(nameMatches) { match in
                                Button { model.presentedCitation = match.citation } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: match.typeLabel == "Web link" ? "link" : "doc.text")
                                            .foregroundStyle(WorkspacePalette.accent)
                                            .frame(width: 22)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(match.title).font(.headline).lineLimit(2)
                                            Text(([match.typeLabel, match.sourceLabel] + (match.matchedFilename ? ["filename “\(match.filename)”"] : []))
                                                    .joined(separator: " · "))
                                                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                        }
                                        Spacer(minLength: 8)
                                        Text("Read").font(.caption).foregroundStyle(.tint)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain).workspaceListRow()
                                .help(match.filename.isEmpty ? match.title : match.filename)
                                .accessibilityLabel("Read \(match.title)")
                            }
                        }
                    }
                    if !model.searchResults.isEmpty {
                        Section(nameMatches.isEmpty ? "" : "In the text") {
                            ForEach(Array(model.searchResults.enumerated()), id: \.offset) { _, result in
                                let row = SearchResultPresentation(result, state: model.state, includesClass: false)
                                Button { model.presentedCitation = result.citation } label: {
                                    VStack(alignment: .leading, spacing: 6) {
                                        HStack(alignment: .firstTextBaseline) {
                                            Text(row.title).font(.headline).lineLimit(1)
                                            Text(row.subtitle).font(.caption).foregroundStyle(.secondary)
                                        }
                                        Text(row.snippet).lineLimit(SearchResultPresentation.snippetLineLimit).foregroundStyle(.primary)
                                        Label("Open Exact Source", systemImage: "arrow.up.right.square").font(.caption).foregroundStyle(.tint)
                                    }.frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(.plain).workspaceListRow()
                                .help(row.details.joined(separator: "\n"))
                            }
                        }
                    }
                }.listStyle(.plain).scrollContentBackground(.hidden)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: classID) { _, _ in model.resetSearchResults(); showScope = false }
        .onChange(of: model.searchMaterialsOnly) { _, _ in model.resetSearchResults() }
        .onChange(of: model.searchSelectedMaterialIDs) { _, _ in model.resetSearchResults() }
        .onChange(of: model.searchTimeLimited) { _, _ in model.resetSearchResults() }
        .onChange(of: model.searchEventFrom) { _, _ in model.resetSearchResults() }
        .onChange(of: model.searchEventUntil) { _, _ in model.resetSearchResults() }
        // Search as the query or scope settles; Return in the field searches at once.
        .task(id: SearchKey(text: model.searchText, materialsOnly: model.searchMaterialsOnly, materials: model.searchSelectedMaterialIDs,
                            timeLimited: model.searchTimeLimited, from: model.searchEventFrom, until: model.searchEventUntil)) {
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard scopeIsValid, !model.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            model.runSearch()
        }
    }
}

private struct InputContextManifestView: View {
    let manifest: [SourceCitation]?
    let open: (SourceCitation) -> Void
    var body: some View {
        if let manifest {
            if manifest.isEmpty {
                Text("Input context reviewed: no source citations recorded.").font(.caption).foregroundStyle(.secondary)
            } else {
                SourcesDisclosure(citations: manifest, open: open)
            }
        } else {
            Text("Agent input context unknown. Answer citations do not establish every source the agent used.").font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct FlowCitationLinks: View {
    let citations: [SourceCitation]
    let open: (SourceCitation) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 6) { ForEach(citations) { citation in Button { open(citation) } label: { Label(citation.label.isEmpty ? "Exact \(citation.sourceKind) Source" : citation.label, systemImage: "link") }.buttonStyle(.link).font(.caption) } }
    }
}
