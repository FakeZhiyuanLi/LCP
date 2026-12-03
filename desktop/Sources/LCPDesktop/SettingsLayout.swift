import AppKit
import Foundation

/// The four Settings tabs. Former tabs moved into sections:
/// Library and Updates → General; Terms, Canvas and Lectures → Classes;
/// Sync and Transcription → Accounts; Agent Access → Agents.
enum SettingsTab: String, CaseIterable, Hashable {
    case general, classes, accounts, agents

    var title: String {
        switch self {
        case .general: "General"
        case .classes: "Classes"
        case .accounts: "Accounts"
        case .agents: "Agents"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .classes: "graduationcap"
        case .accounts: "person.crop.circle"
        case .agents: "person.badge.key"
        }
    }

    var sections: [SettingsSection] { SettingsSection.allCases.filter { $0.tab == self } }
}

enum SettingsSection: String, CaseIterable, Hashable {
    case appearance, library, backupAndRecovery, updates
    case terms, canvasRefresh, lectureFeed, transcriptSections
    case lcpSync, transcription
    case agentSharing

    var tab: SettingsTab {
        switch self {
        case .appearance, .library, .backupAndRecovery, .updates: .general
        case .terms, .canvasRefresh, .lectureFeed, .transcriptSections: .classes
        case .lcpSync, .transcription: .accounts
        case .agentSharing: .agents
        }
    }

    var title: String {
        switch self {
        case .appearance: "Appearance"
        case .library: "Library"
        case .backupAndRecovery: "Backup and Recovery"
        case .updates: "Updates"
        case .terms: "Terms"
        case .canvasRefresh: "Canvas refresh"
        case .lectureFeed: "Lecture feed"
        case .transcriptSections: "Transcript sections"
        case .lcpSync: "LCP Sync"
        case .transcription: "Transcription"
        case .agentSharing: "Share with a remote agent"
        }
    }

    /// How help text names this place, for example "Settings → Classes → Canvas refresh".
    var path: String {
        tab.sections.count == 1 ? "Settings → \(tab.title)" : "Settings → \(tab.title) → \(title)"
    }

    /// The controls each section holds (the move table for the former tabs).
    var controls: [String] {
        switch self {
        case .appearance: ["Appearance", "Match System", "Light", "Dark"]
        case .library: ["Location", "Show Library in Finder", "Details", "Schema", "Repository Revision"]
        case .backupAndRecovery: ["Back Up Library…", "Restore Verified Backup…"]
        case .updates: ["Installed", "Last checked", "Check Now", "Check automatically", "Receive test builds"]
        case .terms: ["Edit…", "Archived", "Create a Term…"]
        case .canvasRefresh: ["Refresh interval", "Status", "Last successful refresh", "Pending reviews",
                              "Refresh Canvas Now", "Review Next Item", "How it works"]
        case .lectureFeed: ["Local Folder", "Producer", "Environment", "Exported", "Imported",
                            "Import Latest Synced Feed", "Clear Unpinned Transcript Cache…"]
        case .transcriptSections: ["Refine Transcript Sections…"]
        case .lcpSync: ["Server", "Sign In", "Sign Up", "Reset Password", "Account", "Storage used", "Last backup",
                        "Back Up Now", "Back Up Anyway…", "Restore into a New Library…", "Sign Out", "Devices",
                        "Revoke…", "Change Password", "Delete Account…", "University accounts on Connections"]
        case .transcription: ["Status", "Check Connection", "Disconnect", "Test and Save Key", "Replace and Test Key",
                              "Get an API Key"]
        case .agentSharing: ["Before you share", "I Understand", "Share classes with an agent", "Create Grant", "Grants",
                             "Rotate…", "Revoke…", "Take Over Publishing…", "Show Recent Tool Calls",
                             "Local agent apps on Connections"]
        }
    }

    /// Shown inside a collapsed "Details" disclosure.
    var collapsedDetails: [String] {
        self == .library ? ["Schema", "Repository Revision"] : []
    }

    /// Where each former Settings tab went.
    static func formerTab(_ name: String) -> [SettingsSection] {
        switch name {
        case "Library": [.library, .backupAndRecovery]
        case "Terms": [.terms]
        case "Canvas": [.canvasRefresh]
        case "Lectures": [.lectureFeed]
        case "Transcription": [.transcription]
        case "Sync": [.lcpSync]
        case "Agent Access": [.agentSharing]
        case "Updates": [.updates]
        default: []
        }
    }
}

extension WorkspaceModel {
    /// Opens the Settings window on the tab (and, in Accounts, the part) holding `section`.
    func openSettings(_ section: SettingsSection) {
        settingsTab = section.tab
        if section == .lcpSync || section == .transcription { accountsPart = section }
        showSettingsWindow()
    }

    /// From Connections → Agents: sharing with a remote agent lives in Settings → Agents.
    func openRemoteAgentSharing() { openSettings(.agentSharing) }

    /// From Settings → Agents: MCP grants and BYOK providers live on the Connections page.
    func openLocalAgentConnections() {
        showConnections(.agents)
        DesktopAppDelegate.active?.showWorkspace()
    }

    /// From Settings → Accounts: Canvas and Google accounts live on the Connections page.
    func openUniversityAccounts() {
        showConnections(.university)
        DesktopAppDelegate.active?.showWorkspace()
    }
}
