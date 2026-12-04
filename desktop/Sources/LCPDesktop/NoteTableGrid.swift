import AppKit
import LCPContextServices

// Build 130: tables edit in the grid, as in Notion. The note text stays a GFM pipe table; a click
// on a cell puts a one-line field over it showing that cell's Markdown, and each committed cell
// rewrites the table (columns padded) as one undoable change. Nothing is written when a cell is
// left unchanged, so an untouched table stays byte for byte as it was.

/// A cell of a table drawn as a grid: the table's first character, its row (-1 is the header) and column.
struct NoteTableCell: Equatable {
    var table: Int
    var row: Int
    var column: Int
}

/// Centres the field's text vertically in the cell.
final class NoteTableCellFieldCell: NSTextFieldCell {
    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        var r = super.drawingRect(forBounds: rect)
        let height = cellSize(forBounds: rect).height
        if height < r.height { r.origin.y += ((r.height - height) / 2).rounded(); r.size.height = height }
        return r
    }
}

/// The field over the cell being edited, and its keys.
final class NoteTableCellEditor: NSObject, NSTextFieldDelegate {
    let field: NSTextField
    let cell: NoteTableCell
    weak var editor: NoteTextView?
    private(set) var finished = false

    init(cell: NoteTableCell, value: String, font: NSFont, alignment: NSTextAlignment, editor: NoteTextView) {
        self.cell = cell
        self.editor = editor
        field = NSTextField(frame: .zero)
        field.cell = NoteTableCellFieldCell(textCell: value)
        super.init()
        field.isEditable = true
        field.isSelectable = true
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = font
        field.alignment = alignment
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.cell?.usesSingleLineMode = true
        field.delegate = self
        field.setAccessibilityLabel(cell.row < 0 ? "Header, column \(cell.column + 1)" : "Row \(cell.row + 1), column \(cell.column + 1)")
    }

    func finish() {
        finished = true
        field.delegate = nil
        field.removeFromSuperview()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertTab(_:)): editor?.commitCell(.next)
        case #selector(NSResponder.insertBacktab(_:)): editor?.commitCell(.previous)
        case #selector(NSResponder.insertNewline(_:)): editor?.commitCell(.down)
        case #selector(NSResponder.cancelOperation(_:)): editor?.commitCell(.stay)
        default: return false
        }
        return true
    }

    /// Focus left the field another way (a click elsewhere): keep what was typed.
    func controlTextDidEndEditing(_ notification: Notification) {
        guard !finished else { return }
        editor?.commitCell(.stay, focusEditor: false)
    }
}

extension NoteTextView {
    /// The table block that starts at `character`, parsed.
    func gridTable(at character: Int) -> (block: NoteBlock, table: NoteTableEditing.Table)? {
        guard let block = NoteBlockEditing.blocks(in: string).first(where: { $0.kind == .table && $0.range.location == character }),
              let table = NoteTableEditing.Table(markdown: (string as NSString).substring(with: block.range)) else { return nil }
        return (block, table)
    }

    /// The tables drawn as grids (their first characters).
    var gridTableStarts: [Int] {
        noteLayout.presentation.drawn.compactMap { character, glyph in
            if case .table = glyph { return character }
            return nil
        }.sorted()
    }

