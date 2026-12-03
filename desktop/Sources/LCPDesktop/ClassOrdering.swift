import AppKit
import SwiftUI
import UniformTypeIdentifiers
import LCPContextCore

/// Build 123: the student's class order, collapsible terms and the Colour menu.
extension WorkspaceModel {
    // MARK: Order

    /// Classes shown in a term's list: archived ones only with Show Archived.
    func isListed(_ course: ClassEnrollment) -> Bool { showArchived || !course.archived }

    /// Shows a new order at once and saves it after SwiftUI has drawn it (builds 125 and 127).
    /// Reorders made before the save starts are saved together, in order, so the last one wins.
    /// A failed save puts the saved order back and shows the error, as `mutate` does.
    private func reorder(_ positions: [UUID: Int?], termID: UUID?, trigger: ClassDragLog.Trigger? = nil) {
        let order = PendingClassOrder(termID: termID, positions: positions)
        pendingClassOrders.append(order)
        let start = ClassDragLog.now(), cpuStart = ClassDragLog.threadCPU()
        state = order.applied(to: state)
        ClassDragLog.log(.orderApplied, ms: ClassDragLog.ms(since: start), count: pendingClassOrders.count, trigger: trigger)
        RenderTick.afterCommit { [weak self] in
            let elapsed = ClassDragLog.ms(since: start), cpu = ClassDragLog.threadCPU() - cpuStart
            self?.lastOrderRenderMilliseconds = elapsed
            self?.lastOrderRenderCPUMilliseconds = cpu
            ClassDragLog.log(.orderRendered, ms: elapsed, cpuMs: cpu)
        }
        scheduleClassOrderSave()
    }

    /// One save for every reorder waiting, started only after the new order has been drawn.
    private func scheduleClassOrderSave() {
        guard !classOrderSaveQueued else { return }
        classOrderSaveQueued = true
        let previous = classOrderSaveTask
        classOrderSaveTask = Task { @MainActor [weak self] in
            await previous?.value
            // Let SwiftUI draw the new order, plus one frame, before any save work on the main actor.
            await RenderTick.afterCommit()
            try? await Task.sleep(for: .milliseconds(16))
            self?.saveClassOrders()
        }
    }

    private func saveClassOrders() {
        classOrderSaveQueued = false
        // Already saved by `flushPendingClassOrders` (on quit) when empty.
        let orders = pendingClassOrders
        guard !orders.isEmpty, let repository else { return }
        let saved = Set(orders.map(\.id))
        let start = ClassDragLog.now()
        ClassDragLog.log(.saveStarted, count: orders.count)
        do {
            try classOrderSaveFault?()
            let before = repository.state.revision
            try repository.update { state in state = orders.reduce(state) { $1.applied(to: $0) } }
            // Only when nothing else was saved in between (`update` reads storage first).
            lastClassOrderSaveRevisions = repository.state.revision == before + 1 ? (before, repository.state.revision) : nil
            pendingClassOrders.removeAll { saved.contains($0.id) }
            classOrderSaveCount += 1
            adoptRepositoryState()
            lastOrderSaveMilliseconds = ClassDragLog.ms(since: start)
            ClassDragLog.log(.saveFinished, ms: lastOrderSaveMilliseconds, count: orders.count)
        } catch {
            pendingClassOrders.removeAll { saved.contains($0.id) }
            adoptRepositoryState()
            errorMessage = error.localizedDescription
            ClassDragLog.log(.saveFailed, ms: ClassDragLog.ms(since: start), count: orders.count)
        }
    }

    /// Saves every reorder still waiting, now and in order, including a dropped order not yet shown.
    /// Called when LCP is about to quit or relaunch (⌘Q, Install and Relaunch), so a reorder made
    /// just before isn't lost.
    func flushPendingClassOrders() {
        applyQueuedClassDrop(trigger: .quit)
        saveClassOrders()
    }

    // MARK: Drops (build 127)

