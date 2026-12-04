import Foundation
import LCPContextServices

/// One change to a note's text and where the selection goes after it (UTF-16 ranges).
struct NoteEdit: Equatable {
    var range: NSRange
    var replacement: String
    var selection: NSRange
}

/// Build 128: the note editor's commands as pure functions over Markdown text, so each can be
/// tested on its own. The text view applies an edit through its normal undoable path.
enum NoteEditing {
    // MARK: Lines

    static func line(at location: Int, in text: String) -> (line: NoteLine, index: Int, lines: [NoteLine])? {
        let lines = NoteBlocks.lines(in: text)
        guard let index = lines.lastIndex(where: { $0.range.location <= location }) else { return nil }
        return (lines[index], index, lines)
    }

    private static func substring(_ text: String, _ range: NSRange) -> String { (text as NSString).substring(with: range) }

    /// The list marker a new item after `line` gets: the same bullet, the next number, an unchecked box.
    static func nextMarker(for line: NoteLine, in text: String) -> String? {
        guard let marker = line.markerRange else { return nil }
        let current = substring(text, marker)
        switch line.kind {
        case .bullet: return String(current.prefix(1)) + " "
        case .task: return String(current.prefix(1)) + " [ ] "
        case .ordered(let number):
            let delimiter = current.contains(")") ? ")" : "."
            return "\(number + 1)\(delimiter) "
        default: return nil
        }
    }

    // MARK: Return

    /// Return: continues a list, quote or callout; Return on an empty item ends it. Also the
    /// Return shortcuts: "```" opens a code block, "$$" a math block, and "---" under text becomes a
    /// divider rather than a heading underline. Nil means a plain line break.
    static func newline(in text: String, selection: NSRange) -> NoteEdit? {
        guard selection.length == 0, let (line, index, lines) = line(at: selection.location, in: text) else { return nil }
        let caret = selection.location
        let lineText = substring(text, line.range)
        let atEnd = caret == NSMaxRange(line.range)
        let trimmed = lineText.trimmingCharacters(in: .whitespaces)
        // ``` + Return: a code block with its closing fence.
        if line.kind == .fence, atEnd, !hasClosing(after: index, in: lines, kind: .fence) {
            let indent = String(lineText.prefix { $0 == " " })
            let insert = "\n" + indent + "\n" + indent + String(trimmed.prefix { $0 == "`" || $0 == "~" })
            return NoteEdit(range: NSRange(location: caret, length: 0), replacement: insert,
                            selection: NSRange(location: caret + 1 + indent.utf16.count, length: 0))
        }
        // $$ + Return: a display math block.
        if line.kind == .mathFence, atEnd, !hasClosing(after: index, in: lines, kind: .mathFence) {
            return NoteEdit(range: NSRange(location: caret, length: 0), replacement: "\n\n$$",
                            selection: NSRange(location: caret + 1, length: 0))
        }
        // --- under a paragraph: keep it a divider by separating it from the text above.
        if line.kind == .setextUnderline, atEnd, trimmed.allSatisfy({ $0 == "-" }) {
            let replacement = "\n" + lineText + "\n"
            return NoteEdit(range: line.range, replacement: replacement,
                            selection: NSRange(location: line.range.location + replacement.utf16.count, length: 0))
        }
        switch line.kind {
        case .bullet, .ordered, .task:
            guard let marker = line.markerRange, let next = nextMarker(for: line, in: text) else { return nil }
            let content = NSRange(location: NSMaxRange(marker), length: NSMaxRange(line.range) - NSMaxRange(marker))
            if substring(text, content).trimmingCharacters(in: .whitespaces).isEmpty {
                // An empty item ends the list: the line becomes an empty paragraph.
                return NoteEdit(range: line.range, replacement: "", selection: NSRange(location: line.range.location, length: 0))
            }
            guard caret >= NSMaxRange(marker) else { return nil }
            let indent = String(lineText.prefix { $0 == " " || $0 == "\t" })
            let insert = "\n" + indent + next
            return NoteEdit(range: NSRange(location: caret, length: 0), replacement: insert,
                            selection: NSRange(location: caret + insert.utf16.count, length: 0))
        case .quote, .calloutBody, .calloutHeader:
            guard let marker = line.markerRange else { return nil }
            if case .calloutHeader = line.kind {} else if substring(text, NSRange(location: NSMaxRange(marker), length: NSMaxRange(line.range) - NSMaxRange(marker)))
                .trimmingCharacters(in: .whitespaces).isEmpty {
                return NoteEdit(range: line.range, replacement: "", selection: NSRange(location: line.range.location, length: 0))
            }
            return NoteEdit(range: NSRange(location: caret, length: 0), replacement: "\n> ",
                            selection: NSRange(location: caret + 3, length: 0))
        default:
            return nil
        }
    }

