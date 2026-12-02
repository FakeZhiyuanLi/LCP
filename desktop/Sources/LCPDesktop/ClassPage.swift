import Foundation
import LCPContextCore
import LCPContextServices

/// What the class page shows below its header: a tab, or class search results while the
/// search field has text. Search never replaces the selected tab, so clearing it returns there.
enum ClassPageContent: Equatable {
    case section(CourseSection)
    case search
}

extension WorkspaceModel {
    var classPageContent: ClassPageContent {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .section(selectedClassSection) : .search
    }

    /// Choosing a tab leaves class search.
    func selectClassSection(_ section: CourseSection) {
        clearClassSearch()
        selectedClassSection = section
    }

    func clearClassSearch() {
        searchText = ""
        resetSearchResults()
    }

    /// ⌘F: focus the class search field.
    func focusClassSearch() { classSearchFocused = true }

    /// Escape in the field: clear the search, return to the tab underneath, and leave the field.
    func escapeClassSearch() {
        clearClassSearch()
        classSearchFocused = false
    }

    func resetSearchResults() {
        searchResults = []; searchHasRun = false; searchOmissions = []
        searchTotal = 0; searchOffset = 0; searchNextOffset = nil
    }

    /// Opens a class on one of its tabs.
    func showClassSection(_ section: CourseSection, for classID: UUID) {
        guard state.classes.contains(where: { $0.id == classID }) else { return }
        selectedClassSection = section
        selection = .classDetail(classID)
        clearClassSearch()
    }

    /// The class menu's "New Note…": opens Notes and the note editor.
    func newNote(for classID: UUID) {
        showClassSection(.notes, for: classID)
        presentedEditor = .newActivity
    }

    /// The former Coursework tab is part of Plan.
    func openCoursework(for classID: UUID) { showClassSection(.planner, for: classID) }

    /// The former Capture tab is the Record control in the Lectures header.
    func openClassRecording(for classID: UUID) { showClassSection(.lectures, for: classID) }

    /// The former Search Sources tab is the class search field.
    func openClassSearch(for classID: UUID, query: String) {
        if selectedClassID != classID { selection = .classDetail(classID) }
        resetSearchResults()
        searchText = query
    }

    func classCoverStats(for classID: UUID) -> [String] {
        func count(_ value: Int, _ one: String, _ many: String) -> String { "\(value) \(value == 1 ? one : many)" }
        return [
            count(state.materials.filter { $0.classID == classID }.count, "material", "materials"),
            count(state.activities.filter { $0.classID == classID }.count, "note", "notes"),
            count(state.recordings.filter { $0.classID == classID && !$0.isRemovedByUser }.count, "lecture", "lectures")
        ]
    }
}

// MARK: Plan · coursework

enum ClassCourseworkAction: CaseIterable {
    case refreshCanvas, addCoursework, universityServices

    var title: String {
        switch self {
        case .refreshCanvas: "Refresh Canvas"
        case .addCoursework: "Add Coursework…"
        case .universityServices: "University Services…"
        }
    }

    var symbol: String {
        switch self {
        case .refreshCanvas: "arrow.clockwise"
        case .addCoursework: "plus"
        case .universityServices: "building.columns"
        }
    }
}

/// The class's coursework, listed once: items the planner focuses on first, in its order,
/// then the rest. A focused Canvas listing without a saved item appears as its own row.
struct ClassCourseworkList: Equatable {
    struct Row: Identifiable, Equatable {
        let id: UUID
        let title: String
        let item: CourseworkItem?
        let focus: PlannerSource?
    }

    let focused: [Row]
    let others: [Row]

    init(items: [CourseworkItem], focus: [PlannerSource]) {
        var remaining = items
        var focused: [Row] = []
        for source in focus {
            let matches = remaining.filter { $0.id == source.id || $0.sourceCitation?.sourceID == source.id }
            if matches.isEmpty {
                guard !focused.contains(where: { $0.id == source.id }) else { continue }
                focused.append(Row(id: source.id, title: source.title, item: nil, focus: source))
            } else {
                remaining.removeAll { item in matches.contains { $0.id == item.id } }
                focused += matches.map { Row(id: $0.id, title: $0.title, item: $0, focus: source) }
            }
        }
        self.focused = focused
        others = remaining.map { Row(id: $0.id, title: $0.title, item: $0, focus: nil) }
    }
}

// MARK: Materials

enum MaterialAddAction: Equatable {
    case importFiles, addWebLink, universityServices, setUpDriveFolder, retryDriveFolder

    var title: String {
        switch self {
        case .importFiles: "Import Files…"
        case .addWebLink: "Add Web Link…"
        case .universityServices: "University Services…"
        case .setUpDriveFolder: "Set Up Google Drive Folder"
        case .retryDriveFolder: "Retry Folder Setup"
        }
    }

    var symbol: String {
        switch self {
        case .importFiles: "doc.badge.plus"
        case .addWebLink: "link"
        case .universityServices: "building.columns"
        case .setUpDriveFolder: "folder.badge.plus"
        case .retryDriveFolder: "arrow.clockwise"
        }
    }

    static func actions(for course: ClassEnrollment) -> [Self] {
        var actions: [Self] = [.importFiles, .addWebLink, .universityServices]
        if course.driveFolder == nil { actions.append(.setUpDriveFolder) }
        else if course.driveFolder?.folderID == nil { actions.append(.retryDriveFolder) }
        return actions
    }
}

/// The Materials tab's Drive line. It appears only for a linked folder or a setup in progress
/// or needing attention; an unlinked class shows setup in the Add menu instead.
enum ClassDriveFolderLine: Equatable {
    case linked(name: String, url: URL?)
    case needsAttention(status: String)

    init?(course: ClassEnrollment, status: String) {
        guard let folder = course.driveFolder else { return nil }
        if let id = folder.folderID {
            self = .linked(name: status, url: Self.folderURL(id))
        } else {
            self = .needsAttention(status: status)
        }
    }

    static func folderURL(_ id: String) -> URL? {
        guard id.range(of: #"\A[A-Za-z0-9_-]+\z"#, options: .regularExpression) != nil else { return nil }
        return URL(string: "https://drive.google.com/drive/folders/" + id)
    }
}
