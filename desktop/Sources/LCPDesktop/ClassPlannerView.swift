import SwiftUI
import LCPContextCore
import LCPContextServices

/// The global Planner page and a class's Plan tab.
///
/// Global page, at 800 pt of content or more: a main column (the request, then the plan) and a
/// 290 pt context column (classes, then coursework) on the page background. Narrower: one
/// column with the class chips, the request, the plan and a short "Coming up" list.
/// The class tab shows the request, the plan and the class's coursework panel.
struct ClassPlannerView: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject private var session: PlannerSession
    /// nil while the first load of AI services is running.
    @State private var profiles: [AgentProviderProfile]?
    @State private var profileError: String?
    @State private var coursework: [PlannerSource] = []
    @State private var showsAllCoursework = false
    @State private var classesExpanded = false
    @State private var fill: ChatDraftEditor.Fill?
    @State private var refreshRequested = false
    @FocusState private var requestFocused: Bool

    private static let planAnchor = "planner-plan"
    private var globalScope: Bool { session.classID == nil }
    private var selectedProfile: AgentProviderProfile? { profiles?.first { $0.id == session.selectedProfileID } }
    private var activeClassIDs: [UUID] { session.classIDs(in: model) }
    private var blocker: String? {
        session.generateBlocker(in: model, profilesLoaded: profiles != nil, hasProfile: selectedProfile != nil)
    }

    init(model: WorkspaceModel, classID: UUID? = nil) {
        self.model = model
        self.session = model.plannerSession(for: classID)
    }

    var body: some View {
        GeometryReader { viewport in
            ScrollViewReader { proxy in
                ScrollView {
                    if globalScope {
                        globalContent(twoColumns: PlannerLayout.usesTwoColumns(viewportWidth: viewport.size.width))
                            .workspacePage()
                    } else {
                        classContent
                    }
                }
                .onChange(of: session.plan?.id) { _, id in
                    guard id != nil else { return }
                    withAnimation { proxy.scrollTo(Self.planAnchor, anchor: .top) }
                }
                .task {
                    // Synthetic previews only (the flag is set only for `--demo` libraries).
                    guard let target = model.previewPlannerScroll else { return }
                    try? await Task.sleep(for: .milliseconds(400))
                    proxy.scrollTo(Self.planAnchor, anchor: target == "end" ? .bottom : .top)
                }
            }
        }
        .task(id: ObjectIdentifier(session)) { await refreshProfiles() }
        .onAppear { refreshCoursework() }
        .onChange(of: activeClassIDs) { _, _ in refreshCoursework() }
        .onChange(of: model.state.revision) { _, _ in refreshCoursework() }
        .task(id: session.objective) {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            refreshCoursework()
        }
    }

    // MARK: Pages

    @ViewBuilder private func globalContent(twoColumns: Bool) -> some View {
        VStack(alignment: .leading, spacing: 28) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Planner").workspacePageTitle()
                Text("Get a short study plan built from your deadlines, readings, notes and lecture transcripts.")
                    .font(.callout)
                    .foregroundStyle(WorkspacePalette.muted)
                    .frame(maxWidth: PlannerLayout.proseWidth, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.activeClasses.isEmpty {
                noClasses
            } else if twoColumns {
                HStack(alignment: .top, spacing: PlannerLayout.columnSpacing) {
                    VStack(alignment: .leading, spacing: 20) {
                        requestCard
                        planSlot
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .leading, spacing: 16) {
                        classesSection
                        Divider()
                        courseworkSection
                    }
                    .frame(width: PlannerLayout.contextWidth, alignment: .leading)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Classes and coursework")
                }
            } else {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(PlannerLayout.oneColumnOrder, id: \.self) { section in
                        oneColumnSection(section)
                            .accessibilitySortPriority(PlannerLayout.voiceOverPriority(section))
                    }
                }
                .accessibilityElement(children: .contain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func oneColumnSection(_ section: PlannerLayout.Section) -> some View {
        switch section {
        case .classes: classesSection
        case .request: requestCard
        case .plan: planSlot
        case .comingUp: courseworkSection
        }
    }

    private var classContent: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Plan for \(model.state.classes.first { $0.id == session.classID }?.shortLabel ?? "this class")")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("Get your next study steps for this class, built from its deadlines, readings, notes and lecture transcripts.")
                    .font(.callout)
                    .foregroundStyle(WorkspacePalette.muted)
                    .frame(maxWidth: PlannerLayout.proseWidth, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            requestCard
            planSlot
            if let classID = session.classID {
                // The class's coursework list and actions with the planner's focus.
                ClassCourseworkPanel(model: model, classID: classID, focus: coursework, refreshFocus: refreshCoursework)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var noClasses: some View {
        ContentUnavailableView {
            Label("No classes yet", systemImage: "books.vertical")
        } description: {
            Text("Add a class to start planning.")
        } actions: {
            Button("New Class…") { model.inWorkspace("New Class") { model.presentedEditor = .newClass } }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    // MARK: Classes

    private var classesSection: some View {
        let classes = model.activeClasses
        let selected = Set(activeClassIDs)
        return VStack(alignment: .leading, spacing: 10) {
            Text("Classes").font(.headline).accessibilityAddTraits(.isHeader)
            if classes.count > PlannerLayout.chipLimit {
                DisclosureGroup(isExpanded: $classesExpanded) {
                    chips(classes).padding(.top, 6)
                } label: {
                    Text("\(selected.count) of \(classes.count) classes included").font(.callout)
                }
            } else {
                chips(classes)
            }
            HStack(spacing: 6) {
                Button("All") { session.selectClasses(Set(classes.map(\.id))) }
                    .buttonStyle(.link)
                    .disabled(selected.count == classes.count)
                    .accessibilityLabel("Include all classes")
                Text("·").foregroundStyle(WorkspacePalette.muted).accessibilityHidden(true)
                Button("None") { session.selectClasses([]) }
                    .buttonStyle(.link)
                    .disabled(selected.isEmpty)
                    .accessibilityLabel("Include no classes")
                Text("·").foregroundStyle(WorkspacePalette.muted).accessibilityHidden(true)
                Text("\(selected.count) of \(classes.count)").foregroundStyle(WorkspacePalette.muted)
            }
            .font(.callout)
        }
    }

    private func chips(_ classes: [ClassEnrollment]) -> some View {
        FlowLayout(spacing: 6, lineSpacing: 6) {
            ForEach(classes) { course in
                let included = activeClassIDs.contains(course.id)
                Toggle(isOn: Binding(
                    get: { included },
                    set: { selected in
                        var ids = Set(activeClassIDs)
                        if selected { ids.insert(course.id) } else { ids.remove(course.id) }
                        session.selectClasses(ids)
                    }
                )) {
                    Text(verbatim: course.shortLabel)
                }
                .toggleStyle(ClassChipToggleStyle())
                .help(course.shortLabel == course.title ? course.title : "\(course.shortLabel): \(course.title)")
                .accessibilityLabel("Include \(course.shortLabel) in plan")
                .accessibilityValue(included ? "Included" : "Not included")
                .accessibilityAddTraits(.isToggle)
            }
        }
    }

    // MARK: Coming up

    private var courseworkSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Coming up").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                if model.canvasSyncInProgress { ProgressView().controlSize(.small) }
                Button {
                    refreshRequested = true
                    model.refreshIfChanged()
                    refreshCoursework()
                    model.syncCanvasNow()
                } label: {
                    Label("Refresh Canvas", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(WorkspacePalette.muted)
                .disabled(model.canvasSyncInProgress)
                .help("Check Canvas for new and changed coursework")
            }
            if refreshRequested && !model.canvasSyncStatus.isEmpty {
                Text(model.canvasSyncStatus)
                    .font(.caption).foregroundStyle(WorkspacePalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let lastRun = model.canvasSyncLastRun {
                Text("Last successful Canvas refresh \(lastRun.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(WorkspacePalette.muted)
            }
            if activeClassIDs.isEmpty {
                Text("Check a class to see what's due.")
                    .font(.callout).foregroundStyle(WorkspacePalette.muted)
            } else if coursework.isEmpty {
                Text("Nothing due right now. You can still plan a review from your readings, notes and lectures.")
                    .font(.callout).foregroundStyle(WorkspacePalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                let shown = showsAllCoursework ? coursework : Array(coursework.prefix(PlannerLayout.collapsedRows))
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(PlannerSource.sections(shown).enumerated()), id: \.offset) { _, section in
                        Text(section.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(WorkspacePalette.muted)
                            .padding(.top, 8)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(Array(section.rows.enumerated()), id: \.element.id) { index, item in
                            if index > 0 { Divider() }
                            PlannerCourseworkRow(item: item, showsClass: globalScope) { model.presentedCitation = $0 }
                        }
                    }
                }
                if coursework.count > PlannerLayout.collapsedRows {
                    HStack(spacing: 6) {
                        Text("\(shown.count) of \(coursework.count)").foregroundStyle(WorkspacePalette.muted)
                        Text("·").foregroundStyle(WorkspacePalette.muted).accessibilityHidden(true)
                        Button(showsAllCoursework ? "Show Fewer" : "Show All") { showsAllCoursework.toggle() }
                            .buttonStyle(.link)
                    }
                    .font(.callout)
                }
            }
        }
    }

    // MARK: Request

    private var requestCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("What do you want to accomplish?", systemImage: "target")
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            editor
            HStack(spacing: 6) {
                ForEach(PlannerSuggestion.all) { suggestion in
                    Button(suggestion.title) { fill = ChatDraftEditor.Fill(text: suggestion.request) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .buttonBorderShape(.capsule)
                        .tint(WorkspacePalette.ink)
                        .help("Fill in: \(suggestion.request)")
                }
            }
            .disabled(session.isGenerating)
            noticeRow
            if profiles?.isEmpty == true { connectService }
            Label(globalScope
                  ? "Sends a snapshot of the selected classes. Nothing in Canvas or your class records changes."
                  : "Sends a snapshot of this class. Nothing in Canvas or your class records changes.",
                  systemImage: "lock.shield")
                .font(.callout)
                .foregroundStyle(WorkspacePalette.muted)
                .frame(maxWidth: PlannerLayout.proseWidth, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            actionRow
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .workspacePanel()
    }

    private var editor: some View {
        ChatDraftEditor(text: $session.objective, isEditable: !session.isGenerating, acceptsFiles: false,
                        attach: { _ in false }, fileHover: { _ in },
                        accessibilityLabel: "Planning request", tabMovesFocus: true, fill: fill)
            .focused($requestFocused)
            .overlay(alignment: .topLeading) {
                if session.objective.isEmpty {
                    Text("What should I work on first? Leave this blank to plan around your next deadlines.")
                        .font(.body)
                        .foregroundStyle(WorkspacePalette.muted)
                        .padding(.horizontal, 5)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .frame(height: 76)
            .padding(8)
            .background(WorkspacePalette.surface, in: RoundedRectangle(cornerRadius: WorkspaceLayout.cornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: WorkspaceLayout.cornerRadius, style: .continuous)
                    .strokeBorder(requestFocused ? WorkspacePalette.accent : WorkspacePalette.inputBorder, lineWidth: requestFocused ? 2 : 1)
                    .allowsHitTesting(false)
            }
    }

    @ViewBuilder private var noticeRow: some View {
        if let notice = session.notice ?? profileError.map({ PlannerSession.Notice.error($0, details: nil) }) {
            switch notice {
            case let .error(text, details):
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Label {
                        Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                    Spacer(minLength: 4)
                    if let details {
                        Button("Copy Error Details") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(details, forType: .string)
                        }
                        .controlSize(.small)
                    }
                }
                .font(.callout)
                .foregroundStyle(WorkspacePalette.ink)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: WorkspaceLayout.cornerRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: WorkspaceLayout.cornerRadius, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.45))
                }
            case .info(let text):
                Label(text, systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(WorkspacePalette.muted)
            }
        }
    }

    private var connectService: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Connect an AI service", systemImage: "point.3.connected.trianglepath.dotted")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text("To make plans, connect an AI service with your own API key. LCP keeps the key in your Mac's Keychain.")
                .font(.callout)
                .foregroundStyle(WorkspacePalette.muted)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("Add AI Service…", systemImage: "key") { model.addBYOKProvider() }
                Button("Open Connections", systemImage: "arrow.right") { model.showConnections(.agents) }
            }
            .buttonStyle(.bordered)
        }
    }

    private var actionRow: some View {
        HStack(alignment: .center, spacing: 10) {
            if let profiles, !profiles.isEmpty {
                AgentProviderMenu(profiles: profiles, selection: $session.selectedProfileID, showsModelInLabel: false,
                                  addTitle: "Add AI Service…", addProvider: { model.addBYOKProvider() },
                                  manageServices: { model.showConnections(.agents) })
                    .tint(WorkspacePalette.ink)
                    .fixedSize()
                    .help(selectedProfile.map { "Model: \($0.model)" } ?? "Choose an AI service")
                    .disabled(session.isGenerating)
            } else if profiles == nil {
                ProgressView().controlSize(.small)
                Text("Loading AI services…").font(.callout).foregroundStyle(WorkspacePalette.muted)
            }
            Spacer(minLength: 8)
            if session.isGenerating {
                progressRow
                Button("Stop", systemImage: "stop.fill") { session.cancel() }
                    .buttonStyle(.bordered)
                    .tint(.orange)
                    .keyboardShortcut(.escape, modifiers: [])
                    .help("Stop generating (Esc)")
            } else {
                if let blocker, profiles != nil {
                    Text(blocker)
                        .font(.callout)
                        .foregroundStyle(WorkspacePalette.muted)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button("Generate Plan", systemImage: "sparkles") { generate() }
                    .buttonStyle(.accentProminent)
                    .disabled(blocker != nil)
                    .keyboardShortcut(.return, modifiers: [.command])
                    .help(blocker ?? "Generate Plan (⌘Return)")
                    .accessibilityHint(blocker ?? "")
            }
        }
    }

    private var progressRow: some View {
        TimelineView(.periodic(from: session.startedAt ?? .now, by: 1)) { timeline in
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(phaseText).font(.callout)
                Text(AgentElapsed.label(timeline.date.timeIntervalSince(session.startedAt ?? timeline.date)))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(WorkspacePalette.muted)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(phaseText)
        }
    }

    private var phaseText: String {
        switch session.phase {
        case .gathering: "Gathering your deadlines and readings…"
        case .waiting: "Waiting for \(selectedProfile?.name ?? "the AI service")…"
        case nil: "Generating…"
        }
    }

    private func generate() {
        guard let selectedProfile, blocker == nil else { return }
        session.generate(in: model, using: selectedProfile)
    }

    // MARK: Plan

    @ViewBuilder private var planSlot: some View {
        Group {
            switch session.planState(in: model) {
            case .none:
                EmptyView()
            case .hidden(let reason):
                Label(reason, systemImage: "eye.slash")
                    .font(.callout)
                    .foregroundStyle(WorkspacePalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            case .current:
                if let plan = session.plan { planCard(plan, outOfDate: nil) }
            case .outOfDate(let classes):
                if let plan = session.plan { planCard(plan, outOfDate: classes) }
            }
        }
        .id(Self.planAnchor)
    }

    private func planCard(_ plan: PlannerSession.Plan, outOfDate: [String]?) -> some View {
        let result = plan.result
        let saved = plan.savedAt != nil
        return VStack(alignment: .leading, spacing: 12) {
            if let outOfDate { outOfDateBanner(outOfDate) }
            VStack(alignment: .leading, spacing: 4) {
                Label(result.isLocalReply ? "Plan from your library" : "Your study plan", systemImage: "checklist")
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(planCaption(plan)).font(.caption).foregroundStyle(WorkspacePalette.muted)
                    Text(saved ? "Saved" : "Not saved")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(saved ? WorkspacePalette.muted : WorkspacePalette.ink)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(saved ? WorkspacePalette.canvas : WorkspacePalette.tintSurface, in: Capsule())
                }
            }
            if let steps = result.steps, !steps.isEmpty {
                PlanStepsView(steps: steps) { model.presentedCitation = $0 }
            } else {
                AgentOutputView(source: result.response.text)
            }
            DisclosureGroup("Sources used (\(result.context.sourceCitations.count))") {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(result.context.sourceCitations) { citation in
                        Button(citation.label.isEmpty ? citation.sourceKind.capitalized : citation.label) {
                            model.presentedCitation = citation
                        }
                        .buttonStyle(.link)
                        .font(.callout)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
            }
            if !result.context.omissions.isEmpty {
                DisclosureGroup("Couldn't use (\(result.context.omissions.count))") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(result.context.omissions.enumerated()), id: \.offset) { _, note in
                            Text(note).font(.callout).foregroundStyle(WorkspacePalette.muted)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
                }
            }
            Divider()
            HStack(alignment: .center, spacing: 12) {
                Label("Check the plan before you save it. Saving adds it to your class notes with links to its sources. It doesn't change anything in Canvas or other school sites.",
                      systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(WorkspacePalette.muted)
                    .frame(maxWidth: PlannerLayout.proseWidth, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if saved {
                    Label("Saved", systemImage: "checkmark.circle.fill").font(.callout.weight(.semibold))
                    openNotes(plan)
                } else {
                    Button(saveTitle(plan)) { session.save(in: model) }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .disabled(session.isGenerating)
                        .help("Saves to: " + planClassLabels(plan).joined(separator: ", "))
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .workspacePanel(highlighted: !saved)
        .opacity(session.isGenerating ? 0.45 : 1)
        .allowsHitTesting(!session.isGenerating)
        .overlay(alignment: .top) {
            if session.isGenerating {
                Label("Generating a new plan…", systemImage: "hourglass")
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(WorkspacePalette.surface, in: Capsule())
                    .overlay { Capsule().strokeBorder(WorkspacePalette.line) }
                    .padding(.top, 14)
            }
        }
    }

    private func outOfDateBanner(_ classes: [String]) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Label("Out of date: this plan was made for \(Self.list(classes)). The selected classes have changed.",
                  systemImage: "clock.arrow.circlepath")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("Generate Again") { generate() }
                .tint(WorkspacePalette.ink)
                .disabled(blocker != nil || session.isGenerating)
                .help(blocker ?? "Generate a plan for the selected classes")
        }
        .padding(10)
        .background(WorkspacePalette.canvas, in: RoundedRectangle(cornerRadius: WorkspaceLayout.cornerRadius, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    private func planClassLabels(_ plan: PlannerSession.Plan) -> [String] {
        plan.classIDs.map { id in model.state.classes.first { $0.id == id }?.shortLabel ?? "Class" }
    }

    private func planCaption(_ plan: PlannerSession.Plan) -> String {
        let count = plan.classIDs.count
        let classes = count == 1 ? "1 class" : "\(count) classes"
        let author = plan.result.isLocalReply ? "Made by LCP from your library" : "\(plan.profile.name) · \(plan.profile.model)"
        return [author, classes, plan.generatedAt.formatted(date: .omitted, time: .shortened)].joined(separator: " · ")
    }

    /// Save names the plan's own classes, which can differ from the selection when it is out of date.
    private func saveTitle(_ plan: PlannerSession.Plan) -> String {
        guard globalScope else { return "Save to Class Notes" }
        let labels = planClassLabels(plan)
        return labels.count <= 2 ? "Save to \(Self.list(labels)) Notes" : "Save to Notes (\(labels.count) Classes)"
    }

    @ViewBuilder private func openNotes(_ plan: PlannerSession.Plan) -> some View {
        let ids = plan.classIDs.filter { id in model.state.classes.contains { $0.id == id } }
        if ids.count == 1, let id = ids.first {
            Button("Open Notes") { model.showClassSection(.notes, for: id) }.buttonStyle(.link)
        } else if !ids.isEmpty {
            Menu("Open Notes") {
                ForEach(ids, id: \.self) { id in
                    Button(model.state.classes.first { $0.id == id }?.shortLabel ?? "Class") { model.showClassSection(.notes, for: id) }
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }

    private static func list(_ labels: [String]) -> String {
        switch labels.count {
        case 0: return "no classes"
        case 1: return labels[0]
        case 2: return "\(labels[0]) and \(labels[1])"
        default: return labels.dropLast().joined(separator: ", ") + " and " + labels[labels.count - 1]
        }
    }

    // MARK: Loading

    private func refreshProfiles() async {
        do {
            let values = try await model.agentProviders.profiles(model.rootURL).filter(\.enabled)
            try Task.checkCancellation()
            profiles = values
            if !values.contains(where: { $0.id == session.selectedProfileID }) {
                session.selectedProfileID = values.first?.id
            }
            profileError = nil
        } catch {
            guard !Task.isCancelled else { return }
            profiles = []
            profileError = "Couldn't load your AI services. " + error.localizedDescription
        }
    }

    private func refreshCoursework() {
        guard let repository = model.repository else { coursework = []; return }
        coursework = ClassPlannerService(repository: repository)
            .courseworkPreview(classIDs: activeClassIDs, objective: session.objective, limit: globalScope ? nil : PlannerLayout.collapsedRows)
    }
}