    /// Records a class dropped into a gap, to show and save once the drag session has ended and
    /// AppKit has removed the drag image. Nothing changes now: `performDrop` only validates and
    /// records. Refused (false) for another term, a gap beside the class, or an out-of-range gap.
    @discardableResult
    func queueClassDrop(_ id: UUID, toGap gap: Int, termID: UUID?) -> Bool {
        guard let positions = ClassOrder.positions(moving: id, toGap: gap, termID: termID, in: state.classes, visible: isListed) else { return false }
        // A drop still waiting (a very quick second drag) is shown first, so drops apply in order.
        applyQueuedClassDrop(trigger: .fallback)
        let drop = QueuedClassDrop(termID: termID, positions: positions)
        queuedClassDrop = drop
        // If the session's end never arrives (or isn't reported before macOS 26), show it anyway.
        let fallback = ClassRowDragSource.reportsSessionEnd ? Self.classDropFallbackAfterEnd : Self.classDropFallback
        DispatchQueue.main.asyncAfter(deadline: .now() + fallback) { [weak self] in
            MainActor.assumeIsolated { self?.applyQueuedClassDrop(id: drop.id, trigger: .fallback) }
        }
        return true
    }

    /// Whether a revision change is exactly the last class order save, which changed only order.
    func isClassOrderSave(from old: UInt64, to new: UInt64) -> Bool {
        guard let revisions = lastClassOrderSaveRevisions else { return false }
        return revisions.before == old && revisions.after == new
    }

    /// Before macOS 26 the session's end isn't reported: show the order two frames after the drop.
    static let classDropFallback: TimeInterval = 0.032
    /// With the session's end reported, a safety net only.
    static let classDropFallbackAfterEnd: TimeInterval = 0.25

    /// A class row's drag began (logging only).
    func classDragStarted() {
        classDragStartedAt = ClassDragLog.now()
        ClassDragLog.log(.dragStarted)
    }

