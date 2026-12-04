import SwiftUI
import AppKit
import LCPContextCore
import LCPContextServices

struct WorkspaceView: View {
    @ObservedObject var model: WorkspaceModel
    @Environment(\.openSettings) private var openSettings
    var body: some View {
        NavigationSplitView {
            WorkspaceSidebar(model: model)
            .navigationSplitViewColumnWidth(min: 208, ideal: 232, max: 310)
        } detail: {
            Group {
                if !model.isReady {
                    VStack(spacing: 18) {
                        ContentUnavailableView("Library Unavailable", systemImage: "externaldrive.badge.exclamationmark", description: Text("Existing files are preserved. Recover a verified backup into a new library, or inspect the storage location in Settings."))
                        Button("Recover Backup to a New Library…") { model.chooseRestore() }.buttonStyle(.accentProminent)
                    }
                } else {
                    switch model.selection {
                    case .classDetail(let id):
                        if let enrollment = model.state.classes.first(where: { $0.id == id }) {
                            ClassContextView(model: model, enrollment: enrollment).id(id)
                        } else { WelcomeView(model: model) }
                    case .connections: ConnectionsPage(model: model).id(model.rootURL)
                    case .planner: ClassPlannerView(model: model).id(model.rootURL).navigationTitle("Planner")
                    case .chat: ChatPage(model: model).id(model.rootURL).navigationTitle("Chat")
                    case .home, nil: WelcomeView(model: model)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(WorkspacePalette.canvas)
            .toolbar {
                // Record is always in the window toolbar (formerly the sidebar's Capture row).
                if #available(macOS 26.0, *) {
                    // The button draws its own system glass; the toolbar's shared glass would
                    // otherwise wrap it tightly.
                    ToolbarItem(placement: .primaryAction) { ToolbarRecordButton(model: model) }
                        .sharedBackgroundVisibility(.hidden)
                    // Keeps the button off the window's rounded trailing edge.
                    ToolbarSpacer(.fixed, placement: .primaryAction)
                } else {
                    ToolbarItem(placement: .primaryAction) { ToolbarRecordButton(model: model) }
                }
            }
            .safeAreaInset(edge: .top) {
                if model.missingPayloadCount > 0 {
                    Label("\(model.missingPayloadCount) source payload(s) are unavailable. Existing context remains usable; relink exact originals or restore a verified backup.", systemImage: "doc.badge.exclamationmark")
                        .font(.callout).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading).padding(12).background(.quaternary)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let notice = model.notice {
                    HStack(alignment: .top) {
                        Image(systemName: "info.circle")
                        Text(notice).font(.callout).textSelection(.enabled)
                        Spacer()
                        Button { model.notice = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).accessibilityLabel("Dismiss notice")
                    }.padding(12).background(.quaternary)
                }
            }
        }
        .tint(WorkspacePalette.accent)
        .disabled(model.libraryTransfer == .restore)
        .safeAreaInset(edge: .bottom) {
            if let transfer = model.libraryTransfer {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(transfer == .restore ? "Validating and restoring your library…" : "Backing up your library…")
                    Spacer()
                    if transfer == .restore, model.captureIsRecording {
                        Button("Stop and Finalize Recording") { model.stopCapture() }
                    }
                    Button("Cancel") { model.cancelLibraryTransfer() }
                        .accessibilityLabel(transfer == .restore ? "Cancel restore" : "Cancel backup")
                }.padding(12).background(.bar)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.pollLocalChanges() }
        .onAppear {
            model.startLocalPolling()
            let open = openSettings
            model.showSettingsWindow = {
                NSApp.activate(ignoringOtherApps: true)
                open()
            }
        }
        // New Note is answered by the Notes page (build 128), not a sheet.
        .sheet(item: Binding(get: { model.presentedEditor == .newActivity ? nil : model.presentedEditor },
                             set: { model.presentedEditor = $0 })) { editor in
            switch editor {
            case .newTerm: TermEditor(model: model)
            case .editTerm: TermEditor(model: model, existing: model.state.terms.first { $0.id == model.editingTermID })
            case .newClass: ClassEditor(model: model, existing: nil)
            case .newClassInTerm(let termID): ClassEditor(model: model, existing: nil, editor: .newClassInTerm(termID))
            case .editClass(let id):
                if let course = model.state.classes.first(where: { $0.id == id }) {
                    ClassEditor(model: model, existing: course)
                }
            case .newAgentGrant: NewAgentGrantView(model: model)
            case .newBYOKProvider: NewBYOKProviderView(model: model)
            case .classPalettePreview: ClassPaletteSheet(model: model)
            case .newActivity: EmptyView()
            case .newCoursework: CourseworkEditor(model: model, existing: nil)
            case .webLink(let classID, let revisionID):
                WebLinkEditor(model: model, classID: classID, revisionID: revisionID)
            case .universityServices(let classID, let source):
                UniversityServicesView(model: model, classID: classID, initialSource: source)
            }
        }
        .sheet(item: $model.presentedCitation) { citation in CitationReaderView(model: model, citation: citation) }
        .sheet(isPresented: Binding(get: { model.transcribeMissingClassID != nil }, set: { if !$0 { model.transcribeMissingClassID = nil } })) {
            if let classID = model.transcribeMissingClassID {
                TranscribeMissingSheet(model: model, classID: classID, elevenLabs: .forLibrary(model.rootURL))
            }
        }
        .sheet(item: $model.transcriptRefineScope) { scope in
            TranscriptRefineSheet(model: model, scope: scope) { model.transcriptRefineScope = nil }
        }
        .sheet(item: $model.recordingOptions, onDismiss: { model.recordingOptionsDismissed() }) { _ in
            RecordingOptionsSheet(model: model)
        }
        .sheet(item: $model.captureConfirmation, onDismiss: {
            // Closing the sheet never discards: the recording stays pending behind the banner.
            if model.captureConfirmation == nil && model.capture?.pendingDecision != nil { model.deferCaptureConfirmation() }
        }) { pending in CaptureConfirmationSheet(model: model, pending: pending) }
        .sheet(item: $model.presentedCanvasCourseworkReview) { review in
            CourseworkReviewView(model: model, review: review)
        }
        .alert("LCP Could Not Complete This Action", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK") { model.errorMessage = nil }
        } message: { Text(model.errorMessage ?? "") }
        .confirmationDialog("Restore this library from backup?", isPresented: Binding(get: { model.restoreURL != nil }, set: { if !$0 { model.restoreURL = nil } }), titleVisibility: .visible) {
            Button("Validate and Restore", role: .destructive) { model.restoreBackup() }
            Button("Cancel", role: .cancel) { model.restoreURL = nil }
        } message: { Text("LCP verifies the backup and all retained payloads before replacing current context. Export a current backup first if you need to retain newer work.") }
    }
}

private struct WorkspaceSidebar: View {
    @ObservedObject var model: WorkspaceModel
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var focusedRoute: WorkspaceRoute?
    @State private var hoveredRoute: WorkspaceRoute?
    /// The class row being dragged and where it would land (build 123).
    @State private var draggingClassID: UUID?
    @State private var dropGap: ClassDropGap?
    /// Each term's class row frames, in that term's rows container (build 124).
    @State private var rowFrames: [String: [UUID: CGRect]] = [:]
    /// The ring shows only for keyboard focus, not the initial focus at launch or a click.
    @State private var keyboardFocus = false

    private static let appVersion = AppVersionInfo(
        infoDictionary: Bundle.main.infoDictionary,
        receipt: AppVersionInfo.readReceipt(at: Bundle.main.url(forResource: "BuildReceipt", withExtension: "json")))

    var body: some View {
        let classColors = model.classColors
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                Image(nsImage: LCPSidebarMark.cachedImage(for: colorScheme))
                    .resizable().interpolation(.high).frame(width: 36, height: 36)
                    .accessibilityHidden(true)
                Text("LCP").font(.system(size: 22, weight: .semibold)).tracking(-1)
                    .foregroundStyle(WorkspacePalette.ink)
            }
            .padding(.leading, 15).padding(.top, 10).padding(.bottom, 20)

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(WorkspaceSidebarItem.primary, id: \.title) { item in
                            row(item.route, title: item.title, icon: item.symbol,
                                count: item.route == .connections ? model.pendingProposalCount : 0,
                                countLabel: "waiting for review")
                                .contextMenu { primaryMenu(item.route) }
                        }
                        ForEach(model.visibleClassGroups) { group in
                            termHeader(group)
                            termRows(group, colors: classColors)
                        }
                    }
                    .padding(.horizontal, 10).padding(.bottom, 12)
                }
                .onChange(of: model.selection) { _, route in
                    if let route { proxy.scrollTo(route) }
                }
            }
            Divider()
            SettingsLink {
                HStack(spacing: 10) {
                    Image(systemName: "gearshape").font(.system(size: 14, weight: .medium))
                        .frame(width: 24).foregroundStyle(WorkspacePalette.muted)
                    Text("Settings").font(.system(size: 13))
                }
                .foregroundStyle(WorkspacePalette.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9).padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu {
                SettingsLink { Text("Open Settings…") }
            }
            .accessibilityIdentifier("workspace-settings")
            .padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 6)
            SidebarVersionFooter(model: model, updates: .shared, appVersion: Self.appVersion)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(WorkspacePalette.surface)
        .onKeyPress(.upArrow) { move(by: -1) }
        .onKeyPress(.downArrow) { move(by: 1) }
        .onChange(of: focusedRoute) { _, value in
            keyboardFocus = value != nil && NSApp.currentEvent?.type == .keyDown
        }
    }

    /// Each row's context menu keeps the actions of the rows merged into it.
    @ViewBuilder private func primaryMenu(_ route: WorkspaceRoute) -> some View {
        switch route {
        case .home:
            Button("Open Home") { model.showHome() }
            Divider()
            Button("New Class…", systemImage: "plus") { model.presentedEditor = .newClass }
            Button("New Term…", systemImage: "calendar.badge.plus") { model.presentedEditor = .newTerm }
            Divider()
            Toggle("Show Archived", isOn: $model.showArchived)
        case .chat:
            Button("Open Chat") { model.showChat() }
            Button("Show Saved Chats") { model.showChat(savedChats: true) }
        case .planner:
            Button("Open Planner") { model.selection = .planner }
        case .connections:
            Button("Open Connections") { model.showConnections() }
            if model.pendingProposalCount > 0 {
                Button("Review Proposals") { model.showConnections(.proposals) }
            }
            Divider()
            Button("New Local Agent Grant…") {
                model.showConnections(.agents)
                model.presentedEditor = .newAgentGrant
            }
            Button("Add BYOK Provider…") {
                model.showConnections(.agents)
                model.addBYOKProvider()
            }
        default:
            EmptyView()
        }
    }

    private func termHeader(_ group: WorkspaceClassGroup) -> some View {
        let collapsed = model.isTermCollapsed(group.term?.id)
        let count = group.classes.count
        return HStack(spacing: 4) {
            Button { model.setTermCollapsed(group.term?.id, !collapsed) } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .rotationEffect(.degrees(collapsed ? 0 : 90))
                        .foregroundStyle(WorkspacePalette.muted)
                        .frame(width: 10)
                    Text(group.title)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(WorkspacePalette.muted)
                    if collapsed {
                        Text("\(count)").font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .foregroundStyle(WorkspacePalette.muted)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(collapsed ? "Expand \(group.title)" : "Collapse \(group.title)")
            .accessibilityLabel(group.title)
            .accessibilityValue(collapsed ? "Collapsed, \(count) \(count == 1 ? "class" : "classes")" : "Expanded")
            .accessibilityAddTraits(.isHeader)
            .accessibilityHint(collapsed ? "Shows this term's classes" : "Hides this term's classes")
            if let term = group.term {
                Button { model.newClass(inTerm: term.id) } label: {
                    Image(systemName: "plus").font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(WorkspacePalette.muted)
                        .frame(width: 20, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("New Class in \(term.name)")
                .accessibilityLabel("New Class in \(term.name)")
            }
        }
        .padding(.leading, 5).padding(.trailing, 4).padding(.top, 20).padding(.bottom, 4)
        .contextMenu {
            Button(collapsed ? "Expand Term" : "Collapse Term", systemImage: collapsed ? "chevron.down" : "chevron.right") {
                model.setTermCollapsed(group.term?.id, !collapsed)
            }
            Button("Sort Term A to Z", systemImage: "arrow.up.arrow.down") { model.sortTermAToZ(group.term?.id) }
                .disabled(!model.termHasCustomOrder(group.term?.id))
            Divider()
            if let term = group.term {
                Button("New Class…", systemImage: "plus") { model.newClass(inTerm: term.id) }
                Divider()
                Button("Edit Term…") { model.editingTermID = term.id; model.presentedEditor = .editTerm }
                Button(term.archived ? "Unarchive Term" : "Archive Term") {
                    model.mutate { state in
                        if let index = state.terms.firstIndex(where: { $0.id == term.id }) {
                            state.terms[index].archived.toggle()
                        }
                    }
                }
            } else {
                Button("New Class…", systemImage: "plus") { model.presentedEditor = .newClass }
            }
        }
    }

    /// A term's visible class rows as one drop target, gaps included. The rows report their real
    /// frames in this container, and one line marks the gap the class would land in.
    private func termRows(_ group: WorkspaceClassGroup, colors: [UUID: ClassColor]) -> some View {
        let rows = model.sidebarRows(in: group)
        let key = WorkspaceModel.termKey(group.term?.id)
        let space = "class-rows-\(key)"
        let frames = rowFrames[key] ?? [:]
        let shown = (dropGap ?? model.previewDropGap).flatMap { $0.termKey == key ? $0.gap : nil }
        let lineY = shown.flatMap { gap in ClassDropGeometry.lineY(gap: gap, rows: rows.compactMap { frames[$0.id] }) }
        // A folded term shows at most the selected class, so it takes no drops.
        let dropRows = model.isTermCollapsed(group.term?.id) ? [] : rows
        return VStack(alignment: .leading, spacing: 3) {
            ForEach(rows) { course in
                classRow(course, color: colors[course.id])
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(key: ClassRowFramesKey.self, value: [course.id: proxy.frame(in: .named(space))])
                        }
                    }
            }
        }
        .coordinateSpace(name: space)
        .onPreferenceChange(ClassRowFramesKey.self) { rowFrames[key] = $0 }
        .overlay(alignment: .topLeading) {
            if let lineY {
                HStack(spacing: 0) {
                    Circle().strokeBorder(WorkspacePalette.accent, lineWidth: 2).frame(width: 8, height: 8)
                    Rectangle().fill(WorkspacePalette.accent).frame(height: 2)
                }
                .frame(height: 8)
                .offset(y: lineY - 4)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .onDrop(of: [ClassRowDrag.type], delegate: TermRowsDropDelegate(
            termID: group.term?.id, rows: dropRows, frames: frames, model: model,
            dragging: $draggingClassID, indicator: $dropGap))
    }

    /// Clears the insertion line once the mouse button is up, so no line is left behind after a drop
    /// outside the sidebar or a cancelled drag. It never clears `draggingClassID`: the hardware can
    /// report the button up a few milliseconds before the drag session calls `performDrop`, which
    /// still needs the ID. `performDrop` clears it, and the next `onDrag` replaces it. A stale ID
    /// after a cancelled drag is harmless: the drop delegate also requires the app-internal class-row
    /// type, which only LCP's own `onDrag` provides, and `onDrag` sets the ID before that drag starts.
    ///
    /// Build 127: on macOS 26 and later the session's real end is reported (`ClassRowDragSource`),
    /// so this polling runs only on earlier systems.
    private func watchForDragEnd() {
        guard !ClassRowDragSource.reportsSessionEnd else { return }
        let model = model
        let timer = Timer(timeInterval: 0.15, repeats: true) { timer in
            guard NSEvent.pressedMouseButtons & 1 == 0 else { return }
            timer.invalidate()
            Task { @MainActor in
                ClassDragLog.log(.mouseUp, ms: model.classDragStartedAt.map(ClassDragLog.ms(since:)))
                dropGap = nil
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    /// A class row: select, context menu, drag to reorder within its term, VoiceOver move actions.
    private func classRow(_ course: ClassEnrollment, color: ClassColor?) -> some View {
        let subtitle = course.displayLabel == course.title ? nil : course.title
        return row(.classDetail(course.id), title: course.shortLabel, subtitle: subtitle, icon: "book.closed", iconColor: color)
            .contextMenu { ClassMenuItems(model: model, enrollment: course, includeOpen: true) }
            .onDrag {
                draggingClassID = course.id
                model.classDragStarted()
                watchForDragEnd()
                let provider = NSItemProvider()
                // App-internal and this-process only: Finder, other apps and LCP's file and text
                // drop targets don't accept this type.
                provider.registerDataRepresentation(forTypeIdentifier: ClassRowDrag.type.identifier, visibility: .ownProcess) { completion in
                    completion(Data(course.id.uuidString.utf8), nil)
                    return nil
                }
                return provider
            } preview: {
                ClassBadge(course, color: color, font: .system(size: 13, weight: .semibold))
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(WorkspacePalette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .modifier(ClassRowDragSource { operation in
                dropGap = nil
                model.classDragSessionEnded(operation)
            })
            .background {
                if model.recordsPreviewRowFrames {
                    GeometryReader { proxy in
                        Color.clear.onAppear { model.previewRowFrames[course.shortLabel] = proxy.frame(in: .global) }
                    }
                }
            }
            .accessibilityActions {
                if model.canMoveClass(course.id, by: -1) {
                    Button("Move Up") { model.moveClass(course.id, by: -1) }
                }
                if model.canMoveClass(course.id, by: 1) {
                    Button("Move Down") { model.moveClass(course.id, by: 1) }
                }
                if model.termHasCustomOrder(course.termID) {
                    Button("Sort Term A to Z") { model.sortTermAToZ(course.termID) }
                }
            }
    }

    private func row(_ route: WorkspaceRoute, title: String, subtitle: String? = nil,
                     icon: String, iconColor: ClassColor? = nil, count: Int = 0, countLabel: String = "pending") -> some View {
        let selected = model.selection == route
        let fill = selected ? WorkspacePalette.tintSurface : (hoveredRoute == route ? WorkspacePalette.tintSurface.opacity(0.5) : .clear)
        let outline = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let accessibilityName = [title, subtitle, count > 0 ? "\(count) \(countLabel)" : nil].compactMap { $0 }.joined(separator: ", ")
        return Button {
            model.selection = route
            focusedRoute = route
        } label: {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .medium)).frame(width: 24)
                    .foregroundStyle(iconColor.map(WorkspacePalette.classDot) ?? (selected ? WorkspacePalette.accent : WorkspacePalette.muted))
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 13, weight: selected || subtitle != nil ? .semibold : .regular))
                        .foregroundStyle(WorkspacePalette.ink)
                    if let subtitle {
                        Text(subtitle).font(.caption).foregroundStyle(WorkspacePalette.muted).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if count > 0 {
                    Text(count.formatted()).font(.caption.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .foregroundStyle(WorkspacePalette.accent)
                        .background(WorkspacePalette.tintSurface, in: Capsule())
                }
            }
            .padding(.horizontal, 9).padding(.vertical, subtitle == nil ? 8 : 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(fill, in: outline)
            .overlay(alignment: .leading) {
                if selected {
                    Capsule().fill(WorkspacePalette.accent).frame(width: 3, height: 15)
                        .padding(.leading, 4)
                }
            }
            .overlay {
                if focusedRoute == route && keyboardFocus && controlActiveState != .inactive {
                    outline.strokeBorder(WorkspacePalette.accent, lineWidth: 1.5)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(outline)
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hoveredRoute = route } else if hoveredRoute == route { hoveredRoute = nil }
        }
        .focusable(true, interactions: .edit)
        .focused($focusedRoute, equals: route)
        .focusEffectDisabled()
        .accessibilityLabel(accessibilityName)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(subtitle ?? title)
        .id(route)
    }

    private func move(by offset: Int) -> KeyPress.Result {
        let routes = model.sidebarRoutes
        guard let focusedRoute, let index = routes.firstIndex(of: focusedRoute) else { return .ignored }
        let next = index + offset
        if routes.indices.contains(next) {
            self.focusedRoute = routes[next]
            keyboardFocus = true
            model.selection = routes[next]
        }
        return .handled
    }
}

struct WelcomeView: View {
    @ObservedObject var model: WorkspaceModel

    var body: some View {
        let groups = model.visibleClassGroups.filter { !$0.classes.isEmpty }
        let classes = groups.flatMap(\.classes)
        let classByID = Dictionary(uniqueKeysWithValues: classes.map { ($0.id, $0) })
        let materials = model.state.materials.filter { classByID[$0.classID] != nil }
        let classColors = model.classColors
        let materialCounts = Dictionary(grouping: materials, by: \.classID).mapValues(\.count)
        let recent = materials.sorted { $0.createdAt > $1.createdAt }.prefix(5)

        GeometryReader { viewport in
            let gridWidth = min(viewport.size.width, WorkspaceLayout.pageWidth) - 2 * WorkspaceLayout.pageInset
            let columnLimit = max(1, Int((gridWidth + 12) / 206))
            ScrollView {
                VStack(alignment: .leading, spacing: 30) {
                    HStack(alignment: .center, spacing: 16) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Home").workspacePageTitle()
                            if !classes.isEmpty {
                                Text("\(classes.count) \(classes.count == 1 ? "class" : "classes") · \(materials.count) \(materials.count == 1 ? "material" : "materials")")
                                    .font(.callout).foregroundStyle(WorkspacePalette.muted)
                            }
                        }
                        Spacer(minLength: 0)
                        // Formerly the sidebar's "+ Add" menu and Archived checkbox.
                        Toggle(HomeControl.showArchived.title, isOn: $model.showArchived)
                            .toggleStyle(.checkbox)
                            .help("Show archived classes and terms")
                        Button(HomeControl.newTerm.title, systemImage: "calendar.badge.plus") { HomeControl.newTerm.perform(model) }
                            .buttonBorderShape(.capsule).controlSize(.large)
                        if !classes.isEmpty {
                            Button(HomeControl.newClass.title, systemImage: "plus") { HomeControl.newClass.perform(model) }
                                .buttonStyle(.accentProminent).buttonBorderShape(.capsule)
                                .controlSize(.large)
                        }
                    }

                    if classes.isEmpty {
                        emptyLibrary
                    } else {
                        ForEach(groups) { group in
                            VStack(alignment: .leading, spacing: 12) {
                                Text(group.title).font(.headline).accessibilityAddTraits(.isHeader)
                                let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: min(group.classes.count, columnLimit))
                                LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                                    ForEach(group.classes) { enrollment in
                                        HomeClassTile(enrollment: enrollment, color: classColors[enrollment.id] ?? .ink, materialCount: materialCounts[enrollment.id, default: 0]) {
                                            model.selection = .classDetail(enrollment.id)
                                        }
                                        .contextMenu { ClassMenuItems(model: model, enrollment: enrollment, includeOpen: true) }
                                    }
                                }
                            }
                        }
                        if !recent.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Recent materials").font(.headline).accessibilityAddTraits(.isHeader)
                                ForEach(recent) { material in
                                    if let enrollment = classByID[material.classID] {
                                        Divider()
                                        recentMaterial(material, in: enrollment)
                                    }
                                }
                            }
                        }
                    }

                }
                .foregroundStyle(WorkspacePalette.ink)
                .workspacePage()
            }
        }
        .background(WorkspacePalette.canvas)
        .navigationTitle("Home")
    }

    private var emptyLibrary: some View {
        let hasArchivedClasses = !model.state.classes.isEmpty
        return VStack(alignment: .leading, spacing: 12) {
            Image(systemName: "books.vertical")
                .font(.system(size: 24, weight: .medium)).foregroundStyle(WorkspacePalette.accent)
                .accessibilityHidden(true)
            Text(hasArchivedClasses ? "Your classes are archived" : "Add your first class")
                .font(.title2.weight(.semibold))
            if hasArchivedClasses {
                Text("Show archived classes to revisit their materials and lectures.").foregroundStyle(WorkspacePalette.muted)
            }
            HStack {
                if hasArchivedClasses {
                    Button("Show archived classes") { model.showArchived = true }
                }
                Button("New Class…") { model.presentedEditor = .newClass }
                .buttonStyle(.accentProminent).buttonBorderShape(.capsule)
            }.padding(.top, 4)
        }
        .padding(26).frame(maxWidth: .infinity, alignment: .leading)
        .background(WorkspacePalette.surface, in: RoundedRectangle(cornerRadius: 18))
        .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(WorkspacePalette.line) }
    }

    private func recentMaterial(_ material: SourceMaterial, in enrollment: ClassEnrollment) -> some View {
        Button {
            guard let revision = model.state.materialRevisions.first(where: { $0.id == material.currentRevisionID && $0.materialID == material.id }) else {
                model.showClassSection(.materials, for: enrollment.id)
                return
            }
            model.presentedCitation = SourceCitation(
                classID: enrollment.id, sourceKind: "material", sourceID: material.id, revisionID: revision.id,
                payloadSHA256: revision.text?.sha256 ?? revision.original.sha256,
                label: "\(material.title) · revision \(revision.sequence)"
            )
        } label: {
            HStack(spacing: 12) {
                Image(systemName: material.kind == MaterialService.webLinkKind ? "link" : "doc.text")
                    .foregroundStyle(WorkspacePalette.muted)
                    .frame(width: 32, height: 32)
                    .background(WorkspacePalette.surface, in: RoundedRectangle(cornerRadius: 9))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(material.title).font(.body.weight(.medium)).lineLimit(2)
                    ClassBadge(enrollment, color: model.classColor(for: enrollment.id))
                }
                Spacer(minLength: 8)
                Text(material.createdAt, format: .dateTime.month(.abbreviated).day().year())
                    .font(.caption).foregroundStyle(WorkspacePalette.muted)
            }
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open \(material.title) in \(enrollment.shortLabel)")
    }
}

