import AppKit
import SwiftUI
import LCPContextCore
import LCPContextServices

/// A source the @ picker offers: an exact citation pinned to its current revision.
struct NoteSourceItem: Identifiable, Equatable {
    let id: String
    let title: String
    let subtitle: String
    let symbol: String
    let citation: SourceCitation
    var accessibilityLabel: String { subtitle.isEmpty ? title : "\(title), \(subtitle)" }
}

// MARK: The text view

final class NoteTextView: NSTextView {
    let noteLayout: NoteLayoutManager
    var styler = NoteStyler()
    /// Toggle header lines folded in this view (fold state is never written into the note).
    var folded: Set<String> = []
    var onEdit: ((String) -> Void)?
    var onSave: (() -> Void)?
    var onOpenCitation: ((SourceCitation) -> Void)?
    var onNotice: ((String) -> Void)?
    /// The @ picker's sources for a query.
    var sources: ((String) -> [NoteSourceItem])?
    /// Validates a pasted lcp:// citation for this note's class; throws with a message if refused.
    var validateCitation: ((SourceCitation) throws -> Void)?
    private var lastCaretKey: String?
    private var restyling = false
    /// Printing: keep the layout exactly as prepared (no restyle while pages are drawn).
    var stylingFrozen = false
    private let popup = NotePopupController()
    private var trigger: (kind: Character, location: Int)?

    static func make(readOnly: Bool, baseSize: CGFloat = 15) -> NoteTextView {
        let storage = NSTextStorage()
        let layout = NoteLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = readOnly ? 0 : 4
        layout.addTextContainer(container)
        let view = NoteTextView(frame: .zero, textContainer: container, layout: layout)
        view.styler = NoteStyler(baseSize: baseSize, revealsCaretLine: !readOnly)
        view.isEditable = !readOnly
        view.isSelectable = true
        view.isRichText = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.importsGraphics = false
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        // Markdown and TeX must stay exactly as typed.
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.smartInsertDeleteEnabled = false
        view.isContinuousSpellCheckingEnabled = !readOnly
        view.textContainerInset = readOnly ? .zero : NSSize(width: 0, height: 6)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.autoresizingMask = [.width]
        view.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        view.font = view.styler.bodyFont
        view.typingAttributes = [.font: view.styler.bodyFont, .foregroundColor: NSColor.textColor]
        layout.displayWidth = { [weak view] in max(40, (view?.textContainer?.size.width ?? 400) - 12) }
        return view
    }

    init(frame: NSRect, textContainer: NSTextContainer, layout: NoteLayoutManager) {
        noteLayout = layout
        super.init(frame: frame, textContainer: textContainer)
    }
    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        noteLayout = container?.layoutManager as? NoteLayoutManager ?? NoteLayoutManager()
        super.init(frame: frameRect, textContainer: container)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: Text

    /// Replaces the whole text (opening a note). Not undoable, and doesn't report an edit.
    func load(_ text: String) {
        guard string != text else { restyle(force: true); return }
        string = text
        undoManager?.removeAllActions()
        restyle(force: true)
    }

    /// Applies an edit through the normal undoable path, then sets the selection.
    func apply(_ edit: NoteEdit) {
        guard shouldChangeText(in: edit.range, replacementString: edit.replacement) else { return }
        textStorage?.replaceCharacters(in: edit.range, with: edit.replacement)
        didChangeText()
        setSelectedRange(edit.selection)
        scrollRangeToVisible(edit.selection)
    }

