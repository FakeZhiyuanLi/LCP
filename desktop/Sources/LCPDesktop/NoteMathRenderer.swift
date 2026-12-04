import AppKit
import SwiftMath

/// Build 128: TeX math typeset natively with SwiftMath (offline, its bundled Latin Modern Math
/// font). Renders are cached by source, size, mode and colour, so long notes stay responsive.
@MainActor
final class NoteMathRenderer {
    static let shared = NoteMathRenderer()

    struct Rendering {
        /// Nil when the source doesn't parse; `error` says why.
        let image: NSImage?
        let error: String?
        /// Typeset metrics: the baseline is `ascent` from the image's top.
        let ascent: CGFloat
        let descent: CGFloat
        let width: CGFloat
        var size: CGSize { CGSize(width: width, height: ascent + descent) }
    }

    private struct Key: Hashable {
        let latex: String
        let display: Bool
        let fontSize: CGFloat
        let color: String
    }

    private var cache: [Key: Rendering] = [:]
    private var order: [Key] = []
    private let limit = 600
    /// Renders actually typeset (tests check the cache).
    private(set) var typesetCount = 0

    func render(_ latex: String, display: Bool, fontSize: CGFloat, color: NSColor) -> Rendering {
        let key = Key(latex: latex, display: display, fontSize: fontSize, color: Self.colorKey(color))
        if let cached = cache[key] { return cached }
        let rendering = typeset(latex, display: display, fontSize: fontSize, color: color)
        cache[key] = rendering
        order.append(key)
        if order.count > limit { cache[order.removeFirst()] = nil }
        return rendering
    }

    func clear() { cache = [:]; order = [] }

    static func colorKey(_ color: NSColor) -> String {
        guard let rgb = color.usingColorSpace(.sRGB) else { return color.description }
        return String(format: "%.3f,%.3f,%.3f,%.3f", rgb.redComponent, rgb.greenComponent, rgb.blueComponent, rgb.alphaComponent)
    }

    private func typeset(_ latex: String, display: Bool, fontSize: CGFloat, color: NSColor) -> Rendering {
        typesetCount += 1
        let source = Self.normalized(latex)
        let fixed = color.usingColorSpace(.sRGB) ?? color
        // MTMathUILabel is SwiftMath's public way to parse and typeset; LCP draws its display list.
        let label = MTMathUILabel(frame: .zero)
        label.displayErrorInline = false
        label.fontSize = fontSize
        label.textColor = fixed
        label.labelMode = display ? .display : .text
        label.textAlignment = .left
        label.latex = source
        if let error = label.error {
            return Rendering(image: nil, error: Self.describe(error), ascent: 0, descent: 0, width: 0)
        }
        // With the frame exactly the typeset size, SwiftMath puts the baseline at `descent` from the
        // bottom and the left edge at 0 (it lifts lines shorter than half the font size, hence the max).
        let fitting = label.fittingSize
        label.frame = CGRect(x: 0, y: 0, width: fitting.width, height: max(fitting.height, fontSize / 2))
        label.layout()
        guard let line = label.displayList else {
            return Rendering(image: nil, error: Self.describe(nil), ascent: 0, descent: 0, width: 0)
        }
        let ascent = ceil(line.ascent + 1), descent = ceil(line.descent + 1), width = ceil(line.width + 2)
        let image = NSImage(size: CGSize(width: width, height: ascent + descent), flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            context.translateBy(x: 1, y: 1)   // the padding around the typeset line
            // A text view's drawing leaves a flipped text matrix behind; glyphs need the identity.
            context.textMatrix = .identity
            line.draw(context)
            context.restoreGState()
            return true
        }
        image.accessibilityDescription = NoteMathAccessibility.label(latex)
        return Rendering(image: image, error: nil, ascent: ascent, descent: descent, width: width)
    }

    /// Small, safe rewrites for TeX that SwiftMath spells differently. The note keeps the original.
    static func normalized(_ latex: String) -> String {
        var source = latex.trimmingCharacters(in: .whitespacesAndNewlines)
        // `\dfrac` and `\tfrac` typeset as `\frac`; `\operatorname{x}` as `\mathrm{x}`.
        for (from, to) in [("\\dfrac", "\\frac"), ("\\tfrac", "\\frac"), ("\\operatorname", "\\mathrm")] {
            source = source.replacingOccurrences(of: from, with: to)
        }
        return source
    }

    static func describe(_ error: NSError?) -> String {
        guard let error else { return "This equation couldn't be typeset." }
        let text = error.localizedDescription
        return text.isEmpty ? "This equation couldn't be typeset." : text
    }
}

/// What VoiceOver says for an equation: its TeX source, so it can be read back exactly.
enum NoteMathAccessibility {
    static func label(_ latex: String) -> String {
        "Equation: " + latex.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
