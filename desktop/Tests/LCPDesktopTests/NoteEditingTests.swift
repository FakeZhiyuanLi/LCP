import Foundation
import XCTest
@testable import LCPDesktop

/// Build 128: the note editor's commands. Fictional note text only.
final class NoteEditingTests: XCTestCase {
    /// Applies an edit and returns the text with "|" marking the caret (or "[…]" a selection).
    private func run(_ text: String, _ edit: NoteEdit?) -> String? {
        guard let edit else { return nil }
        let out = (text as NSString).replacingCharacters(in: edit.range, with: edit.replacement) as NSString
        if edit.selection.length == 0 { return out.replacingCharacters(in: edit.selection, with: "|") }
        return out.replacingCharacters(in: edit.selection, with: "[" + out.substring(with: edit.selection) + "]")
    }

    /// Text with "|" for the caret → (text, caret).
    private func caret(_ marked: String) -> (String, NSRange) {
        let location = (marked as NSString).range(of: "|").location
        return (marked.replacingOccurrences(of: "|", with: ""), NSRange(location: location, length: 0))
    }

    private func enter(_ marked: String) -> String? {
        let (text, selection) = caret(marked)
        return run(text, NoteEditing.newline(in: text, selection: selection))
    }

    // MARK: Lists

    func testReturnContinuesAndEndsLists() {
        XCTAssertEqual(enter("- Velocity|"), "- Velocity\n- |")
        XCTAssertEqual(enter("* Mass|"), "* Mass\n* |")
        XCTAssertEqual(enter("1. First|"), "1. First\n2. |")
        XCTAssertEqual(enter("3) Third|"), "3) Third\n4) |")
        XCTAssertEqual(enter("- [x] Done|"), "- [x] Done\n- [ ] |", "A new to-do starts unchecked")
        XCTAssertEqual(enter("    - Nested|"), "    - Nested\n    - |")
        XCTAssertEqual(enter("- One\n- |"), "- One\n|", "Return on an empty item ends the list")
        XCTAssertEqual(enter("- Split| here"), "- Split\n- | here")
        XCTAssertEqual(enter("> Quoted|"), "> Quoted\n> |")
        XCTAssertEqual(enter("> [!NOTE] Title|"), "> [!NOTE] Title\n> |")
        XCTAssertEqual(enter("> One\n> |"), "> One\n|")
        XCTAssertNil(enter("Plain text|"))
    }

    func testTabIndentsAndOutdentsListItems() {
        let (text, selection) = caret("- Parent\n- Chi|ld")
        XCTAssertEqual(run(text, NoteEditing.tab(in: text, selection: selection, backward: false)), "- Parent\n    - Chi|ld")
        let (nested, inner) = caret("- Parent\n    - Chi|ld")
        XCTAssertEqual(run(nested, NoteEditing.tab(in: nested, selection: inner, backward: true)), "- Parent\n- Chi|ld")
        let (plain, at) = caret("Not a li|st")
        XCTAssertNil(NoteEditing.tab(in: plain, selection: at, backward: false), "Outside lists Tab isn't a list command")
    }

    func testTabMovesBetweenTableCellsAndAddsARow() {
        let table = "| Quantity | Unit |\n| --- | --- |\n| Speed | m/s |"
        let ns = table as NSString
        let start = NSRange(location: ns.range(of: "Quantity").location + 2, length: 0)
        XCTAssertEqual(run(table, NoteEditing.tab(in: table, selection: start, backward: false)), "| Quantity | [Unit] |\n| --- | --- |\n| Speed | m/s |")
        let unit = NSRange(location: ns.range(of: "Unit").location, length: 0)
        XCTAssertEqual(run(table, NoteEditing.tab(in: table, selection: unit, backward: false)), "| Quantity | Unit |\n| --- | --- |\n| [Speed] | m/s |", "The delimiter row is skipped")
        XCTAssertEqual(run(table, NoteEditing.tab(in: table, selection: unit, backward: true)), "| [Quantity] | Unit |\n| --- | --- |\n| Speed | m/s |")
        let last = NSRange(location: ns.range(of: "m/s").location + 1, length: 0)
        XCTAssertEqual(run(table, NoteEditing.tab(in: table, selection: last, backward: false)), table + "\n| | |  |", "A new row, caret in its first cell")
    }

    // MARK: Shortcuts

    func testMarkdownShortcuts() {
        let (todo, afterSpace) = caret("[] |")
        XCTAssertEqual(run(todo, NoteEditing.shortcutAfterSpace(in: todo, caret: afterSpace.location)), "- [ ] |")
        XCTAssertNil(NoteEditing.shortcutAfterSpace(in: "# ", caret: 2), "Headings are already Markdown")
        XCTAssertEqual(enter("```swift|"), "```swift\n|\n```")
        XCTAssertEqual(enter("```|\nlet a = 1\n```"), nil, "A fence that already closes is just a line break")
        XCTAssertEqual(enter("$$|"), "$$\n|\n$$")
        XCTAssertEqual(enter("Some text\n---|"), "Some text\n\n---\n|", "--- under text stays a divider")
    }

