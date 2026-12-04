import AppKit
import LCPContextServices

/// A pipe table drawn as a grid in read views and print (build 128): cells with padding, a
/// semibold header row, light grid lines, and equations rendered in cells. The editor keeps the
/// styled Markdown so the table stays editable as text.
final class NoteTable: @unchecked Sendable {
    struct Layout {
        var size: CGSize
        var columns: [CGFloat]
        var rows: [CGFloat]
        var cells: [[NSAttributedString]]
    }

    static let padX: CGFloat = 8
    static let padY: CGFloat = 5

    let rows: [[String]]
    let font: NSFont
    let mathSize: CGFloat
    let mathColor: NSColor
    private var cached: (width: CGFloat, layout: Layout)?

    /// The equation image a cell's attachment stands for (the attachment itself is blank, so only
    /// LCP draws the equation, the right way up).
    static let mathImage = NSAttributedString.Key("LCPNoteMathImage")

    init(rows: [[String]], font: NSFont, mathSize: CGFloat, mathColor: NSColor = .textColor) {
        self.mathColor = mathColor
        let columns = rows.map(\.count).max() ?? 0
        self.rows = rows.map { $0 + Array(repeating: "", count: max(0, columns - $0.count)) }
        self.font = font
        self.mathSize = mathSize
    }

    /// A cell's text as it reads: inline styles applied and their markers removed, links shown as
    /// their labels, equations as images.
    static func cellString(_ text: String, font: NSFont, header: Bool, mathSize: CGFloat, mathColor: NSColor = .textColor) -> NSAttributedString {
        let base = header ? NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) : font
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
        let cells = rows.enumerated().map { index, row in
            row.map { Self.cellString($0, font: font, header: index == 0, mathSize: mathSize, mathColor: mathColor) }
        }
        let count = rows.first?.count ?? 0
        var natural = [CGFloat](repeating: 0, count: count)
        for row in cells {
            for (column, cell) in row.enumerated() {
                natural[column] = max(natural[column], ceil(cell.boundingRect(with: CGSize(width: 10_000, height: 10_000), options: [.usesLineFragmentOrigin]).width) + Self.padX * 2)
            }
        }
        var columns = natural
        let total = natural.reduce(0, +)
        if total > width, total > 0 { columns = natural.map { max(40, floor($0 * width / total)) } }
        let heights = cells.map { row in
            row.enumerated().map { column, cell in
                ceil(cell.boundingRect(with: CGSize(width: max(10, columns[column] - Self.padX * 2), height: 10_000), options: [.usesLineFragmentOrigin]).height)
            }.max().map { $0 + Self.padY * 2 } ?? 0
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

    /// Draws the grid with its top-left corner at `point` (flipped coordinates).
    func draw(at point: NSPoint, width: CGFloat) {
        let layout = layout(width: width)
        let frame = NSRect(origin: point, size: layout.size)
        if let header = layout.rows.first {
            NSColor.textColor.withAlphaComponent(0.05).setFill()
            NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: header).fill()
        }
        var y = frame.minY
        for (rowIndex, row) in layout.cells.enumerated() {
            var x = frame.minX
            for (column, cell) in row.enumerated() {
                let box = NSRect(x: x + Self.padX, y: y + Self.padY, width: layout.columns[column] - Self.padX * 2, height: layout.rows[rowIndex] - Self.padY * 2)
                Self.drawCell(cell, in: box)
                x += layout.columns[column]
            }
            y += layout.rows[rowIndex]
        }
        // Light grid lines.
        NSColor.separatorColor.setStroke()
        let grid = NSBezierPath()
        grid.lineWidth = 0.75
        var lineY = frame.minY
        for height in [0] + layout.rows {
            lineY += height
            grid.move(to: NSPoint(x: frame.minX, y: lineY)); grid.line(to: NSPoint(x: frame.maxX, y: lineY))
        }
        grid.move(to: NSPoint(x: frame.minX, y: frame.minY)); grid.line(to: NSPoint(x: frame.maxX, y: frame.minY))
        var lineX = frame.minX
        for columnWidth in [0] + layout.columns {
            lineX += columnWidth
            grid.move(to: NSPoint(x: lineX, y: frame.minY)); grid.line(to: NSPoint(x: lineX, y: frame.maxY))
        }
        grid.stroke()
    }
}
