import AppKit
import SwiftUI
import UniformTypeIdentifiers
import LCPContextCore

/// Build 123: the student's class order, collapsible terms and the Colour menu.
extension WorkspaceModel {
    // MARK: Order

    /// Classes shown in a term's list: archived ones only with Show Archived.
    func isListed(_ course: ClassEnrollment) -> Bool { showArchived || !course.archived }

    private func applyPositions(_ positions: [UUID: Int?]) {
        mutate { state in
            for index in state.classes.indices {
                if let position = positions[state.classes[index].id] { state.classes[index].sidebarPosition = position }
            }
        }
    }

    func canMoveClass(_ id: UUID, by delta: Int) -> Bool {
        ClassOrder.canMove(id, by: delta, in: state.classes, visible: isListed)
    }

    /// Move Up (-1) or Move Down (+1) within the class's term. One save.
    @discardableResult
    func moveClass(_ id: UUID, by delta: Int) -> Bool {
        guard let positions = ClassOrder.positions(moving: id, by: delta, in: state.classes, visible: isListed) else { return false }
        applyPositions(positions)
        return errorMessage == nil
    }

    /// A dropped class row. Refused (false, nothing saved) in another term or onto itself.
    @discardableResult
    func dropClass(_ id: UUID, onto target: UUID, after: Bool) -> Bool {
        guard let positions = ClassOrder.positions(dropping: id, onto: target, after: after, in: state.classes) else { return false }
        applyPositions(positions)
        return errorMessage == nil
    }

    /// Sort Term A to Z: clears the term's saved order.
    func sortTermAToZ(_ termID: UUID?) {
        applyPositions(ClassOrder.clearedPositions(termID: termID, in: state.classes))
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

/// The drag type for a sidebar class row. App-internal: nothing outside LCP's sidebar accepts it.
enum ClassRowDrag {
    static let type = UTType(exportedAs: "org.lcp.desktop.class-row")
}

struct ClassDropIndicator: Equatable {
    let classID: UUID
    let after: Bool
}

/// Drops on a class row: the dragged class lands before or after it, within the same term only.
struct ClassRowDropDelegate: DropDelegate {
    let target: ClassEnrollment
    let rowHeight: CGFloat
    let model: WorkspaceModel
    @Binding var dragging: UUID?
    @Binding var indicator: ClassDropIndicator?

    private var draggedClass: ClassEnrollment? {
        dragging.flatMap { id in model.state.classes.first { $0.id == id } }
    }

    func validateDrop(info: DropInfo) -> Bool {
        guard info.hasItemsConforming(to: [ClassRowDrag.type]), let dragged = draggedClass else { return false }
        return dragged.id != target.id && dragged.termID == target.termID
    }

    func dropEntered(info: DropInfo) { update(info) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard validateDrop(info: info) else {
            if indicator?.classID == target.id { indicator = nil }
            return DropProposal(operation: .forbidden)
        }
        update(info)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        if indicator?.classID == target.id { indicator = nil }
    }

    func performDrop(info: DropInfo) -> Bool {
        defer { indicator = nil; dragging = nil }
        guard validateDrop(info: info), let dragged = draggedClass else { return false }
        return model.dropClass(dragged.id, onto: target.id, after: info.location.y > rowHeight / 2)
    }

    private func update(_ info: DropInfo) {
        guard validateDrop(info: info) else { return }
        let next = ClassDropIndicator(classID: target.id, after: info.location.y > rowHeight / 2)
        if indicator != next { indicator = next }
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
