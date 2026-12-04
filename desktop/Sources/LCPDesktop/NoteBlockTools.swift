import AppKit
import SwiftUI
import LCPContextServices

// Build 130: Notion-style block tools in the note editor — the hover handle (+ and ⋮⋮), dragging
// blocks, the block menu, the selection toolbar, and the "/" Date picker.

/// "+" adds a block below (with the "/" menu open); "⋮⋮" drags the block, or opens its menu on a click.
final class NoteBlockHandleView: NSView {
    weak var editor: NoteTextView?
    var blockIndex = 0
    private var dragStart: NSPoint?
    private var dragging = false
    private let plusRect = NSRect(x: 0, y: 0, width: 16, height: 20)
    private let gripRect = NSRect(x: 17, y: 0, width: 14, height: 20)

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Block handle")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        let color = NSColor.tertiaryLabelColor
        let configuration = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        for (name, rect) in [("plus", plusRect), ("ellipsis", gripRect)] {
            guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration) else { continue }
            let tinted = NSImage(size: symbol.size, flipped: false) { r in symbol.draw(in: r); color.set(); r.fill(using: .sourceAtop); return true }
            var target = NSRect(x: rect.midX - symbol.size.width / 2, y: rect.midY - symbol.size.height / 2, width: symbol.size.width, height: symbol.size.height)
            if name == "ellipsis" {
                // The grip: two columns of three dots (⋮⋮).
                _ = target
                color.setFill()
                for column in 0..<2 { for row in 0..<3 {
                    let dot = NSRect(x: rect.midX - 3 + CGFloat(column) * 4.5, y: rect.midY - 5.5 + CGFloat(row) * 4.5, width: 2.4, height: 2.4)
                    NSBezierPath(ovalIn: dot).fill()
                } }
            } else {
                tinted.draw(in: target)
            }
        }
    }

    override func accessibilityChildren() -> [Any]? {
        let plus = NoteAccessibilityElement(role: .button, label: "Add a block below", parent: self,
                                            frame: window?.convertToScreen(convert(plusRect, to: nil)) ?? .zero)
        plus.press = { [weak self] in self.map { $0.editor?.addBlock(below: $0.blockIndex) } }
        let grip = NoteAccessibilityElement(role: .button, label: "Block menu; drag to move the block", parent: self,
                                            frame: window?.convertToScreen(convert(gripRect, to: nil)) ?? .zero)
        grip.press = { [weak self] in self.map { $0.editor?.showBlockMenu(for: $0.blockIndex, from: $0) } }
        return [plus, grip]
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if plusRect.insetBy(dx: -2, dy: -2).contains(point) { editor?.addBlock(below: blockIndex); return }
        dragStart = point
        dragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart, let editor else { return }
        let point = convert(event.locationInWindow, from: nil)
        if !dragging, hypot(point.x - start.x, point.y - start.y) > 3 { dragging = true; editor.beginBlockDrag(blockIndex) }
        if dragging { editor.updateBlockDrag(at: editor.convert(event.locationInWindow, from: nil)) }
    }

    override func mouseUp(with event: NSEvent) {
        defer { dragStart = nil; dragging = false }
        guard let editor else { return }
        if dragging { editor.endBlockDrag(at: editor.convert(event.locationInWindow, from: nil)) }
        else { editor.showBlockMenu(for: blockIndex, from: self) }
    }

    override func resetCursorRects() { addCursorRect(gripRect, cursor: .openHand); addCursorRect(plusRect, cursor: .pointingHand) }
}

// MARK: Selection toolbar

final class NoteSelectionToolbarModel: ObservableObject {
    @Published var bold = false
    var action: ((NoteSelectionToolbar.Action) -> Void)?
}

struct NoteSelectionToolbar: View {
    enum Action: Equatable {
        case turnInto(NoteEditing.Block), color(String?), background(String?), bold, italic, underline, strike, code, link, equation, highlight
        /// Build 132: AI on the selection, and the menu of AI actions.
        case ai(NoteAIAction), aiMenu
    }

    @ObservedObject var model: NoteSelectionToolbarModel

