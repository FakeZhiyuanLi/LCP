import AppKit
import LCPContextServices

/// Build 129: equations are edited in a popover under them, like Notion — a syntax-highlighted
/// TeX field, a live preview, any error, and Done. The note keeps plain Markdown math.
enum NoteEquationEditing {
    /// What the popover edits: an existing span, or a new equation inserted at a range.
    enum Target: Equatable {
        case existing(NoteMath.Span)
        /// A new equation replacing `range` (an empty range inserts; a whole line becomes a block).
        case new(range: NSRange, display: Bool)

        var display: Bool {
            switch self { case .existing(let span): span.display; case .new(_, let display): display }
        }
    }

    /// The edit Done makes. Keeps the equation's own delimiters; an empty source removes an existing
    /// equation; nil when nothing changes (or a new equation is left empty).
    static func edit(in text: String, target: Target, latex: String) -> NoteEdit? {
        let source = latex.trimmingCharacters(in: .whitespacesAndNewlines)
        switch target {
        case .existing(let span):
            if source.isEmpty {
                return NoteEdit(range: span.range, replacement: "", selection: NSRange(location: span.range.location, length: 0))
            }
            guard source != span.latex.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
            let original = (text as NSString).substring(with: span.range)
            let replacement: String
            switch span.delimiter {
            case .dollar: replacement = "$" + source + "$"
            case .parenthesis: replacement = "\\(" + source + "\\)"
            case .bracket: replacement = "\\[" + source + "\\]"
            case .doubleDollar:
                // A block written over several lines stays that way.
                replacement = original.hasPrefix("$$\n") || original.hasPrefix("$$\r\n") ? "$$\n" + source + "\n$$" : "$$" + source + "$$"
            }
            return NoteEdit(range: span.range, replacement: replacement,
                            selection: NSRange(location: span.range.location + replacement.utf16.count, length: 0))
        case .new(let range, let display):
            guard !source.isEmpty else { return nil }
            let replacement = display ? "$$\n" + source + "\n$$" : "$" + source + "$"
            return NoteEdit(range: range, replacement: replacement, selection: NSRange(location: range.location + replacement.utf16.count, length: 0))
        }
    }

    /// The equation at a character, if any.
    static func span(at location: Int, in text: String) -> NoteMath.Span? {
        NoteMath.spans(in: text).first { NSLocationInRange(location, $0.range) }
    }

    // MARK: Moving across equations

    /// Arrow keys treat an equation as one unit: from just before it, Right selects it; from the
    /// selected equation, Right moves past it. Left mirrors this. Nil means the normal move.
    static func move(in text: String, selection: NSRange, forward: Bool) -> NSRange? {
        let spans = NoteMath.spans(in: text)
        if let selected = spans.first(where: { $0.range == selection }) {
            return NSRange(location: forward ? NSMaxRange(selected.range) : selected.range.location, length: 0)
        }
        guard selection.length == 0 else { return nil }
        if forward, let next = spans.first(where: { $0.range.location == selection.location }) { return next.range }
        if !forward, let previous = spans.first(where: { NSMaxRange($0.range) == selection.location }) { return previous.range }
        // A caret that ended up inside an equation (a click, a search) moves to its edge.
        if let inside = spans.first(where: { selection.location > $0.range.location && selection.location < NSMaxRange($0.range) }) {
            return NSRange(location: forward ? NSMaxRange(inside.range) : inside.range.location, length: 0)
        }
        return nil
    }

    // MARK: Highlighting

    enum Token: Equatable { case command, brace, script, comment, environment }

