import AppKit
import LCPContextCore
import LCPContextServices

// Build 128: the note editor. The text storage always holds the note's Markdown exactly; the
// editor only changes how it looks. Markers are hidden (or dimmed on the caret's line), bullets,
// checkboxes, callout icons and equations are drawn in place of their characters, and blocks get
// their backgrounds. TextKit 1 is used because it can hide characters and draw a replacement for
// a run of characters without changing the text, which keeps the Markdown byte-for-byte.

// MARK: Presentation

enum NoteDrawnGlyph {
    case math(NoteMathRenderer.Rendering, latex: String, display: Bool)
    case bullet(level: Int)
    case checkbox(checked: Bool, label: String)
    case calloutIcon(NoteCalloutKind)
    case toggle(open: Bool, title: String)
    /// A pipe table drawn as a grid (read views and print).
    case table(NoteTable)
    /// `[TOC]`: the note's headings as links (build 130).
    case toc([NoteTOCEntry])
    /// An image, file card, player, lecture or bookmark (build 131).
    case media(NoteMediaItem)
}

/// A heading listed in a table of contents or the margin outline.
struct NoteTOCEntry: Equatable {
    let level: Int
    let title: String
    /// Where the heading line starts.
    let location: Int

    /// The note's headings, toggle headings included, in order.
    static func entries(in text: String) -> [NoteTOCEntry] {
        let ns = text as NSString
        return NoteBlocks.lines(in: text).compactMap { line in
            switch line.kind {
            case .heading(let level):
                let marker = line.markerRange.map { NSMaxRange($0) } ?? line.range.location
                let title = ns.substring(with: NSRange(location: marker, length: NSMaxRange(line.range) - marker))
                return NoteTOCEntry(level: level, title: NoteInline.plainText(title).trimmingCharacters(in: .whitespaces), location: line.range.location)
            case .calloutHeader(.toggle):
                guard let title = line.title, let hashes = title.range(of: #"^#{1,6} "#, options: .regularExpression) else { return nil }
                return NoteTOCEntry(level: title[hashes].count - 1, title: NoteInline.plainText(String(title[hashes.upperBound...])), location: line.range.location)
            default: return nil
            }
        }.filter { !$0.title.isEmpty }
    }
}

struct NoteBackground {
    enum Kind { case callout(NoteCalloutKind), code, quote, divider, mathSource(error: Bool), table }
    var kind: Kind
    /// Characters covered (whole lines for blocks).
    var range: NSRange
}

/// What the editor draws differently from plain text, recomputed after each change.
final class NotePresentation {
    var hidden = IndexSet()
    var drawn: [Int: NoteDrawnGlyph] = [:]
    /// Characters on lines drawn with no height (a folded toggle's body, the inside of a display equation).
    var collapsed = IndexSet()
    var backgrounds: [NoteBackground] = []
    /// The equation selected as one unit (its first character), highlighted.
    var selectedMath: Int?
    /// The grid cell being edited (its table's first character, drawn row, column): left blank under the field.
    var editingCell: (table: Int, row: Int, column: Int)?
    /// Space above and below a display equation or table (the same in the editor, read views and print).
    var displayGap: CGFloat = 10
    /// The paragraph spacing ordinary lines end with (part of the gap above a display block).
    var paragraphSpacing: CGFloat = 5
    /// The line spacing of body text.
    var lineSpacing: CGFloat = 3
    /// Extra space below a grid table in the editor, for its hover "+" bar.
    var tableControlsGap: CGFloat = 0
    /// Room reserved below the line holding this character (the AI panel, build 132).
    var extraBelow: (character: Int, height: CGFloat)?
    var lines: [NoteLine] = []
}

// MARK: Styling

/// The note colours (build 130). System colours, so they follow dark mode and Increase Contrast;
/// print uses the light appearance.
enum NoteColorPalette {
    static func text(_ name: String) -> NSColor {
        switch name {
        case "gray": .systemGray
        case "brown": .systemBrown
        case "orange": .systemOrange
        case "yellow": .systemYellow
        case "green": .systemGreen
        case "blue": .systemBlue
        case "purple": .systemPurple
        case "pink": .systemPink
        case "red": .systemRed
        default: .textColor
        }
    }

    static func background(_ name: String) -> NSColor { text(name).withAlphaComponent(0.22) }

    static func apply(_ kind: NoteInlineSpan.Kind, to storage: NSMutableAttributedString, range: NSRange) {
        switch kind {
        case .underline: storage.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: range)
        case .highlight: storage.addAttribute(.backgroundColor, value: background("yellow"), range: range)
        case .color(let name): storage.addAttribute(.foregroundColor, value: text(name), range: range)
        case .background(let name): storage.addAttribute(.backgroundColor, value: background(name), range: range)
        default: break
        }
    }
}

struct NoteStyler {
    var baseSize: CGFloat = 15
    /// Read-only views render everything; the editor reveals syntax on the caret's line.
    var revealsCaretLine = true
    /// Wait for MathJax (print, read views, tests) rather than show placeholders (the editor).
    var waitsForMath: Bool? = nil
    /// Build 131: where media bytes and lectures come from (nil: media draws as placeholders).
    var media: NoteMediaSource? = nil
    /// File cards whose PDF preview is open (keyed by the line's text; view state, never saved).
    var expandedPDFs: Set<String> = []
    /// The media line (its first character) whose caption is being added, and a width being dragged.
    var captionLine: Int? = nil
    var liveWidth: (line: Int, width: CGFloat)? = nil
    /// Build 132: room below a block for the AI panel (the block's last character, the height).
    var aiPanel: (anchorEnd: Int, height: CGFloat)? = nil

    var bodyFont: NSFont { .systemFont(ofSize: baseSize) }
    /// Space above and below display math and tables: 0.7 em.
    var displayGap: CGFloat { (baseSize * 0.7).rounded() }
    /// Latin Modern Math's x-height as a fraction of its size.
    /// MathJax's TeX font x-height as a fraction of its size.
    static let mathXHeight: CGFloat = 0.442
    /// Inline math typeset so its x-height matches the body font's; fractions then come out at
    /// about 85% of body size (TeX's script size is 70% of the math size).
    static func inlineMathFontSize(for body: NSFont) -> CGFloat { ((body.xHeight / mathXHeight) * 2).rounded() / 2 }
    var mathFontSize: CGFloat { Self.inlineMathFontSize(for: bodyFont) }
    var monoFont: NSFont { .monospacedSystemFont(ofSize: baseSize - 1.5, weight: .regular) }

