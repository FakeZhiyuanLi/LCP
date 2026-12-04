import AppKit
import LCPContextServices

/// A pipe table drawn as a grid (build 128; the editor too since build 130): padded cells, a
/// semibold header row on a subtle background, light grid lines inside rounded outer corners,
/// column alignment from the delimiter row, and inline styles and equations rendered in cells.
final class NoteTable: @unchecked Sendable {
    struct Layout {
        var size: CGSize
        var columns: [CGFloat]
        var rows: [CGFloat]
        var cells: [[NSAttributedString]]
    }

    static let padX: CGFloat = 9
    static let padY: CGFloat = 6
    static let cornerRadius: CGFloat = 6

    /// The rows drawn, top to bottom (the header first when it's shown).
    let rows: [[String]]
    /// Whether the first drawn row is the header (GFM's header row is hidden when it's empty).
    let hasHeader: Bool
    let alignments: [NSTextAlignment]
    let font: NSFont
    let mathSize: CGFloat
    let mathColor: NSColor
    private var cached: (width: CGFloat, layout: Layout)?

    /// The equation image a cell's attachment stands for (the attachment itself is blank, so only
    /// LCP draws the equation, the right way up).
    static let mathImage = NSAttributedString.Key("LCPNoteMathImage")

    init(rows: [[String]], hasHeader: Bool = true, alignments: [NSTextAlignment] = [], font: NSFont, mathSize: CGFloat, mathColor: NSColor = .textColor) {
        self.mathColor = mathColor
        let columns = max(rows.map(\.count).max() ?? 0, alignments.count)
        self.rows = rows.map { $0 + Array(repeating: "", count: max(0, columns - $0.count)) }
        self.hasHeader = hasHeader && !rows.isEmpty
        self.alignments = alignments + Array(repeating: .natural, count: max(0, columns - alignments.count))
        self.font = font
        self.mathSize = mathSize
    }

    /// A parsed GFM table as drawn: the header row only when it has text.
    convenience init(_ table: NoteTableEditing.Table, font: NSFont, mathSize: CGFloat, mathColor: NSColor = .textColor) {
        let alignments: [NSTextAlignment] = table.alignments.map {
            switch $0 { case .none, .left: .natural; case .center: .center; case .right: .right }
        }
        self.init(rows: table.hasHeader ? [table.header] + table.rows : table.rows, hasHeader: table.hasHeader,
                  alignments: alignments, font: font, mathSize: mathSize, mathColor: mathColor)
    }

    /// The table row a drawn row shows (-1 is the header, as in `NoteTableEditing`).
    func tableRow(forDrawnRow row: Int) -> Int { hasHeader ? row - 1 : row }
    func drawnRow(forTableRow row: Int) -> Int { hasHeader ? row + 1 : row }

    static func headerFont(_ font: NSFont) -> NSFont { .systemFont(ofSize: font.pointSize, weight: .semibold) }