    override func didChangeText() {
        super.didChangeText()
        restyle(force: true)
        updateTrigger()
        onEdit?(string)
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        guard !stillSelecting else { return }
        restyle(force: false)
        if trigger != nil { updateTrigger() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        restyle(force: true)
    }

    /// What the caret's position means for styling: its lines and any equation it's in.
    private func caretKey() -> String {
        guard isEditable, window?.firstResponder === self || !styler.revealsCaretLine else { return "none" }
        let caret = selectedRange()
        let lines = noteLayout.presentation.lines
        let line = lines.lastIndex { $0.range.location <= caret.location } ?? -1
        let lastLine = lines.lastIndex { $0.range.location <= NSMaxRange(caret) } ?? -1
        let inMath = NoteMath.spans(in: string).firstIndex { caret.location >= $0.range.location && caret.location <= NSMaxRange($0.range) } ?? -1
        return "\(line)-\(lastLine)-\(inMath)"
    }

    func restyle(force: Bool) {
        guard !restyling, !stylingFrozen, !hasMarkedText(), let storage = textStorage else { return }
        let key = caretKey()
        guard force || key != lastCaretKey else { return }
        lastCaretKey = key
        restyling = true
        defer { restyling = false }
        let caret: NSRange? = isEditable && styler.revealsCaretLine && key != "none" ? selectedRange() : nil
        let presentation = styler.style(storage, caret: caret, folded: folded, appearance: effectiveAppearance)
        noteLayout.presentation = presentation
        let full = NSRange(location: 0, length: storage.length)
        noteLayout.invalidateGlyphs(forCharacterRange: full, changeInLength: 0, actualCharacterRange: nil)
        noteLayout.invalidateLayout(forCharacterRange: full, actualCharacterRange: nil)
        typingAttributes = [.font: styler.bodyFont, .foregroundColor: NSColor.textColor]
        if let container = textContainer { noteLayout.ensureLayout(for: container) }
        needsDisplay = true
        invalidateIntrinsicContentSize()
        NSAccessibility.post(element: self, notification: .layoutChanged)
    }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        restyle(force: false)
        return result
    }

    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        popup.hide(); trigger = nil
        DispatchQueue.main.async { [weak self] in self?.restyle(force: false) }
        return result
    }

    override var intrinsicContentSize: NSSize {
        guard let container = textContainer else { return super.intrinsicContentSize }
        noteLayout.ensureLayout(for: container)
        let used = noteLayout.usedRect(for: container)
        return NSSize(width: NSView.noIntrinsicMetric, height: ceil(used.height + textContainerInset.height * 2))
    }

    // MARK: Equation preview

    // MARK: Keys

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, isEditable else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let selection = selectedRange()
        switch (flags, key) {
        case ([.command], "b"): apply(NoteEditing.toggleWrap(in: string, selection: selection, marker: "**")); return true
        case ([.command], "i"): apply(NoteEditing.toggleWrap(in: string, selection: selection, marker: "*")); return true
        case ([.command], "e"): apply(NoteEditing.toggleWrap(in: string, selection: selection, marker: "`")); return true
        case ([.command], "k"): apply(NoteEditing.link(in: string, selection: selection)); return true
        case ([.command, .shift], "e"): apply(NoteEditing.inlineMath(in: string, selection: selection)); return true
        case ([.command], "s"): onSave?(); return true
        default: return super.performKeyEquivalent(with: event)
        }
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // Ctrl-Tab leaves the editor, the macOS document convention.
        if event.keyCode == 48, flags.contains(.control) {
            if flags.contains(.shift) { window?.selectPreviousKeyView(self) } else { window?.selectNextKeyView(self) }
            return
        }
        super.keyDown(with: event)
    }

    override func insertNewline(_ sender: Any?) {
        if popup.isVisible { confirmPopup(); return }
        if let edit = NoteEditing.newline(in: string, selection: selectedRange()) { apply(edit); return }
        super.insertNewline(sender)
    }

    override func insertTab(_ sender: Any?) {
        if popup.isVisible { confirmPopup(); return }
        if let edit = NoteEditing.tab(in: string, selection: selectedRange(), backward: false) { apply(edit); return }
        super.insertTab(sender)
    }

    override func insertBacktab(_ sender: Any?) {
        if let edit = NoteEditing.tab(in: string, selection: selectedRange(), backward: true) { apply(edit); return }
        super.insertBacktab(sender)
    }

    override func moveUp(_ sender: Any?) { if popup.isVisible { popup.move(-1) } else { super.moveUp(sender) } }
    override func moveDown(_ sender: Any?) { if popup.isVisible { popup.move(1) } else { super.moveDown(sender) } }
    override func cancelOperation(_ sender: Any?) {
        if popup.isVisible { popup.hide(); trigger = nil } else { super.cancelOperation(sender) }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        super.insertText(string, replacementRange: replacementRange)
        guard let typed = (string as? String) ?? (string as? NSAttributedString)?.string else { return }
        if typed == " ", let edit = NoteEditing.shortcutAfterSpace(in: self.string, caret: selectedRange().location) { apply(edit); return }
        if typed == "/" || typed == "@" {
            let location = selectedRange().location - 1
            if NoteEditing.opensMenu(in: self.string, at: location) {
                trigger = (Character(typed), location)
                updateTrigger()
            }
        }
    }

    // MARK: Menus

    private func updateTrigger() {
        guard let current = trigger else { popup.hide(); return }
        let ns = string as NSString
        let caret = selectedRange()
        guard current.location < ns.length, ns.character(at: current.location) == (current.kind == "/" ? 47 : 64),
              caret.length == 0, caret.location > current.location else { popup.hide(); trigger = nil; return }
        let query = ns.substring(with: NSRange(location: current.location + 1, length: caret.location - current.location - 1))
        guard !query.contains("\n"), query.count <= 40, current.kind == "@" || !query.contains(" ") else { popup.hide(); trigger = nil; return }
        let items: [NotePopupItem]
        if current.kind == "/" {
            items = NoteEditing.slashItems(matching: query).map {
                NotePopupItem(id: $0.rawValue, title: $0.title, detail: $0.detail, symbol: $0.symbol, accessibilityLabel: $0.accessibilityLabel)
            }
        } else {
            items = (sources?(query) ?? []).map {
                NotePopupItem(id: $0.id, title: $0.title, detail: $0.subtitle, symbol: $0.symbol, accessibilityLabel: $0.accessibilityLabel)
            }
        }
        guard !items.isEmpty || current.kind == "@" else { popup.hide(); return }
        let anchor = firstRect(forCharacterRange: NSRange(location: current.location, length: 1), actualRange: nil)
        popup.show(items: items, title: current.kind == "/" ? "Blocks" : (items.isEmpty ? "No sources match" : "Cite a source"),
                   below: anchor, in: window) { [weak self] item in self?.choose(item) }
    }

    private func confirmPopup() { if let item = popup.selectedItem { choose(item) } else { popup.hide(); trigger = nil } }

    private func choose(_ item: NotePopupItem) {
        guard let current = trigger else { return }
        let caret = selectedRange().location
        let range = NSRange(location: current.location, length: max(1, caret - current.location))
        popup.hide(); trigger = nil
        if current.kind == "/" {
            guard let block = NoteEditing.Block(rawValue: item.id), let edit = NoteEditing.apply(block, in: string, trigger: range) else { return }
            apply(edit)
            if block == .cite {
                trigger = ("@", edit.selection.location - 1)
                updateTrigger()
            }
        } else if let source = sources?(String((string as NSString).substring(with: range).dropFirst())).first(where: { $0.id == item.id })
                    ?? sources?("").first(where: { $0.id == item.id }) {
            let link = NoteCitations.link(for: source.citation, label: source.title)
            apply(NoteEdit(range: range, replacement: link + " ", selection: NSRange(location: range.location + link.utf16.count + 1, length: 0)))
        }
    }

    // MARK: Clicks

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let (character, glyph) = drawnGlyph(at: point) {
            switch glyph {
            case .checkbox where isEditable:
                if let line = noteLayout.presentation.lines.first(where: { $0.checkboxRange?.location == character }),
                   let edit = NoteEditing.toggleCheckbox(in: string, line: line) {
                    let keep = selectedRange()
                    apply(edit)
                    setSelectedRange(keep)
                }
                return
            case .toggle:
                if let line = noteLayout.presentation.lines.first(where: { $0.markerRange?.location == character }) {
                    let header = (string as NSString).substring(with: line.range)
                    if folded.contains(header) { folded.remove(header) } else { folded.insert(header) }
                    restyle(force: true)
                }
                return
            default: break
            }
        }
        super.mouseDown(with: event)
    }

    private func drawnGlyph(at point: NSPoint) -> (Int, NoteDrawnGlyph)? {
        let local = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        for (character, glyph) in noteLayout.presentation.drawn {
            switch glyph { case .checkbox, .toggle: break; default: continue }
            if let (rect, _) = noteLayout.rect(forDrawnCharacter: character), rect.insetBy(dx: -3, dy: -3).contains(local) { return (character, glyph) }
        }
        return nil
    }

    override func clicked(onLink link: Any, at charIndex: Int) {
        if let url = link as? URL ?? (link as? String).flatMap(URL.init(string:)), url.scheme == "lcp" {
            if let citation = try? CitationLink.decode(url) { onOpenCitation?(citation) }
            return
        }
        if let url = link as? URL, ["https", "http"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
    }

    // MARK: Paste

    override func paste(_ sender: Any?) { pasteMarkdown(from: .general) }
    override func pasteAsPlainText(_ sender: Any?) { pasteMarkdown(from: .general) }
    override func pasteAsRichText(_ sender: Any?) { pasteMarkdown(from: .general) }

    /// Markdown or plain text pastes as is; an lcp:// link becomes a mention; rich text becomes
    /// basic Markdown; images aren't supported in notes yet.
    func pasteMarkdown(from pasteboard: NSPasteboard) {
        let range = selectedRange()
        if let markdown = NotePaste.markdown(from: pasteboard) {
            var text = markdown
            if let url = URL(string: markdown.trimmingCharacters(in: .whitespacesAndNewlines)), url.scheme == "lcp" {
                do {
                    let citation = try CitationLink.decode(url)
                    try validateCitation?(citation)
                    text = NoteCitations.link(for: citation)
                } catch {
                    onNotice?(error.localizedDescription.isEmpty ? "That citation can't be used in this note." : error.localizedDescription)
                    return
                }
            }
            apply(NoteEdit(range: range, replacement: text, selection: NSRange(location: range.location + text.utf16.count, length: 0)))
        } else if NotePaste.hasImage(pasteboard) {
            onNotice?("Images can't be pasted into notes yet. Paste text, or add the image to the class's materials.")
        }
    }

    // MARK: Accessibility

    override func accessibilityChildren() -> [Any]? {
        var children = super.accessibilityChildren() ?? []
        for (character, glyph) in noteLayout.presentation.drawn.sorted(by: { $0.key < $1.key }) {
            guard let (rect, _) = noteLayout.rect(forDrawnCharacter: character) else { continue }
            let frame = window?.convertToScreen(convert(rect.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y), to: nil)) ?? .zero
            switch glyph {
            case .checkbox(let checked, let label):
                let element = NoteAccessibilityElement(role: .checkBox, label: NoteEditorAccessibility.checkbox(label: label, checked: checked), parent: self, frame: frame)
                element.value = checked ? 1 : 0
                element.press = { [weak self] in
                    guard let self, let line = self.noteLayout.presentation.lines.first(where: { $0.checkboxRange?.location == character }),
                          let edit = NoteEditing.toggleCheckbox(in: self.string, line: line) else { return }
                    self.apply(edit)
                }
                children.append(element)
            case .math(_, let latex, _):
                children.append(NoteAccessibilityElement(role: .image, label: NoteMathAccessibility.label(latex), parent: self, frame: frame))
            case .toggle(let open, let title):
                let element = NoteAccessibilityElement(role: .disclosureTriangle, label: NoteEditorAccessibility.toggle(title: title, open: open), parent: self, frame: frame)
                element.value = open ? 1 : 0
                children.append(element)
            default: break
            }
        }
        return children
    }
}