    private static func hasClosing(after index: Int, in lines: [NoteLine], kind: NoteLine.Kind) -> Bool {
        lines.dropFirst(index + 1).contains { $0.kind == kind && $0.blockStart == index }
    }

    // MARK: Space shortcuts

    /// After a space is typed: "[] " becomes a to-do ("- [ ] "). Headings, lists and quotes are
    /// already Markdown ("# ", "- ", "1. ", "> "), so they style as typed.
    static func shortcutAfterSpace(in text: String, caret: Int) -> NoteEdit? {
        guard let (line, _, _) = line(at: caret, in: text) else { return nil }
        let before = substring(text, NSRange(location: line.range.location, length: caret - line.range.location))
        let indent = before.prefix { $0 == " " || $0 == "\t" }
        if before.dropFirst(indent.count) == "[] " {
            let start = line.range.location + indent.utf16.count
            return NoteEdit(range: NSRange(location: start, length: 3), replacement: "- [ ] ",
                            selection: NSRange(location: start + 6, length: 0))
        }
        return nil
    }

    // MARK: Tab

    /// Tab and Shift-Tab: indent or outdent the selected list items by four spaces, which nests
    /// them under the item above in CommonMark. In a table, move to the next or previous cell.
    static func tab(in text: String, selection: NSRange, backward: Bool) -> NoteEdit? {
        let lines = NoteBlocks.lines(in: text)
        guard let first = lines.lastIndex(where: { $0.range.location <= selection.location }) else { return nil }
        if case .tableRow = lines[first].kind { return tableCell(in: text, lines: lines, row: first, selection: selection, backward: backward) }
        let last = lines.lastIndex(where: { $0.range.location <= NSMaxRange(selection) }) ?? first
        let items = (first...last).filter {
            switch lines[$0].kind { case .bullet, .ordered, .task: return true; default: return false }
        }
        guard !items.isEmpty, items.count == last - first + 1 else { return nil }
        let block = NSRange(location: lines[first].range.location, length: NSMaxRange(lines[last].range) - lines[first].range.location)
        var shift = 0, firstShift = 0
        var out: [String] = []
        for (n, index) in (first...last).enumerated() {
            let lineText = substring(text, lines[index].range)
            if backward {
                let remove = min(4, lineText.prefix { $0 == " " }.count)
                out.append(String(lineText.dropFirst(remove))); shift -= remove
                if n == 0 { firstShift = -remove }
            } else {
                out.append("    " + lineText); shift += 4
                if n == 0 { firstShift = 4 }
            }
        }
        guard shift != 0 else { return nil }
        let replacement = out.joined(separator: "\n")
        let location = max(lines[first].range.location, selection.location + firstShift)
        let length = selection.length == 0 ? 0 : max(0, selection.length + shift - firstShift)
        return NoteEdit(range: block, replacement: replacement, selection: NSRange(location: location, length: length))
    }

