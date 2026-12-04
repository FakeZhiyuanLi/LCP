import Foundation
import XCTest
import LCPContextServices
@testable import LCPDesktop

/// Build 130: blocks — what moves together, moving, Turn into, duplicate, delete. Fictional text only.
final class NoteBlockEditingTests: XCTestCase {
    static let note = """
    # Fictional Optics
    Light bends at a boundary.
    Second line of the paragraph.

    - Item one
        - Nested under one
    - Item two

    > [!TOGGLE]- Worked example
    > Inside the toggle.

    ```swift
    let n = 1.5
    ```

    $$
    n_1 \\sin\\theta_1 = n_2 \\sin\\theta_2
    $$

    | A | B |
    | --- | --- |
    | 1 | 2 |

    > [!NOTE] Remember
    > Units.
    """

    private func run(_ text: String, _ edit: NoteEdit?) -> String? {
        guard let edit else { return nil }
        return (text as NSString).replacingCharacters(in: edit.range, with: edit.replacement)
    }

    func testBlocksGroupWhatMovesTogether() {
        let blocks = NoteBlockEditing.blocks(in: Self.note)
        XCTAssertEqual(blocks.map(\.kind), [.heading(1), .paragraph, .list, .list, .toggle, .code, .math, .table, .callout])
        let ns = Self.note as NSString
        XCTAssertEqual(ns.substring(with: blocks[1].range), "Light bends at a boundary.\nSecond line of the paragraph.")
        XCTAssertEqual(ns.substring(with: blocks[2].range), "- Item one\n    - Nested under one", "A list item takes its nested items")
        XCTAssertEqual(ns.substring(with: blocks[4].range), "> [!TOGGLE]- Worked example\n> Inside the toggle.", "A toggle takes its body")
        XCTAssertTrue(ns.substring(with: blocks[5].range).hasSuffix("```"))
        XCTAssertEqual(ns.substring(with: blocks[7].range).components(separatedBy: "\n").count, 3, "A table moves whole")
    }

    func testMovingEachKindOfBlock() {
        let text = Self.note
        let blocks = NoteBlockEditing.blocks(in: text)
        // The nested list item moves below "Item two" with its child.
        let swapped = run(text, NoteBlockEditing.move(2, toGap: 4, in: text))!
        XCTAssertTrue(swapped.contains("- Item two\n- Item one\n    - Nested under one\n"), swapped)
        // The toggle moves to the top, whole, separated from the heading by a blank line.
        let toggleUp = run(text, NoteBlockEditing.move(4, toGap: 0, in: text))!
        XCTAssertTrue(toggleUp.hasPrefix("> [!TOGGLE]- Worked example\n> Inside the toggle.\n\n# Fictional Optics"), toggleUp)
        // Code, math, table and callout keep their lines and never merge with a neighbour.
        for index in 5..<blocks.count {
            let moved = run(text, NoteBlockEditing.move(index, toGap: 1, in: text))!
            let body = (text as NSString).substring(with: blocks[index].range)
            XCTAssertTrue(moved.contains("# Fictional Optics\n\n" + body + "\n\nLight bends"), "\(blocks[index].kind):\n\(moved)")
            XCTAssertEqual(NoteBlockEditing.blocks(in: moved).count, blocks.count, "No block merged or split")
        }
        // A paragraph moved next to another paragraph stays its own paragraph.
        let para = "One.\n\nTwo.\n\nThree."
        XCTAssertEqual(run(para, NoteBlockEditing.move(2, toGap: 0, in: para)), "Three.\n\nOne.\n\nTwo.")
        XCTAssertNil(NoteBlockEditing.move(1, toGap: 1, in: para), "Dropping a block where it is changes nothing")
        XCTAssertNil(NoteBlockEditing.move(1, toGap: 2, in: para))
    }