    /// The drag session ended and its image is gone (macOS 26 and later): show a dropped order on
    /// the next run-loop turn, one frame later.
    func classDragSessionEnded(_ operation: ClassDragLog.Operation) {
        ClassDragLog.log(.sessionEnded, ms: classDragStartedAt.map(ClassDragLog.ms(since:)), operation: operation)
        guard let drop = queuedClassDrop else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
            MainActor.assumeIsolated { self?.applyQueuedClassDrop(id: drop.id, trigger: .sessionEnd) }
        }
    }

    /// Shows (and schedules the save of) the dropped order waiting, if any — or only the one with `id`.
    func applyQueuedClassDrop(id: UUID? = nil, trigger: ClassDragLog.Trigger) {
        guard let drop = queuedClassDrop, id == nil || drop.id == id else { return }
        queuedClassDrop = nil
        reorder(drop.positions, termID: drop.termID, trigger: trigger)
    }

    /// The saved state with the reorders still waiting to save laid over it.
    func applyingPendingClassOrders(to saved: ContextState) -> ContextState {
        pendingClassOrders.reduce(saved) { $1.applied(to: $0) }
    }

    /// Waits until every reorder made so far has been saved (or failed).
    func pendingClassOrderSaves() async {
        while let task = classOrderSaveTask {
            await task.value
            if pendingClassOrders.isEmpty { break }
        }
    }

    func canMoveClass(_ id: UUID, by delta: Int) -> Bool {
        ClassOrder.canMove(id, by: delta, in: state.classes, visible: isListed)
    }

    /// Move Up (-1) or Move Down (+1) within the class's term. One save.
    @discardableResult
    func moveClass(_ id: UUID, by delta: Int) -> Bool {
        guard let positions = ClassOrder.positions(moving: id, by: delta, in: state.classes, visible: isListed) else { return false }
        reorder(positions, termID: state.classes.first { $0.id == id }?.termID)
        return true
    }

    /// A class dropped into a gap of its term's visible rows (gap k is between row k−1 and row k).
    /// Refused (false, nothing saved) for another term, a gap beside the class, or an out-of-range gap.
    @discardableResult
    func dropClass(_ id: UUID, toGap gap: Int, termID: UUID?) -> Bool {
        guard let positions = ClassOrder.positions(moving: id, toGap: gap, termID: termID, in: state.classes, visible: isListed) else { return false }
        reorder(positions, termID: termID)
        return true
    }

    /// Sort Term A to Z: clears the term's saved order.
    func sortTermAToZ(_ termID: UUID?) {
        reorder(ClassOrder.clearedPositions(termID: termID, in: state.classes), termID: termID)
    }

    func termHasCustomOrder(_ termID: UUID?) -> Bool {
        state.classes.contains { $0.termID == termID && $0.sidebarPosition != nil }
    }

    // MARK: Colour

    /// Sets (or with nil, clears to Automatic) a class's colour. One save.
    func setClassColor(_ id: UUID, _ colour: ClassColor?) {
        mutate { state in
            guard let index = state.classes.firstIndex(where: { $0.id == id }) else {
                throw DesktopUIError.message("This class is no longer in the library.")
            }
            state.classes[index].color = colour?.rawValue
        }
    }

    /// The colour a class gets with Automatic.
    func automaticClassColor(_ id: UUID) -> ClassColor {
        var classes = state.classes
        if let index = classes.firstIndex(where: { $0.id == id }) { classes[index].color = nil }
        return ClassColor.assignments(for: classes)[id] ?? .cobalt
    }

    // MARK: Collapsed terms

    static func collapsedTermsKey(for root: URL) -> String {
        "LCPDesktop.collapsedTerms.\(root.standardizedFileURL.path)"
    }

    static func termKey(_ termID: UUID?) -> String { termID?.uuidString ?? "no-term" }

    /// A device preference, kept per library. Demo and temporary libraries keep it in memory only.
    var persistsDevicePreferences: Bool {
        guard !isDemoProfile else { return false }
        let path = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
        let temporary = [URL(fileURLWithPath: "/tmp"), URL(fileURLWithPath: "/private/tmp"), FileManager.default.temporaryDirectory]
            .map { $0.resolvingSymlinksInPath().standardizedFileURL.path }
        return !temporary.contains { path.hasPrefix($0 + "/") || path == $0 }
    }

    var collapsedTermKeys: Set<String> {
        let key = Self.collapsedTermsKey(for: rootURL)
        if persistsDevicePreferences { return Set(devicePreferences.stringArray(forKey: key) ?? []) }
        return memoryCollapsedTerms[key] ?? []
    }

    func isTermCollapsed(_ termID: UUID?) -> Bool { collapsedTermKeys.contains(Self.termKey(termID)) }

    func setTermCollapsed(_ termID: UUID?, _ collapsed: Bool) {
        var keys = collapsedTermKeys
        if collapsed { keys.insert(Self.termKey(termID)) } else { keys.remove(Self.termKey(termID)) }
        objectWillChange.send()
        let key = Self.collapsedTermsKey(for: rootURL)
        if persistsDevicePreferences { devicePreferences.set(keys.sorted(), forKey: key) } else { memoryCollapsedTerms[key] = keys }
    }

    /// The rows a term shows: all its listed classes, or when collapsed only the selected class,
    /// so the selection is never hidden.
    func sidebarRows(in group: WorkspaceClassGroup) -> [ClassEnrollment] {
        guard isTermCollapsed(group.term?.id) else { return group.classes }
        return group.classes.filter { $0.id == selectedClassID }
    }
}

/// One reorder: positions for the classes of one term. Applied only to classes still in that term,
/// so a class moved to another term meanwhile keeps the place it has there.
/// A drop recorded by `performDrop`, shown after the drag session ends (build 127).
struct QueuedClassDrop {
    let id = UUID()
    let termID: UUID?
    let positions: [UUID: Int?]
}

struct PendingClassOrder: Equatable {
    let id = UUID()
    let termID: UUID?
    let positions: [UUID: Int?]

    func applied(to state: ContextState) -> ContextState {
        var state = state
        for index in state.classes.indices where state.classes[index].termID == termID {
            if let position = positions[state.classes[index].id] { state.classes[index].sidebarPosition = position }
        }
        return state
    }
}