    var body: some View {
        HStack(spacing: 2) {
            Menu {
                ForEach(NoteBlockEditing.turnIntoTypes) { type in Button(type.title) { model.action?(.turnInto(type)) } }
            } label: { Text("Turn into").font(.callout) }
                .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Turn into")
            divider
            Menu {
                Section("Text colour") {
                    Button("Default") { model.action?(.color(nil)) }
                    ForEach(NoteColors.names, id: \.self) { name in Button(name.capitalized) { model.action?(.color(name)) } }
                }
                Section("Background") {
                    Button("Default background") { model.action?(.background(nil)) }
                    Button("Highlight (yellow)") { model.action?(.highlight) }
                    ForEach(NoteColors.names, id: \.self) { name in Button(name.capitalized + " background") { model.action?(.background(name)) } }
                }
            } label: { Text("A").font(.callout.weight(.semibold)).underline(color: .orange) }
                .menuStyle(.borderlessButton).fixedSize().help("Text colour and highlight").accessibilityLabel("Colour")
            divider
            button("bold", "Bold (⌘B)", .bold)
            button("italic", "Italic (⌘I)", .italic)
            button("underline", "Underline (⌘U)", .underline)
            button("strikethrough", "Strikethrough", .strike)
            button("chevron.left.forwardslash.chevron.right", "Inline code (⌘E)", .code)
            button("link", "Link (⌘K)", .link)
            button("function", "Inline equation (⌘⇧E)", .equation)
            divider
            Button { model.action?(.aiMenu) } label: {
                HStack(spacing: 3) { Image(systemName: "sparkles"); Text("Ask AI").font(.callout); Image(systemName: "chevron.down").font(.caption2) }
                    .padding(.horizontal, 4).frame(height: 22)
            }
            .buttonStyle(.borderless).help("Ask AI about the selection").accessibilityLabel("Ask AI")
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.3)) }
        .fixedSize()
    }

    private var divider: some View { Rectangle().fill(Color.secondary.opacity(0.25)).frame(width: 1, height: 18).padding(.horizontal, 3) }

    private func button(_ symbol: String, _ help: String, _ action: Action) -> some View {
        Button { model.action?(action) } label: { Image(systemName: symbol).frame(width: 22, height: 22) }
            .buttonStyle(.borderless).help(help).accessibilityLabel(String(help.split(separator: " (").first ?? Substring(help)))
    }
}


final class NoteSelectionToolbarController {
    let model = NoteSelectionToolbarModel()
    private var panel: NSPanel?
    var isVisible: Bool { panel?.isVisible == true }

    func show(above rect: NSRect, in window: NSWindow?, action: @escaping (NoteSelectionToolbar.Action) -> Void) {
        guard let window else { return }
        model.action = action
        let panel = self.panel ?? make()
        panel.appearance = window.effectiveAppearance
        let size = panel.contentView?.fittingSize ?? NSSize(width: 420, height: 32)
        panel.setFrame(NSRect(x: rect.minX, y: rect.maxY + 6, width: size.width, height: size.height), display: true)
        if panel.parent == nil { window.addChildWindow(panel, ordered: .above) }
        panel.orderFront(nil)
    }

    func hide() {
        guard let panel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    private func make() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 32), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.hasShadow = true
        panel.backgroundColor = .clear
        panel.becomesKeyOnlyIfNeeded = true
        panel.contentView = NSHostingView(rootView: NoteSelectionToolbar(model: model))
        panel.setAccessibilityLabel("Formatting toolbar")
        self.panel = panel
        return panel
    }
}

// MARK: The editor's block commands

extension NoteTextView {
    var blocks: [NoteBlock] { NoteBlockEditing.blocks(in: string) }

    /// Each block's frame in the view (its lines' fragments), top to bottom.
    func blockFrames(_ blocks: [NoteBlock]) -> [NSRect] {
        guard let container = textContainer else { return [] }
        return blocks.map { block in
            let glyphs = noteLayout.glyphRange(forCharacterRange: block.range, actualCharacterRange: nil)
            var rect = noteLayout.boundingRect(forGlyphRange: glyphs, in: container)
            rect.origin.x = 0; rect.size.width = bounds.width
            return rect.offsetBy(dx: 0, dy: textContainerOrigin.y)
        }
    }

    func blockIndex(at point: NSPoint) -> Int? {
        let frames = blockFrames(blocks)
        return frames.firstIndex { $0.minY - 3 <= point.y && point.y <= $0.maxY + 3 }
    }

    /// "+": a new line below the block, with the "/" menu open on it.
    func addBlock(below index: Int) {
        let all = blocks
        guard all.indices.contains(index) else { return }
        let end = NSMaxRange(all[index].range)
        let insert = all[index].kind == .list ? "\n/" : "\n\n/"
        window?.makeFirstResponder(self)
        apply(NoteEdit(range: NSRange(location: end, length: 0), replacement: insert, selection: NSRange(location: end + insert.utf16.count, length: 0)))
        openSlashMenu(at: end + insert.utf16.count - 1)
    }

    // MARK: Dragging

    func beginBlockDrag(_ index: Int) {
        draggingBlock = index
        NSCursor.closedHand.push()
    }

    func updateBlockDrag(at point: NSPoint) {
        let frames = blockFrames(blocks)
        let gap = NoteBlockEditing.gap(at: point.y, frames: frames)
        dropGap = gap
        needsDisplay = true
    }

