import AppKit
import JavaScriptCore

/// Build 129: TeX typeset by MathJax 3.2.2 (bundled, Apache-2.0) in JavaScriptCore — no web view,
/// no network. MathJax produces SVG, which AppKit draws natively (NSImage reads SVG). One context,
/// created lazily on its own queue, so the main thread never runs MathJax.
final class MathJaxEngine: @unchecked Sendable {
    static let shared = MathJaxEngine()

    struct Result: Sendable, Equatable {
        /// A standalone SVG in MathJax units (1000 per em), or nil with an error message.
        let svg: String?
        let error: String?
        /// The SVG's viewBox: x, y (minus the ascent), width, height, in units of 1/1000 em.
        let viewBox: [Double]
    }

    private let queue = DispatchQueue(label: "org.lcp.Desktop.mathjax", qos: .userInitiated)
    private var context: JSContext?
    private var typesetFunction: JSValue?
    private var loadFailure: String?
    /// How long loading the bundled MathJax took (the cold start), once it has happened.
    private(set) var coldStartMilliseconds: Double?
    private(set) var version: String?

    static func scriptURL() -> URL? {
        if let url = Bundle.main.url(forResource: "mathjax-lcp", withExtension: "js") { return url }
        if let url = Bundle.main.url(forResource: "mathjax-lcp", withExtension: "js", subdirectory: "MathJax") { return url }
        #if SWIFT_PACKAGE
        return Bundle.module.url(forResource: "mathjax-lcp", withExtension: "js", subdirectory: "MathJax")
        #else
        return nil
        #endif
    }

    /// Typesets now (on the engine's queue), waiting for the result. For print, read views and tests.
    func typesetSync(_ tex: String, display: Bool) -> Result {
        queue.sync { run(tex, display: display) }
    }

    /// Typesets on the engine's queue and calls back on the main queue.
    func typeset(_ tex: String, display: Bool, completion: @escaping @Sendable (Result) -> Void) {
        queue.async { [self] in
            let result = run(tex, display: display)
            DispatchQueue.main.async { completion(result) }
        }
    }

    private func load() {
        guard context == nil, loadFailure == nil else { return }
        let start = CFAbsoluteTimeGetCurrent()
        guard let url = Self.scriptURL(), let script = try? String(contentsOf: url, encoding: .utf8), let context = JSContext() else {
            loadFailure = "The math engine isn't available."
            return
        }
        context.name = "LCP MathJax"
        context.evaluateScript(script)
        guard let function = context.objectForKeyedSubscript("lcpTypeset"), !function.isUndefined else {
            loadFailure = "The math engine couldn't start."
            return
        }
        self.context = context
        typesetFunction = function
        version = context.objectForKeyedSubscript("lcpMathJaxVersion")?.toString()
        coldStartMilliseconds = (CFAbsoluteTimeGetCurrent() - start) * 1000
    }

    private func run(_ tex: String, display: Bool) -> Result {
        load()
        guard let typesetFunction else { return Result(svg: nil, error: loadFailure, viewBox: []) }
        guard tex.utf8.count <= 20_000 else { return Result(svg: nil, error: "This equation is too long to typeset.", viewBox: []) }
        let output = typesetFunction.call(withArguments: [tex, display])?.toString() ?? ""
        guard let data = output.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return Result(svg: nil, error: "This equation couldn't be typeset.", viewBox: [])
        }
        if let error = json["error"] { return Result(svg: nil, error: error.isEmpty ? "This equation couldn't be typeset." : error, viewBox: []) }
        guard let svg = json["svg"], let box = Self.viewBox(svg), box.count == 4 else {
            return Result(svg: nil, error: "This equation couldn't be typeset.", viewBox: [])
        }
        return Result(svg: svg, error: nil, viewBox: box)
    }

    static func viewBox(_ svg: String) -> [Double]? {
        guard let range = svg.range(of: #"viewBox="[-0-9.e ]+""#, options: .regularExpression) else { return nil }
        return svg[range].dropFirst(9).dropLast().split(separator: " ").compactMap { Double($0) }
    }
}