private struct HomeClassTile: View {
    let enrollment: ClassEnrollment
    let color: ClassColor
    let materialCount: Int
    let open: () -> Void
    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        Button(action: open) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 0) {
                    if enrollment.displayLabel == enrollment.title {
                        Image(systemName: "book.closed").font(.headline)
                            .foregroundStyle(.white).padding(.leading, 16).accessibilityHidden(true)
                    } else {
                        Text(enrollment.courseCode)
                            .font(.system(.headline, design: .monospaced, weight: .semibold))
                            .lineLimit(2).foregroundStyle(.white)
                            .padding(.leading, 16).padding(.vertical, 9)
                    }
                    Spacer(minLength: 4)
                    CourseCoverLines().frame(width: 68).clipped()
                }
                .frame(height: 56)
                .background(WorkspacePalette.classCover(color))

                VStack(alignment: .leading, spacing: 9) {
                    Text(enrollment.title).font(.title3.weight(.semibold)).lineLimit(2, reservesSpace: true)
                    HStack {
                        Text(enrollment.archived ? "Archived" : "\(materialCount) \(materialCount == 1 ? "material" : "materials")")
                        Spacer(minLength: 4)
                        Image(systemName: "arrow.up.right").font(.caption2.weight(.semibold)).accessibilityHidden(true)
                    }
                    .font(.caption).foregroundStyle(WorkspacePalette.muted)
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
            }
            .multilineTextAlignment(.leading)
            .background(hovered ? WorkspacePalette.tintSurface : WorkspacePalette.surface)
            .clipShape(shape)
            .overlay { shape.strokeBorder(hovered ? WorkspacePalette.accent : WorkspacePalette.line) }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help("Open \(enrollment.displayLabel)")
    }
}

