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
}

/// An equation being edited: its rendering is previewed in space reserved under its source.
struct NoteMathPreview {
    let span: NoteMath.Span
    let rendering: NoteMathRenderer.Rendering
    /// The last character of the source; the line holding it reserves the preview's space.
    var anchor: Int { NSMaxRange(span.range) - 1 }
    /// The height the rendered equation's block takes (display), so editing doesn't move what follows.
    let renderedBlockHeight: CGFloat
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
    /// Equations being edited, previewed under their source.
    var previews: [NoteMathPreview] = []
    /// Space above and below a display equation or table (the same in the editor, read views and print).
    var displayGap: CGFloat = 10
    /// The paragraph spacing ordinary lines end with (part of the gap above a display block).
    var paragraphSpacing: CGFloat = 5
    var lines: [NoteLine] = []
}

// MARK: Styling

struct NoteStyler {
    var baseSize: CGFloat = 15
    /// Read-only views render everything; the editor reveals syntax on the caret's line.
    var revealsCaretLine = true

    var bodyFont: NSFont { .systemFont(ofSize: baseSize) }
    /// Space above and below display math and tables: 0.7 em.
    var displayGap: CGFloat { (baseSize * 0.7).rounded() }
    /// Latin Modern Math's x-height as a fraction of its size.
    static let mathXHeight: CGFloat = 0.431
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
        /// Leading spaces of a nested list item, widened so nesting reads clearly.
        func widenIndent(_ line: NoteLine) {
            guard line.indent > 0 else { return }
            let spaces = (ns.substring(with: line.range) as String).prefix { $0 == " " || $0 == "\t" }.utf16.count
            storage.addAttribute(.kern, value: charWidth * 1.4, range: NSRange(location: line.range.location, length: spaces))
        }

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
            case .code:
                storage.addAttribute(.font, value: monoFont, range: r)
            case .divider:
                if caretLines.contains(index) { storage.addAttribute(.foregroundColor, value: dim, range: r) }
                else { hide(r); p.backgrounds.append(NoteBackground(kind: .divider, range: r)) }
            case .tableRow(let delimiter):
                let firstRow = index == 0 || { if case .tableRow = lines[index - 1].kind { return false }; return true }()
                if !revealsCaretLine {
                    // Read views and print draw the whole table as a grid in place of its first row.
                    if firstRow {
                        var rows: [String] = []
                        var end = NSMaxRange(r)
                        for next in lines[index...] {
                            guard case .tableRow(let isDelimiter) = next.kind else { break }
                            if !isDelimiter { rows.append(ns.substring(with: next.range)) }
                            end = NSMaxRange(next.range)
                        }
                        let block = NSRange(location: r.location, length: end - r.location)
                        hide(block)
                        p.drawn[r.location] = .table(NoteTable(rows: rows.map(NoteBlocks.tableCells), font: bodyFont, mathSize: mathFontSize,
                                                               mathColor: Self.resolvedTextColor(appearance)))
                        storage.addAttribute(.paragraphStyle, value: indentStyle(0, spacing: 0), range: r)
                    } else { collapse(r) }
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
            case .mathFence, .math, .blank, .paragraph:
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
                    }
                    for m in span.markers {
                        if reveal { storage.addAttribute(.foregroundColor, value: dim, range: m) } else { hide(m) }
                    }
                }
            }
        }
        // Equations: drawn in place unless the caret is in them.
        let color = Self.resolvedTextColor(appearance)
        let gap = displayGap
        var displayBlocks: [NSRange] = []
        // In read views and print, a table's equations are drawn inside its grid.
        let tableLines = revealsCaretLine ? [] : lines.filter { if case .tableRow = $0.kind { return true }; return false }.map(\.range)
        for span in math where !tableLines.contains(where: { NSIntersectionRange($0, span.range).length > 0 }) {
            let caretInside = revealsCaretLine && caret.map { c in
                c.location >= span.range.location && c.location <= NSMaxRange(span.range)
                    || (c.length > 0 && NSIntersectionRange(c, span.range).length > 0)
            } == true
            let rendering = NoteMathRenderer.shared.render(span.latex, display: span.display, fontSize: mathFontSize, color: color)
            // A display block's height: the gap above (less the paragraph spacing before it), the
            // equation, and the gap below. Editing the source keeps exactly this height.
            let blockHeight = max(0, gap - paragraph.paragraphSpacing) + rendering.size.height + gap
            if span.display { displayBlocks.append(span.range) }
            let tight = paragraph.mutableCopy() as! NSMutableParagraphStyle
            tight.lineSpacing = 0; tight.paragraphSpacing = 0; tight.paragraphSpacingBefore = 0
            if caretInside || rendering.image == nil {
                storage.addAttributes([.font: span.display ? NSFont.monospacedSystemFont(ofSize: baseSize - 3, weight: .regular) : monoFont,
                                       .foregroundColor: rendering.image == nil ? NSColor.systemOrange : NSColor.textColor], range: span.range)
                if span.display { storage.addAttribute(.paragraphStyle, value: tight, range: span.range) }
                p.backgrounds.append(NoteBackground(kind: .mathSource(error: rendering.image == nil), range: span.range))
                p.hidden.remove(integersIn: span.range.location..<NSMaxRange(span.range))
                if caretInside || (rendering.error != nil && revealsCaretLine) {
                    p.previews.append(NoteMathPreview(span: span, rendering: rendering, renderedBlockHeight: span.display ? blockHeight : 0))
                }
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
        var blocks = displayBlocks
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
        }
    }

    func layoutManager(_ layoutManager: NSLayoutManager, boundingBoxForControlGlyphAt glyphIndex: Int, for textContainer: NSTextContainer,
                       proposedLineFragment proposedRect: NSRect, glyphPosition: NSPoint, characterIndex charIndex: Int) -> NSRect {
        guard let glyph = presentation.drawn[charIndex] else { return .zero }
        let font = (textStorage?.attribute(.font, at: charIndex, effectiveRange: nil) as? NSFont) ?? .systemFont(ofSize: 15)
        var size = size(of: glyph, font: font)
        if case .math(_, _, true) = glyph { size.width = max(10, proposedRect.width - glyphPosition.x - 10) }
        if case .table = glyph { size.width = max(10, proposedRect.width - glyphPosition.x - 2) }
        return NSRect(x: glyphPosition.x, y: 0, width: size.width, height: size.height)
    }

    func layoutManager(_ layoutManager: NSLayoutManager, shouldSetLineFragmentRect lineFragmentRect: UnsafeMutablePointer<NSRect>,
                       lineFragmentUsedRect: UnsafeMutablePointer<NSRect>, baselineOffset: UnsafeMutablePointer<CGFloat>,
                       in textContainer: NSTextContainer, forGlyphRange glyphRange: NSRange) -> Bool {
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
                    // Exactly the gap above, the equation, and the gap below.
                    let height = gapAbove + rendering.size.height + gap
                    lineFragmentRect.pointee.size.height = height
                    lineFragmentUsedRect.pointee.size.height = height
                    baselineOffset.pointee = gapAbove + rendering.ascent
                    return true
                }
                extraTop = max(extraTop, rendering.ascent + 1 - baseline)
                extraBottom = max(extraBottom, rendering.descent + 1 - below)
            case .table(let table)?:
                let height = gapAbove + table.layout(width: displayWidth()).size.height + gap
                lineFragmentRect.pointee.size.height = height
                lineFragmentUsedRect.pointee.size.height = height
                baselineOffset.pointee = gapAbove + 12
                return true
            default: break
            }
        }
        extraTop = max(0, extraTop); extraBottom = max(0, extraBottom)
        // An equation being edited: its preview takes space under the line that ends its source.
        if let preview = presentation.previews.first(where: { NSLocationInRange($0.anchor, characters) }) {
            let previewHeight = Self.previewHeight(preview)
            if preview.span.display {
                // The source lines plus the preview take the rendered block's height (at least), so
                // nothing after the equation moves.
                let start = glyphIndexForCharacter(at: preview.span.range.location)
                let sourceTop = start < glyphRange.location ? self.lineFragmentRect(forGlyphAt: start, effectiveRange: nil).minY : lineFragmentRect.pointee.minY
                let sourceHeight = lineFragmentRect.pointee.maxY - sourceTop + extraTop
                extraBottom += max(previewHeight, preview.renderedBlockHeight - sourceHeight)
            } else {
                extraBottom += previewHeight + Self.previewGap * 2
            }
        }
        guard extraTop > 0 || extraBottom > 0 else { return false }
        lineFragmentRect.pointee.size.height += extraTop + extraBottom
        lineFragmentUsedRect.pointee.size.height += extraTop + extraBottom
        baselineOffset.pointee += extraTop
        return true
    }

    static let previewGap: CGFloat = 2

    /// The preview's height: the rendered equation, or one line for an error message.
    static func previewHeight(_ preview: NoteMathPreview) -> CGFloat {
        preview.rendering.image == nil ? 18 : preview.rendering.size.height
    }

    /// Where an equation's preview is drawn, in text-container coordinates: under its source, in
    /// the space its line reserved.
    func previewRect(_ preview: NoteMathPreview) -> NSRect? {
        guard let storage = textStorage, preview.anchor < storage.length else { return nil }
        let anchorGlyph = glyphIndexForCharacter(at: preview.anchor)
        guard anchorGlyph < numberOfGlyphs else { return nil }
        var effective = NSRange()
        let line = lineFragmentRect(forGlyphAt: anchorGlyph, effectiveRange: &effective)
        let used = lineFragmentUsedRect(forGlyphAt: anchorGlyph, effectiveRange: nil)
        let width = preview.rendering.image == nil ? min(line.width, 360) : preview.rendering.width + 8
        let height = Self.previewHeight(preview)
        // The source text's bottom on that line: its baseline plus the font's descent.
        let font = (storage.attribute(.font, at: preview.anchor, effectiveRange: nil) as? NSFont) ?? .systemFont(ofSize: 13)
        let textBottom = min(line.maxY - height, line.minY + location(forGlyphAt: anchorGlyph).y - font.descender)
        _ = used
        let x: CGFloat
        if preview.span.display {
            x = line.minX + max(0, (line.width - width) / 2)
        } else {
            let start = glyphIndexForCharacter(at: preview.span.range.location)
            let startLine = lineFragmentRect(forGlyphAt: start, effectiveRange: nil)
            x = min(max(line.minX, startLine.minX + location(forGlyphAt: start).x - 4), max(line.minX, line.maxX - width))
        }
        return NSRect(x: x, y: textBottom + (preview.span.display ? 0 : Self.previewGap), width: width, height: height)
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
            size.width = rendering.width
            let x = line.minX + max(0, (line.width - rendering.width) / 2)
            return (NSRect(x: x, y: baseline - rendering.ascent, width: rendering.width, height: rendering.size.height), baseline)
        }
        if case .table(let table) = glyph {
            let gapAbove = max(0, presentation.displayGap - presentation.paragraphSpacing)
            return (NSRect(x: line.minX, y: line.minY + gapAbove, width: displayWidth(), height: table.layout(width: displayWidth()).size.height), baseline)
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
                rendering.image?.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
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
            case .table(let table):
                let top = rect.minY
                table.draw(at: NSPoint(x: origin.x + (textContainers.first?.lineFragmentPadding ?? 0), y: top), width: displayWidth())
            }
        }
        for preview in presentation.previews {
            let glyph = glyphIndexForCharacter(at: preview.anchor)
            guard NSLocationInRange(glyph, glyphsToShow) || glyphsToShow.length > 0, let box = previewRect(preview) else { continue }
            let frame = box.offsetBy(dx: origin.x, dy: origin.y)
            let error = preview.rendering.image == nil
            (error ? NSColor.systemOrange.withAlphaComponent(0.12) : NSColor.textColor.withAlphaComponent(0.04)).setFill()
            NSBezierPath(roundedRect: frame, xRadius: 5, yRadius: 5).fill()
            if let image = preview.rendering.image {
                image.draw(in: NSRect(x: frame.minX + 4, y: frame.minY + 2, width: preview.rendering.width, height: preview.rendering.size.height),
                           from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            } else {
                let message = "Can't typeset: " + (preview.rendering.error ?? "unknown error")
                NSAttributedString(string: message, attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.systemOrange])
                    .draw(with: frame.insetBy(dx: 6, dy: 2), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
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