/// Equation images for the note editor, read views and print: MathJax results drawn as SVG at a
/// size and colour, cached. The editor asks without waiting (a placeholder of about the right size
/// shows until the engine answers); print and read views wait.
@MainActor
final class NoteMathRenderer {
    static let shared = NoteMathRenderer()

    struct Rendering {
        /// Nil when the source doesn't typeset (`error` says why) or while it's a placeholder.
        let image: NSImage?
        let error: String?
        /// The baseline is `ascent` from the image's top.
        let ascent: CGFloat
        let descent: CGFloat
        let width: CGFloat
        /// Not typeset yet: the editor shows a light placeholder of this size.
        var isPlaceholder = false
        var size: CGSize { CGSize(width: width, height: ascent + descent) }
    }

    private struct Key: Hashable { let latex: String; let display: Bool; let fontSize: CGFloat; let color: String }
    private struct Source: Hashable { let latex: String; let display: Bool }

    private var images: [Key: Rendering] = [:]
    private var imageOrder: [Key] = []
    private var results: [Source: MathJaxEngine.Result] = [:]
    private var pending: Set<Source> = []
    private let limit = 1200
    private let engine: MathJaxEngine
    /// MathJax runs (tests check the cache).
    private(set) var typesetCount = 0

    init(engine: MathJaxEngine = .shared) { self.engine = engine }

    static let didRender = Notification.Name("LCPNoteMathDidRender")

    /// The rendering now, typesetting first if needed (waits on the engine).
    func render(_ latex: String, display: Bool, fontSize: CGFloat, color: NSColor) -> Rendering {
        let source = Source(latex: Self.trimmed(latex), display: display)
        if results[source] == nil {
            typesetCount += 1
            results[source] = engine.typesetSync(source.latex, display: display)
        }
        return image(for: source, fontSize: fontSize, color: color)
    }