    func testInlineCommands() {
        let text = "make this bold"
        let word = NSRange(location: 10, length: 4)
        XCTAssertEqual(run(text, NoteEditing.toggleWrap(in: text, selection: word, marker: "**")), "make this **[bold]**")
        let bold = "make this **bold**"
        XCTAssertEqual(run(bold, NoteEditing.toggleWrap(in: bold, selection: NSRange(location: 12, length: 4), marker: "**")), "make this [bold]", "⌘B again unwraps")
        XCTAssertEqual(run("", NoteEditing.toggleWrap(in: "", selection: NSRange(location: 0, length: 0), marker: "`")), "`|`")
        XCTAssertEqual(run(text, NoteEditing.link(in: text, selection: word)), "make this [bold]([https://])")
        XCTAssertEqual(run("v = ", NoteEditing.inlineMath(in: "v = ", selection: NSRange(location: 4, length: 0))), "v = $[x]$")
    }

    func testCheckboxToggles() {
        let text = "- [ ] Read the fictional handout"
        let line = NoteBlocks_first(text)
        XCTAssertEqual(run(text, NoteEditing.toggleCheckbox(in: text, line: line)), "- [x] Read the fictional handout|")
        let done = "- [x] Read"
        XCTAssertEqual(run(done, NoteEditing.toggleCheckbox(in: done, line: NoteBlocks_first(done))), "- [ ] Read|")
    }

    // MARK: Slash menu

    func testSlashMenuFiltersAndConverts() {
        XCTAssertEqual(NoteEditing.slashItems(matching: "").count, 28, "Build 130 added Heading 4, three toggle headings, Table of contents, Emoji and Date; build 131 Image, File, Audio or video and Lecture; build 132 Lecture notes")
        XCTAssertEqual(NoteEditing.slashItems(matching: "head").prefix(3), [.heading1, .heading2, .heading3])
        XCTAssertEqual(NoteEditing.slashItems(matching: "h2").first, .heading2)
        XCTAssertEqual(NoteEditing.slashItems(matching: "tod").first, .todo)
        XCTAssertEqual(NoteEditing.slashItems(matching: "latex").prefix(2), [.mathBlock, .inlineMath])
        XCTAssertEqual(NoteEditing.slashItems(matching: "zzz"), [])
        func slash(_ marked: String, _ block: NoteEditing.Block) -> String? {
            let text = marked.replacingOccurrences(of: "|", with: "")
            let slashAt = (text as NSString).range(of: "/", options: .backwards)
            let end = (marked as NSString).range(of: "|").location
            return run(text, NoteEditing.apply(block, in: text, trigger: NSRange(location: slashAt.location, length: end - slashAt.location)))
        }
        XCTAssertEqual(slash("Kinematics /h1|", .heading1), "# Kinematics|")
        XCTAssertEqual(slash("/todo|", .todo), "- [ ] |")
        XCTAssertEqual(slash("- Item /num|", .numbered), "1. Item|", "The new block replaces the old marker")
        XCTAssertEqual(slash("/call|", .callout), "> [!NOTE] |")
        XCTAssertEqual(slash("/tog|", .toggle), "> [!TOGGLE]- Toggle\n> |")
        XCTAssertEqual(slash("/code|", .code), "```\n|\n```")
        XCTAssertEqual(slash("/math|", .mathBlock), "$$\n|\n$$")
        XCTAssertEqual(slash("Speed /inl|", .inlineMath), "Speed $[x]$")
        XCTAssertEqual(slash("/div|", .divider), "---\n|")
        XCTAssertEqual(slash("/tab|", .table), "| Column 1 | Column 2 |\n| --- | --- |\n| | |  |")
        XCTAssertEqual(slash("/q|", .quote), "> |")
        XCTAssertEqual(slash("/te|", .text), "|")
    }

    func testMenusOpenOnlyAtALineStartOrAfterASpace() {
        XCTAssertTrue(NoteEditing.opensMenu(in: "/", at: 0))
        XCTAssertTrue(NoteEditing.opensMenu(in: "word /", at: 5))
        XCTAssertTrue(NoteEditing.opensMenu(in: "a\n@", at: 2))
        XCTAssertFalse(NoteEditing.opensMenu(in: "and/or", at: 3), "A slash inside a word is text")
        XCTAssertFalse(NoteEditing.opensMenu(in: "me@example.com", at: 2))
    }

    func testSlashMenuItemsHaveAccessibilityLabels() {
        for block in NoteEditing.Block.allCases {
            XCTAssertTrue(block.accessibilityLabel.hasPrefix(block.title + ", "))
            XCTAssertFalse(block.detail.isEmpty)
        }
    }

    private func NoteBlocks_first(_ text: String) -> NoteLine { NoteEditing.line(at: 0, in: text)!.line }
}

import LCPContextServices
