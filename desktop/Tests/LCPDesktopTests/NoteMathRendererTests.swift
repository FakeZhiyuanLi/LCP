import AppKit
import XCTest
@testable import LCPDesktop

/// Build 128: SwiftMath typesets the common cases; errors are reported; renders are cached.
@MainActor
final class NoteMathRendererTests: XCTestCase {
    /// The common cases from the build 128 brief, by group.
    static let coverage: [(String, String)] = [
        ("fraction", #"\frac{-b \pm \sqrt{b^2-4ac}}{2a}"#),
        ("root", #"\sqrt[3]{x}"#),
        ("sub- and superscripts", #"x_i^2 + a_{n+1}"#),
        ("Greek", #"\alpha + \beta = \Gamma \cdot \omega"#),
        ("sum", #"\sum_{k=1}^{n} k^2"#),
        ("integral", #"\int_0^\infty e^{-x}\,dx"#),
        ("limit", #"\lim_{n \to \infty} \left(1 + \frac{1}{n}\right)^n"#),
        ("pmatrix", #"\begin{pmatrix} a & b \\ c & d \end{pmatrix}"#),
        ("bmatrix", #"\begin{bmatrix} 1 & 0 \\ 0 & 1 \end{bmatrix}"#),
        ("aligned", #"\begin{aligned} f(x) &= (x+1)^2 \\ &= x^2 + 2x + 1 \end{aligned}"#),
        ("cases", #"|x| = \begin{cases} x & x \ge 0 \\ -x & x < 0 \end{cases}"#),
        ("text", #"v = 3\text{ m/s}"#),
        ("mathbb", #"\mathbb{R}^n"#),
        ("vec", #"\vec{F} = m\vec{a}"#),
        ("hat", #"\hat{x}"#),
        ("overline", #"\overline{z}"#),
        ("partial", #"\frac{\partial f}{\partial x}"#),
        ("infinity", #"\infty"#),
    ]

    func testTheCommonCasesRender() {
        let renderer = NoteMathRenderer()
        var failures: [String] = []
        for (name, latex) in Self.coverage {
            let result = renderer.render(latex, display: true, fontSize: 16, color: .labelColor)
            if result.image == nil || result.width < 4 || result.ascent <= 0 { failures.append("\(name): \(result.error ?? "no image")") }
        }
        XCTAssertEqual(failures, [], "Cases that don't render")
    }

    func testAParseErrorIsReported() {
        let renderer = NoteMathRenderer()
        let bad = renderer.render(#"\frac{1}{"#, display: false, fontSize: 14, color: .labelColor)
        XCTAssertNil(bad.image)
        XCTAssertNotNil(bad.error)
        XCTAssertFalse(bad.error!.isEmpty)
        let unknown = renderer.render(#"\notacommand{x}"#, display: false, fontSize: 14, color: .labelColor)
        XCTAssertNil(unknown.image)
        XCTAssertNotNil(unknown.error)
    }

    func testRendersAreCachedAndFollowTheColour() {
        let renderer = NoteMathRenderer()
        _ = renderer.render("x^2", display: false, fontSize: 14, color: .black)
        _ = renderer.render("x^2", display: false, fontSize: 14, color: .black)
        XCTAssertEqual(renderer.typesetCount, 1)
        _ = renderer.render("x^2", display: false, fontSize: 14, color: .white)
        XCTAssertEqual(renderer.typesetCount, 2, "Another colour (dark mode, Increase Contrast) typesets again")
    }

    func testEquationsAreAnnouncedWithTheirSource() {
        XCTAssertEqual(NoteMathAccessibility.label(" x^2 "), "Equation: x^2")
        let image = NoteMathRenderer().render(#"\frac{a}{b}"#, display: false, fontSize: 14, color: .labelColor).image
        XCTAssertEqual(image?.accessibilityDescription, #"Equation: \frac{a}{b}"#)
    }
}