    private static func tableCell(in text: String, lines: [NoteLine], row: Int, selection: NSRange, backward: Bool) -> NoteEdit? {
        // Cells of every row in this table, as content ranges (between pipes, trimmed).
        var rows: [Int] = []
        var i = row
        while i >= 0, case .tableRow = lines[i].kind { i -= 1 }
        i += 1
        while i < lines.count, case .tableRow(let delimiter) = lines[i].kind { if !delimiter { rows.append(i) }; i += 1 }
        var cells: [NSRange] = []
        for index in rows { cells += cellRanges(in: text, line: lines[index].range) }
        let caret = selection.location
        let current = cells.firstIndex { $0.location <= caret && caret <= NSMaxRange($0) }
        if backward {
            let previous = current.map { $0 > 0 ? cells[$0 - 1] : nil } ?? cells.last { NSMaxRange($0) < caret }
            guard let previous else { return nil }
            return NoteEdit(range: NSRange(location: caret, length: 0), replacement: "", selection: previous)
        }
        if let next = current.map({ $0 + 1 < cells.count ? cells[$0 + 1] : nil }) ?? cells.first(where: { $0.location > caret }) {
            return NoteEdit(range: NSRange(location: caret, length: 0), replacement: "", selection: next)
        }
        // From the last cell: a new row with the same number of columns.
        guard let lastRow = rows.last else { return nil }
        let columns = cellRanges(in: text, line: lines[lastRow].range).count
        let insert = "\n|" + String(repeating: "  |", count: max(1, columns))
        let end = NSMaxRange(lines[lastRow].range)
        return NoteEdit(range: NSRange(location: end, length: 0), replacement: insert, selection: NSRange(location: end + 3, length: 0))
    }

    /// Each cell's content range in a pipe-table row (between the pipes, without padding spaces).
    static func cellRanges(in text: String, line: NSRange) -> [NSRange] {
        let ns = text as NSString
        var pipes: [Int] = []
        var i = line.location
        while i < NSMaxRange(line) {
            let c = ns.character(at: i)
            if c == 92 { i += 2; continue }   // \|
            if c == 124 { pipes.append(i) }
            i += 1
        }
        var bounds = pipes
        let trimmedStart = line.location + (ns.substring(with: line).prefix { $0 == " " }.utf16.count)
        if bounds.first != trimmedStart { bounds.insert(trimmedStart - 1, at: 0) }
        if let last = bounds.last, ns.substring(with: NSRange(location: last + 1, length: NSMaxRange(line) - last - 1)).trimmingCharacters(in: .whitespaces).isEmpty == false {
            bounds.append(NSMaxRange(line))
        }
        var cells: [NSRange] = []
        for (a, b) in zip(bounds, bounds.dropFirst()) {
            var start = a + 1, end = b
            while start < end, ns.character(at: start) == 32 { start += 1 }
            while end > start, ns.character(at: end - 1) == 32 { end -= 1 }
            if start == end, b - a > 1 { start = a + 1 + min(1, b - a - 1); end = start }
            cells.append(NSRange(location: start, length: end - start))
        }
        return cells
    }

    // MARK: Inline commands

    /// ⌘B, ⌘I, ⌘E: wraps the selection in a marker, or removes it if the selection is already
    /// wrapped. With no selection, inserts the pair and puts the caret between them.
    static func toggleWrap(in text: String, selection: NSRange, marker: String) -> NoteEdit {
        let ns = text as NSString
        let width = marker.utf16.count
        let selected = ns.substring(with: selection)
        if selected.count >= width * 2, selected.hasPrefix(marker), selected.hasSuffix(marker) {
            let inner = String(selected.dropFirst(marker.count).dropLast(marker.count))
            return NoteEdit(range: selection, replacement: inner, selection: NSRange(location: selection.location, length: inner.utf16.count))
        }
        if selection.location >= width, NSMaxRange(selection) + width <= ns.length,
           ns.substring(with: NSRange(location: selection.location - width, length: width)) == marker,
           ns.substring(with: NSRange(location: NSMaxRange(selection), length: width)) == marker {
            let outer = NSRange(location: selection.location - width, length: selection.length + width * 2)
            return NoteEdit(range: outer, replacement: selected, selection: NSRange(location: outer.location, length: selection.length))
        }
        return NoteEdit(range: selection, replacement: marker + selected + marker,
                        selection: NSRange(location: selection.location + width, length: selection.length))
    }