    func headingFont(_ level: Int) -> NSFont {
        let sizes: [CGFloat] = [1.85, 1.45, 1.2, 1.07, 1, 1]
        return .systemFont(ofSize: (baseSize * sizes[max(0, min(5, level - 1))]).rounded(), weight: level <= 2 ? .bold : .semibold)
    }

    static func titleFor(_ kind: NoteCalloutKind) -> String {
        switch kind {
        case .note: "Note"
        case .tip: "Tip"
        case .important: "Important"
        case .warning: "Warning"
        case .caution: "Caution"
        case .toggle: "Toggle"
        }
    }

    static func tint(_ kind: NoteCalloutKind) -> NSColor {
        switch kind {
        case .note: .systemBlue
        case .tip: .systemGreen
        case .important: .systemPurple
        case .warning: .systemOrange
        case .caution: .systemRed
        case .toggle: .secondaryLabelColor
        }
    }

    /// The text colour resolved for an appearance, so equations are drawn in it.
    static func resolvedTextColor(_ appearance: NSAppearance?) -> NSColor {
        var color = NSColor.textColor
        (appearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance {
            color = NSColor.textColor.usingColorSpace(.sRGB) ?? .black
        }
        return color
    }

    @MainActor
    func style(_ storage: NSTextStorage, caret: NSRange?, folded: Set<String>, appearance: NSAppearance?) -> NotePresentation {
        let text = storage.string
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        let p = NotePresentation()
        p.displayGap = displayGap
        let lines = NoteBlocks.lines(in: text)
        p.lines = lines
        let math = NoteMath.spans(in: text)
        let mathRanges = math.map(\.range)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = baseSize * 0.22
        paragraph.paragraphSpacing = baseSize * 0.35
        p.paragraphSpacing = paragraph.paragraphSpacing
        p.lineSpacing = paragraph.lineSpacing
        p.tableControlsGap = revealsCaretLine ? 8 : 0
        p.extraBelow = aiPanel.map { ($0.anchorEnd, $0.height) }
        let base: [NSAttributedString.Key: Any] = [.font: bodyFont, .foregroundColor: NSColor.textColor, .paragraphStyle: paragraph]
        let dim = NSColor.tertiaryLabelColor
        let caretLines: Set<Int> = {
            guard revealsCaretLine, let caret else { return [] }
            return Set(lines.indices.filter { index in
                let r = lines[index].range
                return NSLocationInRange(caret.location, NSRange(location: r.location, length: r.length + 1))
                    || (caret.length > 0 && NSIntersectionRange(caret, r).length > 0)
            })
        }()
        func hide(_ range: NSRange) { if range.length > 0 { p.hidden.insert(integersIn: range.location..<NSMaxRange(range)) } }
        func marker(_ range: NSRange?, line: Int, replacement: NoteDrawnGlyph? = nil) {
            guard let range, range.length > 0 else { return }
            if caretLines.contains(line) {
                storage.addAttribute(.foregroundColor, value: dim, range: range)
            } else if let replacement {
                p.drawn[range.location] = replacement
                hide(NSRange(location: range.location + 1, length: range.length - 1))
            } else { hide(range) }
        }
        func indentStyle(_ head: CGFloat, first: CGFloat? = nil, spacing: CGFloat? = nil) -> NSParagraphStyle {
            let style = paragraph.mutableCopy() as! NSMutableParagraphStyle
            style.headIndent = head
            style.firstLineHeadIndent = first ?? head
            if let spacing { style.paragraphSpacing = spacing }
            return style
        }
        let charWidth = ("M" as NSString).size(withAttributes: [.font: bodyFont]).width * 0.62
        /// A line drawn with no height (read views and print hide code fences and table rules).
        func collapse(_ r: NSRange) {
            let length = min(ns.length - r.location, r.length + 1)
            guard length > 0 else { return }
            p.collapsed.insert(integersIn: r.location..<(r.location + length))
            hide(NSRange(location: r.location, length: length))
        }
        /// The last line of a block drawn in place (a table, media): no height, but its line break
        /// stays a real break, so the text after the block starts on a line of its own (with the break
        /// hidden too, a narrow first letter after the block could join the block's line).
        func collapseLastLine(_ r: NSRange) {
            collapse(r)
            if NSMaxRange(r) < ns.length { p.hidden.remove(NSMaxRange(r)) }
        }
        /// Leading spaces of a nested list item, widened so nesting reads clearly.
        func widenIndent(_ line: NoteLine) {
            guard line.indent > 0 else { return }
            let spaces = (ns.substring(with: line.range) as String).prefix { $0 == " " || $0 == "\t" }.utf16.count
            storage.addAttribute(.kern, value: charWidth * 1.4, range: NSRange(location: line.range.location, length: spaces))
        }

        // Build 130: tables are drawn as grids, in the editor too, unless the caret is in one (then
        // its Markdown shows, as with every other marker). Keyed by the table's first line.
        var gridTables: [Int: (range: NSRange, grid: NoteTable)] = [:]
        var gridLineStart: [Int: Int] = [:]
        var tableLine = 0
        while tableLine < lines.count {
            guard case .tableRow = lines[tableLine].kind else { tableLine += 1; continue }
            var end = tableLine
            while end + 1 < lines.count, case .tableRow = lines[end + 1].kind { end += 1 }
            let range = NSRange(location: lines[tableLine].range.location, length: NSMaxRange(lines[end].range) - lines[tableLine].range.location)
            let hasCaret = (tableLine...end).contains { caretLines.contains($0) }
            if !hasCaret {
                let color = Self.resolvedTextColor(appearance)
                var grid: NoteTable?
                if let table = NoteTableEditing.Table(markdown: ns.substring(with: range)) {
                    grid = NoteTable(table, font: bodyFont, mathSize: mathFontSize, mathColor: color)
                } else if !revealsCaretLine {
                    // Read views and print: rows without a delimiter row still draw as a grid.
                    let rows = lines[tableLine...end].filter { $0.kind != .tableRow(delimiter: true) }.map { NoteBlocks.tableCells(ns.substring(with: $0.range)) }
                    grid = NoteTable(rows: rows, font: bodyFont, mathSize: mathFontSize, mathColor: color)
                }
                if let grid {
                    gridTables[tableLine] = (range, grid)
                    for line in tableLine...end { gridLineStart[line] = tableLine }
                }
            }
            tableLine = end + 1
        }

        // Build 131: media blocks — a line of its own (or a bookmark's quote lines), always drawn.
        var mediaStarts: [Int: (end: Int, block: NoteMedia.Block)] = [:]
        var mediaLine: [Int: Int] = [:]
        for (index, line) in lines.enumerated() {
            let block: NoteMedia.Block?
            var end = index
            switch line.kind {
            case .paragraph:
                block = NoteMedia.block(line: ns.substring(with: line.range))
            case .quote where index == 0 || lines[index - 1].kind != .quote || mediaLine[index - 1] == nil:
                // A web bookmark is a run of quote lines headed `> [!BOOKMARK] [title](url)`.
                let text = ns.substring(with: line.range)
                guard text.hasPrefix("> [!BOOKMARK] ") else { block = nil; break }
                let following = lines.dropFirst(index + 1).prefix { $0.kind == .quote }.map { ns.substring(with: $0.range) }
                block = NoteMedia.block(line: text, following: Array(following))
                if case .bookmark? = block { end = index + NoteMedia.bookmarkBody(Array(following)).count }
            default: block = nil
            }
            guard let block else { continue }
            mediaStarts[index] = (end, block)
            for i in index...end { mediaLine[i] = index }
        }

        var codeTops: [(NSRange, NSParagraphStyle)] = []
        storage.beginEditing()
        storage.setAttributes(base, range: full)
        var foldedBlock: Int?
        for (index, line) in lines.enumerated() {
            let r = line.range
            let lineText = ns.substring(with: r)
            // A folded toggle's body: no height.
            if let open = foldedBlock, line.blockStart == open, case .calloutBody = line.kind {
                p.collapsed.insert(integersIn: r.location..<max(r.location + 1, NSMaxRange(r) + 1))
                hide(NSRange(location: r.location, length: min(ns.length - r.location, r.length + 1)))
                continue
            }
            foldedBlock = nil
            if let start = mediaLine[index] {
                if index == start, let entry = mediaStarts[start] {
                    let range = NSRange(location: r.location, length: NSMaxRange(lines[entry.end].range) - r.location)
                    hide(range)
                    p.drawn[r.location] = .media(mediaItem(entry.block, line: r.location))
                    storage.addAttribute(.paragraphStyle, value: indentStyle(0, spacing: 0), range: r)
                } else if mediaStarts[start]?.end == index { collapseLastLine(r) } else { collapse(r) }
                continue
            }
            let listIndent = CGFloat(line.indent) * charWidth * 2.4
            switch line.kind { case .bullet, .ordered, .task: widenIndent(line); default: break }
            switch line.kind {
            case .heading(let level):
                storage.addAttribute(.font, value: headingFont(level), range: r)
                storage.addAttribute(.paragraphStyle, value: indentStyle(0, spacing: baseSize * 0.5), range: r)
                marker(line.markerRange, line: index)
            case .setextUnderline:
                if caretLines.contains(index) { storage.addAttribute(.foregroundColor, value: dim, range: r) } else { hide(r) }
            case .bullet:
                let markerWidth = charWidth * 2
                storage.addAttribute(.paragraphStyle, value: indentStyle(listIndent + markerWidth, first: 0, spacing: baseSize * 0.15), range: r)
                if let m = line.markerRange {
                    marker(NSRange(location: m.location, length: 1), line: index, replacement: .bullet(level: line.indent / 4))
                }
            case .ordered:
                storage.addAttribute(.paragraphStyle, value: indentStyle(listIndent + charWidth * 3, first: 0, spacing: baseSize * 0.15), range: r)
                if let m = line.markerRange { storage.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: m) }
            case .task(let checked):
                storage.addAttribute(.paragraphStyle, value: indentStyle(listIndent + charWidth * 3, first: 0, spacing: baseSize * 0.15), range: r)
                if let m = line.markerRange, let box = line.checkboxRange {
                    let content = NSRange(location: NSMaxRange(m), length: NSMaxRange(r) - NSMaxRange(m))
                    if caretLines.contains(index) {
                        storage.addAttribute(.foregroundColor, value: dim, range: m)
                    } else {
                        hide(NSRange(location: m.location, length: box.location - m.location))
                        p.drawn[box.location] = .checkbox(checked: checked, label: ns.substring(with: content))
                        hide(NSRange(location: box.location + 1, length: box.length - 1))
                    }
                    if checked {
                        storage.addAttributes([.foregroundColor: NSColor.secondaryLabelColor,
                                               .strikethroughStyle: NSUnderlineStyle.single.rawValue], range: content)
                    }
                }
            case .quote:
                storage.addAttribute(.paragraphStyle, value: indentStyle(14), range: r)
                storage.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: r)
                marker(line.markerRange, line: index)
                p.backgrounds.append(NoteBackground(kind: .quote, range: r))
            case .calloutHeader(let kind):
                let isToggle = kind == .toggle
                let open = !folded.contains(lineText)
                storage.addAttribute(.font, value: NSFont.systemFont(ofSize: baseSize, weight: .semibold), range: r)
                storage.addAttribute(.paragraphStyle, value: indentStyle(isToggle ? 2 : 12, first: isToggle ? 0 : 12), range: r)
                marker(line.markerRange, line: index,
                       replacement: isToggle ? .toggle(open: open, title: line.title ?? "") : .calloutIcon(kind))
                if isToggle && !open { foldedBlock = index }
                // A toggle heading (`> [!TOGGLE]- ## Title`) is set in that heading's type.
                if isToggle, let title = line.title, let marker = line.markerRange,
                   let hashes = title.range(of: #"^#{1,6} "#, options: .regularExpression) {
                    let level = title[hashes].count - 1
                    let titleStart = NSMaxRange(marker)
                    let hashRange = NSRange(location: titleStart, length: title[hashes].utf16.count)
                    storage.addAttribute(.font, value: headingFont(level), range: NSRange(location: titleStart, length: NSMaxRange(r) - titleStart))
                    if caretLines.contains(index) { storage.addAttribute(.foregroundColor, value: dim, range: hashRange) } else { hide(hashRange) }
                }
                if !isToggle {
                    // The box covers the header and its body lines.
                    var end = NSMaxRange(r)
                    for next in lines.dropFirst(index + 1) {
                        guard next.blockStart == index, case .calloutBody = next.kind else { break }
                        end = NSMaxRange(next.range)
                    }
                    p.backgrounds.append(NoteBackground(kind: .callout(kind), range: NSRange(location: r.location, length: end - r.location)))
                }
            case .calloutBody(let kind):
                let head: CGFloat = kind == .toggle ? 22 : 12
                storage.addAttribute(.paragraphStyle, value: indentStyle(head), range: r)
                marker(line.markerRange, line: index)
            case .fence:
                storage.addAttributes([.font: monoFont, .foregroundColor: dim], range: r)
                if !revealsCaretLine { collapse(r) }
                else if !caretLines.contains(index) {
                    // Build 130: the fences hide off the caret's line, like other markers. The opening
                    // one becomes a slim strip at the block's top that the language label sits in; the
                    // closing one takes no height.
                    collapse(r)
                    if line.blockStart == index, index + 1 < lines.count, lines[index + 1].kind == .code {
                        // Room above the first code line for the language label.
                        let top = paragraph.mutableCopy() as! NSMutableParagraphStyle
                        top.paragraphSpacingBefore = 20
                        codeTops.append((lines[index + 1].range, top))
                    }
                }
            case .code:
                storage.addAttribute(.font, value: monoFont, range: r)
                if let start = line.blockStart, lines.indices.contains(start) {
                    let fence = ns.substring(with: lines[start].range).trimmingCharacters(in: .whitespaces)
                    let language = NoteCodeHighlighter.language(String(fence.drop { $0 == "`" || $0 == "~" }))
                    for (range, token) in NoteCodeHighlighter.highlight(lineText, language: language) {
                        storage.addAttribute(.foregroundColor, value: NoteCodeHighlighter.color(token),
                                             range: NSRange(location: r.location + range.location, length: range.length))
                    }
                }
            case .divider:
                if caretLines.contains(index) { storage.addAttribute(.foregroundColor, value: dim, range: r) }
                else { hide(r); p.backgrounds.append(NoteBackground(kind: .divider, range: r)) }
            case .tableRow(let delimiter):
                let firstRow = index == 0 || { if case .tableRow = lines[index - 1].kind { return false }; return true }()
                if let start = gridLineStart[index] {
                    // Drawn as a grid in place of its first row; the pipes and the delimiter row are hidden.
                    if index == start, let table = gridTables[start] {
                        hide(table.range)
                        p.drawn[r.location] = .table(table.grid)
                        storage.addAttribute(.paragraphStyle, value: indentStyle(0, spacing: 0), range: r)
                    } else if index + 1 == lines.count || gridLineStart[index + 1] != start { collapseLastLine(r) } else { collapse(r) }
                    break
                }
                storage.addAttribute(.font, value: monoFont, range: r)
                if delimiter { storage.addAttribute(.foregroundColor, value: dim, range: r) }
                var i = r.location
                while i < NSMaxRange(r) {
                    if ns.character(at: i) == 124 { storage.addAttribute(.foregroundColor, value: dim, range: NSRange(location: i, length: 1)) }
                    i += 1
                }
                if firstRow {
                    var end = NSMaxRange(r)
                    for next in lines.dropFirst(index + 1) { guard case .tableRow = next.kind else { break }; end = NSMaxRange(next.range) }
                    p.backgrounds.append(NoteBackground(kind: .table, range: NSRange(location: r.location, length: end - r.location)))
                }
            case .toc:
                if caretLines.contains(index) { storage.addAttribute(.foregroundColor, value: dim, range: r) }
                else {
                    p.drawn[r.location] = .toc(NoteTOCEntry.entries(in: text))
                    hide(NSRange(location: r.location + 1, length: r.length - 1))
                }
            case .blank:
                // Exactly one body line: no paragraph spacing on an empty line (build 130).
                storage.addAttribute(.paragraphStyle, value: indentStyle(0, spacing: 0), range: NSRange(location: r.location, length: min(ns.length - r.location, max(1, r.length + 1))))
            case .mathFence, .math, .paragraph:
                break
            }
            // Code block backgrounds, from the opening fence to the closing one.
            if line.kind == .fence, line.blockStart == index {
                var end = NSMaxRange(r)
                for next in lines.dropFirst(index + 1) where next.blockStart == index { end = NSMaxRange(next.range) }
                p.backgrounds.append(NoteBackground(kind: .code, range: NSRange(location: r.location, length: end - r.location)))
            }
            // Inline styles, outside code and math.
            switch line.kind {
            case .code, .fence, .math, .mathFence, .divider, .setextUnderline: break
            default:
                for span in NoteInline.spans(in: text, range: r, excluded: mathRanges) {
                    let reveal = caretLines.contains(index)
                    switch span.kind {
                    case .bold: storage.applyFontTraits(.boldFontMask, range: span.contentRange)
                    case .italic: storage.applyFontTraits(.italicFontMask, range: span.contentRange)
                    case .strikethrough: storage.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: span.contentRange)
                    case .code:
                        storage.addAttributes([.font: monoFont, .backgroundColor: NSColor.quaternaryLabelColor.withAlphaComponent(0.35)], range: span.contentRange)
                    case .link(let url):
                        if let target = URL(string: url) {
                            let mention = target.scheme == "lcp"
                            storage.addAttributes([.link: target, .foregroundColor: NSColor.controlAccentColor,
                                                   .underlineStyle: mention ? 0 : NSUnderlineStyle.single.rawValue], range: span.contentRange)
                            if mention {
                                storage.addAttribute(.backgroundColor, value: NSColor.controlAccentColor.withAlphaComponent(0.12), range: span.contentRange)
                                storage.addAttribute(.toolTip, value: "Open the cited source", range: span.contentRange)
                            }
                        }
                    case .underline, .highlight, .color, .background:
                        NoteColorPalette.apply(span.kind, to: storage, range: span.contentRange)
                    }
                    for m in span.markers {
                        if reveal { storage.addAttribute(.foregroundColor, value: dim, range: m) } else { hide(m) }
                    }
                }
                // Build 131: `[12:34]` plays the lecture embedded above it from that moment.
                for stamp in NoteMedia.timestamps(in: lineText) where !mathRanges.contains(where: { NSLocationInRange(r.location + stamp.range.location, $0) }) {
                    let range = NSRange(location: r.location + stamp.range.location, length: stamp.range.length)
                    storage.addAttributes([.link: URL(string: "lcp-time:\(Int(stamp.seconds))")!, .foregroundColor: NSColor.controlAccentColor,
                                           .underlineStyle: 0, .backgroundColor: NSColor.controlAccentColor.withAlphaComponent(0.1),
                                           .toolTip: "Play the lecture from \(NoteMedia.timestampLabel(stamp.seconds))"], range: range)
                }
            }
        }
        for (range, style) in codeTops { storage.addAttribute(.paragraphStyle, value: style, range: range) }
        // Equations: always drawn in place (build 129).
        let color = Self.resolvedTextColor(appearance)
        let gap = displayGap
        var displayBlocks: [NSRange] = []
        // In read views and print, a table's equations are drawn inside its grid.
        let tableLines = gridTables.values.map(\.range) + mediaStarts.map { start, entry in
            NSRange(location: lines[start].range.location, length: NSMaxRange(lines[entry.end].range) - lines[start].range.location)
        }
        for span in math where !tableLines.contains(where: { NSIntersectionRange($0, span.range).length > 0 }) {
            // Build 129: equations always render; they're edited in a popover, not on the line.
            let waits = waitsForMath ?? !revealsCaretLine
            let rendering = waits
                ? NoteMathRenderer.shared.render(span.latex, display: span.display, fontSize: mathFontSize, color: color)
                : NoteMathRenderer.shared.renderWithoutWaiting(span.latex, display: span.display, fontSize: mathFontSize, color: color)
            if span.display { displayBlocks.append(span.range) }
            let tight = paragraph.mutableCopy() as! NSMutableParagraphStyle
            tight.lineSpacing = 0; tight.paragraphSpacing = 0; tight.paragraphSpacingBefore = 0
            if rendering.error != nil {
                // Doesn't typeset: the source in the warning colour (the popover shows the message).
                storage.addAttributes([.font: span.display ? NSFont.monospacedSystemFont(ofSize: baseSize - 3, weight: .regular) : monoFont,
                                       .foregroundColor: NSColor.systemOrange,
                                       .toolTip: "Can't typeset: " + (rendering.error ?? "")], range: span.range)
                if span.display { storage.addAttribute(.paragraphStyle, value: tight, range: span.range) }
                p.backgrounds.append(NoteBackground(kind: .mathSource(error: true), range: span.range))
                p.hidden.remove(integersIn: span.range.location..<NSMaxRange(span.range))
                continue
            }
            p.hidden.remove(integersIn: span.range.location..<NSMaxRange(span.range))
            p.drawn[span.range.location] = .math(rendering, latex: span.latex, display: span.display)
            hide(NSRange(location: span.range.location + 1, length: span.range.length - 1))
            // Lines wholly inside a multi-line display equation take no height.
            for line in lines where line.range.location > span.range.location && NSMaxRange(line.range) <= NSMaxRange(span.range) {
                p.collapsed.insert(integersIn: line.range.location..<(NSMaxRange(line.range) + 1))
            }
            if span.display { storage.addAttribute(.paragraphStyle, value: tight, range: span.range) }
        }
        // Blank lines next to a display equation or a table take no height (unless the caret is on
        // them), so the gap around the block is the display gap, not a whole empty line.
        var blocks = displayBlocks + mediaStarts.map { start, entry in
            NSRange(location: lines[start].range.location, length: NSMaxRange(lines[entry.end].range) - lines[start].range.location)
        }
        for (index, line) in lines.enumerated() where index == 0 || { if case .tableRow = lines[index - 1].kind { return false }; return true }() {
            if case .tableRow = line.kind { blocks.append(line.range) }
        }
        for (index, line) in lines.enumerated() where line.kind == .blank && !caretLines.contains(index) {
            let previous = index > 0 ? lines[index - 1].range : nil
            let next = index + 1 < lines.count ? lines[index + 1].range : nil
            let touches = blocks.contains { block in
                (previous.map { NSIntersectionRange($0, block).length > 0 || NSMaxRange(block) == NSMaxRange($0) } ?? false)
                    || (next.map { $0.location == block.location || NSIntersectionRange($0, block).length > 0 } ?? false)
            }
            if touches { collapse(line.range) }
        }
        storage.endEditing()
        return p
    }
}