    /// The rendering if it's ready; otherwise a placeholder, and the engine is asked in the
    /// background. `didRender` is posted when results arrive.
    func renderWithoutWaiting(_ latex: String, display: Bool, fontSize: CGFloat, color: NSColor) -> Rendering {
        let source = Source(latex: Self.trimmed(latex), display: display)
        if results[source] != nil { return image(for: source, fontSize: fontSize, color: color) }
        if !pending.contains(source) {
            pending.insert(source)
            typesetCount += 1
            engine.typeset(source.latex, display: display) { [weak self] result in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.pending.remove(source)
                    self.results[source] = result
                    self.scheduleNotification()
                }
            }
        }
        return Self.placeholder(latex: source.latex, display: display, fontSize: fontSize)
    }

    /// Whether every equation asked for so far has its result (tests and print wait for this).
    var isIdle: Bool { pending.isEmpty }

    private var notificationScheduled = false
    private func scheduleNotification() {
        guard !notificationScheduled else { return }
        notificationScheduled = true
        // One restyle for a batch of results.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.notificationScheduled = false
                NotificationCenter.default.post(name: Self.didRender, object: nil)
            }
        }
    }

    func clear() { images = [:]; imageOrder = []; results = [:] }

    static func trimmed(_ latex: String) -> String { forTypesetting(latex.trimmingCharacters(in: .whitespacesAndNewlines)) }

    /// MathJax lays a `\tag` out across the container's full width, which can't be drawn at a fixed
    /// size, so the tag follows the equation instead: `\tag{1}` → `\qquad (1)`. The note keeps its source.
    static func forTypesetting(_ latex: String) -> String {
        guard latex.contains("\\tag") else { return latex }
        var out = latex.replacingOccurrences(of: #"\\tag\*\{([^{}]*)\}"#, with: #"\\qquad \\text{$1}"#, options: .regularExpression)
        out = out.replacingOccurrences(of: #"\\tag\{([^{}]*)\}"#, with: #"\\qquad (\\text{$1})"#, options: .regularExpression)
        return out
    }

    static func colorKey(_ color: NSColor) -> String {
        guard let rgb = color.usingColorSpace(.sRGB) else { return color.description }
        return String(format: "%02X%02X%02X", Int((rgb.redComponent * 255).rounded()), Int((rgb.greenComponent * 255).rounded()),
                      Int((rgb.blueComponent * 255).rounded()))
    }

    private func image(for source: Source, fontSize: CGFloat, color: NSColor) -> Rendering {
        let key = Key(latex: source.latex, display: source.display, fontSize: fontSize, color: Self.colorKey(color))
        if let cached = images[key] { return cached }
        let rendering = Self.rendering(results[source]!, latex: source.latex, fontSize: fontSize, color: key.color)
        images[key] = rendering
        imageOrder.append(key)
        if imageOrder.count > limit { images[imageOrder.removeFirst()] = nil }
        return rendering
    }

    /// MathJax's SVG at a size (1000 units per em) and colour, as an image with typeset metrics.
    static func rendering(_ result: MathJaxEngine.Result, latex: String, fontSize: CGFloat, color: String) -> Rendering {
        guard var svg = result.svg, result.viewBox.count == 4 else {
            return Rendering(image: nil, error: result.error ?? "This equation couldn't be typeset.", ascent: 0, descent: 0, width: 0)
        }
        let scale = fontSize / 1000
        let box = result.viewBox
        let width = CGFloat(box[2]) * scale, height = CGFloat(box[3]) * scale
        let ascent = CGFloat(-box[1]) * scale
        // Size only the root <svg> in points (MathJax gives ex, or 100% for a tagged equation).
        if let tagEnd = svg.range(of: ">") {
            var root = String(svg[svg.startIndex..<tagEnd.lowerBound])
            root = root.replacingOccurrences(of: #" width="[^"]*""#, with: String(format: " width=\"%.3fpt\"", width), options: .regularExpression)
            root = root.replacingOccurrences(of: #" height="[^"]*""#, with: String(format: " height=\"%.3fpt\"", height), options: .regularExpression)
            root = root.replacingOccurrences(of: #" style="[^"]*""#, with: "", options: .regularExpression)
            svg = root + svg[tagEnd.lowerBound...]
        }
        svg = svg.replacingOccurrences(of: "currentColor", with: "#" + color)
        guard let image = NSImage(data: Data(svg.utf8)) else {
            return Rendering(image: nil, error: "This equation couldn't be drawn.", ascent: 0, descent: 0, width: 0)
        }
        image.size = NSSize(width: width, height: height)
        image.accessibilityDescription = NoteMathAccessibility.label(latex)
        return Rendering(image: image, error: nil, ascent: ascent, descent: height - ascent, width: width)
    }

    /// About the typeset size, so the line keeps its height while the engine works.
    static func placeholder(latex: String, display: Bool, fontSize: CGFloat) -> Rendering {
        let visible = latex.replacingOccurrences(of: #"\\[a-zA-Z]+|[{}^_\s]"#, with: "", options: .regularExpression)
        let width = min(fontSize * 30, max(fontSize, CGFloat(visible.count) * fontSize * 0.55))
        let fraction = latex.contains("\\frac") || latex.contains("\\begin") || latex.contains("\\sum") || latex.contains("\\int")
        let ascent = fontSize * (display && fraction ? 1.4 : 0.8), descent = fontSize * (display && fraction ? 0.9 : 0.3)
        return Rendering(image: nil, error: nil, ascent: ascent, descent: descent, width: width, isPlaceholder: true)
    }
}

/// What VoiceOver says for an equation: its TeX source, so it can be read back exactly.
enum NoteMathAccessibility {
    static func label(_ latex: String) -> String {
        "Equation: " + latex.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