    /// A cell's text as it reads: inline styles applied and their markers removed, links shown as
    /// their labels, equations as images.
    static func cellString(_ text: String, font: NSFont, header: Bool, mathSize: CGFloat, mathColor: NSColor = .textColor) -> NSAttributedString {
        let base = header ? headerFont(font) : font
        let color = NSColor.textColor
        let out = NSMutableAttributedString()
        let ns = text as NSString
        var location = 0
        func appendText(_ range: NSRange) {
            guard range.length > 0 else { return }
            let piece = ns.substring(with: range)
            let attributed = NSMutableAttributedString(string: piece, attributes: [.font: base, .foregroundColor: color])
            let spans = NoteInline.spans(in: piece, range: NSRange(location: 0, length: (piece as NSString).length))
            for span in spans {
                switch span.kind {
                case .bold: attributed.applyFontTraits(.boldFontMask, range: span.contentRange)
                case .italic: attributed.applyFontTraits(.italicFontMask, range: span.contentRange)
                case .strikethrough: attributed.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: span.contentRange)
                case .code: attributed.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: font.pointSize - 1, weight: .regular), range: span.contentRange)
                case .link: break
                case .underline, .highlight, .color, .background: NoteColorPalette.apply(span.kind, to: attributed, range: span.contentRange)
                }
            }
            for marker in spans.flatMap(\.markers).sorted(by: { $0.location > $1.location }) {
                attributed.deleteCharacters(in: marker)
            }
            out.append(attributed)
        }
        for span in NoteMath.spans(in: text) {
            appendText(NSRange(location: location, length: span.range.location - location))
            // Layout and drawing run on the main thread (TextKit 1 here is main-thread only).
            let rendering = MainActor.assumeIsolated {
                NoteMathRenderer.shared.render(span.latex, display: false, fontSize: mathSize, color: mathColor)
            }
            if let image = rendering.image {
                let attachment = NSTextAttachment()
                attachment.image = NSImage(size: rendering.size)
                attachment.bounds = CGRect(x: 0, y: -rendering.descent, width: rendering.width, height: rendering.size.height)
                let piece = NSMutableAttributedString(attachment: attachment)
                piece.addAttribute(Self.mathImage, value: image, range: NSRange(location: 0, length: piece.length))
                out.append(piece)
            } else {
                out.append(NSAttributedString(string: ns.substring(with: span.range), attributes: [.font: base, .foregroundColor: NSColor.systemOrange]))
            }
            location = NSMaxRange(span.range)
        }
        appendText(NSRange(location: location, length: ns.length - location))
        return out
    }

    func layout(width: CGFloat) -> Layout {
        if let cached, abs(cached.width - width) < 0.5 { return cached.layout }
        let plain = rows.enumerated().map { index, row in
            row.map { Self.cellString($0, font: font, header: hasHeader && index == 0, mathSize: mathSize, mathColor: mathColor) }
        }
        let count = rows.first?.count ?? 0
        var natural = [CGFloat](repeating: 0, count: count)
        for row in plain {
            for (column, cell) in row.enumerated() {
                natural[column] = max(natural[column], ceil(cell.boundingRect(with: CGSize(width: 10_000, height: 10_000), options: [.usesLineFragmentOrigin]).width) + Self.padX * 2)
            }
        }
        var columns = natural
        let total = natural.reduce(0, +)
        if total > width, total > 0 { columns = natural.map { max(40, floor($0 * width / total)) } }
        // Measured unaligned (a right-aligned string's natural width would be the whole box), then aligned.
        let cells = plain.map { row in
            row.enumerated().map { column, cell -> NSAttributedString in
                guard alignments[column] != .natural, cell.length > 0 else { return cell }
                let aligned = NSMutableAttributedString(attributedString: cell)
                let style = NSMutableParagraphStyle()
                style.alignment = alignments[column]
                aligned.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: aligned.length))
                return aligned
            }
        }
        let heights = cells.map { row in
            row.enumerated().map { column, cell in
                ceil(cell.boundingRect(with: CGSize(width: max(10, columns[column] - Self.padX * 2), height: 10_000), options: [.usesLineFragmentOrigin]).height)
            }.max().map { max($0, ceil(font.ascender - font.descender + font.leading)) + Self.padY * 2 } ?? 0
        }
        let layout = Layout(size: CGSize(width: columns.reduce(0, +), height: heights.reduce(0, +)), columns: columns, rows: heights, cells: cells)
        cached = (width, layout)
        return layout
    }

    /// Lays a cell out with TextKit and draws its text, then its equations at their glyph positions.
    static func drawCell(_ cell: NSAttributedString, in box: NSRect) {
        let storage = NSTextStorage(attributedString: cell)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: box.width, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        let glyphs = layout.glyphRange(for: container)
        layout.drawGlyphs(forGlyphRange: glyphs, at: box.origin)
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            guard let attachment = value as? NSTextAttachment,
                  let image = storage.attribute(Self.mathImage, at: range.location, effectiveRange: nil) as? NSImage else { return }
            let glyph = layout.glyphIndexForCharacter(at: range.location)
            let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let location = layout.location(forGlyphAt: glyph)
            let bounds = attachment.bounds
            let rect = NSRect(x: box.minX + line.minX + location.x, y: box.minY + line.minY + location.y - bounds.height,
                              width: bounds.width, height: bounds.height)
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
    }

    /// A drawn cell's frame, relative to the table's top-left corner.
    func cellFrame(drawnRow row: Int, column: Int, width: CGFloat) -> NSRect? {
        let layout = layout(width: width)
        guard layout.rows.indices.contains(row), layout.columns.indices.contains(column) else { return nil }
        return NSRect(x: layout.columns[..<column].reduce(0, +), y: layout.rows[..<row].reduce(0, +),
                      width: layout.columns[column], height: layout.rows[row])
    }

    /// The drawn cell under a point relative to the table's top-left corner.
    func cell(at point: NSPoint, width: CGFloat) -> (row: Int, column: Int)? {
        let layout = layout(width: width)
        guard point.x >= 0, point.y >= 0, point.x < layout.size.width, point.y < layout.size.height else { return nil }
        var y: CGFloat = 0, row = 0
        while row < layout.rows.count - 1, point.y >= y + layout.rows[row] { y += layout.rows[row]; row += 1 }
        var x: CGFloat = 0, column = 0
        while column < layout.columns.count - 1, point.x >= x + layout.columns[column] { x += layout.columns[column]; column += 1 }
        return (row, column)
    }

    /// Draws the grid with its top-left corner at `point` (flipped coordinates).
    func draw(at point: NSPoint, width: CGFloat, skipping skipped: (row: Int, column: Int)? = nil) {
        let layout = layout(width: width)
        guard layout.size.width > 0, layout.size.height > 0 else { return }
        let frame = NSRect(origin: point, size: layout.size)
        let outline = NSBezierPath(roundedRect: frame.insetBy(dx: 0.5, dy: 0.5), xRadius: Self.cornerRadius, yRadius: Self.cornerRadius)
        NSGraphicsContext.saveGraphicsState()
        outline.addClip()
        if hasHeader, let header = layout.rows.first {
            NSColor.textColor.withAlphaComponent(0.045).setFill()
            NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: header).fill()
        }
        // Light inner grid lines.
        NSColor.separatorColor.setStroke()
        let grid = NSBezierPath()
        grid.lineWidth = 1
        var lineY = frame.minY
        for height in layout.rows.dropLast() {
            lineY += height
            grid.move(to: NSPoint(x: frame.minX, y: lineY.rounded() + 0.5)); grid.line(to: NSPoint(x: frame.maxX, y: lineY.rounded() + 0.5))
        }
        var lineX = frame.minX
        for columnWidth in layout.columns.dropLast() {
            lineX += columnWidth
            grid.move(to: NSPoint(x: lineX.rounded() + 0.5, y: frame.minY)); grid.line(to: NSPoint(x: lineX.rounded() + 0.5, y: frame.maxY))
        }
        grid.stroke()
        NSGraphicsContext.restoreGraphicsState()
        NSColor.separatorColor.setStroke()
        outline.lineWidth = 1
        outline.stroke()
        var y = frame.minY
        for (rowIndex, row) in layout.cells.enumerated() {
            var x = frame.minX
            for (column, cell) in row.enumerated() {
                let box = NSRect(x: x + Self.padX, y: y + Self.padY, width: layout.columns[column] - Self.padX * 2, height: layout.rows[rowIndex] - Self.padY * 2)
                if skipped?.row != rowIndex || skipped?.column != column { Self.drawCell(cell, in: box) }
                x += layout.columns[column]
            }
            y += layout.rows[rowIndex]
        }
    }
}