extension NoteStyler {
    /// The drawn form of a media block, with its image or icon resolved.
    @MainActor
    func mediaItem(_ block: NoteMedia.Block, line: Int) -> NoteMediaItem {
        let content: NoteMediaItem.Content
        switch block {
        case .embed(let asset, let caption):
            if asset.isAudio { content = .audio(asset, caption: caption) }
            else if asset.isVideo { content = .video(asset, caption: caption) }
            else if asset.isImage || asset.isPDF { content = .image(asset, caption: caption, image: NoteMediaCache.image(asset, source: media)) }
            else { content = .file(asset, label: caption.isEmpty ? asset.name : caption, expanded: false) }
        case .file(let asset, let label):
            content = .file(asset, label: label, expanded: expandedPDFs.contains(NoteMedia.markdown(block)))
        case .lecture(let id, let title):
            // Without a media source (an AI answer under review, some read views), don't claim the audio is missing.
            content = .lecture(id, title: media?.lectureTitle(id) ?? title, available: media.map { $0.lectureAudioURL(id) != nil } ?? true)
        case .bookmark(let bookmark):
            content = .bookmark(bookmark, icon: bookmark.icon.flatMap { NoteMediaCache.image($0, source: media) })
        }
        return NoteMediaItem(content: content, block: block, interactive: revealsCaretLine, reservesCaption: captionLine == line,
                             liveWidth: liveWidth?.line == line ? liveWidth?.width : nil, font: bodyFont)
    }
}

