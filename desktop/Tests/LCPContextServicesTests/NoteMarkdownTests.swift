import Foundation
import XCTest
import LCPContextCore
@testable import LCPContextServices

/// Build 128: the note format. Fictional note text only.
final class NoteMarkdownTests: XCTestCase {
    private func latex(_ text: String) -> [String] { NoteMath.spans(in: text).map(\.latex) }
    private func displays(_ text: String) -> [Bool] { NoteMath.spans(in: text).map(\.display) }

    // MARK: Math delimiters

    func testDollarDelimiters() {
        XCTAssertEqual(latex("The root is $x = \\frac{-b}{2a}$ here."), ["x = \\frac{-b}{2a}"])
        XCTAssertEqual(displays("Inline $a$ and display $$\\int_0^1 x\\,dx$$."), [false, true])
        XCTAssertEqual(latex("$$\n\\sum_{k=1}^n k\n$$"), ["\n\\sum_{k=1}^n k\n"])
        XCTAssertEqual(latex("Two: $a$, $b$."), ["a", "b"])
    }

    func testBackslashDelimitersFromAIProviders() {
        XCTAssertEqual(latex("Inline \\(e^{i\\pi}+1=0\\) form."), ["e^{i\\pi}+1=0"])
        XCTAssertEqual(NoteMath.spans(in: "Display \\[\\lim_{n\\to\\infty} a_n\\] form.").map(\.delimiter), [.bracket])
        XCTAssertEqual(displays("\\(a\\) and \\[b\\]"), [false, true])
    }

    func testCurrencyAndEscapesStayText() {
        XCTAssertEqual(latex("It costs $5 and $10 at the fictional shop."), [])
        XCTAssertEqual(latex("Between $5 and $ 10"), [])
        XCTAssertEqual(latex("Escaped \\$x\\$ stays text"), [])
        XCTAssertEqual(latex("A $ alone"), [])
        XCTAssertEqual(latex("$x$1 is not math (a digit follows)"), [])
        XCTAssertEqual(latex("Price $20, but $y$ is math"), ["20, but $y"], "pandoc's rule: the first valid closing $ wins")
        XCTAssertEqual(latex("Only $y$ is math: costs $3."), ["y"])
    }

    func testNoMathInCodeOrAcrossBlankLines() {
        XCTAssertEqual(latex("Code `$x$` stays code, $y$ doesn't."), ["y"])
        XCTAssertEqual(latex("```\n$$a$$\n```\n$b$"), ["b"])
        XCTAssertEqual(latex("$a\n\nb$"), [])
        XCTAssertEqual(latex("$$a\n\nb$$"), [])
        XCTAssertEqual(latex("$a\nb$"), ["a\nb"], "A single line break inside a paragraph is fine")
    }

    func testOnlyClosedSpansWhileStreaming() {
        XCTAssertEqual(latex("Partial $x^2 + "), [])
        XCTAssertEqual(latex("Partial $$\\int_0"), [])
        XCTAssertEqual(latex("Done $x^2$ then \\(y"), ["x^2"])
    }

    // MARK: Blocks

    static let sample = """
    # Fictional Kinematics
    Some text with **bold**, *italic*, `code` and $v = at$.

    ## Tasks
    - [ ] Read the fictional handout
    - [x] Solve problem 3
    1. First
       2. Nested
    - Bullet
      - Child

    > [!NOTE] Remember
    > Units matter.

    > [!TOGGLE]- Worked example
    > $$x = \\frac{-b \\pm \\sqrt{b^2-4ac}}{2a}$$
    > Done.

    > A plain quote

    | Quantity | Unit |
    | --- | --- |
    | Speed | m/s |

    ```swift
    let x = 1 // $not math$
    ```

    ---

    $$
    \\begin{pmatrix} a & b \\\\ c & d \\end{pmatrix}
    $$
    Setext heading
    ---
    """

    func testLinesAreClassified() {
        let lines = NoteBlocks.lines(in: Self.sample)
        let kinds = lines.map(\.kind)
        XCTAssertEqual(kinds[0], .heading(level: 1))
        XCTAssertEqual(kinds[3], .heading(level: 2))
        XCTAssertEqual(kinds[4], .task(checked: false))
        XCTAssertEqual(kinds[5], .task(checked: true))
        XCTAssertEqual(kinds[6], .ordered(number: 1))
        XCTAssertEqual(kinds[7], .ordered(number: 2))
        XCTAssertEqual(lines[7].indent, 3)
        XCTAssertEqual(kinds[8], .bullet)
        XCTAssertEqual(kinds[11], .calloutHeader(.note))
        XCTAssertEqual(lines[11].title, "Remember")
        XCTAssertEqual(kinds[12], .calloutBody(.note))
        XCTAssertEqual(kinds[14], .calloutHeader(.toggle))
        XCTAssertEqual(lines[14].title, "Worked example")
        XCTAssertEqual(kinds[15], .calloutBody(.toggle))
        XCTAssertEqual(lines[16].blockStart, 14)
        XCTAssertEqual(kinds[18], .quote)
        XCTAssertEqual(kinds[20], .tableRow(delimiter: false))
        XCTAssertEqual(kinds[21], .tableRow(delimiter: true))
        XCTAssertEqual(kinds[24], .fence)
        XCTAssertEqual(kinds[25], .code)
        XCTAssertEqual(kinds[28], .divider)
        XCTAssertEqual(kinds[30], .mathFence)
        XCTAssertEqual(kinds[31], .math)
        XCTAssertEqual(kinds[32], .mathFence)
        XCTAssertEqual(kinds[33], .heading(level: 2))
        XCTAssertEqual(kinds[34], .setextUnderline)
        let ns = Self.sample as NSString
        XCTAssertEqual(ns.substring(with: lines[4].checkboxRange!), "[ ]")
        XCTAssertEqual(ns.substring(with: lines[4].markerRange!), "- [ ] ")
        XCTAssertEqual(ns.substring(with: lines[0].markerRange!), "# ")
        XCTAssertEqual(NoteBlocks.tableCells("| Speed | m/s |"), ["Speed", "m/s"])
        XCTAssertEqual(latex(Self.sample).count, 3, "Inline v = at, the toggle's formula and the matrix; not the code comment")
    }

