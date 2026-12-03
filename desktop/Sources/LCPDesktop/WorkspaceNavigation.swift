import Foundation
import LCPContextCore

/// The workspace's pages. The sidebar shows Home, Chat, Planner and Connections above
/// the term groups. Recording Options (formerly the Capture page) is a sheet, not a page.
enum WorkspaceRoute: Hashable, Codable {
    case home, chat, planner, connections
    case classDetail(UUID)

    /// Reads the current form and every form saved before the four-row sidebar.
    init(from decoder: Decoder) throws {
        self = try SavedWorkspaceRoute(from: decoder).route
    }
}

/// Where a merged page opens when an old route asked for one of its parts.
enum WorkspaceRouteFocus: Equatable {
    case savedChats, proposals
}

enum ConnectionsFocus: Equatable {
    case proposals, university, agents
}

/// A saved route from `window-context.json`, including the routes of the eight-row sidebar.
/// Only the current form is written (`WorkspaceRoute`'s synthesized encoding).
struct SavedWorkspaceRoute: Decodable, Equatable {
    let route: WorkspaceRoute
    let focus: WorkspaceRouteFocus?

    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        guard container.allKeys.count == 1, let key = container.allKeys.first else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Expected one workspace route."))
        }
        switch key.stringValue {
        case "home", "welcome": (route, focus) = (.home, nil)
        case "chat", "universityChat": (route, focus) = (.chat, nil)
        case "chatHistory": (route, focus) = (.chat, .savedChats)
        case "planner": (route, focus) = (.planner, nil)
        case "connections", "universityConnections": (route, focus) = (.connections, nil)
        case "review": (route, focus) = (.connections, .proposals)
        // The Capture page became the Recording Options sheet; never pop a sheet at launch.
        case "capture": (route, focus) = (.home, nil)
        case "classDetail":
            let values = try container.nestedContainer(keyedBy: Key.self, forKey: key)
            (route, focus) = (.classDetail(try values.decode(UUID.self, forKey: Key(stringValue: "_0"))), nil)
        default:
            throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "Unknown workspace route.")
        }
    }
}

/// The four rows at the top of the sidebar.
struct WorkspaceSidebarItem: Equatable {
    let route: WorkspaceRoute
    let title: String
    let symbol: String

    static let primary: [Self] = [
        Self(route: .home, title: "Home", symbol: "house"),
        Self(route: .chat, title: "Chat", symbol: "bubble.left.and.bubble.right"),
        Self(route: .planner, title: "Planner", symbol: "sparkles"),
        Self(route: .connections, title: "Connections", symbol: "link"),
    ]
}

extension WorkspaceSidebarItem {
    /// Below the class list: Settings, then the version footer.
    static let footer = ["Settings"]
}

/// Home's header controls (formerly the sidebar's "+ Add" menu and Archived checkbox).
enum HomeControl: CaseIterable {
    case showArchived, newTerm, newClass

    var title: String {
        switch self {
        case .showArchived: "Show Archived"
        case .newTerm: "New Term…"
        case .newClass: "New Class"
        }
    }

    @MainActor func perform(_ model: WorkspaceModel) {
        switch self {
        case .showArchived: model.showArchived.toggle()
        case .newTerm: model.presentedEditor = .newTerm
        case .newClass: model.presentedEditor = .newClass
        }
    }
}

/// The View menu's page items (plus Class Planner while a class is open).
enum WorkspaceViewMenuItem: CaseIterable {
    case home, chat, planner, connections, recordingOptions

    var title: String {
        switch self {
        case .home: "Home"
        case .chat: "Chat"
        case .planner: "Planner"
        case .connections: "Connections"
        case .recordingOptions: "Recording Options…"
        }
    }

    var symbol: String {
        switch self {
        case .home: "house"
        case .chat: "bubble.left.and.bubble.right"
        case .planner: "sparkles"
        case .connections: "link"
        case .recordingOptions: "mic"
        }
    }
}

/// The Connections page shows proposals at the top only while some are pending,
/// or while the user asked to see reviewed ones.
enum ConnectionsPageContent {
    static func showsProposals(state: ContextState, showingReviewed: Bool) -> Bool {
        state.proposals.contains { $0.state == "pending" } || (showingReviewed && !state.proposals.isEmpty)
    }
}

extension WorkspaceModel {
    var pendingProposalCount: Int { state.proposals.filter { $0.state == "pending" }.count }

    /// The order arrow keys walk in the sidebar.
    var sidebarRoutes: [WorkspaceRoute] {
        WorkspaceSidebarItem.primary.map(\.route) + visibleClassGroups.flatMap { sidebarRows(in: $0).map { .classDetail($0.id) } }
    }

    func showHome() { selection = .home }

    /// University chat; `savedChats` also opens the saved-chats column (formerly Chat History).
    func showChat(savedChats: Bool = false) {
        if savedChats { chatHistoryShown = true }
        selection = .chat
    }

    /// The merged Connections page: university accounts, transcription, class resources,
    /// agent grants and providers, and proposals waiting for review.
    func showConnections(_ focus: ConnectionsFocus? = nil) {
        connectionsFocus = focus
        selection = .connections
    }

    /// Opens the BYOK editor where you are, as before.
    func addBYOKProvider() { presentedEditor = .newBYOKProvider }

    func newClass(inTerm termID: UUID) { presentedEditor = .newClassInTerm(termID) }

    /// Adds a class, or applies an edit if the class is unchanged since the editor opened.
    /// Returns the saved class, or nil with `errorMessage` set.
    @discardableResult
    func saveClass(_ draft: ClassEnrollment, existing: ClassEnrollment?) -> ClassEnrollment? {
        var enrollment = draft
        errorMessage = nil
        mutate { state in
            if let index = state.classes.firstIndex(where: { $0.id == enrollment.id }) {
                var baseline = existing
                baseline?.driveFolder = state.classes[index].driveFolder
                // Reordering the sidebar while the editor is open isn't a conflicting edit.
                baseline?.sidebarPosition = state.classes[index].sidebarPosition
                guard state.classes[index] == baseline else { throw DesktopUIError.message("This class changed while the editor was open. Reopen it before applying these changes.") }
                enrollment.driveFolder = state.classes[index].driveFolder
                // Moving to another term clears the place, so the class lands at the end of its new term.
                enrollment.sidebarPosition = enrollment.termID == state.classes[index].termID ? state.classes[index].sidebarPosition : nil
                state.classes[index] = enrollment
            } else {
                guard existing == nil else { throw DesktopUIError.message("This class is no longer in the library.") }
                enrollment.driveFolder = ClassDriveFolder(for: enrollment)
                state.classes.append(enrollment)
            }
        }
        guard errorMessage == nil else { return nil }
        if existing == nil { processPendingDriveFolders() }
        return enrollment
    }

    func openViewMenuItem(_ item: WorkspaceViewMenuItem) {
        switch item {
        case .home: inWorkspace("Home") { self.showHome() }
        case .chat: openUniversityChat()
        case .planner: inWorkspace("Planner") { self.selection = .planner }
        case .connections: inWorkspace("Connections") { self.showConnections() }
        case .recordingOptions: openCapture()
        }
    }
}