    func testMoveUpAndDownWithTheKeyboard() {
        let text = "- A\n- B\n    - B1\n- C"
        let b = (text as NSString).range(of: "B1").location
        XCTAssertEqual(run(text, NoteBlockEditing.moveBlock(at: b, up: true, in: text)), "- B\n    - B1\n- A\n- C",
                       "⌘⇧↑ from a nested item moves its item (with children)")
        XCTAssertEqual(run(text, NoteBlockEditing.moveBlock(at: 0, up: false, in: text)), "- B\n    - B1\n- A\n- C")
        XCTAssertNil(NoteBlockEditing.moveBlock(at: 0, up: true, in: text), "Already first")
    }

    func testTurnIntoEveryType() {
        let para = "Snell's law"
        let block = NoteBlockEditing.blocks(in: para)[0]
        let expected: [(NoteEditing.Block, String)] = [
            (.text, "Snell's law"), (.heading1, "# Snell's law"), (.heading2, "## Snell's law"), (.heading3, "### Snell's law"),
            (.heading4, "#### Snell's law"), (.bullet, "- Snell's law"), (.numbered, "1. Snell's law"), (.todo, "- [ ] Snell's law"),
            (.toggle, "> [!TOGGLE]- Snell's law"), (.toggleHeading1, "> [!TOGGLE]- # Snell's law"),
            (.toggleHeading2, "> [!TOGGLE]- ## Snell's law"), (.toggleHeading3, "> [!TOGGLE]- ### Snell's law"),
            (.quote, "> Snell's law"), (.callout, "> [!NOTE] Snell's law"), (.code, "```\nSnell's law\n```"), (.mathBlock, "$$\nSnell's law\n$$"),
        ]
        for (type, result) in expected {
            XCTAssertEqual(run(para, NoteBlockEditing.turn(block, into: type, in: para)) ?? para, result, "\(type)")
        }
        XCTAssertEqual(Set(expected.map(\.0)), Set(NoteBlockEditing.turnIntoTypes))
        // Back again: a toggle heading's content comes out as plain text.
        let toggle = "> [!TOGGLE]- ## Summary\n> Body line"
        XCTAssertEqual(run(toggle, NoteBlockEditing.turn(NoteBlockEditing.blocks(in: toggle)[0], into: .text, in: toggle)), "Summary\nBody line")
        let list = "- One\n- Two"
        XCTAssertEqual(run(list, NoteBlockEditing.turn(NoteBlockEditing.blocks(in: list)[0], into: .numbered, in: list)), "1. One\n- Two")
    }

    func testDuplicateDeleteAndCopyAsMarkdown() {
        let text = "Intro\n\n> [!NOTE] Tip\n> Body\n\nEnd"
        let callout = NoteBlockEditing.blocks(in: text)[1]
        XCTAssertEqual(run(text, NoteBlockEditing.duplicate(callout, in: text)), "Intro\n\n> [!NOTE] Tip\n> Body\n\n> [!NOTE] Tip\n> Body\n\nEnd")
        XCTAssertEqual(run(text, NoteBlockEditing.delete(callout, in: text)), "Intro\n\nEnd")
        XCTAssertEqual(NoteBlockEditing.markdown(of: callout, in: text), "> [!NOTE] Tip\n> Body")
    }

    func testTheDragModelPicksAGapFromThePointer() {
        // Block tops at 0, 40, 100; a pointer above a block's middle drops before it.
        let frames = [CGRect(x: 0, y: 0, width: 10, height: 30), CGRect(x: 0, y: 40, width: 10, height: 50), CGRect(x: 0, y: 100, width: 10, height: 20)]
        XCTAssertEqual(NoteBlockEditing.gap(at: 5, frames: frames), 0)
        XCTAssertEqual(NoteBlockEditing.gap(at: 20, frames: frames), 1)
        XCTAssertEqual(NoteBlockEditing.gap(at: 80, frames: frames), 2)
        XCTAssertEqual(NoteBlockEditing.gap(at: 500, frames: frames), 3)
    }
}