// MARK: Layout

final class NoteLayoutManager: NSLayoutManager, NSLayoutManagerDelegate {
    var presentation = NotePresentation()
    /// The width display equations are centred in.
    var displayWidth: () -> CGFloat = { 400 }

    override init() {
        super.init()
        delegate = self
        // Notes are short; contiguous layout keeps every drawn glyph's position current after edits.
        allowsNonContiguousLayout = false
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func layoutManager(_ layoutManager: NSLayoutManager, shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
                       properties props: UnsafePointer<NSLayoutManager.GlyphProperty>, characterIndexes charIndexes: UnsafePointer<Int>,
                       font aFont: NSFont, forGlyphRange glyphRange: NSRange) -> Int {
        let count = glyphRange.length
        var properties = [NSLayoutManager.GlyphProperty](repeating: [], count: count)
        var changed = false
        for i in 0..<count {
            var property = props[i]
            let character = charIndexes[i]
            if presentation.drawn[character] != nil {
                property = .controlCharacter; changed = true
            } else if presentation.hidden.contains(character) {
                property = .null; changed = true
            }
            properties[i] = property
        }
        guard changed else { return 0 }
        properties.withUnsafeBufferPointer { buffer in
            layoutManager.setGlyphs(glyphs, properties: buffer.baseAddress!, characterIndexes: charIndexes, font: aFont, forGlyphRange: glyphRange)
        }
        return count
    }

    func layoutManager(_ layoutManager: NSLayoutManager, shouldUse action: NSLayoutManager.ControlCharacterAction,
                       forControlCharacterAt charIndex: Int) -> NSLayoutManager.ControlCharacterAction {
        presentation.drawn[charIndex] != nil ? .whitespace : action
    }

    func size(of glyph: NoteDrawnGlyph, font: NSFont) -> CGSize {
        let line = font.ascender - font.descender
        switch glyph {
        case .math(let rendering, _, let display):
            return display ? CGSize(width: max(rendering.width, displayWidth()), height: rendering.size.height) : rendering.size
        case .bullet: return CGSize(width: font.pointSize * 1.2, height: line)
        case .checkbox: return CGSize(width: font.pointSize * 1.5, height: line)
        case .calloutIcon, .toggle: return CGSize(width: font.pointSize * 1.45, height: line)
        case .table(let table): return CGSize(width: displayWidth(), height: table.layout(width: displayWidth()).size.height)
        case .toc(let entries): return CGSize(width: displayWidth(), height: Self.tocHeight(entries, font: font))
        case .media(let item): return CGSize(width: displayWidth(), height: item.height(width: displayWidth()))
        }
    }

    func layoutManager(_ layoutManager: NSLayoutManager, boundingBoxForControlGlyphAt glyphIndex: Int, for textContainer: NSTextContainer,
                       proposedLineFragment proposedRect: NSRect, glyphPosition: NSPoint, characterIndex charIndex: Int) -> NSRect {
        guard let glyph = presentation.drawn[charIndex] else { return .zero }
        let font = (textStorage?.attribute(.font, at: charIndex, effectiveRange: nil) as? NSFont) ?? .systemFont(ofSize: 15)
        var size = size(of: glyph, font: font)
        if case .math(_, _, true) = glyph { size.width = max(10, proposedRect.width - glyphPosition.x - 10) }
        if case .table = glyph { size.width = max(10, proposedRect.width - glyphPosition.x - 10) }
        if case .toc = glyph { size.width = max(10, proposedRect.width - glyphPosition.x - 10) }
        if case .media = glyph { size.width = max(10, proposedRect.width - glyphPosition.x - 10) }
        return NSRect(x: glyphPosition.x, y: 0, width: size.width, height: size.height)
    }

    func layoutManager(_ layoutManager: NSLayoutManager, shouldSetLineFragmentRect lineFragmentRect: UnsafeMutablePointer<NSRect>,
                       lineFragmentUsedRect: UnsafeMutablePointer<NSRect>, baselineOffset: UnsafeMutablePointer<CGFloat>,
                       in textContainer: NSTextContainer, forGlyphRange glyphRange: NSRange) -> Bool {
        var changed = fragment(lineFragmentRect, lineFragmentUsedRect: lineFragmentUsedRect, baselineOffset: baselineOffset, forGlyphRange: glyphRange)
        // Room for the AI panel below its block (the rect grows; the text's own size doesn't).
        if let extra = presentation.extraBelow, extra.height > 0 {
            let characters = characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
            if NSLocationInRange(extra.character, characters) {
                lineFragmentRect.pointee.size.height += extra.height
                changed = true
            }
        }
        return changed
    }

    private func fragment(_ lineFragmentRect: UnsafeMutablePointer<NSRect>, lineFragmentUsedRect: UnsafeMutablePointer<NSRect>,
                          baselineOffset: UnsafeMutablePointer<CGFloat>, forGlyphRange glyphRange: NSRange) -> Bool {
        let characters = characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        guard characters.length > 0 else { return false }
        if (characters.location..<NSMaxRange(characters)).allSatisfy({ presentation.collapsed.contains($0) }) {
            lineFragmentRect.pointee.size.height = 0
            lineFragmentUsedRect.pointee.size.height = 0
            baselineOffset.pointee = 0
            return true
        }
        var extraTop: CGFloat = 0, extraBottom: CGFloat = 0
        let baseline = baselineOffset.pointee
        let below = lineFragmentUsedRect.pointee.height - baseline
        let gap = presentation.displayGap
        let gapAbove = max(0, gap - presentation.paragraphSpacing)
        for character in characters.location..<NSMaxRange(characters) {
            switch presentation.drawn[character] {
            case .math(let rendering, _, let display)?:
                if display {
                    // Exactly the gap above, the equation (scaled to fit the column if wider), and the gap below.
                    let scale = displayScale(rendering)
                    let height = gapAbove + rendering.size.height * scale + gap
                    lineFragmentRect.pointee.size.height = height
                    lineFragmentUsedRect.pointee.size.height = height
                    baselineOffset.pointee = gapAbove + rendering.ascent * scale
                    return true
                }
                extraTop = max(extraTop, rendering.ascent + 1 - baseline)
                extraBottom = max(extraBottom, rendering.descent + 1 - below)
            case .toc(let entries)?:
                // Spaced like a paragraph (build 130): its rows, then ordinary line and paragraph spacing.
                let font = (textStorage?.attribute(.font, at: character, effectiveRange: nil) as? NSFont) ?? .systemFont(ofSize: 15)
                let height = Self.tocHeight(entries, font: font) + presentation.lineSpacing + presentation.paragraphSpacing
                lineFragmentRect.pointee.size.height = height
                lineFragmentUsedRect.pointee.size.height = height - presentation.paragraphSpacing
                baselineOffset.pointee = font.ascender
                return true
            case .media(let item)?:
                let height = gapAbove + item.height(width: displayWidth()) + gap
                lineFragmentRect.pointee.size.height = height
                lineFragmentUsedRect.pointee.size.height = height
                baselineOffset.pointee = gapAbove + 12
                return true
            case .table(let table)?:
                let height = gapAbove + table.layout(width: displayWidth()).size.height + gap + presentation.tableControlsGap
                lineFragmentRect.pointee.size.height = height
                lineFragmentUsedRect.pointee.size.height = height
                baselineOffset.pointee = gapAbove + 12
                return true
            default: break
            }
        }
        extraTop = max(0, extraTop); extraBottom = max(0, extraBottom)
        guard extraTop > 0 || extraBottom > 0 else { return false }
        lineFragmentRect.pointee.size.height += extraTop + extraBottom
        lineFragmentUsedRect.pointee.size.height += extraTop + extraBottom
        baselineOffset.pointee += extraTop
        return true
    }

    static func tocRowHeight(_ font: NSFont) -> CGFloat { ceil((font.ascender - font.descender) * 1.45) }
    /// Rows 1.45 lines apart; the last row is one line high, so the block ends where its text does.
    static func tocHeight(_ entries: [NoteTOCEntry], font: NSFont) -> CGFloat {
        CGFloat(max(1, entries.count) - 1) * tocRowHeight(font) + ceil(font.ascender - font.descender)
    }

    /// The heading a click on a table of contents row goes to.
    func tocEntry(at point: NSPoint, character: Int) -> NoteTOCEntry? {
        guard case .toc(let entries)? = presentation.drawn[character], let (rect, _) = rect(forDrawnCharacter: character) else { return nil }
        let font = (textStorage?.attribute(.font, at: character, effectiveRange: nil) as? NSFont) ?? .systemFont(ofSize: 15)
        let row = Int((point.y - rect.minY) / Self.tocRowHeight(font))
        return entries.indices.contains(row) ? entries[row] : nil
    }

    /// A display equation wider than the column is drawn scaled down to fit.
    func displayScale(_ rendering: NoteMathRenderer.Rendering) -> CGFloat {
        let available = displayWidth()
        return rendering.width > available && rendering.width > 0 ? max(0.4, available / rendering.width) : 1
    }

    /// Where a drawn glyph sits, in text-container coordinates (flipped), with its baseline.
    func rect(forDrawnCharacter character: Int) -> (rect: NSRect, baseline: CGFloat)? {
        guard let glyph = presentation.drawn[character], let storage = textStorage, character < storage.length else { return nil }
        let glyphIndex = glyphIndexForCharacter(at: character)
        guard glyphIndex < numberOfGlyphs else { return nil }
        let line = lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
        guard line.height > 0 else { return nil }
        let location = self.location(forGlyphAt: glyphIndex)
        let font = (storage.attribute(.font, at: character, effectiveRange: nil) as? NSFont) ?? .systemFont(ofSize: 15)
        var size = size(of: glyph, font: font)
        let baseline = line.minY + location.y
        if case .math(let rendering, _, true) = glyph {
            let scale = displayScale(rendering)
            let width = rendering.width * scale
            let x = line.minX + max(0, (line.width - width) / 2)
            return (NSRect(x: x, y: baseline - rendering.ascent * scale, width: width, height: rendering.size.height * scale), baseline)
        }
        if case .toc(let entries) = glyph {
            let font = (storage.attribute(.font, at: character, effectiveRange: nil) as? NSFont) ?? .systemFont(ofSize: 15)
            return (NSRect(x: line.minX, y: line.minY, width: displayWidth(), height: Self.tocHeight(entries, font: font)), baseline)
        }
        if case .media(let item) = glyph {
            let gapAbove = max(0, presentation.displayGap - presentation.paragraphSpacing)
            let padding = textContainers.first?.lineFragmentPadding ?? 0
            return (NSRect(x: line.minX + padding, y: line.minY + gapAbove, width: displayWidth(), height: item.height(width: displayWidth())), baseline)
        }
        if case .table(let table) = glyph {
            // The grid's own size, from the text's left edge (so clicks find the cell drawn there).
            let gapAbove = max(0, presentation.displayGap - presentation.paragraphSpacing)
            let size = table.layout(width: displayWidth()).size
            let padding = textContainers.first?.lineFragmentPadding ?? 0
            return (NSRect(x: line.minX + padding, y: line.minY + gapAbove, width: size.width, height: size.height), baseline)
        }
        if case .math(let rendering, _, false) = glyph {
            return (NSRect(x: line.minX + location.x, y: baseline - rendering.ascent, width: size.width, height: size.height), baseline)
        }
        return (NSRect(x: line.minX + location.x, y: baseline - font.ascender, width: size.width, height: font.ascender - font.descender), baseline)
    }

    override func drawGlyphs(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawGlyphs(forGlyphRange: glyphsToShow, at: origin)
        let characters = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        for (character, glyph) in presentation.drawn where NSLocationInRange(character, characters) {
            guard let (box, baseline) = rect(forDrawnCharacter: character) else { continue }
            let rect = box.offsetBy(dx: origin.x, dy: origin.y)
            let font = (textStorage?.attribute(.font, at: character, effectiveRange: nil) as? NSFont) ?? .systemFont(ofSize: 15)
            switch glyph {
            case .math(let rendering, _, _):
                if let image = rendering.image {
                    image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                } else if rendering.isPlaceholder {
                    // Not typeset yet: a light box of about the right size.
                    NSColor.textColor.withAlphaComponent(0.07).setFill()
                    NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 3, yRadius: 3).fill()
                }
                if presentation.selectedMath == character {
                    NSColor.selectedTextBackgroundColor.withAlphaComponent(0.45).setFill()
                    NSBezierPath(roundedRect: rect.insetBy(dx: -2, dy: -1), xRadius: 3, yRadius: 3).fill()
                    rendering.image?.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                }
            case .bullet(let level):
                let d = font.pointSize * 0.36
                let center = NSPoint(x: rect.minX + font.pointSize * 0.35, y: origin.y + baseline - font.xHeight / 2)
                let dot = NSBezierPath(ovalIn: NSRect(x: center.x - d / 2, y: center.y - d / 2, width: d, height: d))
                NSColor.labelColor.setFill(); NSColor.labelColor.setStroke()
                if level % 3 == 1 { dot.lineWidth = 1.2; dot.stroke() } else if level % 3 == 2 {
                    NSBezierPath(rect: NSRect(x: center.x - d / 2, y: center.y - d / 2, width: d, height: d)).fill()
                } else { dot.fill() }
            case .checkbox(let checked, _):
                let side = font.pointSize * 1.0
                let box = NSRect(x: rect.minX + 1, y: origin.y + baseline - font.capHeight / 2 - side / 2 - 1, width: side, height: side)
                let path = NSBezierPath(roundedRect: box, xRadius: 3.5, yRadius: 3.5)
                if checked {
                    NSColor.controlAccentColor.setFill(); path.fill()
                    let tick = NSBezierPath()
                    tick.move(to: NSPoint(x: box.minX + side * 0.24, y: box.midY))
                    tick.line(to: NSPoint(x: box.minX + side * 0.43, y: box.maxY - side * 0.26))
                    tick.line(to: NSPoint(x: box.maxX - side * 0.22, y: box.minY + side * 0.26))
                    tick.lineWidth = 1.8; NSColor.white.setStroke(); tick.stroke()
                } else {
                    path.lineWidth = 1.3; NSColor.secondaryLabelColor.setStroke(); path.stroke()
                }
            case .calloutIcon(let kind):
                let emoji = ["NOTE": "ℹ️", "TIP": "💡", "IMPORTANT": "❗️", "WARNING": "⚠️", "CAUTION": "⛔️"][kind.rawValue] ?? "ℹ️"
                let text = NSAttributedString(string: emoji, attributes: [.font: NSFont.systemFont(ofSize: font.pointSize * 0.95)])
                let size = text.size()
                text.draw(at: NSPoint(x: rect.minX + (rect.width - size.width) / 2 - 2, y: origin.y + baseline - font.ascender))
            case .toggle(let open, _):
                // A small triangle: right when folded, down when open.
                let side = font.pointSize * 0.5
                let center = NSPoint(x: rect.minX + side, y: origin.y + baseline - font.capHeight / 2)
                let path = NSBezierPath()
                if open {
                    path.move(to: NSPoint(x: center.x - side / 2, y: center.y - side / 3))
                    path.line(to: NSPoint(x: center.x + side / 2, y: center.y - side / 3))
                    path.line(to: NSPoint(x: center.x, y: center.y + side / 2))
                } else {
                    path.move(to: NSPoint(x: center.x - side / 3, y: center.y - side / 2))
                    path.line(to: NSPoint(x: center.x + side / 2, y: center.y))
                    path.line(to: NSPoint(x: center.x - side / 3, y: center.y + side / 2))
                }
                path.close()
                NSColor.secondaryLabelColor.setFill(); path.fill()
            case .toc(let entries):
                let row = Self.tocRowHeight(font)
                if entries.isEmpty {
                    NSAttributedString(string: "Add headings to build a table of contents.", attributes: [.font: font, .foregroundColor: NSColor.tertiaryLabelColor])
                        .draw(at: NSPoint(x: rect.minX + 2, y: rect.minY))
                }
                for (index, entry) in entries.enumerated() {
                    let indent = CGFloat(max(0, entry.level - 1)) * font.pointSize * 1.2
                    NSAttributedString(string: entry.title, attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor,
                                                                         .underlineStyle: NSUnderlineStyle.single.rawValue,
                                                                         .underlineColor: NSColor.separatorColor])
                        .draw(with: NSRect(x: rect.minX + 2 + indent, y: rect.minY + CGFloat(index) * row, width: rect.width - indent - 4, height: row),
                              options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
                }
            case .media(let item):
                item.draw(in: rect)
            case .table(let table):
                let editing = presentation.editingCell.flatMap { $0.table == character ? ($0.row, $0.column) : nil }
                table.draw(at: rect.origin, width: displayWidth(), skipping: editing)
            }
        }
    }

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard let container = textContainers.first else { return }
        let visible = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        for background in presentation.backgrounds where NSIntersectionRange(background.range, visible).length > 0 || background.range.length == 0 {
            let glyphs = glyphRange(forCharacterRange: background.range, actualCharacterRange: nil)
            var union = NSRect.null
            enumerateLineFragments(forGlyphRange: glyphs) { rect, used, _, fragmentGlyphs, _ in
                guard rect.height > 0 else { return }
                // A fragment that starts before the block (hidden lines merge into the one above,
                // such as a table drawn in place) isn't part of it.
                let fragment = self.characterRange(forGlyphRange: fragmentGlyphs, actualGlyphRange: nil)
                if fragment.location < background.range.location, background.range.length > 0,
                   self.presentation.drawn[fragment.location] != nil { return }
                // Nor one whose only characters in the block are hidden (a hidden code fence after a blank line).
                if fragment.location < background.range.location, background.range.length > 0,
                   (background.range.location..<min(NSMaxRange(fragment), NSMaxRange(background.range))).allSatisfy(self.presentation.hidden.contains) { return }
                union = union.union(NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: used.height))
            }
            guard !union.isNull else { continue }
            let width = container.size.width - container.lineFragmentPadding * 2
            var box = NSRect(x: origin.x + container.lineFragmentPadding - 4, y: origin.y + union.minY - 2, width: width + 8, height: union.height + 4)
            switch background.kind {
            case .callout(let kind):
                NoteStyler.tint(kind).withAlphaComponent(0.1).setFill()
                NSBezierPath(roundedRect: box.insetBy(dx: 0, dy: -3), xRadius: 6, yRadius: 6).fill()
            case .code:
                NSColor.textColor.withAlphaComponent(0.06).setFill()
                NSBezierPath(roundedRect: box.insetBy(dx: 0, dy: -2), xRadius: 6, yRadius: 6).fill()
            case .table:
                NSColor.quaternaryLabelColor.withAlphaComponent(0.6).setStroke()
                let path = NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4); path.lineWidth = 1; path.stroke()
            case .quote:
                NSColor.tertiaryLabelColor.setFill()
                NSRect(x: box.minX + 4, y: box.minY + 2, width: 3, height: box.height - 4).fill()
            case .divider:
                box = NSRect(x: box.minX + 4, y: (box.midY).rounded() - 0.5, width: box.width - 8, height: 1)
                NSColor.separatorColor.setFill(); box.fill()
            case .mathSource(let error):
                let used = NSRect(x: origin.x + union.minX, y: box.minY, width: union.width, height: box.height)
                (error ? NSColor.systemOrange.withAlphaComponent(0.14) : NSColor.controlAccentColor.withAlphaComponent(0.08)).setFill()
                NSBezierPath(roundedRect: background.range.length > 0 ? used : box, xRadius: 4, yRadius: 4).fill()
            }
        }
    }
}