enum NoteEditorAccessibility {
    static func checkbox(label: String, checked: Bool) -> String {
        "To-do, \(checked ? "done" : "not done"): \(label.trimmingCharacters(in: .whitespaces))"
    }
    static func toggle(title: String, open: Bool) -> String { "Toggle, \(open ? "expanded" : "collapsed"): \(title)" }
}

final class NoteAccessibilityElement: NSAccessibilityElement {
    var press: (() -> Void)?
    var value: Int?

    init(role: NSAccessibility.Role, label: String, parent: Any, frame: NSRect) {
        super.init()
        setAccessibilityRole(role)
        setAccessibilityLabel(label)
        setAccessibilityParent(parent)
        setAccessibilityFrame(frame)
    }

    override func accessibilityValue() -> Any? { value.map { NSNumber(value: $0) } }
    override func accessibilityPerformPress() -> Bool { press?(); return press != nil }
}

/// Converts what's on the pasteboard to Markdown text.
enum NotePaste {
    static func markdown(from pasteboard: NSPasteboard) -> String? {
        if let string = pasteboard.string(forType: .string) { return string }
        for type in [NSPasteboard.PasteboardType.rtf, .rtfd, .html] {
            guard let data = pasteboard.data(forType: type) else { continue }
            let options: [NSAttributedString.DocumentReadingOptionKey: Any] =
                [.documentType: type == .html ? NSAttributedString.DocumentType.html : (type == .rtfd ? .rtfd : .rtf)]
            if let attributed = try? NSAttributedString(data: data, options: options, documentAttributes: nil) {
                return markdown(from: attributed)
            }
        }
        return nil
    }