    /// ⌘K: "[selection](https://)" with the address selected to type over.
    static func link(in text: String, selection: NSRange) -> NoteEdit {
        let label = (text as NSString).substring(with: selection)
        let shown = label.isEmpty ? "link" : label
        let replacement = "[\(shown)](https://)"
        let urlStart = selection.location + shown.utf16.count + 3
        return NoteEdit(range: selection, replacement: replacement, selection: NSRange(location: urlStart, length: 8))
    }

    /// ⌘⇧E: an inline equation around the selection, or "$x$" with the x selected.
    static func inlineMath(in text: String, selection: NSRange) -> NoteEdit {
        let selected = (text as NSString).substring(with: selection)
        let inner = selected.isEmpty ? "x" : selected
        return NoteEdit(range: selection, replacement: "$" + inner + "$", selection: NSRange(location: selection.location + 1, length: inner.utf16.count))
    }

    // MARK: To-dos

    static func toggleCheckbox(in text: String, line: NoteLine) -> NoteEdit? {
        guard case .task(let checked) = line.kind, let box = line.checkboxRange else { return nil }
        return NoteEdit(range: box, replacement: checked ? "[ ]" : "[x]", selection: NSRange(location: NSMaxRange(line.range), length: 0))
    }

    // MARK: Slash menu

    enum Block: String, CaseIterable, Identifiable {
        case text = "Text", heading1 = "Heading 1", heading2 = "Heading 2", heading3 = "Heading 3", heading4 = "Heading 4"
        case bullet = "Bulleted list", numbered = "Numbered list", todo = "To-do", toggle = "Toggle"
        case quote = "Quote", callout = "Callout", code = "Code", divider = "Divider", table = "Table"
        case mathBlock = "Math block", inlineMath = "Inline math", cite = "Cite a source"
        case toggleHeading1 = "Toggle heading 1", toggleHeading2 = "Toggle heading 2", toggleHeading3 = "Toggle heading 3"
        case toc = "Table of contents", emoji = "Emoji", date = "Date"
        // Build 131: media.
        case image = "Image", file = "File", media = "Audio or video", lecture = "Lecture"
        // Build 132.
        case lectureNotes = "Lecture notes"

        var id: String { rawValue }
        var title: String { rawValue }

        var symbol: String {
            switch self {
            case .text: "text.alignleft"
            case .heading1: "textformat.size.larger"
            case .heading2: "textformat.size"
            case .heading3: "textformat.size.smaller"
            case .heading4: "textformat"
            case .toggleHeading1, .toggleHeading2, .toggleHeading3: "chevron.right.square"
            case .toc: "list.bullet.indent"
            case .emoji: "face.smiling"
            case .date: "calendar"
            case .image: "photo"
            case .file: "doc"
            case .media: "play.rectangle"
            case .lecture: "waveform"
            case .lectureNotes: "sparkles"
            case .bullet: "list.bullet"
            case .numbered: "list.number"
            case .todo: "checkmark.square"
            case .toggle: "chevron.right"
            case .quote: "text.quote"
            case .callout: "exclamationmark.bubble"
            case .code: "chevron.left.forwardslash.chevron.right"
            case .divider: "minus"
            case .table: "tablecells"
            case .mathBlock: "function"
            case .inlineMath: "x.squareroot"
            case .cite: "at"
            }
        }

        var detail: String {
            switch self {
            case .text: "Plain text"
            case .heading1: "Big section heading"
            case .heading2: "Medium section heading"
            case .heading3: "Small section heading"
            case .heading4: "Smallest section heading"
            case .toggleHeading1: "A big heading that shows or hides content"
            case .toggleHeading2: "A medium heading that shows or hides content"
            case .toggleHeading3: "A small heading that shows or hides content"
            case .toc: "Links to this note's headings"
            case .emoji: "Insert an emoji"
            case .date: "A date, or a coursework due date"
            case .image: "Upload an image, or embed one from a link"
            case .file: "Attach a file, shown as a card"
            case .media: "An audio or video player"
            case .lecture: "Embed a recording from this class"
            case .lectureNotes: "AI notes from a transcribed lecture, for review"
            case .bullet: "A simple bulleted list"
            case .numbered: "A list with numbers"
            case .todo: "Track tasks with a checkbox"
            case .toggle: "Show or hide content"
            case .quote: "Capture a quote"
            case .callout: "Make text stand out"
            case .code: "A block of code"
            case .divider: "Separate sections"
            case .table: "A simple table"
            case .mathBlock: "A display equation (TeX)"
            case .inlineMath: "An equation in a line (TeX)"
            case .cite: "Mention a source from this class"
            }
        }