private struct ClassMenuItems: View {
    @ObservedObject var model: WorkspaceModel
    let enrollment: ClassEnrollment
    let includeOpen: Bool

    var body: some View {
        if includeOpen {
            Button("Open Class", systemImage: "book") { model.selection = .classDetail(enrollment.id) }
        }
        Button("Open Class Planner", systemImage: "sparkles") {
            model.openPlanner(for: enrollment.id)
        }
        Button("Open Class Chat", systemImage: "bubble.left.and.bubble.right") {
            model.openClassChat(for: enrollment.id)
        }
        Divider()
        Button("New Note…", systemImage: "square.and.pencil") {
            model.newNote(for: enrollment.id)
        }
        Button("Import Material…", systemImage: "square.and.arrow.down") { model.importMaterials(for: enrollment.id) }
        ClassDriveFolderActions(model: model, course: enrollment)
        Button("Export Class Context…", systemImage: "square.and.arrow.up") { model.exportContextBundle(for: enrollment.id) }
        Divider()
        Button("Move Up", systemImage: "arrow.up") { model.moveClass(enrollment.id, by: -1) }
            .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            .disabled(!model.canMoveClass(enrollment.id, by: -1))
        Button("Move Down", systemImage: "arrow.down") { model.moveClass(enrollment.id, by: 1) }
            .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            .disabled(!model.canMoveClass(enrollment.id, by: 1))
        Button("Sort Term A to Z", systemImage: "arrow.up.arrow.down") { model.sortTermAToZ(enrollment.termID) }
            .disabled(!model.termHasCustomOrder(enrollment.termID))
        ClassColorMenu(model: model, enrollment: enrollment)
        Divider()
        Button("Edit Class…", systemImage: "pencil") { model.presentedEditor = .editClass(enrollment.id) }
        Button(enrollment.archived ? "Unarchive Class" : "Archive Class", systemImage: "archivebox") {
            let archive = !enrollment.archived
            model.mutate { state in
                guard let index = state.classes.firstIndex(where: { $0.id == enrollment.id }) else {
                    throw DesktopUIError.message("This class is no longer in the library.")
                }
                state.classes[index].archived = archive
            }
            if model.errorMessage == nil && archive && !model.showArchived && model.selectedClassID == enrollment.id {
                model.selection = .home
            }
        }
    }
}

