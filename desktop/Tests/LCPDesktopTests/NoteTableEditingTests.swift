import Foundation
import XCTest
@testable import LCPDesktop

/// Build 130: table editing on GFM pipe tables. Fictional data only.
final class NoteTableEditingTests: XCTestCase {
    let table = "| Quantity | Unit |\n| :--- | ---: |\n| Speed | m/s |\n| Mass | kg |"

    private func apply(_ text: String, _ edit: NoteEdit?) -> String {
        guard let edit else { return text }
        return (text as NSString).replacingCharacters(in: edit.range, with: edit.replacement)
    }
    private func at(_ needle: String, _ text: String) -> Int { (text as NSString).range(of: needle).location }

    func testParseAndFormatFitTheWidths() throws {
        let parsed = try XCTUnwrap(NoteTableEditing.Table(markdown: table))
        XCTAssertEqual(parsed.header, ["Quantity", "Unit"])
        XCTAssertEqual(parsed.rows, [["Speed", "m/s"], ["Mass", "kg"]])
        XCTAssertEqual(parsed.alignments, [.left, .right])
        XCTAssertEqual(parsed.markdown, "| Quantity | Unit |\n| :------- | ---: |\n| Speed    |  m/s |\n| Mass     |   kg |")
        XCTAssertEqual(NoteTableEditing.Table(markdown: parsed.markdown)?.rows, parsed.rows, "Round-trips")
    }

    func testAddAndRemoveRowsAndColumns() {
        var text = table
        text = apply(text, NoteTableEditing.addRow(below: at("Speed", text), in: text))
        XCTAssertEqual(NoteTableEditing.Table(markdown: text)?.rows, [["Speed", "m/s"], ["", ""], ["Mass", "kg"]])
        text = apply(text, NoteTableEditing.addColumn(right: at("Unit", text), in: text))
        XCTAssertEqual(NoteTableEditing.Table(markdown: text)?.header, ["Quantity", "Unit", ""])
        XCTAssertEqual(NoteTableEditing.Table(markdown: text)?.rows.first, ["Speed", "m/s", ""])
        text = apply(text, NoteTableEditing.removeColumn(at: at("Unit", text), in: text))
        XCTAssertEqual(NoteTableEditing.Table(markdown: text)?.header, ["Quantity", ""])
        text = apply(text, NoteTableEditing.removeRow(at: at("Mass", text), in: text))
        XCTAssertEqual(NoteTableEditing.Table(markdown: text)?.rows, [["Speed", ""], ["", ""]])
        XCTAssertNil(NoteTableEditing.removeRow(at: at("Quantity", text), in: text), "The header row isn't removed; toggle it instead")
    }

    func testTheHeaderRowToggle() {
        var text = table
        text = apply(text, NoteTableEditing.toggleHeader(at: at("Speed", text), in: text))
        let off = NoteTableEditing.Table(markdown: text)
        XCTAssertEqual(off?.header, ["", ""], "GFM always has a header row: off is an empty one")
        XCTAssertEqual(off?.rows.first, ["Quantity", "Unit"])
        XCTAssertEqual(off?.hasHeader, false)
        text = apply(text, NoteTableEditing.toggleHeader(at: at("Speed", text), in: text))
        XCTAssertEqual(NoteTableEditing.Table(markdown: text)?.header, ["Quantity", "Unit"])
    }

    func testTabStillMovesBetweenCells() {
        let text = NoteTableEditing.Table(markdown: table)!.markdown
        let speed = at("Speed", text)
        let edit = NoteEditing.tab(in: text, selection: NSRange(location: speed, length: 0), backward: false)
        XCTAssertEqual((text as NSString).substring(with: edit!.selection), "m/s")
    }
}
