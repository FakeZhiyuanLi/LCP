import AppKit
import XCTest
@testable import LCPDesktop

/// Builds 128–129: TeX typesets (MathJax since 129), errors are reported, renders are cached.
@MainActor
final class NoteMathRendererTests: XCTestCase {
    /// The 18 common cases from build 128.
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

    /// Build 129's MathJax benchmark: the 18 above plus the Notion test and harder cases.
    static let benchmark: [(String, String)] = coverage + [
        ("Notion test", #"\operatorname*{argmax}_{\theta} \; \underbrace{\prod_{i=1}^{n} p(x_i \mid \theta)}_{\text{likelihood}} \quad A = \begin{bmatrix} 1 & 0 \\ 0 & \lambda \end{bmatrix}, \; \mathcal{O}(n \log n), \; \binom{n}{k}, \; \boxed{E = mc^2}"#),
        ("align", #"\begin{align} a &= b + c \\ d &= e \end{align}"#),
        ("align*", #"\begin{align*} x &= 1 \\ y &= 2 \end{align*}"#),
        ("gather", #"\begin{gather} a + b = c \\ d = e \end{gather}"#),
        ("cases (piecewise)", #"f(x) = \begin{cases} 0 & x < 0 \\ 1 & x \geq 0 \end{cases}"#),
        ("array", #"\left[\begin{array}{cc|c} 1 & 2 & 3 \\ 4 & 5 & 6 \end{array}\right]"#),
        ("tag", #"E = mc^2 \tag{1}"#),
        ("xrightarrow", #"A \xrightarrow{f} B \xleftarrow[g]{} C"#),
        ("overset / underset", #"\overset{\text{def}}{=} \quad \underset{x \to 0}{\lim}"#),
        ("cancel", #"\frac{\cancel{x} y}{\cancel{x}} = y"#),
        ("color", #"\color{red}{a} + {\color{blue} b}"#),
        ("mathfrak", #"\mathfrak{g} = \mathfrak{sl}_2"#),
        ("mathscr", #"\mathscr{L}\{f\}"#),
        ("operatorname", #"\operatorname{tr}(A) = \operatorname{rank}(B)"#),
        ("dfrac", #"\dfrac{1}{1+\dfrac{1}{x}}"#),
        ("left/right", #"\left\langle \frac{a}{b} \middle| c \right\rangle"#),
        ("mhchem", #"\ce{2H2 + O2 -> 2H2O}"#),
        ("mhchem ions", #"\ce{SO4^2- + Ba^2+ -> BaSO4 v}"#),
        ("nabla, times", #"\nabla \times \vec{E} = -\frac{\partial \vec{B}}{\partial t}"#),
        ("set builder", #"\{ x \in \mathbb{Z} \mid x^2 < 10 \}"#),
        ("double integral", #"\iint_D f(x,y)\,dA"#),
        ("product, binom", #"\prod_{k=1}^{n} \binom{n}{k}"#),
    ]

    func testTheBenchmarkTypesetsAndReportsTimings() {
        let renderer = NoteMathRenderer()
        var failures: [String] = []
        let clock = ContinuousClock()
        var times: [Double] = []
        for (name, latex) in Self.benchmark {
            let start = clock.now
            let result = renderer.render(latex, display: true, fontSize: 16, color: .labelColor)
            let elapsed = clock.now - start
            times.append(Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1e3)
            if result.image == nil || result.width < 4 || result.ascent <= 0 { failures.append("\(name): \(result.error ?? "no image")") }
        }
        XCTAssertGreaterThanOrEqual(Self.benchmark.count, 40)
        XCTAssertEqual(failures, [], "Expressions that don't typeset")
        let warm = times.dropFirst().sorted()
        print(String(format: "MATHJAX benchmark: %d expressions, cold start %.0f ms, first %.1f ms, median %.1f ms, max %.1f ms",
                     Self.benchmark.count, MathJaxEngine.shared.coldStartMilliseconds ?? -1, times[0], warm[warm.count / 2], warm.last ?? 0))
    }

    func testANoteWith200EquationsOpensQuickly() {
        let renderer = NoteMathRenderer()
        _ = renderer.render("x", display: false, fontSize: 16, color: .labelColor)   // warm
        let clock = ContinuousClock()
        let start = clock.now
        for i in 0..<200 { _ = renderer.render("\\frac{a_{\(i)}}{b} + \\sqrt{x_\(i)}", display: i % 5 == 0, fontSize: 16, color: .labelColor) }
        let elapsed = clock.now - start
        let ms = Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1e3
        print(String(format: "MATHJAX 200 equations: %.0f ms (%.2f ms each)", ms, ms / 200))
        XCTAssertLessThan(ms, 3_000)
    }

    func testAParseErrorIsReported() {
        let renderer = NoteMathRenderer()
        let bad = renderer.render(#"\frac{1}{"#, display: false, fontSize: 14, color: .labelColor)
        XCTAssertNil(bad.image)
        XCTAssertNotNil(bad.error)
        XCTAssertFalse(bad.error!.isEmpty)
        let unknown = renderer.render(#"\notacommand{x}"#, display: false, fontSize: 14, color: .labelColor)
        XCTAssertNil(unknown.image)
        XCTAssertEqual(unknown.error?.contains("notacommand"), true, unknown.error ?? "")
    }

    /// Changed in 129: MathJax typesets a source once; another colour or size only redraws it.
    func testRendersAreCachedAndFollowTheColour() {
        let renderer = NoteMathRenderer()
        let black = renderer.render("x^2", display: false, fontSize: 14, color: .black)
        _ = renderer.render("x^2", display: false, fontSize: 14, color: .black)
        XCTAssertEqual(renderer.typesetCount, 1)
        let white = renderer.render("x^2", display: false, fontSize: 14, color: .white)
        XCTAssertEqual(renderer.typesetCount, 1, "Typeset once")
        XCTAssertFalse(black.image === white.image, "Drawn again in the other colour (dark mode, Increase Contrast)")
        _ = renderer.render("x^2", display: true, fontSize: 14, color: .black)
        XCTAssertEqual(renderer.typesetCount, 2, "Display style is its own typesetting")
    }

    func testTheEditorShowsAPlaceholderThenTheEquation() async {
        let renderer = NoteMathRenderer()
        let placeholder = renderer.renderWithoutWaiting(#"\sum_{k=1}^n k"#, display: true, fontSize: 16, color: .labelColor)
        XCTAssertTrue(placeholder.isPlaceholder)
        XCTAssertNil(placeholder.image)
        XCTAssertGreaterThan(placeholder.size.height, 10, "It keeps a size while it waits")
        let rendered = expectation(forNotification: NoteMathRenderer.didRender, object: nil)
        await fulfillment(of: [rendered], timeout: 5)
        let ready = renderer.renderWithoutWaiting(#"\sum_{k=1}^n k"#, display: true, fontSize: 16, color: .labelColor)
        XCTAssertFalse(ready.isPlaceholder)
        XCTAssertNotNil(ready.image)
        XCTAssertTrue(renderer.isIdle)
    }

    func testEquationsAreAnnouncedWithTheirSource() {
        XCTAssertEqual(NoteMathAccessibility.label(" x^2 "), "Equation: x^2")
        let image = NoteMathRenderer().render(#"\frac{a}{b}"#, display: false, fontSize: 14, color: .labelColor).image
        XCTAssertEqual(image?.accessibilityDescription, #"Equation: \frac{a}{b}"#)
    }
}