/// The drag type for a sidebar class row. App-internal: nothing outside LCP's sidebar accepts it.
enum ClassRowDrag {
    static let type = UTType(exportedAs: "org.lcp.desktop.class-row")
}

/// Where a dragged class would land: a gap in one term's list of visible rows.
struct ClassDropGap: Equatable {
    let termKey: String
    let gap: Int
}

/// Maps the pointer to a gap between rows, from the rows' real frames (top to bottom, in the rows'
/// container). Gap k is between row k−1 and row k; each row's midpoint is the boundary, so the
/// spacing between two rows belongs to the gap between them.
enum ClassDropGeometry {
    static func gap(at y: CGFloat, rows: [CGRect]) -> Int {
        rows.filter { $0.midY <= y }.count
    }

    /// The line's centre: the top edge for gap 0, the bottom edge for gap n, otherwise the middle
    /// of the spacing between the two rows.
    static func lineY(gap: Int, rows: [CGRect]) -> CGFloat? {
        guard !rows.isEmpty, (0...rows.count).contains(gap) else { return nil }
        if gap == 0 { return rows[0].minY }
        if gap == rows.count { return rows[rows.count - 1].maxY }
        return (rows[gap - 1].maxY + rows[gap].minY) / 2
    }
}

/// Collects class row frames in their term's container.
struct ClassRowFramesKey: PreferenceKey {
    static var defaultValue: [UUID: CGRect] { [:] }
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// One drop target per term: its whole list of visible class rows, gaps included. Only a class from
/// the same term is accepted; the gaps beside it show no line and drop nothing.
struct TermRowsDropDelegate: DropDelegate {
    let termID: UUID?
    let rows: [ClassEnrollment]
    let frames: [UUID: CGRect]
    let model: WorkspaceModel
    @Binding var dragging: UUID?
    @Binding var indicator: ClassDropGap?

    private var termKey: String { WorkspaceModel.termKey(termID) }

    /// The gap under the pointer, or nil when the drag isn't for this term or wouldn't move anything.
    func targetGap(_ info: DropInfo) -> Int? {
        Self.targetGap(dragging: dragging, isClassRow: info.hasItemsConforming(to: [ClassRowDrag.type]),
                       y: info.location.y, rows: rows, frames: frames)
    }

    /// The drop decision on its own. It depends on the dragged class and the pointer, never on the
    /// insertion line, so a line already cleared by the mouse-up watcher can't refuse a drop.
    static func targetGap(dragging: UUID?, isClassRow: Bool, y: CGFloat, rows: [ClassEnrollment], frames: [UUID: CGRect]) -> Int? {
        guard isClassRow, let dragging, let index = rows.firstIndex(where: { $0.id == dragging }) else { return nil }
        let rects = rows.compactMap { frames[$0.id] }
        guard rects.count == rows.count else { return nil }
        let gap = ClassDropGeometry.gap(at: y, rows: rects)
        return ClassOrder.isNoOpGap(gap, draggedIndex: index) ? nil : gap
    }

    func validateDrop(info: DropInfo) -> Bool {
        guard info.hasItemsConforming(to: [ClassRowDrag.type]), let dragging else { return false }
        return rows.contains { $0.id == dragging }
    }

    func dropEntered(info: DropInfo) { update(info) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        update(info)
        return DropProposal(operation: targetGap(info) == nil ? .forbidden : ClassRowDragSource.acceptedOperation)
    }

    func dropExited(info: DropInfo) { clear() }

    /// The minimum while AppKit ends the drag (build 127): work out the gap, record the move and
    /// return. The order is shown and saved after the session ends (`queueClassDrop`).
    func performDrop(info: DropInfo) -> Bool {
        let start = ClassDragLog.now()
        ClassDragLog.log(.dropEntered, ms: model.classDragStartedAt.map(ClassDragLog.ms(since:)))
        defer { clear(); dragging = nil }
        guard let gap = targetGap(info), let dragging else {
            ClassDragLog.log(.dropRefused, ms: ClassDragLog.ms(since: start))
            return false
        }
        let accepted = model.queueClassDrop(dragging, toGap: gap, termID: termID)
        ClassDragLog.log(accepted ? .dropReturned : .dropRefused, ms: ClassDragLog.ms(since: start))
        return accepted
    }