    func endBlockDrag(at point: NSPoint) {
        NSCursor.pop()
        defer { draggingBlock = nil; dropGap = nil; needsDisplay = true }
        guard let index = draggingBlock else { return }
        let gap = NoteBlockEditing.gap(at: point.y, frames: blockFrames(blocks))
        if let edit = NoteBlockEditing.move(index, toGap: gap, in: string) { apply(edit) }
    }

    /// The insertion line's y for a gap: between the blocks around it.
    func dropLineY(for gap: Int) -> CGFloat? {
        let frames = blockFrames(blocks)
        guard !frames.isEmpty else { return nil }
        if gap == 0 { return frames[0].minY - 2 }
        if gap >= frames.count { return frames[frames.count - 1].maxY + 2 }
        return (frames[gap - 1].maxY + frames[gap].minY) / 2
    }

    // MARK: Block menu

    func showBlockMenu(for index: Int, from view: NSView) {
        let all = blocks
        guard all.indices.contains(index) else { return }
        let menu = blockMenu(for: all[index], index: index)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.height + 2), in: view)
    }

    func blockMenu(for block: NoteBlock, index: Int) -> NSMenu {
        let menu = NSMenu(title: "Block")
        let turnInto = NSMenuItem(title: "Turn into", action: nil, keyEquivalent: "")
        let turnMenu = NSMenu()
        for type in NoteBlockEditing.turnIntoTypes {
            turnMenu.addItem(ClosureMenuItem(type.title) { [weak self] in self?.applyBlock(at: block) { NoteBlockEditing.turn($0, into: type, in: $1) } })
        }
        turnInto.submenu = turnMenu
        // Media (build 131) can't turn into text or be coloured.
        let isMedia = block.kind == .media
        if !isMedia { menu.addItem(turnInto) }
        let colour = NSMenuItem(title: "Colour", action: nil, keyEquivalent: "")
        let colourMenu = NSMenu()
        colourMenu.addItem(NSMenuItem.sectionHeader(title: "Text colour"))
        colourMenu.addItem(ClosureMenuItem("Default") { [weak self] in self?.applyBlock(at: block) { NoteBlockEditing.colour($0, name: nil, background: false, in: $1) } })
        for name in NoteColors.names {
            colourMenu.addItem(ClosureMenuItem(name.capitalized, swatch: NoteColorPalette.text(name)) { [weak self] in
                self?.applyBlock(at: block) { NoteBlockEditing.colour($0, name: name, background: false, in: $1) } })
        }
        colourMenu.addItem(NSMenuItem.sectionHeader(title: "Background"))
        colourMenu.addItem(ClosureMenuItem("Default background") { [weak self] in self?.applyBlock(at: block) { NoteBlockEditing.colour($0, name: nil, background: true, in: $1) } })
        for name in NoteColors.names {
            colourMenu.addItem(ClosureMenuItem(name.capitalized + " background", swatch: NoteColorPalette.background(name)) { [weak self] in
                self?.applyBlock(at: block) { NoteBlockEditing.colour($0, name: name, background: true, in: $1) } })
        }
        colour.submenu = colourMenu
        if !isMedia { menu.addItem(colour); menu.addItem(.separator()) }
        let duplicate = ClosureMenuItem("Duplicate") { [weak self] in self?.applyBlock(at: block) { NoteBlockEditing.duplicate($0, in: $1) } }
        duplicate.keyEquivalent = "d"; duplicate.keyEquivalentModifierMask = .command
        menu.addItem(duplicate)
        menu.addItem(ClosureMenuItem("Delete") { [weak self] in self?.applyBlock(at: block) { NoteBlockEditing.delete($0, in: $1) } })
        menu.addItem(ClosureMenuItem("Copy as Markdown") { [weak self] in
            guard let self else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(NoteBlockEditing.markdown(of: block, in: self.string), forType: .string)
        })
        if let targets = noteTargets?(), !targets.isEmpty {
            let move = NSMenuItem(title: "Move to another note", action: nil, keyEquivalent: "")
            let moveMenu = NSMenu()
            for (id, title) in targets {
                moveMenu.addItem(ClosureMenuItem(title) { [weak self] in
                    guard let self else { return }
                    let markdown = NoteBlockEditing.markdown(of: block, in: self.string)
                    if self.moveBlockToNote?(markdown, id) == true { self.applyBlock(at: block) { NoteBlockEditing.delete($0, in: $1) } }
                })
            }
            move.submenu = moveMenu
            menu.addItem(move)
        }
        if block.kind == .table {
            menu.addItem(.separator())
            // Row and column actions act on the cell last edited in the grid (or the caret's cell when the
            // Markdown shows), and leave a grid a grid.
            let start = block.range.location
            menu.addItem(ClosureMenuItem("Add Row Below") { [weak self] in self?.tableMenuEdit(start) { NoteTableEditing.addRow(below: $0, in: $1) } })
            menu.addItem(ClosureMenuItem("Add Column Right") { [weak self] in self?.tableMenuEdit(start) { NoteTableEditing.addColumn(right: $0, in: $1) } })
            menu.addItem(ClosureMenuItem("Remove Row") { [weak self] in self?.tableMenuEdit(start) { NoteTableEditing.removeRow(at: $0, in: $1) } })
            menu.addItem(ClosureMenuItem("Remove Column") { [weak self] in self?.tableMenuEdit(start) { NoteTableEditing.removeColumn(at: $0, in: $1) } })
            let header = NoteTableEditing.Table(markdown: (string as NSString).substring(with: block.range))?.hasHeader ?? true
            let item = ClosureMenuItem("Header Row") { [weak self] in self?.tableMenuEdit(start) { NoteTableEditing.toggleHeader(at: $0, in: $1) } }
            item.state = header ? .on : .off
            menu.addItem(item)
            menu.addItem(ClosureMenuItem("Edit as Markdown") { [weak self] in self?.editTableAsMarkdown(start) })
        }
        menu.addItem(.separator())
        // Build 132: AI on this block.
        let ask = ClosureMenuItem("Ask AI…") { [weak self] in self?.openAI(.ask(""), block: block) }
        ask.keyEquivalent = "j"; ask.keyEquivalentModifierMask = .command
        ask.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
        menu.addItem(ask)
        if !isMedia {
            let actions = NSMenuItem(title: "AI actions", action: nil, keyEquivalent: "")
            actions.submenu = aiActionsMenu(selection: block.range, block: block, includesAsk: false)
            menu.addItem(actions)
        }
        menu.autoenablesItems = false
        return menu
    }

    /// Applies a block command to the block, re-found in the current text by its start.
    func applyBlock(at block: NoteBlock, _ command: (NoteBlock, String) -> NoteEdit?) {
        guard let current = blocks.first(where: { $0.range.location == block.range.location }) ?? blocks.first(where: { NSLocationInRange(block.range.location, $0.range) }),
              let edit = command(current, string) else { return }
        apply(edit)
    }

    // MARK: Selection toolbar actions

    func applyToolbar(_ action: NoteSelectionToolbar.Action) {
        let selection = selectedRange()
        switch action {
        case .bold: apply(NoteEditing.toggleWrap(in: string, selection: selection, marker: "**"))
        case .italic: apply(NoteEditing.toggleWrap(in: string, selection: selection, marker: "*"))
        case .strike: apply(NoteEditing.toggleWrap(in: string, selection: selection, marker: "~~"))
        case .code: apply(NoteEditing.toggleWrap(in: string, selection: selection, marker: "`"))
        case .highlight: apply(NoteEditing.toggleWrap(in: string, selection: selection, marker: "=="))
        case .underline: apply(NoteEditing.toggleWrap(in: string, selection: selection, open: "<u>", close: "</u>"))
        case .link: apply(NoteEditing.link(in: string, selection: selection))
        case .equation: openEquationEditor(.new(range: selection, display: false), initial: (string as NSString).substring(with: selection))
        case .color(let name): if let edit = NoteEditing.colour(in: string, selection: selection, name: name, background: false) { apply(edit) }
        case .background(let name): if let edit = NoteEditing.colour(in: string, selection: selection, name: name, background: true) { apply(edit) }
        case .ai(let action): openAI(action, selection: selection.length > 0 ? selection : nil)
        case .aiMenu: showAIMenu(for: selection)
        case .turnInto(let type):
            if let block = blocks.last(where: { $0.range.location <= selection.location }), let edit = NoteBlockEditing.turn(block, into: type, in: string) { apply(edit) }
        }
    }
}

/// A menu item that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, swatch: NSColor? = nil, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
        if let swatch {
            image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
                swatch.setFill(); NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 3, yRadius: 3).fill(); return true
            }
        }
    }
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc func run() { handler() }
}

/// An entry in the "/" Date picker: a date, or a coursework due date (a mention when the coursework
/// has a source, so it links to it).
struct NoteDateItem: Equatable {
    let id: String
    let title: String
    let detail: String
    let symbol: String
    let markdown: String

    static func formatted(_ date: Date) -> String { date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().year()) }

    static func defaults(now: Date = Date()) -> [NoteDateItem] {
        let calendar = Calendar.current
        return [("Today", 0), ("Tomorrow", 1), ("Next week", 7)].map { title, days in
            let date = calendar.date(byAdding: .day, value: days, to: now) ?? now
            return NoteDateItem(id: "d-\(days)", title: title, detail: formatted(date), symbol: "calendar", markdown: formatted(date))
        }
    }
}
