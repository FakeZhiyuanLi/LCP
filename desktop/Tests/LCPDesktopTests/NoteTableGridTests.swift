import AppKit
import XCTest
import LCPContextServices
@testable import LCPDesktop

/// Build 130 review: tables draw and edit as a grid, code fences hide off the caret's line, and the
/// table of contents is spaced like other blocks. Fictional text only.
@MainActor
final class NoteTableGridTests: XCTestCase {
    private var windows: [NSWindow] = []
    override func tearDown() { windows.forEach { $0.close() }; windows = []; super.tearDown() }

    static let table = "| Wave | Speed (m/s) |\n| :--- | ---: |\n| Sound | 343 |\n| Light | $3 \\times 10^8$ |"
    static let note = "Fictional intro.\n\n" + table + "\n\nAfter the table."

    private func editor(_ text: String) -> NoteTextView {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        windows.append(window)
        let view = NoteTextView.make(readOnly: false)
        view.frame = window.contentView!.bounds
        window.contentView!.addSubview(view)
        view.load(text)
        window.makeFirstResponder(view)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.restyle(force: true)
        return view
    }

    private var start: Int { (Self.note as NSString).range(of: "| Wave").location }

    private func click(_ view: NoteTextView, at point: NSPoint) {
        let inWindow = view.convert(point, to: nil)
        let event = NSEvent.mouseEvent(with: .leftMouseDown, location: inWindow, modifierFlags: [], timestamp: 0,
                                       windowNumber: view.window!.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        view.mouseDown(with: event)
    }

    private func center(_ rect: NSRect) -> NSPoint { NSPoint(x: rect.midX, y: rect.midY) }

    func testTheTableDrawsAsAGridWithNoPipesOrDelimiterRow() throws {
        let view = editor(Self.note)
        let presentation = view.noteLayout.presentation
        guard case .table(let grid)? = presentation.drawn[start] else { return XCTFail("Not drawn as a grid") }
        let range = (Self.note as NSString).range(of: Self.table)
        for character in range.location..<NSMaxRange(range) where character != start {
            XCTAssertTrue(presentation.hidden.contains(character), "Character \(character) shows")
        }
        XCTAssertFalse(presentation.backgrounds.contains { if case .table = $0.kind { return true }; return false }, "No Markdown table box")
        XCTAssertTrue(grid.hasHeader)
        XCTAssertEqual(grid.rows.count, 3, "Header and two rows; the delimiter row isn't a row")
        XCTAssertEqual(grid.alignments, [.natural, .right], "Alignment from the delimiter row")
        let layout = grid.layout(width: 500)
        let header = try XCTUnwrap(layout.cells[0][0].attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        XCTAssertEqual(header.fontDescriptor.object(forKey: .traits).flatMap { ($0 as? [NSFontDescriptor.TraitKey: Any])?[.weight] as? CGFloat } ?? 0,
                       NSFont.Weight.semibold.rawValue, accuracy: 0.01, "Semibold header")
        XCTAssertFalse(NSFontManager.shared.traits(of: layout.cells[1][0].attribute(.font, at: 0, effectiveRange: nil) as! NSFont).contains(.fixedPitchFontMask),
                       "Body font, not monospace")
        XCTAssertTrue(layout.cells[2][1].containsAttachments, "Math in a cell is rendered")
        XCTAssertFalse(layout.cells.flatMap { $0 }.contains { $0.string.contains("|") })
        // An empty header row is hidden.
        let headless = try XCTUnwrap(NoteTableEditing.Table(markdown: "|  |  |\n| --- | --- |\n| a | b |"))
        XCTAssertEqual(NoteTable(headless, font: .systemFont(ofSize: 15), mathSize: 16).rows, [["a", "b"]])
        // The caret in the table shows its Markdown; leaving it draws the grid again.
        view.setSelectedRange(NSRange(location: start + 3, length: 0))
        view.restyle(force: true)
        XCTAssertNil(view.noteLayout.presentation.drawn[start])
        XCTAssertFalse(view.noteLayout.presentation.hidden.contains(start + 1))
        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.restyle(force: true)
        XCTAssertNotNil(view.gridFrame(start))
    }

    func testCellEditingRegeneratesTheTableAndUndoes() throws {
        let view = editor(Self.note)
        let sound = try XCTUnwrap(view.cellFrame(NoteTableCell(table: start, row: 0, column: 1)))
        click(view, at: center(sound))
        let editing = try XCTUnwrap(view.cellEditor)
        XCTAssertEqual(editing.cell, NoteTableCell(table: start, row: 0, column: 1))
        XCTAssertEqual(editing.field.stringValue, "343")
        XCTAssertTrue(view.window?.firstResponder === editing.field.currentEditor())
        XCTAssertNotNil(view.gridFrame(start), "Still a grid while a cell is edited")
        editing.field.stringValue = "343 | approx."
        view.commitCell(.stay)
        var expected = try XCTUnwrap(NoteTableEditing.Table(markdown: Self.table))
        expected.rows[0][1] = "343 \\| approx."
        XCTAssertEqual(view.string, "Fictional intro.\n\n" + expected.markdown + "\n\nAfter the table.", "One regenerated GFM table, the pipe escaped")
        XCTAssertNotNil(view.gridFrame(start), "The grid stays a grid")
        view.undoManager?.undo()
        XCTAssertEqual(view.string, Self.note, "One undo restores the note byte for byte")
        // Leaving a cell unchanged writes nothing, even though the table isn't padded.
        click(view, at: center(try XCTUnwrap(view.cellFrame(NoteTableCell(table: start, row: 1, column: 1)))))
        XCTAssertEqual(view.cellEditor?.field.stringValue, "$3 \\times 10^8$", "The cell's Markdown")
        view.commitCell(.stay)
        XCTAssertEqual(view.string, Self.note)
        XCTAssertNil(view.cellEditor)
    }

    func testTabShiftTabAndReturnInTheGrid() throws {
        let view = editor(Self.note)
        view.beginCellEdit(NoteTableCell(table: start, row: -1, column: 0))
        func press(_ selector: Selector) {
            let editing = view.cellEditor!
            _ = editing.control(editing.field, textView: NSTextView(), doCommandBy: selector)
        }
        press(#selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(view.cellEditor?.cell, NoteTableCell(table: start, row: -1, column: 1))
        press(#selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(view.cellEditor?.cell, NoteTableCell(table: start, row: 0, column: 0), "Tab wraps to the next row")
        press(#selector(NSResponder.insertBacktab(_:)))
        XCTAssertEqual(view.cellEditor?.cell, NoteTableCell(table: start, row: -1, column: 1))
        XCTAssertEqual(view.string, Self.note, "Moving through unchanged cells writes nothing")
        view.beginCellEdit(NoteTableCell(table: start, row: 0, column: 1))
        press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(view.cellEditor?.cell, NoteTableCell(table: start, row: 1, column: 1), "Return moves down")
        XCTAssertEqual(view.string, Self.note)
        view.cellEditor?.field.stringValue = "Fast"
        press(#selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(view.cellEditor?.cell, NoteTableCell(table: start, row: 2, column: 1), "Return in the last row adds a row")
        let table = try XCTUnwrap(view.gridTable(at: start)?.table)
        XCTAssertEqual(table.rows, [["Sound", "343"], ["Light", "Fast"], ["", ""]])
        press(#selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(view.cellEditor?.cell, NoteTableCell(table: start, row: 3, column: 0), "Tab after the last cell adds a row")
        press(#selector(NSResponder.cancelOperation(_:)))
        XCTAssertNil(view.cellEditor)
        XCTAssertTrue(view.window?.firstResponder === view, "Escape returns to the note")
        XCTAssertNotNil(view.gridFrame(start), "with the caret outside the table")
        XCTAssertEqual(view.gridTable(at: start)?.table.rows.count, 4)
        XCTAssertTrue(view.string.hasSuffix("\n\nAfter the table."))
    }

    func testHoverControlsAddARowAndAColumn() throws {
        let view = editor(Self.note)
        view.updateTableHover(at: center(try XCTUnwrap(view.gridFrame(start)?.frame)))
        XCTAssertEqual(view.hoveredTable, start)
        let controls = try XCTUnwrap(view.tableControls(start))
        click(view, at: center(controls.addRow))
        XCTAssertEqual(view.gridTable(at: start)?.table.rows.count, 3)
        XCTAssertEqual(view.cellEditor?.cell, NoteTableCell(table: start, row: 2, column: 0), "The new row's first cell is edited")
        view.commitCell(.stay)
        click(view, at: center(try XCTUnwrap(view.tableControls(start)).addColumn))
        let table = try XCTUnwrap(view.gridTable(at: start)?.table)
        XCTAssertEqual(table.columns, 3)
        XCTAssertEqual(view.cellEditor?.cell, NoteTableCell(table: start, row: -1, column: 2))
        view.commitCell(.stay)
        view.undoManager?.undo(); view.undoManager?.undo()
        XCTAssertEqual(view.string, Self.note, "Each control is one undoable change")
        // The block menu's row and column actions still work, and leave the grid a grid.
        let block = try XCTUnwrap(view.blocks.first { $0.kind == .table })
        let menu = view.blockMenu(for: block, index: view.blocks.firstIndex(of: block)!)
        (menu.items.first { $0.title == "Add Column Right" } as? ClosureMenuItem)?.run()
        XCTAssertEqual(view.gridTable(at: start)?.table.columns, 3)
        XCTAssertNotNil(view.gridFrame(start))
    }

    func testEditAsMarkdownRevealsTheSourceUntilTheCaretLeaves() throws {
        let view = editor(Self.note)
        let block = try XCTUnwrap(view.blocks.first { $0.kind == .table })
        let menu = view.blockMenu(for: block, index: view.blocks.firstIndex(of: block)!)
        let item = try XCTUnwrap(menu.items.first { $0.title == "Edit as Markdown" } as? ClosureMenuItem)
        item.run()
        XCTAssertTrue(NSLocationInRange(view.selectedRange().location, block.range))
        XCTAssertNil(view.noteLayout.presentation.drawn[start], "The Markdown shows")
        XCTAssertFalse(view.noteLayout.presentation.hidden.contains(start))
        view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
        view.restyle(force: true)
        XCTAssertNotNil(view.gridFrame(start), "A grid again once the caret leaves")
        XCTAssertEqual(view.string, Self.note)
    }

    func testCodeFencesHideOffTheCaretLine() {
        let text = "Before.\n\n```python\nprint(1)\n```\n\nAfter."
        let ns = text as NSString
        let open = ns.range(of: "```python"), close = ns.range(of: "```", options: .backwards)
        let view = editor(text)
        let hidden = view.noteLayout.presentation.hidden
        XCTAssertTrue((open.location..<NSMaxRange(open)).allSatisfy(hidden.contains), "Opening fence hidden")
        XCTAssertTrue((close.location..<NSMaxRange(close)).allSatisfy(hidden.contains), "Closing fence hidden")
        XCTAssertFalse(hidden.contains(ns.range(of: "print").location))
        XCTAssertFalse(view.codeLanguageLabels().isEmpty, "The language label stays")
        view.setSelectedRange(NSRange(location: open.location + 3, length: 0))
        view.restyle(force: true)
        XCTAssertFalse(view.noteLayout.presentation.hidden.contains(open.location + 3), "Shown on the caret's line")
        view.setSelectedRange(NSRange(location: close.location + 1, length: 0))
        view.restyle(force: true)
        XCTAssertFalse(view.noteLayout.presentation.hidden.contains(close.location), "Shown on the caret's line")
    }

    func testTheTableOfContentsIsSpacedLikeAParagraph() throws {
        let text = "[TOC]\n\n## Alpha\n\nA fictional paragraph.\n\n## Beta\n\nEnd."
        let view = editor(text)
        view.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        view.restyle(force: true)
        let layout = view.noteLayout
        func fragment(_ marker: String) -> NSRect {
            layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: (text as NSString).range(of: marker).location), effectiveRange: nil)
        }
        let toc = fragment("[TOC]"), paragraph = fragment("A fictional")
        let rows = try XCTUnwrap(layout.rect(forDrawnCharacter: 0)?.rect)
        let font = view.styler.bodyFont
        // ("Alpha": a heading's hidden "## " sits at the end of the blank line above it.)
        XCTAssertEqual(fragment("Alpha").minY - toc.maxY, fragment("Beta").minY - paragraph.maxY, accuracy: 0.5,
                       "The same space before the next heading as after a paragraph")
        XCTAssertEqual(toc.height - rows.height, paragraph.height - ceil(font.ascender - font.descender), accuracy: 1.5,
                       "No extra gap below the last entry")
        XCTAssertEqual(rows.minY, toc.minY, "No extra gap above")
    }
}
