import XCTest
import LCPContextCore
@testable import LCPDesktop

/// Stage 3: Settings has four tabs. Every control from the former eight tabs moved
/// into one of them; long explanations were shortened, not removed.
@MainActor
final class SettingsLayoutTests: XCTestCase {
    private var roots: [URL] = []
    private var settingsWindowRequests = 0

    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }

    private func makeModel() -> WorkspaceModel {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-settings-\(UUID())")
        roots.append(root)
        let model = WorkspaceModel(arguments: ["--profile-root", root.appendingPathComponent("Library").path])
        model.canvasSyncInterval = .manual
        model.showSettingsWindow = { [weak self] in self?.settingsWindowRequests += 1 }
        return model
    }

    // MARK: Tabs and sections

    func testSettingsHasGeneralClassesAccountsAgentsInOrder() {
        XCTAssertEqual(SettingsTab.allCases.map(\.title), ["General", "Classes", "Accounts", "Agents"])
        XCTAssertEqual(SettingsTab.general.sections.map(\.title), ["Appearance", "Library", "Backup and Recovery", "Updates"])
        XCTAssertEqual(SettingsTab.classes.sections.map(\.title), ["Terms", "Canvas refresh", "Lecture feed", "Transcript sections"])
        XCTAssertEqual(SettingsTab.accounts.sections.map(\.title), ["LCP Sync", "Transcription"])
        XCTAssertEqual(SettingsTab.agents.sections.map(\.title), ["Share with a remote agent"])
        for tab in SettingsTab.allCases {
            XCTAssertTrue(tab.sections.allSatisfy { $0.tab == tab })
        }
    }

    func testEveryFormerTabsControlsLiveInItsNewTab() {
        let expected: [(String, SettingsTab, [String])] = [
            ("Library", .general, ["Location", "Show Library in Finder", "Schema", "Repository Revision",
                                   "Back Up Library…", "Restore Verified Backup…"]),
            ("Updates", .general, ["Installed", "Last checked", "Check Now", "Check automatically", "Receive test builds"]),
            ("Terms", .classes, ["Edit…", "Archived", "Create a Term…"]),
            ("Canvas", .classes, ["Refresh interval", "Status", "Last successful refresh", "Pending reviews",
                                  "Refresh Canvas Now", "Review Next Item", "How it works"]),
            ("Lectures", .classes, ["Local Folder", "Producer", "Environment", "Exported", "Imported",
                                    "Import Latest Synced Feed", "Clear Unpinned Transcript Cache…"]),
            ("Transcription", .accounts, ["Status", "Check Connection", "Disconnect", "Test and Save Key", "Get an API Key"]),
            ("Sync", .accounts, ["Server", "Sign In", "Sign Up", "Reset Password", "Back Up Now", "Restore into a New Library…",
                                 "Devices", "Sign Out", "Change Password", "Delete Account…"]),
            ("Agent Access", .agents, ["Before you share", "Share classes with an agent", "Grants", "Rotate…", "Revoke…",
                                       "Show Recent Tool Calls"]),
        ]
        for (formerTab, tab, controls) in expected {
            let sections = SettingsSection.formerTab(formerTab)
            XCTAssertFalse(sections.isEmpty, formerTab)
            XCTAssertTrue(sections.allSatisfy { $0.tab == tab }, formerTab)
            let present = Set(sections.flatMap(\.controls))
            for control in controls {
                XCTAssertTrue(present.contains(control), "\(formerTab): \(control)")
            }
        }
        // Schema and revision are in a collapsed Details disclosure.
        XCTAssertEqual(SettingsSection.library.collapsedDetails, ["Schema", "Repository Revision"])
        // The developer-facing Capture text is gone from Settings.
        XCTAssertNil(SettingsSection.allCases.first { $0.title == "Capture" })
    }

    // MARK: Entry points

    func testOpenSettingsEntryPointsSelectTheRightTab() {
        let model = makeModel()
        model.openSettings(.agentSharing)
        XCTAssertEqual(model.settingsTab, .agents)
        XCTAssertEqual(settingsWindowRequests, 1)

        model.openSettings(.transcription)
        XCTAssertEqual(model.settingsTab, .accounts)
        XCTAssertEqual(model.accountsPart, .transcription)

        model.openSettings(.lcpSync)
        XCTAssertEqual(model.settingsTab, .accounts)
        XCTAssertEqual(model.accountsPart, .lcpSync)

        model.openSettings(.canvasRefresh)
        XCTAssertEqual(model.settingsTab, .classes)
        model.openSettings(.updates)
        XCTAssertEqual(model.settingsTab, .general)
        XCTAssertEqual(settingsWindowRequests, 5)

        // Text that names a Settings location uses the new tab and section.
        XCTAssertEqual(SettingsSection.canvasRefresh.path, "Settings → Classes → Canvas refresh")
        XCTAssertEqual(SettingsSection.lcpSync.path, "Settings → Accounts → LCP Sync")
        XCTAssertEqual(SettingsSection.agentSharing.path, "Settings → Agents")
    }

    func testConnectionsAndSettingsLinkToEachOther() {
        let model = makeModel()
        // Connections → Agents: "Share with a remote agent" opens Settings → Agents.
        model.openRemoteAgentSharing()
        XCTAssertEqual(model.settingsTab, .agents)
        XCTAssertEqual(settingsWindowRequests, 1)
        // Settings → Agents: local agent apps are on the Connections page.
        model.openLocalAgentConnections()
        XCTAssertEqual(model.selection, .connections)
        XCTAssertEqual(model.connectionsFocus, .agents)
        // Settings → Accounts: university accounts are on the Connections page.
        model.selection = .home
        model.openUniversityAccounts()
        XCTAssertEqual(model.selection, .connections)
        XCTAssertEqual(model.connectionsFocus, .university)
    }

    // MARK: Labels

    func testRenamedLabels() {
        XCTAssertEqual(ProposalReviewView.acceptTitle, "Accept into Class Notes")
        XCTAssertEqual(DesktopMenuBarView.newNoteTitle(for: "FICT 101"), "New Note for FICT 101…")
        XCTAssertEqual(DesktopMenuBarView.newNoteMenuTitle, "New Note")
        XCTAssertEqual(CitationSourceKind.label(for: "activity"), "Class note")
    }
}
