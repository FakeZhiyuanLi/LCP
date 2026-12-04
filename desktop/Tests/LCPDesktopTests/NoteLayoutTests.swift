import AppKit
import PDFKit
import XCTest
import LCPContextServices
@testable import LCPDesktop

/// Build 128 review fixes: equation editing doesn't move what follows, the preview sits under the
/// source, inline math matches the body's x-height, display math has a 0.7 em gap, and tables
/// draw as grids in print. Fictional text only.
@MainActor
final class NoteLayoutTests: XCTestCase {
    private var windows: [NSWindow] = []
    override func tearDown() { windows.forEach { $0.close() }; windows = []; super.tearDown() }

    private func editor(_ text: String) -> NoteTextView {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        windows.append(window)
        let view = NoteTextView.make(readOnly: false)
        view.frame = window.contentView!.bounds
        window.contentView!.addSubview(view)
        view.load(text)
        window.makeFirstResponder(view)
        return view
    }

    /// The top of the line holding `marker`'s first character.
    private func top(of marker: String, in view: NoteTextView) -> CGFloat {
        let location = (view.string as NSString).range(of: marker).location
        let layout = view.noteLayout
        layout.ensureLayout(for: view.textContainer!)
        return layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: location), effectiveRange: nil).minY
    }

    func testEditingADisplayEquationDoesNotMoveWhatFollows() {
        let text = "Intro line.\n\n$$\\int_0^1 x^2\\,dx = \\frac{1}{3}$$\n\nAfter the equation."
        let view = editor(text)
        view.setSelectedRange(NSRange(location: 3, length: 0))
        view.restyle(force: true)
        let before = top(of: "After", in: view)
        let equation = (text as NSString).range(of: "\\int")
        view.setSelectedRange(NSRange(location: equation.location + 2, length: 0))
        view.restyle(force: true)
        let preview = try! XCTUnwrap(view.noteLayout.presentation.previews.first)
        let after = top(of: "After", in: view)
        XCTAssertEqual(after, before, accuracy: 1, "The following block stays put")
        // The preview sits under the source line and above the next block.
        let box = try! XCTUnwrap(view.noteLayout.previewRect(preview))
        let sourceLine = top(of: "$$\\int", in: view)
        XCTAssertGreaterThan(box.minY, sourceLine + 8)
        XCTAssertLessThanOrEqual(box.maxY, after + 1)
        XCTAssertGreaterThanOrEqual(box.height, preview.rendering.size.height)
    }

    func testEditingAnInlineEquationPreviewsItBelowTheLine() {
        let text = "Roots $x = \\frac{-b}{2a}$ here.\nNext line."
        let view = editor(text)
        view.setSelectedRange(NSRange(location: 9, length: 0))
        view.restyle(force: true)
        let preview = try! XCTUnwrap(view.noteLayout.presentation.previews.first)
        let box = try! XCTUnwrap(view.noteLayout.previewRect(preview))
        let next = top(of: "Next", in: view)
        XCTAssertLessThanOrEqual(box.maxY, next + 1, "In flow: the next line starts below the preview")
        XCTAssertGreaterThan(box.minY, top(of: "Roots", in: view) + 10)
    }

    func testInlineMathMatchesTheBodyXHeight() {
        let styler = NoteStyler(baseSize: 15)
        let size = NoteStyler.inlineMathFontSize(for: styler.bodyFont)
        XCTAssertEqual(size * NoteStyler.mathXHeight, styler.bodyFont.xHeight, accuracy: 0.3)
        XCTAssertGreaterThanOrEqual(size * 0.7, styler.bodyFont.pointSize * 0.8, "Fraction parts are at least 80% of body size")
        // A line with an inline fraction grows only a little.
        let fraction = NoteMathRenderer().render("\\frac{n}{m}", display: false, fontSize: size, color: .labelColor)
        let line = styler.bodyFont.ascender - styler.bodyFont.descender
        XCTAssertLessThan(fraction.size.height, line * 1.9)
        // The read renderer and print use the same size.
        XCTAssertEqual(NoteStyler.inlineMathFontSize(for: NoteStyler(baseSize: 13).bodyFont) / 13, size / 15, accuracy: 0.05)
    }

    func testDisplayMathHasTheSameGapAboveAndBelow() {
        let styler = NoteStyler(baseSize: 13, revealsCaretLine: false)
        XCTAssertEqual(styler.displayGap, (13 * 0.7).rounded())
        let view = NoteTextView.make(readOnly: true, baseSize: 13)
        view.textContainer?.size = NSSize(width: 500, height: CGFloat.greatestFiniteMagnitude)
        view.load("about\n\n$$E = \\frac{1}{1 - \\alpha}$$\n\nslots")
        let layout = view.noteLayout
        layout.ensureLayout(for: view.textContainer!)
        let ns = view.string as NSString
        let equationAt = ns.range(of: "$$").location
        guard let (image, _) = layout.rect(forDrawnCharacter: equationAt) else { return XCTFail("Not drawn") }
        let aboutBottom = layout.lineFragmentUsedRect(forGlyphAt: layout.glyphIndexForCharacter(at: 0), effectiveRange: nil).maxY
        let slotsTop = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: ns.range(of: "slots").location), effectiveRange: nil).minY
        XCTAssertEqual(image.minY - aboutBottom, styler.displayGap, accuracy: 2.5, "Gap above")
        XCTAssertEqual(slotsTop - image.maxY, styler.displayGap, accuracy: 2.5, "Gap below")
    }

    func testTablesPrintAsGrids() throws {
        let body = "| Structure | Lookup |\n| --- | --- |\n| Hash table | $O(1)$ expected |\n| **Tree** | $O(\\log n)$ |"
        let data = NotePDF.render(title: "Fictional table", subtitle: "Fictional", body: body)
        let text = try XCTUnwrap(PDFDocument(data: data)?.string)
        XCTAssertTrue(text.contains("Structure"))
        XCTAssertTrue(text.contains("Hash table"))
        XCTAssertTrue(text.contains("Tree"))
        XCTAssertFalse(text.contains("|"), "No pipes: a drawn grid")
        XCTAssertFalse(text.contains("**"))
        let table = NoteTable(rows: [["A", "B"], ["1", "$x^2$"]], font: .systemFont(ofSize: 13), mathSize: 16)
        let layout = table.layout(width: 400)
        XCTAssertEqual(layout.columns.count, 2)
        XCTAssertEqual(layout.rows.count, 2)
        XCTAssertTrue(layout.cells[0][0].attribute(.font, at: 0, effectiveRange: nil).map { NSFontManager.shared.traits(of: $0 as! NSFont).contains(.boldFontMask) } ?? false, "Header row in bold")
        XCTAssertTrue(layout.cells[1][1].containsAttachments, "Math in a cell is rendered")
    }

    func testMenusSitAboveTheEditor() {
        let view = editor("Some text\n")
        view.window?.orderBack(nil)
        view.setSelectedRange(NSRange(location: 10, length: 0))
        view.insertText("/", replacementRange: view.selectedRange())
        // A child window ordered above the editor's window: drawn over all editor content.
        let panel = try! XCTUnwrap(view.window?.childWindows?.first)
        XCTAssertTrue(panel.parent === view.window)
        XCTAssertTrue(panel.isVisible)
        XCTAssertGreaterThanOrEqual(panel.level.rawValue, view.window!.level.rawValue)
    }
}
