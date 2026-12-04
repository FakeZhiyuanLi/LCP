import AppKit
import Quartz
import UniformTypeIdentifiers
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
    /// Build 131: a recording to embed by reference ("@" on a lecture), not a citation.
    var lectureID: UUID? = nil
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
    var mathObserver: NSObjectProtocol?
    private var equationPopover: NSPopover?

    deinit { if let mathObserver { NotificationCenter.default.removeObserver(mathObserver) } }

    // MARK: Equation editor (build 129)

    /// Opens the equation popover under an equation (or at the caret for a new one).
    func openEquationEditor(_ target: NoteEquationEditing.Target, initial: String? = nil) {
        guard isEditable else { return }
        equationPopover?.close()
        let latex: String
        let anchorRange: NSRange
        switch target {
        case .existing(let span): latex = span.latex.trimmingCharacters(in: .whitespacesAndNewlines); anchorRange = span.range
        case .new(let range, _): latex = initial ?? ""; anchorRange = range
        }
        let controller = NoteEquationEditorController(latex: latex, display: target.display)
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.animates = false
        popover.appearance = effectiveAppearance
        controller.onDone = { [weak self, weak popover] source in
            guard let self else { return }
            popover?.close()
            if let edit = NoteEquationEditing.edit(in: self.string, target: self.current(target), latex: source) { self.apply(edit) }
            self.window?.makeFirstResponder(self)
        }
        controller.onCancel = { [weak self, weak popover] in
            popover?.close()
            self?.window?.makeFirstResponder(self)
        }
        equationPopover = popover
        lastEquationTarget = target
        popover.show(relativeTo: anchorRect(for: anchorRange), of: self, preferredEdge: .maxY)
    }

    /// The target re-read from the current text (the note may have changed while the popover was open).
    private func current(_ target: NoteEquationEditing.Target) -> NoteEquationEditing.Target {
        guard case .existing(let span) = target else { return target }
        return NoteMath.spans(in: string).first(where: { $0.range.location == span.range.location }).map { .existing($0) } ?? target
    }

    /// Tests and previews: the target the popover was last opened for, and whether it's showing.
    private(set) var lastEquationTarget: NoteEquationEditing.Target?
    var isEquationEditorShown: Bool { equationPopover?.isShown == true }
    var equationEditor: NoteEquationEditorController? { equationPopover?.contentViewController as? NoteEquationEditorController }

    private func anchorRect(for range: NSRange) -> NSRect {
        if let (rect, _) = noteLayout.rect(forDrawnCharacter: range.location) {
            return rect.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
        }
        let glyphs = noteLayout.glyphRange(forCharacterRange: NSRange(location: range.location, length: max(0, min(1, (string as NSString).length - range.location))), actualCharacterRange: nil)
        var rect = textContainer.map { noteLayout.boundingRect(forGlyphRange: glyphs, in: $0) } ?? .zero
        if rect.width < 2 { rect.size.width = 2 }
        return rect.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
    }

    /// Printing: keep the layout exactly as prepared (no restyle while pages are drawn).
    var stylingFrozen = false
    let popup = NotePopupController()
    // Build 131: media.
    let mediaState = NoteMediaState()
    // Build 132: AI in notes.
    var aiEnvironment: NoteAIEnvironment?
    var aiSession: NoteAISession?
    var media: NoteMediaSource? {
        get { styler.media }
        set { styler.media = newValue }
    }
    private var trigger: (kind: Character, location: Int)?
    // Build 130: block tools.
    var draggingBlock: Int?
    var dropGap: Int?
    /// Notes this block can move to (id, title), and the move itself (true when it was saved there).
    var noteTargets: (() -> [(UUID, String)])?
    var moveBlockToNote: ((String, UUID) -> Bool)?
    /// "/" Date: dates and the class's coursework due dates.
    var dateItems: (() -> [NoteDateItem])?
    let selectionToolbar = NoteSelectionToolbarController()
    // Build 130: grid tables.
    var cellEditor: NoteTableCellEditor?
    var hoveredTable: Int?
    var lastGridCell: NoteTableCell?
    private lazy var handle: NoteBlockHandleView = {
        let view = NoteBlockHandleView(frame: NSRect(x: 0, y: 0, width: 32, height: 20))
        view.editor = self
        view.isHidden = true
        addSubview(view)
        return view
    }()
    /// The left margin the block handle sits in.
    static let handleMargin: CGFloat = 36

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
        view.textContainerInset = readOnly ? .zero : NSSize(width: handleMargin, height: 6)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.autoresizingMask = [.width]
        view.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        view.font = view.styler.bodyFont
        view.typingAttributes = [.font: view.styler.bodyFont, .foregroundColor: NSColor.textColor]
        layout.displayWidth = { [weak view] in max(40, (view?.textContainer?.size.width ?? 400) - 12) }
        // Equations typeset in the background swap in when they arrive.
        view.mathObserver = NotificationCenter.default.addObserver(forName: NoteMathRenderer.didRender, object: nil, queue: .main) { [weak view] _ in
            MainActor.assumeIsolated { view?.restyle(force: true) }
        }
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
        var ranges = ranges
        // Undoing or redoing a grid table's edit selects the table's text, which would show its
        // Markdown: a grid stays a grid, with the caret just outside it.
        if let undo = undoManager, undo.isUndoing || undo.isRedoing, ranges.count == 1, let range = ranges.first?.rangeValue,
           let block = blocks.first(where: { $0.kind == .table && NSIntersectionRange($0.range, range).length > 0 }),
           gridTableStarts.contains(block.range.location) {
            ranges = [NSValue(range: NSRange(location: caretOutside(block.range.location, length: block.range.length), length: 0))]
        }
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        guard !stillSelecting else { return }
        restyle(force: false)
        if trigger != nil { updateTrigger() }
        updateSelectionToolbar()
    }

    /// The formatting toolbar shows over a text selection (not a selected equation).
    func updateSelectionToolbar() {
        let selection = selectedRange()
        guard isEditable, selection.length > 0, window?.firstResponder === self,
              !NoteMath.spans(in: string).contains(where: { $0.range == selection }) else { selectionToolbar.hide(); return }
        let rect = firstRect(forCharacterRange: NSRange(location: selection.location, length: min(selection.length, 1)), actualRange: nil)
        selectionToolbar.show(above: rect, in: window) { [weak self] action in self?.applyToolbar(action) }
    }

    // MARK: Hover handle (build 130)

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.userInfo?["noteHandle"] != nil }.forEach(removeTrackingArea)
        guard isEditable else { return }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: ["noteHandle": true]))
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard draggingBlock == nil else { return }
        let point = convert(event.locationInWindow, from: nil)
        showHandle(at: point)
        updateTableHover(at: point)
        updateMediaHover(at: point)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if draggingBlock == nil, !handle.frame.contains(convert(event.locationInWindow, from: nil)) { handle.isHidden = true }
        if hoveredTable != nil { hoveredTable = nil; needsDisplay = true }
    }

    /// Shows + and ⋮⋮ beside the block under `point` (or hides them).
    func showHandle(at point: NSPoint) {
        guard isEditable, let index = blockIndex(at: point) else { if !handle.frame.contains(point) { handle.isHidden = true }; return }
        let frame = blockFrames(blocks)[index]
        let firstLine = min(frame.height, (styler.bodyFont.ascender - styler.bodyFont.descender) + 4)
        handle.blockIndex = index
        handle.frame = NSRect(x: 2, y: frame.minY + max(0, (firstLine - 20) / 2), width: 32, height: 20)
        handle.isHidden = false
        handle.needsDisplay = true
    }

    var isHandleShown: Bool { !handle.isHidden }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        // Each code block's language, at its top right; a click opens the language picker.
        if isEditable {
            for (fence, rect) in codeLanguageLabels() where rect.intersects(dirtyRect) {
                let info = (string as NSString).substring(with: fence.range).trimmingCharacters(in: .whitespaces).drop { $0 == "`" || $0 == "~" }
                let title = NoteCodeHighlighter.title(NoteCodeHighlighter.language(String(info))) + " ⌄"
                let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor]
                let size = (title as NSString).size(withAttributes: attributes)
                let box = NSRect(x: rect.maxX - size.width - 12, y: rect.minY, width: size.width + 12, height: rect.height)
                NSColor.textColor.withAlphaComponent(0.06).setFill()
                NSBezierPath(roundedRect: box, xRadius: 5, yRadius: 5).fill()
                (title as NSString).draw(at: NSPoint(x: box.minX + 6, y: box.midY - size.height / 2), withAttributes: attributes)
            }
        }
        drawTableControls()
        drawMediaControls()
        // The drop line while a block is dragged.
        if let gap = dropGap, let y = dropLineY(for: gap) {
            NSColor.controlAccentColor.setFill()
            NSBezierPath(roundedRect: NSRect(x: Self.handleMargin - 4, y: y - 1.5, width: bounds.width - Self.handleMargin, height: 3), xRadius: 1.5, yRadius: 1.5).fill()
        }
    }

    /// Opens the "/" menu for a "/" already in the text at `location`.
    func openSlashMenu(at location: Int) {
        trigger = ("/", location)
        updateTrigger()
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
        return "\(line)-\(lastLine)-\(inMath)-\(caret.length)"
    }

    func restyle(force: Bool) {
        guard !restyling, !stylingFrozen, !hasMarkedText(), let storage = textStorage else { return }
        let key = caretKey()
        guard force || key != lastCaretKey else { return }
        lastCaretKey = key
        restyling = true
        defer { restyling = false }
        let caret: NSRange? = isEditable && styler.revealsCaretLine && key != "none" ? selectedRange() : nil
        reserveAIPanel()
        let presentation = styler.style(storage, caret: caret, folded: folded, appearance: effectiveAppearance)
        let selection = selectedRange()
        if selection.length > 0, presentation.drawn[selection.location] != nil,
           NoteMath.spans(in: storage.string).contains(where: { $0.range == selection }) {
            presentation.selectedMath = selection.location
        }
        noteLayout.presentation = presentation
        let full = NSRange(location: 0, length: storage.length)
        noteLayout.invalidateGlyphs(forCharacterRange: full, changeInLength: 0, actualCharacterRange: nil)
        noteLayout.invalidateLayout(forCharacterRange: full, actualCharacterRange: nil)
        typingAttributes = [.font: styler.bodyFont, .foregroundColor: NSColor.textColor]
        if let container = textContainer { noteLayout.ensureLayout(for: container) }
        positionCellEditor()
        layoutMediaViews()
        positionAIPanel()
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
        selectionToolbar.hide()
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
        case ([.command, .shift], "e"):
            // The selection (if any) becomes the new inline equation's source.
            openEquationEditor(.new(range: selection, display: false), initial: (string as NSString).substring(with: selection))
            return true
        case ([.command], "s"): onSave?(); return true
        case ([.command], "u"): applyToolbar(.underline); return true
        case ([.command], "j"): openAI(.ask("")); return true
        case ([.command], "d"):
            if let block = blocks.last(where: { $0.range.location <= selection.location }) { apply(NoteBlockEditing.duplicate(block, in: string)) }
            return true
        case ([.command, .shift], "\u{F700}"), ([.command, .shift, .numericPad], "\u{F700}"), ([.command, .shift, .function], "\u{F700}"),
             ([.command, .shift, .numericPad, .function], "\u{F700}"):
            if let edit = NoteBlockEditing.moveBlock(at: selection.location, up: true, in: string) { apply(edit) }
            return true
        case ([.command, .shift], "\u{F701}"), ([.command, .shift, .numericPad], "\u{F701}"), ([.command, .shift, .function], "\u{F701}"),
             ([.command, .shift, .numericPad, .function], "\u{F701}"):
            if let edit = NoteBlockEditing.moveBlock(at: selection.location, up: false, in: string) { apply(edit) }
            return true
        case ([.command], "f"): findAction(.showFindInterface); return true
        case ([.command, .option], "f"): findAction(.showReplaceInterface); return true
        default: return super.performKeyEquivalent(with: event)
        }
    }

    /// ⌘F and ⌥⌘F: the find bar, with replace (build 130).
    func findAction(_ action: NSTextFinder.Action) {
        let item = NSMenuItem()
        item.tag = action.rawValue
        performTextFinderAction(item)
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
        // Return on a selected equation edits it.
        if let span = NoteMath.spans(in: string).first(where: { $0.range == selectedRange() }) { openEquationEditor(.existing(span)); return }
        // "$$" + Return: a new display equation in the popover, replacing the "$$" line.
        if let (line, index, lines) = NoteEditing.line(at: selectedRange().location, in: string), line.kind == .mathFence,
           selectedRange() == NSRange(location: NSMaxRange(line.range), length: 0),
           !lines.dropFirst(index + 1).contains(where: { $0.kind == .mathFence && $0.blockStart == index }) {
            openEquationEditor(.new(range: line.range, display: true))
            return
        }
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

    // Equations move as one unit (build 129).
    override func moveRight(_ sender: Any?) {
        if let range = NoteEquationEditing.move(in: string, selection: selectedRange(), forward: true) { setSelectedRange(range); return }
        super.moveRight(sender)
    }
    override func moveLeft(_ sender: Any?) {
        if let range = NoteEquationEditing.move(in: string, selection: selectedRange(), forward: false) { setSelectedRange(range); return }
        super.moveLeft(sender)
    }

    override func moveUp(_ sender: Any?) { if popup.isVisible { popup.move(-1) } else { super.moveUp(sender) } }
    override func moveDown(_ sender: Any?) { if popup.isVisible { popup.move(1) } else { super.moveDown(sender) } }
    override func cancelOperation(_ sender: Any?) {
        if popup.isVisible { popup.hide(); trigger = nil } else if cancelAI() { return } else { super.cancelOperation(sender) }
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
            guard let block = NoteEditing.Block(rawValue: item.id) else { return }
            if block == .emoji || block == .date {
                apply(NoteEdit(range: range, replacement: "", selection: NSRange(location: range.location, length: 0)))
                if block == .emoji { NSApp.orderFrontCharacterPalette(self) } else { openDatePicker(at: range.location) }
                return
            }
            if block == .lectureNotes {
                apply(NoteEdit(range: range, replacement: "", selection: NSRange(location: range.location, length: 0)))
                openLectureNotesPicker(at: range.location)
                return
            }
            if [.image, .file, .media, .lecture].contains(block) {
                apply(NoteEdit(range: range, replacement: "", selection: NSRange(location: range.location, length: 0)))
                switch block {
                case .image: openImagePicker(at: range.location)
                case .lecture: openLecturePicker(at: range.location)
                default: openFilePicker(at: range.location, audiovisual: block == .media)
                }
                return
            }
            if block == .inlineMath || block == .mathBlock {
                // Remove "/query", then edit the new equation in the popover.
                apply(NoteEdit(range: range, replacement: "", selection: NSRange(location: range.location, length: 0)))
                let line = NoteEditing.line(at: range.location, in: string)?.line
                let emptyLine = line.map { (string as NSString).substring(with: $0.range).trimmingCharacters(in: .whitespaces).isEmpty } ?? true
                let target: NoteEquationEditing.Target = block == .mathBlock && emptyLine
                    ? .new(range: line?.range ?? NSRange(location: range.location, length: 0), display: true)
                    : .new(range: NSRange(location: range.location, length: 0), display: block == .mathBlock)
                openEquationEditor(target)
                return
            }
            guard let edit = NoteEditing.apply(block, in: string, trigger: range) else { return }
            apply(edit)
            if block == .cite {
                trigger = ("@", edit.selection.location - 1)
                updateTrigger()
            }
        } else if let source = sources?(String((string as NSString).substring(with: range).dropFirst())).first(where: { $0.id == item.id })
                    ?? sources?("").first(where: { $0.id == item.id }), let lecture = source.lectureID {
            // "@" on a recording embeds it by reference (build 131).
            apply(NoteEdit(range: range, replacement: "", selection: NSRange(location: range.location, length: 0)))
            insertMedia([.lecture(lecture, title: source.title)], at: range.location)
        } else if let source = sources?(String((string as NSString).substring(with: range).dropFirst())).first(where: { $0.id == item.id })
                    ?? sources?("").first(where: { $0.id == item.id }) {
            let link = NoteCitations.link(for: source.citation, label: source.title)
            apply(NoteEdit(range: range, replacement: link + " ", selection: NSRange(location: range.location + link.utf16.count + 1, length: 0)))
        }
    }

    // MARK: Clicks

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        // Grid tables: a cell opens its editor; the hover "+" bars add a row or column.
        if handleTableClick(at: point) { return }
        // Media: hover controls, Quick Look, file card buttons, bookmarks (build 131).
        if handleMediaClick(at: point, event: event) { return }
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
            case .math:
                if let span = NoteMath.spans(in: string).first(where: { $0.range.location == character }) {
                    setSelectedRange(span.range)
                    if isEditable { openEquationEditor(.existing(span)) }
                }
                return
            case .toc:
                let local = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
                if let entry = noteLayout.tocEntry(at: local, character: character) { scrollToCharacter(entry.location) }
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
        // The code block's language label.
        if isEditable, let (fence, label) = codeLanguageLabel(at: point) { showLanguageMenu(fence: fence, at: label); return }
        super.mouseDown(with: event)
    }

    /// Moves the caret to a heading and scrolls it into view (TOC rows, the margin outline).
    func scrollToCharacter(_ location: Int) {
        let target = NSRange(location: min(location, (string as NSString).length), length: 0)
        setSelectedRange(target)
        scrollRangeToVisible(target)
        window?.makeFirstResponder(self)
    }

    /// The language label at a code block's top right: its fence line and the label's rect.
    func codeLanguageLabel(at point: NSPoint) -> (NoteLine, NSRect)? {
        for (fence, rect) in codeLanguageLabels() where rect.insetBy(dx: -4, dy: -4).contains(point) { return (fence, rect) }
        return nil
    }

    func codeLanguageLabels() -> [(NoteLine, NSRect)] {
        guard let container = textContainer else { return [] }
        return noteLayout.presentation.lines.compactMap { line in
            guard line.kind == .fence, line.blockStart == noteLayout.presentation.lines.firstIndex(of: line) else { return nil }
            // A hidden fence: the label sits in the space above the first code line.
            let lines = noteLayout.presentation.lines
            let index = lines.firstIndex(of: line) ?? 0
            let rect: NSRect
            if noteLayout.presentation.hidden.contains(line.range.location), index + 1 < lines.count, lines[index + 1].kind == .code,
               NSMaxRange(lines[index + 1].range) <= noteLayout.textStorage?.length ?? 0 {
                let first = noteLayout.glyphIndexForCharacter(at: lines[index + 1].range.location)
                rect = noteLayout.lineFragmentRect(forGlyphAt: first, effectiveRange: nil)
            } else {
                let glyphs = noteLayout.glyphRange(forCharacterRange: NSRange(location: line.range.location, length: max(1, line.range.length)), actualCharacterRange: nil)
                rect = noteLayout.boundingRect(forGlyphRange: glyphs, in: container)
            }
            let width: CGFloat = 96
            return (line, NSRect(x: textContainerOrigin.x + container.size.width - width - 8, y: textContainerOrigin.y + rect.minY + 2, width: width, height: 18))
        }
    }

    private func showLanguageMenu(fence: NoteLine, at rect: NSRect) {
        let menu = NSMenu(title: "Language")
        let current = NoteCodeHighlighter.language(String((string as NSString).substring(with: fence.range).trimmingCharacters(in: .whitespaces).drop { $0 == "`" || $0 == "~" }))
        for (name, title) in NoteCodeHighlighter.languages {
            let item = ClosureMenuItem(title) { [weak self] in
                guard let self else { return }
                let text = (self.string as NSString).substring(with: fence.range)
                let indent = String(text.prefix { $0 == " " })
                let ticks = String(text.trimmingCharacters(in: .whitespaces).prefix { $0 == "`" || $0 == "~" })
                self.apply(NoteEdit(range: fence.range, replacement: indent + ticks + name, selection: self.selectedRange()))
            }
            item.state = name == current ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: rect.minX, y: rect.maxY + 2), in: self)
    }

    /// "/" Date: today, tomorrow, next week, and the class's coursework due dates.
    func openDatePicker(at location: Int) {
        let items = dateItems?() ?? NoteDateItem.defaults()
        let anchor = firstRect(forCharacterRange: NSRange(location: max(0, location - 1), length: 1), actualRange: nil)
        popup.show(items: items.map { NotePopupItem(id: $0.id, title: $0.title, detail: $0.detail, symbol: $0.symbol, accessibilityLabel: $0.title + ", " + $0.detail) },
                   title: "Date", below: anchor, in: window) { [weak self] chosen in
            guard let self, let item = items.first(where: { $0.id == chosen.id }) else { return }
            self.popup.hide()
            let insert = item.markdown
            self.apply(NoteEdit(range: NSRange(location: location, length: 0), replacement: insert, selection: NSRange(location: location + insert.utf16.count, length: 0)))
        }
    }

    private func drawnGlyph(at point: NSPoint) -> (Int, NoteDrawnGlyph)? {
        let local = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        for (character, glyph) in noteLayout.presentation.drawn {
            switch glyph { case .checkbox, .toggle, .math, .toc: break; default: continue }
            if let (rect, _) = noteLayout.rect(forDrawnCharacter: character), rect.insetBy(dx: -3, dy: -3).contains(local) { return (character, glyph) }
        }
        return nil
    }

    override func clicked(onLink link: Any, at charIndex: Int) {
        if let url = link as? URL ?? (link as? String).flatMap(URL.init(string:)), url.scheme == "lcp-time" {
            _ = playTimestamp(at: charIndex)
            return
        }
        if let url = link as? URL ?? (link as? String).flatMap(URL.init(string:)), url.scheme == "lcp" {
            // A transcript moment in a note that embeds its lecture plays from that moment (build 131).
            if let citation = try? CitationLink.decode(url) {
                if isEditable, playCitation(citation) { return }
                onOpenCitation?(citation)
            }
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
        // Build 131: files and images become media blocks.
        if importMedia(from: pasteboard, at: range.location) { return }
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
            // A bare web link on a line of its own: offer a bookmark (nothing is fetched unless chosen).
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.contains(" "), !trimmed.contains("\n"), trimmed.hasPrefix("http") {
                let inserted = NSRange(location: range.location + (text as NSString).range(of: trimmed).location, length: (trimmed as NSString).length)
                let line = (string as NSString).lineRange(for: inserted)
                if (string as NSString).substring(with: line).trimmingCharacters(in: .whitespacesAndNewlines) == trimmed { offerBookmark(for: inserted) }
            }
        }
    }

    // MARK: Drop (build 131)

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        super.acceptableDragTypes + [.fileURL, .png, .tiff, NSPasteboard.PasteboardType(UTType.jpeg.identifier)]
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let pasteboard = sender.draggingPasteboard
        if sender.draggingSource as? NoteTextView !== self, isEditable,
           !Self.fileURLs(pasteboard).isEmpty || Self.pastedImage(pasteboard) != nil {
            let location = characterIndexForInsertion(at: convert(sender.draggingLocation, from: nil))
            if importMedia(from: pasteboard, at: location) { return true }
        }
        return super.performDragOperation(sender)
    }

    // MARK: Quick Look (build 131)

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { mediaState.quickLookURL != nil }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = self }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = nil }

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
    var media: NoteMediaSource? = nil
    var ai: NoteAIEnvironment? = nil
    var focusToken: UUID?
    var scrollTarget: Int? = nil
    var noteTargets: (() -> [(UUID, String)])? = nil
    var moveBlockToNote: ((String, UUID) -> Bool)? = nil
    var dateItems: (() -> [NoteDateItem])? = nil
    let onSave: () -> Void
    let openCitation: (SourceCitation) -> Void
    let notice: (String) -> Void
    let sources: (String) -> [NoteSourceItem]
    let validateCitation: (SourceCitation) throws -> Void
    var accessibilityLabel = "Note text"

    final class Coordinator { var focused: UUID?; var scrolled: Int? }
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
        view.noteTargets = noteTargets
        view.moveBlockToNote = moveBlockToNote
        view.dateItems = dateItems
        if view.media !== media { view.media = media; view.restyle(force: true) }
        view.aiEnvironment = ai
        if let scrollTarget, scrollTarget != context.coordinator.scrolled {
            context.coordinator.scrolled = scrollTarget
            DispatchQueue.main.async { view.scrollToCharacter(scrollTarget) }
        }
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

extension NoteTextView: QLPreviewPanelDataSource {
    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { mediaState.quickLookURL == nil ? 0 : 1 }
    }
    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated { mediaState.quickLookURL.map { $0 as NSURL } }
    }
}