    static func hasImage(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.canReadObject(forClasses: [NSImage.self], options: nil) || pasteboard.data(forType: .png) != nil || pasteboard.data(forType: .tiff) != nil
    }

    /// Basic Markdown from rich text: bold, italic, code-like fixed pitch, links and list bullets.
    static func markdown(from attributed: NSAttributedString) -> String {
        var out = ""
        attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length)) { attributes, range, _ in
            var text = (attributed.string as NSString).substring(with: range)
            text = text.replacingOccurrences(of: "\u{2028}", with: "\n").replacingOccurrences(of: "\u{00A0}", with: " ")
            // Rich-text list bullets ("•\t") become Markdown bullets.
            text = text.replacingOccurrences(of: "\t•\t", with: "- ").replacingOccurrences(of: "•\t", with: "- ")
            let font = attributes[.font] as? NSFont
            let traits = font.map { NSFontManager.shared.traits(of: $0) } ?? []
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !text.contains("\n") {
                if let link = attributes[.link] as? URL ?? (attributes[.link] as? String).flatMap(URL.init(string:)) {
                    text = "[\(text)](\(link.absoluteString))"
                } else if font?.isFixedPitch == true {
                    text = "`\(text)`"
                } else if traits.contains(.boldFontMask) && traits.contains(.italicFontMask) {
                    text = "***\(text)***"
                } else if traits.contains(.boldFontMask) {
                    text = "**\(text)**"
                } else if traits.contains(.italicFontMask) {
                    text = "*\(text)*"
                }
            }
            out += text
        }
        return out
    }
}