    func testEveryCalloutKindAndTheToggleMarker() {
        for kind in NoteCalloutKind.allCases {
            let lines = NoteBlocks.lines(in: "> [!\(kind.rawValue)] Title\n> Body")
            XCTAssertEqual(lines.map(\.kind), [.calloutHeader(kind), .calloutBody(kind)])
        }
        XCTAssertEqual(NoteBlocks.lines(in: "> [!toggle]- Summary").first?.kind, .calloutHeader(.toggle))
    }

    func testInlineSpansSkipCodeAndMath() {
        let text = "A **bold** and *it* with `**no**` and [a link](https://example.com) $a*b*c$"
        let math = NoteMath.spans(in: text).map(\.range)
        let spans = NoteInline.spans(in: text, range: NSRange(location: 0, length: (text as NSString).length), excluded: math)
        XCTAssertEqual(spans.map(\.kind), [.bold, .italic, .code, .link("https://example.com")])
    }

    // MARK: Citations

    private func citation(_ label: String, classID: UUID = UUID()) -> SourceCitation {
        SourceCitation(classID: classID, sourceKind: "material", sourceID: UUID(), revisionID: UUID(),
                       payloadSHA256: String(repeating: "a", count: 64), label: label)
    }

    func testCitationsAreTheMentionsInTheBody() {
        let a = citation("Fictional handout [p. 2]"), b = citation("Lecture 3")
        let body = "See \(NoteCitations.link(for: a)) and \(NoteCitations.link(for: b)), again \(NoteCitations.link(for: a))."
        XCTAssertEqual(NoteCitations.citations(in: body), [a, b])
        XCTAssertEqual(NoteCitations.mentions(in: body).first?.label, "Fictional handout [p. 2]")
        let removed = NoteCitations.replacingMentions(in: body) { $0.citation.id == b.id ? "" : NoteCitations.link(for: $0.citation) }
        XCTAssertEqual(NoteCitations.citations(in: removed), [a])
        XCTAssertEqual(NoteCitations.citations(in: "`\(NoteCitations.link(for: a))` in code"), [])
        XCTAssertEqual(NoteCitations.citations(in: "[x](lcp://citation/not-valid)"), [])
        let printed = NoteCitations.replacingMentions(in: body) { $0.label }
        XCTAssertFalse(printed.contains("lcp://"))
    }
}

/// Build 130: inline forms for underline, highlight and colour, allow-listed exactly.
final class NoteInlineFormTests: XCTestCase {
    private func kinds(_ text: String) -> [NoteInlineSpan.Kind] {
        NoteInline.spans(in: text, range: NSRange(location: 0, length: (text as NSString).length)).map(\.kind)
    }

    func testUnderlineHighlightAndColours() {
        XCTAssertEqual(kinds("An <u>underlined</u> word"), [.underline])
        XCTAssertEqual(kinds("A ==highlighted== word"), [.highlight])
        XCTAssertEqual(kinds(#"Some <span data-color="red">red</span> text"#), [.color("red")])
        XCTAssertEqual(kinds(#"A <span data-bg="yellow">marked</span> phrase"#), [.background("yellow")])
        XCTAssertEqual(kinds(#"**bold <span data-color="blue">blue</span>**"#), [.bold, .color("blue")])
        let text = #"x <span data-color="green">ok</span>"#
        let span = NoteInline.spans(in: text, range: NSRange(location: 0, length: (text as NSString).length))[0]
        XCTAssertEqual((text as NSString).substring(with: span.contentRange), "ok")
        XCTAssertEqual(span.markers.map { (text as NSString).substring(with: $0) }, [#"<span data-color="green">"#, "</span>"])
    }

    func testOnlyTheAllowListedFormsAreRecognised() {
        XCTAssertEqual(kinds(#"<span data-color="chartreuse">x</span>"#), [], "Unknown colour")
        XCTAssertEqual(kinds(#"<span style="color:red">x</span>"#), [], "Arbitrary attributes stay text")
        XCTAssertEqual(kinds(#"<span data-color="red" onclick="x">x</span>"#), [])
        XCTAssertEqual(kinds("<U>x</U> <u class=\"a\">y</u>"), [])
        XCTAssertEqual(kinds("a == b and c == d"), [], "Spaced equals aren't a highlight")
        XCTAssertEqual(kinds("`<u>code</u>`"), [.code], "Nothing inside code")
        XCTAssertEqual(NoteColors.names, ["gray", "brown", "orange", "yellow", "green", "blue", "purple", "pink", "red"])
    }

    func testPlainTextDropsTheMarkupReadably() {
        XCTAssertEqual(NoteInline.plainText(#"<u>a</u> ==b== <span data-color="red">c</span> <span data-bg="blue">d</span>"#), "a b c d")
    }
}