    /// A grid and its frame in view coordinates.
    func gridFrame(_ character: Int) -> (grid: NoteTable, frame: NSRect)? {
        guard case .table(let grid)? = noteLayout.presentation.drawn[character],
              let (rect, _) = noteLayout.rect(forDrawnCharacter: character) else { return nil }
        return (grid, rect.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y))
    }

    /// A cell's frame in view coordinates.
    func cellFrame(_ cell: NoteTableCell) -> NSRect? {
        guard let (grid, frame) = gridFrame(cell.table),
              let box = grid.cellFrame(drawnRow: grid.drawnRow(forTableRow: cell.row), column: cell.column, width: noteLayout.displayWidth()) else { return nil }
        return box.offsetBy(dx: frame.minX, dy: frame.minY)
    }

    /// The grid cell under a point (view coordinates).
    func gridCell(at point: NSPoint) -> NoteTableCell? {
        for start in gridTableStarts {
            guard let (grid, frame) = gridFrame(start), frame.contains(point),
                  let (row, column) = grid.cell(at: NSPoint(x: point.x - frame.minX, y: point.y - frame.minY), width: noteLayout.displayWidth()) else { continue }
            return NoteTableCell(table: start, row: grid.tableRow(forDrawnRow: row), column: column)
        }
        return nil
    }

    /// The hover "+" bars: below the grid (add a row) and at its right (add a column).
    func tableControls(_ character: Int) -> (addRow: NSRect, addColumn: NSRect)? {
        guard let (_, frame) = gridFrame(character) else { return nil }
        return (NSRect(x: frame.minX, y: frame.maxY + 3, width: frame.width, height: 14),
                NSRect(x: frame.maxX + 3, y: frame.minY, width: 14, height: frame.height))
    }

    /// Hovering over or just beside a grid shows its controls.
    func updateTableHover(at point: NSPoint) {
        let hovered = gridTableStarts.first { start in
            guard let (_, frame) = gridFrame(start) else { return false }
            return NSRect(x: frame.minX, y: frame.minY, width: frame.width + 20, height: frame.height + 20).contains(point)
        }
        if hovered != hoveredTable { hoveredTable = hovered; needsDisplay = true }
    }

    func drawTableControls() {
        guard isEditable, let start = hoveredTable ?? cellEditor?.cell.table, let controls = tableControls(start) else { return }
        for rect in [controls.addRow, controls.addColumn] {
            NSColor.textColor.withAlphaComponent(0.06).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
            let plus = NSAttributedString(string: "+", attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor])
            let size = plus.size()
            plus.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
        }
        if let editing = cellEditor, let box = cellFrame(editing.cell) {
            NSColor.controlAccentColor.setStroke()
            let outline = NSBezierPath(rect: box.insetBy(dx: 1, dy: 1))
            outline.lineWidth = 2
            outline.stroke()
        }
    }

    /// A click on a hover control or a grid cell (true when handled).
    func handleTableClick(at point: NSPoint) -> Bool {
        guard isEditable else { return false }
        for start in gridTableStarts {
            guard let controls = tableControls(start) else { continue }
            if controls.addRow.contains(point) { addTableRow(start); return true }
            if controls.addColumn.contains(point) { addTableColumn(start); return true }
        }
        guard let cell = gridCell(at: point) else { return false }
        beginCellEdit(cell)
        return true
    }

    /// "+" below the grid: a new last row, its first cell being edited.
    func addTableRow(_ start: Int) {
        commitCell(.stay, focusEditor: false)
        guard let (block, table) = gridTable(at: start) else { return }
        let grown = NoteTableEditing.appendRow(table)
        guard let edit = NoteTableEditing.replacing(block, in: string, with: grown, original: table, caret: caretOutside(start, length: grown.markdown.utf16.count)) else { return }
        applyGridEdit(edit)
        beginCellEdit(NoteTableCell(table: start, row: grown.rows.count - 1, column: 0))
    }

    /// "+" at the grid's right: a new last column, its first cell being edited.
    func addTableColumn(_ start: Int) {
        commitCell(.stay, focusEditor: false)
        guard let (block, table) = gridTable(at: start) else { return }
        let grown = NoteTableEditing.appendColumn(table)
        guard let edit = NoteTableEditing.replacing(block, in: string, with: grown, original: table, caret: caretOutside(start, length: grown.markdown.utf16.count)) else { return }
        applyGridEdit(edit)
        beginCellEdit(NoteTableCell(table: start, row: grown.hasHeader ? -1 : 0, column: grown.columns - 1))
    }

    /// Where the caret goes while the grid is edited: outside the table, so it stays a grid.
    func caretOutside(_ start: Int, length: Int) -> Int {
        let end = start + length
        let total = (string as NSString).length + length - (gridTable(at: start)?.block.range.length ?? length)
        if end < total { return end + 1 }
        return max(0, start - 1)
    }

    /// Applies a table rewrite as one undoable change without moving the view.
    func applyGridEdit(_ edit: NoteEdit) {
        guard shouldChangeText(in: edit.range, replacementString: edit.replacement) else { return }
        textStorage?.replaceCharacters(in: edit.range, with: edit.replacement)
        didChangeText()
        setSelectedRange(edit.selection)
    }

    /// Opens the field over a cell.
    func beginCellEdit(_ cell: NoteTableCell) {
        if cellEditor != nil { commitCell(.stay, focusEditor: false) }
        guard isEditable, let (_, table) = gridTable(at: cell.table),
              let value = NoteTableEditing.cell(table, row: cell.row, column: cell.column) else { return }
        let header = cell.row < 0 && table.hasHeader
        let alignment: NSTextAlignment = switch table.alignments[cell.column] { case .center: .center; case .right: .right; default: .natural }
        let editing = NoteTableCellEditor(cell: cell, value: value, font: header ? NoteTable.headerFont(styler.bodyFont) : styler.bodyFont,
                                          alignment: alignment, editor: self)
        cellEditor = editing
        lastGridCell = cell
        addSubview(editing.field)
        restyle(force: true)
        positionCellEditor()
        window?.makeFirstResponder(editing.field)
        editing.field.currentEditor()?.selectedRange = NSRange(location: (value as NSString).length, length: 0)
        if let frame = cellFrame(cell) { scrollToVisible(frame.insetBy(dx: 0, dy: -8)) }
        needsDisplay = true
    }

    /// Keeps the field over its cell after layout changes.
    func positionCellEditor() {
        guard let editing = cellEditor else { return }
        if case .table(let grid)? = noteLayout.presentation.drawn[editing.cell.table] {
            noteLayout.presentation.editingCell = (editing.cell.table, grid.drawnRow(forTableRow: editing.cell.row), editing.cell.column)
        }
        guard let box = cellFrame(editing.cell) else { return }
        editing.field.frame = NSRect(x: box.minX + NoteTable.padX - 2, y: box.minY + 2, width: box.width - NoteTable.padX * 2 + 4, height: box.height - 4)
    }

    /// Writes the cell being edited (if it changed) and moves as the key asks; with no next cell
    /// the caret returns to the note, outside the table.
    func commitCell(_ move: NoteTableEditing.Move, focusEditor: Bool = true) {
        guard let editing = cellEditor else { return }
        cellEditor = nil
        noteLayout.presentation.editingCell = nil
        let value = editing.field.stringValue
        editing.finish()
        defer { needsDisplay = true }
        guard let (block, table) = gridTable(at: editing.cell.table) else { restyle(force: true); return }
        let result = NoteTableEditing.edit(table, row: editing.cell.row, column: editing.cell.column, value: value, move: move)
        let length = result.table == table ? block.range.length : result.table.markdown.utf16.count
        let caret = caretOutside(editing.cell.table, length: length)
        if let edit = NoteTableEditing.replacing(block, in: string, with: result.table, original: table, caret: caret) {
            applyGridEdit(edit)
        } else {
            restyle(force: true)
        }
        if let next = result.next {
            beginCellEdit(NoteTableCell(table: editing.cell.table, row: next.row, column: next.column))
        } else if focusEditor {
            setSelectedRange(NSRange(location: caret, length: 0))
            window?.makeFirstResponder(self)
        }
    }

    /// Block menu: a row or column action on the cell last edited (or the first one), keeping the grid.
    func tableMenuEdit(_ start: Int, _ make: (Int, String) -> NoteEdit?) {
        commitCell(.stay, focusEditor: false)
        guard let (block, _) = gridTable(at: start) else { return }
        let isGrid = gridFrame(start) != nil
        let location: Int
        if isGrid {
            let cell = lastGridCell.flatMap { $0.table == start ? $0 : nil }
            location = NoteTableEditing.location(row: cell?.row ?? -1, column: cell?.column ?? 0, of: block, in: string)
        } else {
            location = NSLocationInRange(selectedRange().location, block.range) ? selectedRange().location : block.range.location + 2
        }
        guard let edit = make(location, string) else { return }
        if isGrid {
            let caret = caretOutside(start, length: (edit.replacement as NSString).length)
            applyGridEdit(NoteEdit(range: edit.range, replacement: edit.replacement, selection: NSRange(location: caret, length: 0)))
        } else {
            apply(edit)
        }
    }

    /// "Edit as Markdown": the caret goes into the table, which shows its source until the caret leaves.
    func editTableAsMarkdown(_ start: Int) {
        commitCell(.stay, focusEditor: false)
        guard let (block, _) = gridTable(at: start) else { return }
        let location = NoteTableEditing.location(row: -1, column: 0, of: block, in: string)
        window?.makeFirstResponder(self)
        setSelectedRange(NSRange(location: location, length: 0))
        restyle(force: true)
        scrollRangeToVisible(NSRange(location: location, length: 0))
    }
}