// MARK: Equation preview

/// Under an equation being edited: its rendering, or the error in the warning colour.
final class NoteMathPreviewView: NSView {
    private let image = NSImageView()
    private let message = NSTextField(wrappingLabelWithString: "")
    private var stack: NSStackView!

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.borderWidth = 1
        message.font = .systemFont(ofSize: 11)
        message.textColor = .systemOrange
        message.maximumNumberOfLines = 3
        image.imageScaling = .scaleNone
        stack = NSStackView(views: [image, message])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 9, bottom: 6, right: 9)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
                                     stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor)])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        layer?.borderColor = NSColor.separatorColor.cgColor
    }

    func show(_ rendering: NoteMathRenderer.Rendering, latex: String) {
        image.image = rendering.image
        image.isHidden = rendering.image == nil
        message.stringValue = rendering.error.map { "Can't typeset: \($0)" } ?? ""
        message.isHidden = rendering.error == nil
        message.preferredMaxLayoutWidth = 320
        setAccessibilityLabel(rendering.error.map { "Equation error: \($0)" } ?? "Equation preview: \(latex)")
        needsDisplay = true
    }
}

// MARK: Popup menus

struct NotePopupItem: Identifiable, Equatable {
    let id: String
    let title: String
    let detail: String
    let symbol: String
    let accessibilityLabel: String
}

final class NotePopupModel: ObservableObject {
    @Published var items: [NotePopupItem] = []
    @Published var selection = 0
    @Published var title = ""
    var choose: ((NotePopupItem) -> Void)?
}

/// The "/" menu and the @ picker: a small panel under the caret. The editor keeps keyboard focus
/// and drives it with the arrow keys, Return, Tab and Esc; VoiceOver hears each selection.
final class NotePopupController {
    let model = NotePopupModel()
    private var panel: NSPanel?
    var isVisible: Bool { panel?.isVisible == true }
    var selectedItem: NotePopupItem? { model.items.indices.contains(model.selection) ? model.items[model.selection] : nil }