    private func update(_ info: DropInfo) {
        let next = targetGap(info).map { ClassDropGap(termKey: termKey, gap: $0) }
        if next == nil { clear() } else if indicator != next { indicator = next }
    }

    private func clear() {
        if indicator?.termKey == termKey { indicator = nil }
    }
}

/// "Colour" in a class's context menu: Automatic (showing the colour it gives) and the palette,
/// each with a real swatch and its name, with a checkmark on the current choice.
struct ClassColorMenu: View {
    @ObservedObject var model: WorkspaceModel
    let enrollment: ClassEnrollment

    var body: some View {
        let automatic = model.automaticClassColor(enrollment.id)
        let current = enrollment.color.flatMap(ClassColor.init(rawValue:))
        Menu {
            Picker("Colour", selection: Binding<ClassColor?>(get: { current }, set: { model.setClassColor(enrollment.id, $0) })) {
                Label { Text("Automatic (\(automatic.name))") } icon: { Image(nsImage: ClassSwatchImage.image(for: automatic)) }
                    .tag(ClassColor?.none)
                ForEach(ClassColor.allCases, id: \.self) { colour in
                    Label { Text(colour.name) } icon: { Image(nsImage: ClassSwatchImage.image(for: colour)) }
                        .tag(ClassColor?.some(colour))
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Label("Colour", systemImage: "paintpalette")
        }
    }
}

/// A small filled circle in a class colour, as a non-template image so menus draw it in colour.
enum ClassSwatchImage {
    @MainActor private static var cache: [String: NSImage] = [:]

    @MainActor static func image(for colour: ClassColor) -> NSImage {
        let dark = NSApp?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let key = colour.rawValue + (dark ? "-dark" : "-light")
        if let cached = cache[key] { return cached }
        let entry = WorkspacePalette.classPalette(colour)
        let hex = dark ? entry.dot.dark : entry.cover.light
        let image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                    blue: CGFloat(hex & 255) / 255, alpha: 1).setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
        image.isTemplate = false
        cache[key] = image
        return image
    }
}

// MARK: Appearance

/// Settings → General → Appearance (build 123). An app preference in UserDefaults, not library data.
enum AppAppearance: String, CaseIterable, Identifiable {
    case system, light, dark

    static let defaultsKey = "LCPDesktop.appearance"
    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: "Match System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    /// The app-wide appearance: nil follows the system.
    var appearanceName: NSAppearance.Name? {
        switch self {
        case .system: nil
        case .light: .aqua
        case .dark: .darkAqua
        }
    }

    static func stored(in defaults: UserDefaults) -> AppAppearance {
        defaults.string(forKey: defaultsKey).flatMap(AppAppearance.init(rawValue:)) ?? .system
    }
}

extension WorkspaceModel {
    /// The Appearance setting. Demo and temporary libraries keep it in memory only.
    var appearancePreference: AppAppearance {
        get { persistsDevicePreferences ? AppAppearance.stored(in: devicePreferences) : (memoryAppearance ?? .system) }
        set {
            objectWillChange.send()
            if persistsDevicePreferences { devicePreferences.set(newValue.rawValue, forKey: AppAppearance.defaultsKey) }
            else { memoryAppearance = newValue }
            applyAppearance()
        }
    }

    /// Applies the setting to the whole app through `NSApp.appearance`, so windows, Settings, sheets,
    /// alerts, panels and menus all follow it at once. Synthetic previews' fixed scheme wins.
    func applyAppearance() {
        guard !previewOwnsAppearance, let app = NSApp else { return }
        app.appearance = appearancePreference.appearanceName.flatMap(NSAppearance.init(named:))
    }
}
