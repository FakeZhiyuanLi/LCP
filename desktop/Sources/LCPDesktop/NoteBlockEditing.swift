import Foundation
import LCPContextServices

/// One block of a note (build 130): what the ⋮⋮ handle moves, Turn into converts, and Duplicate,
/// Delete and Copy as Markdown act on.
struct NoteBlock: Equatable {
    enum Kind: Equatable { case paragraph, heading(Int), list, quote, callout, toggle, code, math, table, divider, toc, media }
    var kind: Kind
    /// Line indices (into `NoteBlocks.lines`).
    var lines: Range<Int>
    /// From the first line's start to the last line's end (no trailing line break).
    var range: NSRange
}

/// Block commands as pure functions over Markdown text. The editor applies each as one undoable edit.
enum NoteBlockEditing {
    // MARK: Blocks

    static func blocks(in text: String) -> [NoteBlock] {
        let lines = NoteBlocks.lines(in: text)
        let ns = text as NSString
        var blocks: [NoteBlock] = []
        var i = 0
        func isList(_ kind: NoteLine.Kind) -> Bool {
            switch kind { case .bullet, .ordered, .task: true; default: false }
        }
        while i < lines.count {
            let line = lines[i]
            var end = i + 1
            var kind: NoteBlock.Kind
            switch line.kind {
            case .blank, .setextUnderline:
                i += 1; continue
            case .fence:
                kind = .code
                while end < lines.count, lines[end].blockStart == i { end += 1 }
            case .mathFence:
                kind = .math
                while end < lines.count, lines[end].blockStart == i { end += 1 }
            case .math, .code:
                kind = .paragraph
            case .calloutHeader(let callout):
                kind = callout == .toggle ? .toggle : .callout
                while end < lines.count, lines[end].blockStart == i, case .calloutBody = lines[end].kind { end += 1 }
            case .calloutBody:
                kind = .quote
            case .quote:
                kind = .quote
                while end < lines.count, lines[end].kind == .quote { end += 1 }
                // A web bookmark (build 131) is a media block: its header and up to two quote lines.
                let following = lines[(i + 1)..<end].map { ns.substring(with: $0.range) }
                if case .bookmark? = NoteMedia.block(line: ns.substring(with: line.range), following: following) {
                    kind = .media
                    end = i + 1 + NoteMedia.bookmarkBody(following).count
                }
            case .tableRow:
                kind = .table
                while end < lines.count, case .tableRow = lines[end].kind { end += 1 }
            case .heading(let level):
                kind = .heading(level)
                if end < lines.count, lines[end].kind == .setextUnderline { end += 1 }
            case .bullet, .ordered, .task:
                kind = .list
                // Nested items and continuation lines indented under this item.
                while end < lines.count, lines[end].kind != .blank, lines[end].indent > line.indent || (!isList(lines[end].kind) && lines[end].kind == .paragraph && lines[end].indent > 0) { end += 1 }
            case .divider:
                kind = .divider
            case .toc:
                kind = .toc
            case .paragraph:
                // An image, file, player or lecture is a block of its own (build 131).
                func isMedia(_ index: Int) -> Bool { NoteMedia.block(line: ns.substring(with: lines[index].range)) != nil }
                if isMedia(i) { kind = .media; break }
                kind = .paragraph
                while end < lines.count, lines[end].kind == .paragraph && !isMedia(end) || lines[end].kind == .math { end += 1 }
            }
            let first = lines[i].range, last = lines[end - 1].range
            blocks.append(NoteBlock(kind: kind, lines: i..<end, range: NSRange(location: first.location, length: NSMaxRange(last) - first.location)))
            i = end
        }
        return blocks
    }

    static func blockIndex(at location: Int, in blocks: [NoteBlock]) -> Int? {
        blocks.lastIndex { $0.range.location <= location }.flatMap { index in
            location <= NSMaxRange(blocks[index].range) || index == blocks.count - 1 ? index : index
        }
    }

    // MARK: Moving