    func show(items: [NotePopupItem], title: String, below anchor: NSRect, in window: NSWindow?, choose: @escaping (NotePopupItem) -> Void) {
        guard let window else { return }
        let changed = model.items.map(\.id) != items.map(\.id)
        model.items = items
        model.title = title
        model.choose = choose
        if changed { model.selection = 0 }
        let panel = self.panel ?? makePanel()
        panel.appearance = window.effectiveAppearance
        let height = min(320, CGFloat(items.count) * 40 + 34)
        panel.setFrame(NSRect(x: anchor.minX, y: anchor.minY - height - 4, width: 300, height: max(60, height)), display: true)
        if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
        if changed, let item = selectedItem { announce(item) }
    }

    func hide() {
        guard let panel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    func move(_ delta: Int) {
        guard !model.items.isEmpty else { return }
        model.selection = (model.selection + delta + model.items.count) % model.items.count
        if let item = selectedItem { announce(item) }
    }

    private func announce(_ item: NotePopupItem) {
        let position = "\(model.selection + 1) of \(model.items.count)"
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: "\(item.accessibilityLabel), \(position)", .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        // Above everything in the editor's window, like a menu.
        panel.level = .popUpMenu
        panel.hasShadow = true
        panel.backgroundColor = .clear
        panel.becomesKeyOnlyIfNeeded = true
        panel.contentView = NSHostingView(rootView: NotePopupList(model: model))
        panel.setAccessibilityLabel("Note menu")
        self.panel = panel
        return panel
    }
}

struct NotePopupList: View {
    @ObservedObject var model: NotePopupModel

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(model.title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.top, 8)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 1) {
                        ForEach(Array(model.items.enumerated()), id: \.element.id) { index, item in
                            Button { model.selection = index; model.choose?(item) } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: item.symbol).frame(width: 26, height: 26)
                                        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(item.title).font(.callout).lineLimit(1)
                                        if !item.detail.isEmpty { Text(item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(index == model.selection ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 6))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(item.id)
                            .accessibilityLabel(item.accessibilityLabel)
                            .accessibilityAddTraits(index == model.selection ? .isSelected : [])
                        }
                    }.padding(.horizontal, 4).padding(.bottom, 6)
                }
                .onChange(of: model.selection) { _, selection in
                    if model.items.indices.contains(selection) { proxy.scrollTo(model.items[selection].id) }
                }
            }
        }
        .frame(width: 300)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.secondary.opacity(0.25)) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(model.title)
    }
}

// MARK: SwiftUI

/// The note body editor.
struct NoteEditorView: NSViewRepresentable {
    @Binding var text: String
    var focusToken: UUID?
    let onSave: () -> Void
    let openCitation: (SourceCitation) -> Void
    let notice: (String) -> Void
    let sources: (String) -> [NoteSourceItem]
    let validateCitation: (SourceCitation) throws -> Void
    var accessibilityLabel = "Note text"

    final class Coordinator { var focused: UUID? }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        let view = NoteTextView.make(readOnly: false)
        view.minSize = NSSize(width: 0, height: 200)
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.setAccessibilityLabel(accessibilityLabel)
        scroll.documentView = view
        view.load(text)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NoteTextView else { return }
        view.onEdit = { text = $0 }
        view.onSave = onSave
        view.onOpenCitation = openCitation
        view.onNotice = notice
        view.sources = sources
        view.validateCitation = validateCitation
        if view.string != text { view.load(text) }
        if let token = focusToken, token != context.coordinator.focused {
            context.coordinator.focused = token
            DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        }
    }
}

/// Read-only Markdown with math, the same rendering as the editor (build 128). Text stays
/// selectable and copying gives the source.
struct NoteMarkdownView: NSViewRepresentable {
    let source: String
    var baseSize: CGFloat = 13
    var openCitation: ((SourceCitation) -> Void)?

    func makeNSView(context: Context) -> NoteTextView {
        let view = NoteTextView.make(readOnly: true, baseSize: baseSize)
        view.load(source)
        return view
    }

    func updateNSView(_ view: NoteTextView, context: Context) {
        view.onOpenCitation = openCitation
        if view.string != source { view.load(source) }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: NoteTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? 400
        guard let container = view.textContainer, width.isFinite, width > 0 else { return nil }
        if abs(container.size.width - width) > 0.5 {
            container.size = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            view.frame.size.width = width
        }
        view.noteLayout.ensureLayout(for: container)
        let used = view.noteLayout.usedRect(for: container)
        return CGSize(width: width, height: ceil(used.height))
    }
}