struct ClassContextView: View {
    @ObservedObject var model: WorkspaceModel
    let enrollment: ClassEnrollment
    @State private var expandedMaterial: UUID?
    @State private var selectedRecording: UUID?
    @State private var showUnassigned = false
    private var compactCover: Bool { model.classPageContent == .section(.chat) }

    var body: some View {
        VStack(spacing: 0) {
            courseCover
                .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 10)
            HStack(spacing: 12) {
                CourseSectionPicker(selection: Binding(
                    get: { model.selectedClassSection },
                    set: { model.selectClassSection($0) }))
                ClassSearchField(model: model, classLabel: enrollment.shortLabel)
                    .frame(minWidth: 150, idealWidth: 240, maxWidth: 260)
            }
            // No system focus ring around the whole row: it drew straight edges just
            // outside the tab capsule and the search field. Each control draws its own.
            .focusEffectDisabled()
            .padding(.horizontal, 20).padding(.bottom, 12)
            Group {
                switch model.classPageContent {
                case .search:
                    ClassSearchView(model: model, classID: enrollment.id)
                case .section(.planner):
                    ClassPlannerView(model: model, classID: enrollment.id).id(model.rootURL)
                case .section(.chat):
                    ClassChatView(model: model, classID: enrollment.id).id(model.rootURL)
                case .section(.materials):
                    MaterialLibraryView(model: model, classID: enrollment.id, expandedMaterial: $expandedMaterial)
                case .section(.lectures):
                    LectureLibraryView(model: model, classID: enrollment.id, selectedRecordingID: $selectedRecording, showUnassigned: $showUnassigned)
                case .section(.notes):
                    NotesPage(model: model, classID: enrollment.id)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, 20).padding(.bottom, 16)
        }
        .navigationTitle(enrollment.shortLabel)
    }