        /// What VoiceOver says for the item.
        var accessibilityLabel: String { "\(title), \(detail)" }
    }

    /// Items matching what's typed after "/", best first: title prefix, then word prefix, then contains.
    static func slashItems(matching query: String) -> [Block] {
        let q = query.lowercased().trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return Block.allCases }
        let aliases: [Block: [String]] = [.heading1: ["h1", "title"], .heading2: ["h2"], .heading3: ["h3"], .bullet: ["ul", "-"],
                                          .numbered: ["ol", "1."], .todo: ["checkbox", "task", "[]"], .code: ["```"],
                                          .divider: ["hr", "---", "line"], .mathBlock: ["equation", "latex", "tex", "$$"],
                                          .inlineMath: ["equation", "latex", "tex", "$"], .cite: ["@", "mention", "source", "citation"],
                                          .callout: ["note", "tip", "warning"], .toggle: ["details", "fold"],
                                          .heading4: ["h4"], .toc: ["toc", "contents", "outline"], .date: ["today", "due", "deadline"],
                                          .emoji: ["smile", "icon"], .image: ["photo", "picture", "img"],
                                          .file: ["attachment", "pdf", "upload"], .media: ["audio", "video", "sound", "movie"],
                                          .lecture: ["recording", "class recording"], .lectureNotes: ["ai", "transcript", "summary"]]
        func rank(_ block: Block) -> Int? {
            let title = block.title.lowercased().replacingOccurrences(of: "-", with: "")
            if title.hasPrefix(q) || block.title.lowercased().hasPrefix(q) { return 0 }
            if title.split(separator: " ").contains(where: { $0.hasPrefix(q) }) { return 1 }
            if (aliases[block] ?? []).contains(where: { $0.hasPrefix(q) }) { return 2 }
            if title.contains(q) { return 3 }
            return nil
        }
        return Block.allCases.compactMap { block in rank(block).map { (block, $0) } }.sorted { $0.1 < $1.1 }.map(\.0)
    }

    /// Applies a slash item: `trigger` is the "/query" just typed. The block replaces the line's
    /// marker; text already on the line stays. Nil for "Cite a source" (the source picker opens).
    static func apply(_ block: Block, in text: String, trigger: NSRange) -> NoteEdit? {
        let ns = text as NSString
        guard let (line, _, _) = line(at: trigger.location, in: text) else { return nil }
        // The line without the trigger and without any existing block marker.
        let lineStart = line.range.location
        var content = ns.substring(with: NSRange(location: lineStart, length: trigger.location - lineStart))
            + ns.substring(with: NSRange(location: NSMaxRange(trigger), length: NSMaxRange(line.range) - NSMaxRange(trigger)))
        let indent = String(content.prefix { $0 == " " || $0 == "\t" })
        content.removeFirst(indent.count)
        if let marker = line.markerRange, marker.location >= lineStart, NSMaxRange(marker) <= trigger.location {
            let markerText = ns.substring(with: marker)
            if content.hasPrefix(markerText.trimmingCharacters(in: .init(charactersIn: " \t")) ) || content.hasPrefix(markerText) {
                content.removeFirst(min(content.count, markerText.count))
            }
        }
        content = content.trimmingCharacters(in: .init(charactersIn: " "))
        func lineBlock(_ prefix: String, _ suffix: String = "", caretOffset: Int? = nil) -> NoteEdit {
            let replacement = indent + prefix + content + suffix
            let caret = lineStart + (indent + prefix + content).utf16.count + (caretOffset ?? 0)
            return NoteEdit(range: line.range, replacement: replacement, selection: NSRange(location: caret, length: 0))
        }
        switch block {
        case .text: return lineBlock("")
        case .heading1: return lineBlock("# ")
        case .heading2: return lineBlock("## ")
        case .heading3: return lineBlock("### ")
        case .heading4: return lineBlock("#### ")
        case .toggleHeading1, .toggleHeading2, .toggleHeading3:
            let hashes = String(repeating: "#", count: block == .toggleHeading1 ? 1 : block == .toggleHeading2 ? 2 : 3)
            let title = content.isEmpty ? "Heading" : content
            let replacement = indent + "> [!TOGGLE]- " + hashes + " " + title + "\n" + indent + "> "
            return NoteEdit(range: line.range, replacement: replacement,
                            selection: NSRange(location: lineStart + replacement.utf16.count, length: 0))
        case .toc:
            let replacement = (content.isEmpty ? "" : indent + content + "\n\n") + indent + "[TOC]\n"
            return NoteEdit(range: line.range, replacement: replacement, selection: NSRange(location: lineStart + replacement.utf16.count, length: 0))
        case .emoji, .date, .image, .file, .media, .lecture, .lectureNotes:
            // The editor opens the emoji picker, date picker or a media picker in place of the trigger.
            return NoteEdit(range: trigger, replacement: "", selection: NSRange(location: trigger.location, length: 0))
        case .bullet: return lineBlock("- ")
        case .numbered: return lineBlock("1. ")
        case .todo: return lineBlock("- [ ] ")
        case .quote: return lineBlock("> ")
        case .callout: return lineBlock("> [!NOTE] ")
        case .toggle:
            let title = content.isEmpty ? "Toggle" : content
            let replacement = indent + "> [!TOGGLE]- " + title + "\n" + indent + "> "
            return NoteEdit(range: line.range, replacement: replacement,
                            selection: NSRange(location: lineStart + replacement.utf16.count, length: 0))
        case .code:
            let replacement = indent + "```\n" + indent + content + "\n" + indent + "```"
            return NoteEdit(range: line.range, replacement: replacement,
                            selection: NSRange(location: lineStart + (indent + "```\n" + indent + content).utf16.count, length: 0))
        case .divider:
            let replacement = (content.isEmpty ? "" : indent + content + "\n\n") + indent + "---\n"
            return NoteEdit(range: line.range, replacement: replacement, selection: NSRange(location: lineStart + replacement.utf16.count, length: 0))
        case .table:
            let header = indent + "| Column 1 | Column 2 |\n" + indent + "| --- | --- |\n" + indent + "|  |  |"
            let replacement = (content.isEmpty ? "" : indent + content + "\n\n") + header
            return NoteEdit(range: line.range, replacement: replacement,
                            selection: NSRange(location: lineStart + replacement.utf16.count - 5, length: 0))
        case .mathBlock:
            let replacement = indent + "$$\n" + indent + content + "\n" + indent + "$$"
            return NoteEdit(range: line.range, replacement: replacement,
                            selection: NSRange(location: lineStart + (indent + "$$\n" + indent + content).utf16.count, length: 0))
        case .inlineMath:
            // In place of the trigger, the line's text unchanged.
            return NoteEdit(range: trigger, replacement: "$x$", selection: NSRange(location: trigger.location + 1, length: 1))
        case .cite:
            return NoteEdit(range: trigger, replacement: "@", selection: NSRange(location: trigger.location + 1, length: 0))
        }
    }

    // MARK: Triggers

    /// Whether "/" or "@" just typed at `location` starts a menu: at the start of a line (after
    /// any indent or list marker) or after a space.
    static func opensMenu(in text: String, at location: Int) -> Bool {
        let ns = text as NSString
        guard location < ns.length else { return false }
        if location == 0 { return true }
        let previous = ns.character(at: location - 1)
        return previous == 32 || previous == 10 || previous == 9
    }
}