    /// Ranges to colour in the source field: commands, braces, ^ and _, \begin/\end names, comments.
    static func highlight(_ latex: String) -> [(NSRange, Token)] {
        let ns = latex as NSString
        var out: [(NSRange, Token)] = []
        let patterns: [(String, Token)] = [(#"\\(?:begin|end)\{[^}]*\}"#, .environment), (#"\\[a-zA-Z]+|\\."#, .command),
                                           (#"[{}\[\]]"#, .brace), (#"[\^_]"#, .script), (#"(?<!\\)%.*$"#, .comment)]
        var taken = IndexSet()
        for (pattern, token) in patterns {
            let regex = try! NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
            for match in regex.matches(in: latex, range: NSRange(location: 0, length: ns.length)) {
                let r = match.range
                guard !taken.intersects(integersIn: r.location..<NSMaxRange(r)) else { continue }
                taken.insert(integersIn: r.location..<NSMaxRange(r))
                out.append((r, token))
            }
        }
        return out.sorted { $0.0.location < $1.0.location }
    }
}

private extension NSColor {
    func resolved(in appearance: NSAppearance) -> NSColor {
        var out = self
        appearance.performAsCurrentDrawingAppearance { out = self.usingColorSpace(.sRGB) ?? self }
        return out
    }
}

/// The popover's source field: Return is Done, Shift-Return a new line, Esc cancels.
final class NoteEquationSourceView: NSTextView {
    var onDone: (() -> Void)?
    var onCancel: (() -> Void)?
    var onChange: ((String) -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 {
            if event.modifierFlags.contains(.shift) { insertText("\n", replacementRange: selectedRange()); return }
            onDone?(); return
        }
        if event.keyCode == 53 { onCancel?(); return }
        super.keyDown(with: event)
    }

    override func didChangeText() {
        super.didChangeText()
        highlight()
        onChange?(string)
    }

    func highlight() {
        guard let storage = textStorage else { return }
        let full = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        storage.setAttributes([.font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular), .foregroundColor: NSColor.textColor], range: full)
        for (range, token) in NoteEquationEditing.highlight(string) {
            let color: NSColor = switch token {
            case .command: .systemPurple
            case .environment: .systemTeal
            case .brace: .secondaryLabelColor
            case .script: .systemOrange
            case .comment: .tertiaryLabelColor
            }
            storage.addAttribute(.foregroundColor, value: color, range: range)
        }
        storage.endEditing()
    }
}

/// The popover's content: the source, a live preview, any error, and Done.
@MainActor
final class NoteEquationEditorController: NSViewController {
    let display: Bool
    private let source = NoteEquationSourceView()
    private let preview = NSImageView()
    private let message = NSTextField(wrappingLabelWithString: "")
    private var previewToken = 0
    var onDone: ((String) -> Void)?
    var onCancel: (() -> Void)?

    init(latex: String, display: Bool) {
        self.display = display
        super.init(nibName: nil, bundle: nil)
        source.string = latex
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var latex: String { source.string }

    override func loadView() {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        source.isRichText = false
        source.allowsUndo = true
        source.isAutomaticQuoteSubstitutionEnabled = false
        source.isAutomaticDashSubstitutionEnabled = false
        source.isAutomaticTextReplacementEnabled = false
        source.isAutomaticSpellingCorrectionEnabled = false
        source.isContinuousSpellCheckingEnabled = false
        source.textContainerInset = NSSize(width: 4, height: 5)
        source.isVerticallyResizable = true
        source.autoresizingMask = [.width]
        source.setAccessibilityLabel(display ? "Block equation source (TeX)" : "Inline equation source (TeX)")
        scroll.documentView = source
        source.onDone = { [weak self] in self?.done() }
        source.onCancel = { [weak self] in self?.onCancel?() }
        source.onChange = { [weak self] _ in self?.updatePreview() }
        preview.imageScaling = .scaleProportionallyDown
        preview.setAccessibilityLabel("Equation preview")
        message.font = .systemFont(ofSize: 11)
        message.textColor = .systemOrange
        message.maximumNumberOfLines = 3
        let hint = NSTextField(labelWithString: "Shift-Return for a new line")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .tertiaryLabelColor
        let done = NSButton(title: "Done ↩", target: self, action: #selector(doneClicked))
        done.bezelStyle = .push
        done.keyEquivalent = ""
        done.setAccessibilityLabel("Done")
        let row = NSStackView(views: [hint, NSView(), done])
        row.orientation = .horizontal
        let stack = NSStackView(views: [scroll, preview, message, row])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        NSLayoutConstraint.activate([scroll.widthAnchor.constraint(equalToConstant: 380), scroll.heightAnchor.constraint(equalToConstant: display ? 84 : 56),
                                     row.widthAnchor.constraint(equalTo: scroll.widthAnchor),
                                     preview.widthAnchor.constraint(lessThanOrEqualToConstant: 380),
                                     preview.heightAnchor.constraint(lessThanOrEqualToConstant: 160)])
        // Opaque, so the note doesn't show through behind the source and preview.
        stack.wantsLayer = true
        stack.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        view = stack
        source.highlight()
        updatePreview()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.layer?.backgroundColor = NSColor.windowBackgroundColor.resolved(in: view.effectiveAppearance).cgColor
        updatePreview()   // now in the popover's appearance, so the preview has the right text colour
        view.window?.makeFirstResponder(source)
        source.setSelectedRange(NSRange(location: (source.string as NSString).length, length: 0))
    }

    @objc private func doneClicked() { done() }
    private func done() { onDone?(source.string) }

    private func updatePreview() {
        let text = source.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { preview.image = nil; message.stringValue = display ? "Type a TeX equation, like \\int_0^1 x^2\\,dx" : "Type a TeX equation, like x^2"; message.textColor = .secondaryLabelColor; return }
        let rendering = NoteMathRenderer.shared.render(text, display: display, fontSize: display ? 20 : 18,
                                                       color: NoteStyler.resolvedTextColor(view.effectiveAppearance))
        preview.image = rendering.image
        preview.isHidden = rendering.image == nil
        message.textColor = .systemOrange
        message.stringValue = rendering.error.map { "Can't typeset: \($0)" } ?? ""
        message.isHidden = rendering.error == nil
    }
}