    private static func isListLine(_ line: String) -> Bool {
        line.range(of: #"^[ \t]*([-*+]|\d{1,9}[.)])( |$)"#, options: .regularExpression) != nil
    }

    /// Moves block `index` to `gap` (0 is before the first block; `blocks.count` after the last).
    /// The block keeps its lines; blank lines keep it from merging with a neighbouring paragraph,
    /// quote or table, while list items move within a list without one. Nil if nothing changes.
    static func move(_ index: Int, toGap gap: Int, in text: String) -> NoteEdit? {
        let blocks = blocks(in: text)
        guard blocks.indices.contains(index), (0...blocks.count).contains(gap), gap != index, gap != index + 1 else { return nil }
        var lines = text.components(separatedBy: "\n")
        let block = blocks[index]
        let moving = Array(lines[block.lines])
        let movingIsList = block.kind == .list
        // The line the block goes before (or the end), as an index into the text without the block.
        var target = gap < blocks.count ? blocks[gap].lines.lowerBound : lines.count
        if gap == blocks.count, let last = blocks.last { target = last.lines.upperBound }
        // A list item dropped just after a list item joins that list (no blank line between).
        if movingIsList, gap > 0, gap - 1 != index, blocks[gap - 1].kind == .list { target = blocks[gap - 1].lines.upperBound }
        lines.removeSubrange(block.lines)
        if target > block.lines.lowerBound { target -= block.lines.count }
        // Removing the block may leave two blank lines (or a leading blank): keep one.
        let removedAt = block.lines.lowerBound
        if removedAt < lines.count, removedAt > 0, lines[removedAt].trimmingCharacters(in: .whitespaces).isEmpty,
           lines[removedAt - 1].trimmingCharacters(in: .whitespaces).isEmpty {
            lines.remove(at: removedAt)
            if target > removedAt { target -= 1 }
        } else if removedAt == 0, !lines.isEmpty, lines[0].trimmingCharacters(in: .whitespaces).isEmpty {
            lines.remove(at: 0)
            if target > 0 { target -= 1 }
        }
        target = min(max(0, target), lines.count)
        var insert = moving
        func needsBlank(_ neighbour: String) -> Bool {
            !neighbour.trimmingCharacters(in: .whitespaces).isEmpty && !(movingIsList && isListLine(neighbour))
        }
        if target > 0, needsBlank(lines[target - 1]) { insert.insert("", at: 0) }
        if target < lines.count, needsBlank(lines[target]) { insert.append("") }
        lines.insert(contentsOf: insert, at: target)
        // Don't leave the note ending in a blank line it didn't have.
        if !text.hasSuffix("\n"), lines.last?.isEmpty == true { lines.removeLast() }
        let result = lines.joined(separator: "\n")
        guard result != text else { return nil }
        let start = lines[..<target].reduce(0) { $0 + ($1 as NSString).length + 1 } + (insert.first == "" ? 1 : 0)
        return NoteEdit(range: NSRange(location: 0, length: (text as NSString).length), replacement: result,
                        selection: NSRange(location: min(start, (result as NSString).length), length: 0))
    }

    /// ⌘⇧↑ / ⌘⇧↓: the block holding `location` swaps with the one above or below.
    static func moveBlock(at location: Int, up: Bool, in text: String) -> NoteEdit? {
        let all = blocks(in: text)
        guard let index = all.lastIndex(where: { $0.range.location <= location }) else { return nil }
        return up ? (index > 0 ? move(index, toGap: index - 1, in: text) : nil)
                  : (index + 1 < all.count ? move(index, toGap: index + 2, in: text) : nil)
    }

    /// The gap a dragged block drops into, from the pointer's y and the blocks' frames (top to bottom).
    static func gap(at y: CGFloat, frames: [CGRect]) -> Int {
        frames.filter { $0.midY <= y }.count
    }

    // MARK: Turn into, duplicate, delete

    static let turnIntoTypes: [NoteEditing.Block] = [.text, .heading1, .heading2, .heading3, .heading4, .bullet, .numbered, .todo,
                                                     .toggle, .toggleHeading1, .toggleHeading2, .toggleHeading3, .quote, .callout, .code, .mathBlock]

    /// The block's text without its block syntax (the lines a Turn into keeps).
    static func content(of block: NoteBlock, in text: String) -> [String] {
        let ns = text as NSString
        let lines = NoteBlocks.lines(in: text)
        var out: [String] = []
        for index in block.lines {
            let line = lines[index]
            var value = ns.substring(with: line.range)
            switch line.kind {
            case .fence, .mathFence, .setextUnderline: continue
            case .code, .math: break
            case .calloutHeader:
                var title = line.title ?? ""
                if let hashes = title.range(of: #"^#{1,6} "#, options: .regularExpression) { title.removeSubrange(hashes) }
                value = title
            default:
                if let marker = line.markerRange { value = ns.substring(with: NSRange(location: NSMaxRange(marker), length: NSMaxRange(line.range) - NSMaxRange(marker))) }
                if case .paragraph = line.kind { value = value.trimmingCharacters(in: .whitespaces) }
                if case .bullet = line.kind {} else if case .ordered = line.kind {} else if case .task = line.kind {} else {}
            }
            out.append(value)
        }
        return out.isEmpty ? [""] : out
    }

    static func turn(_ block: NoteBlock, into type: NoteEditing.Block, in text: String) -> NoteEdit? {
        let lines = content(of: block, in: text)
        let first = lines[0]
        let rest = Array(lines.dropFirst())
        let replacement: String
        func prefixed(_ marker: String) -> String { ([marker + first] + rest.map { marker + $0 }).joined(separator: "\n") }
        func callout(_ header: String) -> String { ([header + first] + rest.map { "> " + $0 }).joined(separator: "\n") }
        switch type {
        case .text: replacement = lines.joined(separator: "\n")
        case .heading1: replacement = (["# " + first] + rest).joined(separator: "\n")
        case .heading2: replacement = (["## " + first] + rest).joined(separator: "\n")
        case .heading3: replacement = (["### " + first] + rest).joined(separator: "\n")
        case .heading4: replacement = (["#### " + first] + rest).joined(separator: "\n")
        case .bullet: replacement = prefixed("- ")
        case .numbered: replacement = lines.enumerated().map { "\($0.offset + 1). " + $0.element }.joined(separator: "\n")
        case .todo: replacement = prefixed("- [ ] ")
        case .toggle: replacement = callout("> [!TOGGLE]- ")
        case .toggleHeading1: replacement = callout("> [!TOGGLE]- # ")
        case .toggleHeading2: replacement = callout("> [!TOGGLE]- ## ")
        case .toggleHeading3: replacement = callout("> [!TOGGLE]- ### ")
        case .quote: replacement = prefixed("> ")
        case .callout: replacement = callout("> [!NOTE] ")
        case .code: replacement = "```\n" + lines.joined(separator: "\n") + "\n```"
        case .mathBlock: replacement = "$$\n" + lines.joined(separator: "\n") + "\n$$"
        default: return nil
        }
        let existing = (text as NSString).substring(with: block.range)
        guard replacement != existing else { return nil }
        return NoteEdit(range: block.range, replacement: replacement, selection: NSRange(location: block.range.location + replacement.utf16.count, length: 0))
    }

    static func markdown(of block: NoteBlock, in text: String) -> String { (text as NSString).substring(with: block.range) }

    /// Duplicate ⌘D: a copy below, separated by a blank line.
    static func duplicate(_ block: NoteBlock, in text: String) -> NoteEdit {
        let body = markdown(of: block, in: text)
        let separator = block.kind == .list ? "\n" : "\n\n"
        let insert = separator + body
        return NoteEdit(range: NSRange(location: NSMaxRange(block.range), length: 0), replacement: insert,
                        selection: NSRange(location: NSMaxRange(block.range) + (separator as NSString).length, length: 0))
    }

    /// Delete: the block and the blank line that separated it.
    static func delete(_ block: NoteBlock, in text: String) -> NoteEdit {
        let ns = text as NSString
        var range = block.range
        // Take one line break after it, and one blank line if it was separated by one.
        if NSMaxRange(range) < ns.length { range.length += 1 }
        if NSMaxRange(range) < ns.length, ns.character(at: NSMaxRange(range)) == 10 { range.length += 1 }
        else if range.location > 0, NSMaxRange(range) >= ns.length, ns.character(at: range.location - 1) == 10 {
            range.location -= 1; range.length += 1
            if range.location > 0, ns.character(at: range.location - 1) == 10 { range.location -= 1; range.length += 1 }
        }
        return NoteEdit(range: range, replacement: "", selection: NSRange(location: range.location, length: 0))
    }
}

// MARK: Colour and inline wraps (build 130)

extension NoteBlockEditing {
    /// Colours a whole block: each line's text (after its marker) is wrapped in
    /// `<span data-color="…">` (or `data-bg`). `nil` removes that kind of colour.
    static func colour(_ block: NoteBlock, name: String?, background: Bool, in text: String) -> NoteEdit? {
        let ns = text as NSString
        let lines = NoteBlocks.lines(in: text)
        let attribute = background ? "data-bg" : "data-color"
        let pattern = try! NSRegularExpression(pattern: #"^<span "# + attribute + #"="[a-z]+">(.*)</span>$"#)
        var pieces: [String] = []
        for index in block.lines {
            let line = lines[index]
            let lineText = ns.substring(with: line.range)
            switch line.kind {
            case .fence, .code, .math, .mathFence, .tableRow, .divider, .toc, .blank, .setextUnderline:
                pieces.append(lineText); continue
            default: break
            }
            let markerEnd = line.markerRange.map { NSMaxRange($0) - line.range.location } ?? 0
            var head = (lineText as NSString).substring(to: markerEnd)
            var body = (lineText as NSString).substring(from: markerEnd)
            if case .calloutHeader = line.kind, let title = line.title {
                // A callout's or toggle's title (after any toggle-heading hashes).
                let titleStart = lineText.utf16.count - title.utf16.count
                head = (lineText as NSString).substring(to: titleStart); body = title
                if let hashes = body.range(of: #"^#{1,6} "#, options: .regularExpression) { head += body[hashes]; body.removeSubrange(hashes) }
            }
            if let match = pattern.firstMatch(in: body, range: NSRange(location: 0, length: (body as NSString).length)) {
                body = (body as NSString).substring(with: match.range(at: 1))
            }
            if let name, NoteColors.names.contains(name), !body.isEmpty {
                body = "<span \(attribute)=\"\(name)\">" + body + "</span>"
            }
            pieces.append(head + body)
        }
        let replacement = pieces.joined(separator: "\n")
        guard replacement != ns.substring(with: block.range) else { return nil }
        return NoteEdit(range: block.range, replacement: replacement, selection: NSRange(location: block.range.location + replacement.utf16.count, length: 0))
    }
}

extension NoteEditing {
    /// Wraps the selection with an opening and closing marker (underline `<u>…</u>`, colour spans),
    /// or removes the pair if the selection is already wrapped.
    static func toggleWrap(in text: String, selection: NSRange, open: String, close: String) -> NoteEdit {
        let ns = text as NSString
        let selected = ns.substring(with: selection)
        let o = open.utf16.count, c = close.utf16.count
        if selected.hasPrefix(open), selected.hasSuffix(close), selected.utf16.count >= o + c {
            let inner = (selected as NSString).substring(with: NSRange(location: o, length: selected.utf16.count - o - c))
            return NoteEdit(range: selection, replacement: inner, selection: NSRange(location: selection.location, length: inner.utf16.count))
        }
        if selection.location >= o, NSMaxRange(selection) + c <= ns.length,
           ns.substring(with: NSRange(location: selection.location - o, length: o)) == open,
           ns.substring(with: NSRange(location: NSMaxRange(selection), length: c)) == close {
            let outer = NSRange(location: selection.location - o, length: selection.length + o + c)
            return NoteEdit(range: outer, replacement: selected, selection: NSRange(location: outer.location, length: selection.length))
        }
        return NoteEdit(range: selection, replacement: open + selected + close, selection: NSRange(location: selection.location + o, length: selection.length))
    }

    /// Colours the selection (text or background); `nil` removes a colour span around it.
    static func colour(in text: String, selection: NSRange, name: String?, background: Bool) -> NoteEdit? {
        let ns = text as NSString
        let attribute = background ? "data-bg" : "data-color"
        // Remove an existing span of this kind right around the selection.
        let pattern = try! NSRegularExpression(pattern: #"<span "# + attribute + #"="([a-z]+)">$"#)
        let before = ns.substring(to: selection.location)
        var range = selection, inner = ns.substring(with: selection)
        if let match = pattern.firstMatch(in: before, range: NSRange(location: 0, length: (before as NSString).length)),
           ns.substring(from: NSMaxRange(selection)).hasPrefix("</span>") {
            range = NSRange(location: match.range.location, length: NSMaxRange(selection) + 7 - match.range.location)
        }
        guard let name else {
            return range == selection ? nil : NoteEdit(range: range, replacement: inner, selection: NSRange(location: range.location, length: inner.utf16.count))
        }
        guard NoteColors.names.contains(name), !inner.isEmpty else { return nil }
        let open = "<span \(attribute)=\"\(name)\">"
        inner = open + inner + "</span>"
        return NoteEdit(range: range, replacement: inner, selection: NSRange(location: range.location + open.utf16.count, length: selection.length))
    }
}