    private var courseCover: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .center, spacing: 10) {
                if enrollment.displayLabel != enrollment.title {
                    Text(enrollment.courseCode)
                        .font(.system(.caption, design: .monospaced, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 5))
                }
                if compactCover {
                    Text(enrollment.title)
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                        .help(enrollment.title)
                        .accessibilityAddTraits(.isHeader)
                        .textSelection(.enabled)
                }
                if let term = model.state.terms.first(where: { $0.id == enrollment.termID }) {
                    Text(term.name).font(.callout).foregroundStyle(.white.opacity(0.86))
                }
                if enrollment.archived { Label("Archived", systemImage: "archivebox").font(.caption) }
                Spacer(minLength: 4)
                Menu {
                    ClassMenuItems(model: model, enrollment: enrollment, includeOpen: false)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(WorkspacePalette.ink)
                        .frame(width: 30, height: 26)
                        .contentShape(Capsule())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .tint(WorkspacePalette.accent)
                .fixedSize()
                .padding(.horizontal, 2)
                .background(WorkspacePalette.surface, in: Capsule())
                .overlay { RoundedRectangle(cornerRadius: 40, style: .circular).strokeBorder(WorkspacePalette.line).allowsHitTesting(false) }
                .accessibilityLabel("Class actions")
                .help("Class actions")
            }
            if !compactCover {
                Text(enrollment.title)
                    .font(.system(size: 26, weight: .semibold)).tracking(-0.6)
                    .accessibilityAddTraits(.isHeader)
                    .textSelection(.enabled)
                let details = [enrollment.instructor, enrollment.section, enrollment.sessionDetails ?? "", enrollment.location ?? ""]
                    .filter { !$0.isEmpty }.joined(separator: "  ·  ")
                if !details.isEmpty {
                    Text(details).font(.callout).textSelection(.enabled)
                }
                HStack(spacing: 16) {
                    ForEach(Array(zip(model.classCoverStats(for: enrollment.id), ["doc.on.doc", "note.text", "waveform"])), id: \.0) { stat, symbol in
                        Label(stat, systemImage: symbol)
                    }
                }
                .font(.caption.weight(.medium)).foregroundStyle(.white.opacity(0.85))
                .padding(.top, 2)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, compactCover ? 16 : 20)
        .padding(.vertical, compactCover ? 8 : 13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            WorkspacePalette.classCover(model.classColor(for: enrollment.id) ?? .ink)
                .overlay { LinearGradient(colors: [.black.opacity(0.46), .clear], startPoint: .leading, endPoint: .trailing) }
                .overlay(alignment: .trailing) { CourseCoverLines().frame(maxWidth: 270) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

/// The class search field (formerly the Search Sources tab). ⌘F focuses it; Escape or
/// the clear button empties it and returns to the tab underneath.
struct ClassSearchField: View {
    @ObservedObject var model: WorkspaceModel
    let classLabel: String
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 7) {
            Button { model.focusClassSearch() } label: {
                Image(systemName: "magnifyingglass").foregroundStyle(WorkspacePalette.muted)
            }
            .buttonStyle(.plain)
            .keyboardShortcut("f", modifiers: .command)
            .accessibilityLabel("Search \(classLabel)")
            .help("Search this class (⌘F)")
            TextField("Search class", text: $model.searchText)
                .textFieldStyle(.plain)
                .focused($focused)
                .onSubmit { model.runSearch() }
                .onExitCommand { model.escapeClassSearch() }
                .onKeyPress(.escape) { model.escapeClassSearch(); return .handled }
                .accessibilityLabel("Search \(classLabel)'s materials, lectures, and notes")
            if !model.searchText.isEmpty {
                Button { clear() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(WorkspacePalette.muted)
                    .accessibilityLabel("Clear class search")
                    .help("Clear search")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(WorkspacePalette.surface, in: Capsule())
        .overlay {
            RoundedRectangle(cornerRadius: 40, style: .circular)
                .strokeBorder(focused ? WorkspacePalette.accent : WorkspacePalette.line, lineWidth: focused ? 1.5 : 1)
                .allowsHitTesting(false)
        }
        // The model owns focus so ⌘F and Escape work the same from menus, keys and tests.
        .onChange(of: model.classSearchFocused) { _, wanted in if focused != wanted { focused = wanted } }
        .onChange(of: focused) { _, now in if model.classSearchFocused != now { model.classSearchFocused = now } }
        .onAppear { if model.classSearchFocused { focused = true } }
    }

    private func clear() {
        model.escapeClassSearch()
    }
}
