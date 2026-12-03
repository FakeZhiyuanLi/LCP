import AppKit
import SwiftUI
import XCTest
import LCPContextCore
@testable import LCPDesktop

/// Build 122: pieces Chat and the Planner share, and class colours through the workspace.
@MainActor
final class AgentComponentsTests: XCTestCase {
    func testErrorDetailsAreCopiedExactly() {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("LCP-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("stale", forType: .string)
        AgentErrorRow.copy("Fictional diagnostics: stage generation, HTTP 503.", to: pasteboard)
        XCTAssertEqual(pasteboard.string(forType: .string), "Fictional diagnostics: stage generation, HTTP 503.")
        XCTAssertEqual(pasteboard.pasteboardItems?.count, 1)
    }

    func testOneSourcesLabelEverywhere() throws {
        XCTAssertEqual(SourcesDisclosure.title(count: 3), "Sources used (3)")
        XCTAssertEqual(SourcesDisclosure.omissionsTitle(count: 1), "Couldn't use (1)")
        XCTAssertEqual(AgentProviderSetupCard<EmptyView>.message(purpose: "start a chat"),
                       "To start a chat, connect an AI service with your own API key. LCP keeps the key in your Mac's Keychain.")
        // Chat, the Planner and Notes no longer build their own source lists or setup cards.
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/LCPDesktop")
        for file in ["ClassChatView.swift", "ClassPlannerView.swift", "ContextPanels.swift"] {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            for retired in ["\"Sources · ", "Reviewed input context ·", "\"Sources used (", "Connect an agent provider", "Add BYOK Provider…\""] {
                XCTAssertFalse(text.contains(retired), "\(file) still contains \(retired)")
            }
        }
    }

    func testAChosenClassColourIsSavedAndWins() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-colour-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = WorkspaceModel(arguments: ["--profile-root", root.appendingPathComponent("Library").path])
        model.canvasSyncInterval = .manual
        let term = AcademicTerm(name: "Fictional Term", timeZoneID: "America/Los_Angeles")
        let first = ClassEnrollment(termID: term.id, courseCode: "FICT 101", title: "Fictional Logic")
        let second = ClassEnrollment(termID: term.id, courseCode: "FICT 202", title: "Fictional Literature")
        model.mutate { $0.terms = [term]; $0.classes = [first, second] }
        XCTAssertEqual(model.classColor(for: first.id), ClassColor.allCases[0])
        XCTAssertEqual(model.classColor(for: second.id), ClassColor.allCases[1])
        XCTAssertNil(model.state.classes[0].color, "Defaults are computed, not written")

        var edited = second
        edited.color = ClassColor.teal.rawValue
        XCTAssertNotNil(model.saveClass(edited, existing: second))
        XCTAssertEqual(model.classColor(for: second.id), .teal)
        XCTAssertEqual(model.classColor(for: first.id), ClassColor.allCases[0], "Other classes keep their colours")
        let reopened = WorkspaceModel(arguments: ["--profile-root", root.appendingPathComponent("Library").path])
        XCTAssertEqual(reopened.state.classes.first { $0.id == second.id }?.color, ClassColor.teal.rawValue)
    }
}
