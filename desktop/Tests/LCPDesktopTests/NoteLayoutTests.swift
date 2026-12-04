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

    /// Changed in 129 (was "editing reveals the source in place"): the caret moving onto an
    /// equation selects it as a unit and nothing moves; editing happens in the popover.
    func testMovingOntoAnEquationSelectsItAndDoesNotChangeTheLayout() {
        let text = "Intro line.\n\n$$\\int_0^1 x^2\\,dx = \\frac{1}{3}$$\n\nAfter the equation."
        let view = editor(text)
        view.setSelectedRange(NSRange(location: 3, length: 0))
        view.restyle(force: true)
        let before = top(of: "After", in: view)
        let equation = (text as NSString).range(of: "$$\\int")
        view.setSelectedRange(NSRange(location: equation.location, length: 0))
        view.moveRight(nil)
        let span = try! XCTUnwrap(NoteMath.spans(in: text).first)
        XCTAssertEqual(view.selectedRange(), span.range, "Selected as one unit")
        view.restyle(force: true)
        XCTAssertEqual(view.noteLayout.presentation.selectedMath, span.range.location)
        XCTAssertEqual(top(of: "After", in: view), before, accuracy: 0.5, "Nothing moves")
        view.moveRight(nil)
        XCTAssertEqual(view.selectedRange(), NSRange(location: NSMaxRange(span.range), length: 0))
        view.moveLeft(nil)
        XCTAssertEqual(view.selectedRange(), span.range)
        view.moveLeft(nil)
        XCTAssertEqual(view.selectedRange(), NSRange(location: span.range.location, length: 0))
    }

    func testTheEquationPopoverEditsCancelsAndUndoes() throws {
        let text = "Roots $x = \\frac{-b}{2a}$ here."
        let view = editor(text)
        view.window?.orderBack(nil)
        let span = try XCTUnwrap(NoteMath.spans(in: text).first)
        view.setSelectedRange(span.range)
        view.insertNewline(nil)   // Return on a selected equation
        XCTAssertTrue(view.isEquationEditorShown)
        XCTAssertEqual(view.lastEquationTarget, .existing(span))
        let editor = try XCTUnwrap(view.equationEditor)
        _ = editor.view
        XCTAssertEqual(editor.latex, "x = \\frac{-b}{2a}")
        editor.onCancel?()
        XCTAssertEqual(view.string, text, "Esc changes nothing")
        view.openEquationEditor(.existing(span))
        view.equationEditor?.onDone?("x = \\frac{-b \\pm \\sqrt{D}}{2a}")
        XCTAssertEqual(view.string, "Roots $x = \\frac{-b \\pm \\sqrt{D}}{2a}$ here.")
        view.undoManager?.undo()
        XCTAssertEqual(view.string, text, "Undoable")
        // Done with an empty source removes the equation.
        view.openEquationEditor(.existing(span))
        view.equationEditor?.onDone?("  ")
        XCTAssertEqual(view.string, "Roots  here.")
    }

    func testNewEquationsOpenThePopoverEmpty() throws {
        let view = editor("Speed ")
        view.window?.orderBack(nil)
        view.setSelectedRange(NSRange(location: 6, length: 0))
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0, windowNumber: view.window!.windowNumber,
                                                   context: nil, characters: "E", charactersIgnoringModifiers: "e", isARepeat: false, keyCode: 14))
        XCTAssertTrue(view.performKeyEquivalent(with: event), "⌘⇧E")
        XCTAssertEqual(view.lastEquationTarget, .new(range: NSRange(location: 6, length: 0), display: false))
        XCTAssertEqual(view.equationEditor?.latex, "")
        view.equationEditor?.onDone?("v = at")
        XCTAssertEqual(view.string, "Speed $v = at$")
        // "$$" + Return opens it for a display equation in place of the "$$" line.
        let block = editor("Intro\n$$")
        block.window?.orderBack(nil)
        block.setSelectedRange(NSRange(location: 8, length: 0))
        block.insertNewline(nil)
        XCTAssertEqual(block.lastEquationTarget, .new(range: NSRange(location: 6, length: 2), display: true))
        block.equationEditor?.onDone?("\\int_0^1 x\\,dx")
        XCTAssertEqual(block.string, "Intro\n$$\n\\int_0^1 x\\,dx\n$$")
    }

    func testEquationEditingHelpers() {
        let text = "a \\(x\\) b $$\ny\n$$"
        let spans = NoteMath.spans(in: text)
        XCTAssertEqual(NoteEquationEditing.edit(in: text, target: .existing(spans[0]), latex: "x^2")?.replacement, "\\(x^2\\)", "Keeps \\( \\)")
        XCTAssertEqual(NoteEquationEditing.edit(in: text, target: .existing(spans[1]), latex: "z")?.replacement, "$$\nz\n$$", "A multi-line block stays multi-line")
        XCTAssertNil(NoteEquationEditing.edit(in: text, target: .existing(spans[0]), latex: " x "), "Unchanged")
        XCTAssertNil(NoteEquationEditing.edit(in: text, target: .new(range: NSRange(location: 0, length: 0), display: false), latex: ""))
        let tokens = NoteEquationEditing.highlight("\\frac{a}{b}^2 % note").map(\.1)
        XCTAssertEqual(tokens.first, .command)
        XCTAssertTrue(tokens.contains(.brace) && tokens.contains(.script) && tokens.contains(.comment))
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
        XCTAssertEqual(layout.cells[0][0].attribute(.font, at: 0, effectiveRange: nil) as? NSFont, NoteTable.headerFont(.systemFont(ofSize: 13)), "Header row in semibold (build 130; was bold)")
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
