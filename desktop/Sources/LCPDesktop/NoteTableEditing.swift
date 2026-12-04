import Foundation
import LCPContextServices

/// Build 130: editing GFM pipe tables — rows, columns, the header row — by rewriting the table with
/// its cells padded so the columns fit their widest cell. A table is only rewritten when it's edited.
enum NoteTableEditing {
    enum Alignment: Equatable { case none, left, center, right }

    struct Table: Equatable {
        var header: [String]
        var alignments: [Alignment]
        var rows: [[String]]

        /// GFM always has a header row; an empty one means the table is shown without a header.
        var hasHeader: Bool { header.contains { !$0.trimmingCharacters(in: .whitespaces).isEmpty } }
        var columns: Int { header.count }

        init?(markdown: String) {
            let lines = markdown.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            guard lines.count >= 2 else { return nil }
            let delimiter = NoteBlocks.tableCells(lines[1])
            guard !delimiter.isEmpty, delimiter.allSatisfy({ $0.range(of: #"^:?-+:?$"#, options: .regularExpression) != nil }) else { return nil }
            header = NoteBlocks.tableCells(lines[0])
            alignments = delimiter.map { cell in
                switch (cell.hasPrefix(":"), cell.hasSuffix(":")) {
                case (true, true): .center
                case (true, false): .left
                case (false, true): .right
                default: .none
                }
            }
            rows = lines.dropFirst(2).map(NoteBlocks.tableCells)
            normalize()
        }

        init(header: [String], alignments: [Alignment], rows: [[String]]) {
            self.header = header; self.alignments = alignments; self.rows = rows
            normalize()
        }

        mutating func normalize() {
            let count = max(header.count, alignments.count, rows.map(\.count).max() ?? 0, 1)
            func pad(_ row: [String]) -> [String] { Array(row.prefix(count)) + Array(repeating: "", count: max(0, count - row.count)) }
            header = pad(header)
            alignments = Array(alignments.prefix(count)) + Array(repeating: .none, count: max(0, count - alignments.count))
            rows = rows.map(pad)
        }

        /// The table with every column padded to its widest cell.
        var markdown: String {
            let widths = (0..<columns).map { column in
                max(3, ([header] + rows).map { $0[column].count }.max() ?? 0)
            }
            func line(_ cells: [String]) -> String {
                "| " + cells.enumerated().map { column, cell in
                    let space = String(repeating: " ", count: widths[column] - cell.count)
                    return alignments[column] == .right ? space + cell : alignments[column] == .center
                        ? String(repeating: " ", count: (widths[column] - cell.count) / 2) + cell + String(repeating: " ", count: (widths[column] - cell.count + 1) / 2)
                        : cell + space
                }.joined(separator: " | ") + " |"
            }
            let delimiter = "| " + alignments.enumerated().map { column, alignment in
                let dashes = widths[column] - (alignment == .center ? 2 : alignment == .none ? 0 : 1)
                switch alignment {
                case .none: return String(repeating: "-", count: widths[column])
                case .left: return ":" + String(repeating: "-", count: dashes)
                case .right: return String(repeating: "-", count: dashes) + ":"
                case .center: return ":" + String(repeating: "-", count: dashes) + ":"
                }
            }.joined(separator: " | ") + " |"
            return ([line(header), delimiter] + rows.map(line)).joined(separator: "\n")
        }
    }

    /// The table holding `location`, its range, and the caret's row (-1 for the header) and column.
    static func locate(_ location: Int, in text: String) -> (table: Table, block: NoteBlock, row: Int, column: Int)? {
        guard let block = NoteBlockEditing.blocks(in: text).first(where: { $0.kind == .table && NSLocationInRange(location, NSRange(location: $0.range.location, length: $0.range.length + 1)) }),
              let table = Table(markdown: (text as NSString).substring(with: block.range)) else { return nil }
        let lines = NoteBlocks.lines(in: text)
        var row = -1, column = 0
        for (offset, index) in block.lines.enumerated() where lines[index].range.location <= location {
            row = offset == 0 ? -1 : offset - 2
            let cells = NoteEditing.cellRanges(in: text, line: lines[index].range)
            column = cells.lastIndex { $0.location <= location } ?? 0
        }
        return (table, block, max(-1, row), min(column, table.columns - 1))
    }

    private static func replace(_ block: NoteBlock, with table: Table, caretRow: Int, column: Int, in text: String) -> NoteEdit {
        let markdown = table.markdown
        // The caret goes to the start of the cell it was in (header is row -1).
        let lines = markdown.components(separatedBy: "\n")
        let lineIndex = max(0, min(lines.count - 1, caretRow < 0 ? 0 : caretRow + 2))
        let before = lines[..<lineIndex].reduce(0) { $0 + ($1 as NSString).length + 1 }
        let pipes = lines[lineIndex].indices.filter { lines[lineIndex][$0] == "|" }
        let pipe = pipes.indices.contains(column) ? lines[lineIndex].distance(from: lines[lineIndex].startIndex, to: pipes[column]) + 2 : 2
        return NoteEdit(range: block.range, replacement: markdown, selection: NSRange(location: block.range.location + before + pipe, length: 0))
    }

    static func addRow(below location: Int, in text: String) -> NoteEdit? {
        guard var found = locate(location, in: text) else { return nil }
        let at = max(0, found.row + 1)
        found.table.rows.insert(Array(repeating: "", count: found.table.columns), at: min(at, found.table.rows.count))
        return replace(found.block, with: found.table, caretRow: at, column: 0, in: text)
    }

    static func removeRow(at location: Int, in text: String) -> NoteEdit? {
        guard var found = locate(location, in: text), found.row >= 0, found.table.rows.indices.contains(found.row) else { return nil }
        found.table.rows.remove(at: found.row)
        return replace(found.block, with: found.table, caretRow: min(found.row, found.table.rows.count - 1), column: found.column, in: text)
    }

    static func addColumn(right location: Int, in text: String) -> NoteEdit? {
        guard var found = locate(location, in: text) else { return nil }
        let at = found.column + 1
        found.table.header.insert("", at: at)
        found.table.alignments.insert(.none, at: at)
        for index in found.table.rows.indices { found.table.rows[index].insert("", at: at) }
        return replace(found.block, with: found.table, caretRow: found.row, column: at, in: text)
    }

    static func removeColumn(at location: Int, in text: String) -> NoteEdit? {
        guard var found = locate(location, in: text), found.table.columns > 1 else { return nil }
        let at = found.column
        found.table.header.remove(at: at)
        found.table.alignments.remove(at: at)
        for index in found.table.rows.indices { found.table.rows[index].remove(at: at) }
        return replace(found.block, with: found.table, caretRow: found.row, column: max(0, at - 1), in: text)
    }

    /// Header row on or off. Off moves the header into the first row and leaves an empty header.
    static func toggleHeader(at location: Int, in text: String) -> NoteEdit? {
        guard var found = locate(location, in: text) else { return nil }
        if found.table.hasHeader {
            found.table.rows.insert(found.table.header, at: 0)
            found.table.header = Array(repeating: "", count: found.table.columns)
        } else if !found.table.rows.isEmpty {
            found.table.header = found.table.rows.removeFirst()
        } else { return nil }
        return replace(found.block, with: found.table, caretRow: max(-1, found.row), column: found.column, in: text)
    }

    // MARK: Grid editing (build 130)

    /// What a key does in the grid's cell editor.
    enum Move: Equatable { case stay, next, previous, down }

    /// A cell's text as stored in a pipe table: one line, with any unescaped pipe escaped.
    static func cellMarkdown(_ value: String) -> String {
        var out = ""
        var escaped = false
        for character in value.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ") {
            if character == "|" && !escaped { out.append("\\") }
            out.append(character)
            escaped = character == "\\" && !escaped
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// The cell's text in the editor (as stored).
    static func cell(_ table: Table, row: Int, column: Int) -> String? {
        guard table.header.indices.contains(column) else { return nil }
        if row < 0 { return table.header[column] }
        return table.rows.indices.contains(row) ? table.rows[row][column] : nil
    }

    /// Sets a cell, then moves as the key asks: Tab to the next cell (a new row after the last),
    /// Shift-Tab to the previous one, Return down a row (a new row below the last). Returns the
    /// table and the cell to edit next (nil to stop editing).
    static func edit(_ table: Table, row: Int, column: Int, value: String?, move: Move) -> (table: Table, next: (row: Int, column: Int)?) {
        var table = table
        if let value, table.header.indices.contains(column) {
            let stored = cellMarkdown(value)
            if row < 0 { table.header[column] = stored } else if table.rows.indices.contains(row) { table.rows[row][column] = stored }
        }
        let firstRow = table.hasHeader ? -1 : 0
        let empty = Array(repeating: "", count: table.columns)
        switch move {
        case .stay: return (table, nil)
        case .next:
            if column + 1 < table.columns { return (table, (row, column + 1)) }
            if row + 1 >= table.rows.count { table.rows.append(empty) }
            return (table, (row + 1, 0))
        case .previous:
            if column > 0 { return (table, (row, column - 1)) }
            if row - 1 >= firstRow { return (table, (row - 1, table.columns - 1)) }
            return (table, (row, column))
        case .down:
            if row + 1 >= table.rows.count { table.rows.append(empty) }
            return (table, (row + 1, column))
        }
    }

    /// The edit replacing a table block with `table`, or nil when nothing changed (so the note
    /// stays byte for byte as it was). The caret is left at `caret`.
    static func replacing(_ block: NoteBlock, in text: String, with table: Table, original: Table, caret: Int) -> NoteEdit? {
        guard table != original else { return nil }
        return NoteEdit(range: block.range, replacement: table.markdown, selection: NSRange(location: caret, length: 0))
    }

    /// The hover "+" controls: a row added at the bottom, a column at the right.
    static func appendRow(_ table: Table) -> Table {
        var table = table
        table.rows.append(Array(repeating: "", count: table.columns))
        return table
    }

    static func appendColumn(_ table: Table) -> Table {
        var table = table
        table.header.append(""); table.alignments.append(.none)
        for index in table.rows.indices { table.rows[index].append("") }
        return table
    }

    /// The first character of a cell's text in the note (for block-menu actions on that cell).
    static func location(row: Int, column: Int, of block: NoteBlock, in text: String) -> Int {
        let lines = NoteBlocks.lines(in: text)
        let offset = row < 0 ? 0 : row + 2
        guard offset < block.lines.count else { return block.range.location }
        let line = lines[block.lines.lowerBound + offset].range
        let cells = NoteEditing.cellRanges(in: text, line: line)
        return cells.indices.contains(column) ? cells[column].location : line.location
    }
}
