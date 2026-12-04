import AppKit
import AVKit
import PDFKit
import Quartz
import SwiftUI
import UniformTypeIdentifiers
import LCPContextCore
import LCPContextServices

// Build 131: media in the editor — players and the PDF preview as live views over their blocks,
// image hover controls (resize, caption, "⋯"), Quick Look and Open on temporary copies, import by
// paste, drop and the "/" pickers, lecture timestamps, and web bookmarks on request.

/// The editor's live media views and media state (one per text view).
@MainActor
final class NoteMediaState {
    var views: [String: NSView] = [:]
    var hovered: Int?
    var captionField: NSTextField?
    var captionDelegate: NoteMediaCaptionDelegate?
    var quickLookURL: URL?
    var bookmarkOffer: (range: NSRange, url: URL)?
    /// Tests and previews: the last timestamp played (lecture, seconds).
    var lastSeek: (lecture: UUID, seconds: Double)?
    var picker: NSPopover?
    /// Each bookmark fetch the editor started (tests check none happen on paste).
    var bookmarkFetches = 0
}

final class NoteMediaCaptionDelegate: NSObject, NSTextFieldDelegate {
    var commit: ((String?) -> Void)?
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) { commit?((control as? NSTextField)?.stringValue); return true }
        if selector == #selector(NSResponder.cancelOperation(_:)) { commit?(nil); return true }
        return false
    }
    func controlTextDidEndEditing(_ notification: Notification) { commit?((notification.object as? NSTextField)?.stringValue) }
}

extension NoteTextView {
    // MARK: Blocks

    /// The media blocks drawn now: their first character, item and frame in view coordinates.
    func mediaEntries() -> [(character: Int, item: NoteMediaItem, frame: NSRect)] {
        noteLayout.presentation.drawn.compactMap { character, glyph -> (Int, NoteMediaItem, NSRect)? in
            guard case .media(let item) = glyph, let (rect, _) = noteLayout.rect(forDrawnCharacter: character) else { return nil }
            return (character, item, rect.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y))
        }.sorted { $0.0 < $1.0 }
    }

    /// The media block starting at a character: its range in the text and what it holds.
    func mediaBlock(at character: Int) -> (range: NSRange, block: NoteMedia.Block)? {
        guard let block = NoteBlockEditing.blocks(in: string).first(where: { $0.kind == .media && $0.range.location == character }) else { return nil }
        let ns = string as NSString
        let lines = ns.substring(with: block.range).components(separatedBy: "\n")
        guard let media = NoteMedia.block(line: lines[0], following: Array(lines.dropFirst())) else { return nil }
        return (block.range, media)
    }

    /// Replaces a media block's Markdown (caption, width, a replaced file) as one undoable edit.
    func replaceMedia(at character: Int, with block: NoteMedia.Block) {
        guard let (range, _) = mediaBlock(at: character) else { return }
        let markdown = NoteMedia.markdown(block)
        apply(NoteEdit(range: range, replacement: markdown, selection: NSRange(location: range.location + (markdown as NSString).length, length: 0)))
    }

    // MARK: Live views

    /// Places players and PDF previews over their blocks, creating and removing them as needed.
    func layoutMediaViews() {
        guard isEditable else { return }
        var wanted: Set<String> = []
        var seen: [String: Int] = [:]
        for (_, item, frame) in mediaEntries() {
            guard let box = item.playerRect(in: frame) else { continue }
            let base: String
            switch item.content {
            case .audio(let asset, _): base = "audio-\(asset.sha256)"
            case .video(let asset, _): base = "video-\(asset.sha256)"
            case .lecture(let id, _, true): base = "lecture-\(id.uuidString)"
            case .file(let asset, _, true) where asset.isPDF: base = "pdf-\(asset.sha256)"
            default: continue
            }
            let key = base + "-\(seen[base, default: 0])"
            seen[base, default: 0] += 1
            wanted.insert(key)
            let view = mediaState.views[key] ?? makeMediaView(for: item)
            guard let view else { continue }
            if view.superview !== self { addSubview(view); mediaState.views[key] = view }
            if view.frame != box { view.frame = box }
        }
        for (key, view) in mediaState.views where !wanted.contains(key) {
            (view as? AVPlayerView)?.player?.pause()
            view.removeFromSuperview()
            mediaState.views[key] = nil
        }
    }

    private func makeMediaView(for item: NoteMediaItem) -> NSView? {
        switch item.content {
        case .audio(let asset, _), .video(let asset, _):
            guard let data = media?.assetData(asset), let url = try? NoteAssetFiles.temporaryCopy(of: data, asset: asset) else { return nil }
            let view = AVPlayerView()
            view.player = AVPlayer(url: url)
            view.controlsStyle = .inline
            view.showsFullScreenToggleButton = asset.isVideo
            view.setAccessibilityLabel((asset.isVideo ? "Video: " : "Audio: ") + asset.name)
            return view
        case .lecture(let id, let title, _):
            guard let url = media?.lectureAudioURL(id) else { return nil }
            let view = AVPlayerView()
            view.player = AVPlayer(url: url)
            view.controlsStyle = .inline
            view.setAccessibilityLabel("Lecture recording: " + title)
            return view
        case .file(let asset, _, _):
            guard let data = media?.assetData(asset), let document = PDFDocument(data: data) else { return nil }
            let view = PDFView()
            view.document = document
            view.autoScales = true
            view.displayMode = .singlePageContinuous
            view.setAccessibilityLabel("Preview of " + asset.name)
            return view
        default: return nil
        }
    }

    /// The player for an embedded lecture (the first embed of it in this note).
    func lecturePlayer(_ id: UUID) -> AVPlayer? { (mediaState.views["lecture-\(id.uuidString)-0"] as? AVPlayerView)?.player }

    // MARK: Timestamps

    /// Plays an embedded lecture from a moment.
    func seekLecture(_ id: UUID, to seconds: Double) {
        mediaState.lastSeek = (id, seconds)
        guard let player = lecturePlayer(id) else {
            onNotice?("This lecture's audio isn't on this Mac, so it can't play from \(NoteMedia.timestampLabel(seconds)).")
            return
        }
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        player.play()
    }

    /// A click on `[12:34]`: the lecture embedded nearest above it plays from that moment.
    func playTimestamp(at location: Int) -> Bool {
        guard let stamp = NoteMedia.timestamps(in: string).first(where: { NSLocationInRange(location, $0.range) }),
              let lecture = NoteMedia.lecture(forTimestampAt: location, in: string) else { return false }
        seekLecture(lecture, to: stamp.seconds)
        return true
    }

    /// A transcript-moment citation in a note that embeds its lecture plays the lecture from that moment.
    func playCitation(_ citation: SourceCitation) -> Bool {
        guard NoteMedia.lectures(in: string).contains(citation.sourceID), let start = media?.cueStart(citation) else { return false }
        seekLecture(citation.sourceID, to: start)
        return true
    }

    // MARK: Hover controls

    func updateMediaHover(at point: NSPoint) {
        let hovered = mediaEntries().first { entry in
            guard case .image = entry.item.content else { return false }
            return entry.item.imageRect(in: entry.frame).insetBy(dx: -12, dy: -4).contains(point)
        }?.character
        if hovered != mediaState.hovered { mediaState.hovered = hovered; needsDisplay = true }
    }

    enum MediaControl: Equatable { case resizeLeft, resizeRight, caption, more }

    /// The hovered image's controls: resize handles at its sides, Caption and "⋯" at its top right.
    func mediaControls(_ character: Int) -> [(MediaControl, NSRect)] {
        guard let entry = mediaEntries().first(where: { $0.character == character }), case .image = entry.item.content else { return [] }
        let image = entry.item.imageRect(in: entry.frame)
        let handle = CGSize(width: 6, height: min(48, image.height * 0.4))
        let more = NSRect(x: image.maxX - 34, y: image.minY + 8, width: 26, height: 22)
        let caption = NSRect(x: more.minX - 70, y: more.minY, width: 64, height: 22)
        return [(.resizeLeft, NSRect(x: image.minX + 6, y: image.midY - handle.height / 2, width: handle.width, height: handle.height)),
                (.resizeRight, NSRect(x: image.maxX - 12, y: image.midY - handle.height / 2, width: handle.width, height: handle.height)),
                (.caption, caption), (.more, more)]
    }

    func drawMediaControls() {
        guard isEditable, let character = mediaState.hovered else { return }
        for (control, rect) in mediaControls(character) {
            switch control {
            case .resizeLeft, .resizeRight:
                let path = NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3)
                NSColor.black.withAlphaComponent(0.55).setFill(); path.fill()
                NSColor.white.withAlphaComponent(0.9).setStroke(); path.lineWidth = 1; path.stroke()
            case .caption, .more:
                let path = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)
                NSColor.black.withAlphaComponent(0.6).setFill(); path.fill()
                let title = control == .caption ? "Caption" : "⋯"
                let text = NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .semibold), .foregroundColor: NSColor.white])
                let size = text.size()
                text.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
            }
        }
    }

    // MARK: Clicks

    /// Media clicks: hover controls, an image (Quick Look), a file card's buttons, a bookmark (opens it).
    func handleMediaClick(at point: NSPoint, event: NSEvent?) -> Bool {
        if let character = mediaState.hovered {
            for (control, rect) in mediaControls(character) where rect.insetBy(dx: -4, dy: -4).contains(point) {
                switch control {
                case .resizeLeft, .resizeRight: trackResize(character, control: control, from: point, event: event)
                case .caption: beginCaptionEdit(character)
                case .more: showMediaMenu(character, at: rect)
                }
                return true
            }
        }
        guard let entry = mediaEntries().first(where: { $0.frame.contains(point) }) else { return false }
        switch entry.item.content {
        case .image(let asset, _, _):
            if entry.item.imageRect(in: entry.frame).contains(point) { quickLook(asset); return true }
            if entry.item.captionRect(in: entry.frame).contains(point) { beginCaptionEdit(entry.character); return true }
        case .file(let asset, _, let expanded):
            for (button, rect) in entry.item.cardButtons(in: entry.frame) where rect.contains(point) {
                switch button {
                case .quickLook: quickLook(asset)
                case .open: openAsset(asset)
                case .showInFinder: showInFinder(asset)
                case .preview: togglePDFPreview(entry.character, expanded: !expanded)
                }
                return true
            }
            return entry.item.playerRect(in: entry.frame)?.contains(point) != true
        case .bookmark(let bookmark, _):
            if let url = URL(string: bookmark.url), ["http", "https"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
            return true
        case .audio, .video, .lecture:
            return entry.item.playerRect(in: entry.frame)?.contains(point) != true
        }
        return true
    }

    func togglePDFPreview(_ character: Int, expanded: Bool) {
        guard let (_, block) = mediaBlock(at: character) else { return }
        let key = NoteMedia.markdown(block)
        if expanded { styler.expandedPDFs.insert(key) } else { styler.expandedPDFs.remove(key) }
        restyle(force: true)
    }

    // MARK: Resize

    /// Stores an image's width (points) in its link as one undoable edit.
    func resizeMedia(at character: Int, width: Int?) {
        guard let (_, block) = mediaBlock(at: character) else { return }
        replaceMedia(at: character, with: NoteMedia.setWidth(width, of: block))
    }

    private func trackResize(_ character: Int, control: MediaControl, from start: NSPoint, event: NSEvent?) {
        guard let entry = mediaEntries().first(where: { $0.character == character }), let window, event != nil else { return }
        let startWidth = entry.item.imageRect(in: entry.frame).width
        let column = entry.frame.width
        var width = startWidth
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let point = convert(next.locationInWindow, from: nil)
            let delta = point.x - start.x
            width = max(40, min(column, startWidth + (control == .resizeRight ? delta : -delta))).rounded()
            if next.type == .leftMouseUp { break }
            styler.liveWidth = (character, width)
            restyle(force: true)
        }
        styler.liveWidth = nil
        resizeMedia(at: character, width: width >= column - 1 ? nil : Int(width))
    }

    // MARK: Caption

    func beginCaptionEdit(_ character: Int) {
        guard isEditable, let (_, block) = mediaBlock(at: character) else { return }
        endCaptionEdit(nil)
        styler.captionLine = character
        restyle(force: true)
        guard let entry = mediaEntries().first(where: { $0.character == character }) else { return }
        let field = NSTextField(string: { if case .embed(_, let caption) = block { return caption }; return "" }())
        field.placeholderString = "Write a caption…"
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = entry.item.captionFont
        field.textColor = .secondaryLabelColor
        field.frame = entry.item.captionRect(in: entry.frame).insetBy(dx: -2, dy: 0)
        field.setAccessibilityLabel("Caption")
        let delegate = NoteMediaCaptionDelegate()
        delegate.commit = { [weak self] value in self?.endCaptionEdit(value) }
        field.delegate = delegate
        mediaState.captionField = field
        mediaState.captionDelegate = delegate
        addSubview(field)
        window?.makeFirstResponder(field)
    }

    /// Ends caption editing; a value is written (as one undoable edit) unless it's unchanged.
    func endCaptionEdit(_ value: String?) {
        guard let field = mediaState.captionField, let character = styler.captionLine else { return }
        mediaState.captionField = nil
        mediaState.captionDelegate?.commit = nil
        mediaState.captionDelegate = nil
        field.delegate = nil
        field.removeFromSuperview()
        styler.captionLine = nil
        if let value, let (_, block) = mediaBlock(at: character), case .embed(_, let old) = block, old != value {
            replaceMedia(at: character, with: NoteMedia.setCaption(value.trimmingCharacters(in: .whitespacesAndNewlines), of: block))
        } else {
            restyle(force: true)
        }
        window?.makeFirstResponder(self)
    }

    // MARK: "⋯" menu, Quick Look, Open, Show in Finder

    func mediaMenu(_ character: Int) -> NSMenu {
        let menu = NSMenu(title: "Image")
        guard let (_, block) = mediaBlock(at: character), case .embed(let asset, _) = block else { return menu }
        menu.addItem(ClosureMenuItem("Replace…") { [weak self] in self?.chooseFiles(types: [.image, .pdf], multiple: false) { urls in
            guard let self, let url = urls.first, let new = self.importFile(url) else { return }
            var replaced = new
            replaced.width = asset.width
            if case .embed(_, let caption) = block { self.replaceMedia(at: character, with: .embed(replaced, caption: caption)) }
        } })
        menu.addItem(ClosureMenuItem("Download…") { [weak self] in self?.downloadAsset(asset) })
        menu.addItem(ClosureMenuItem("Show in Finder") { [weak self] in self?.showInFinder(asset) })
        menu.addItem(ClosureMenuItem("Copy") { [weak self] in self?.copyAsset(asset) })
        if asset.width != nil {
            menu.addItem(ClosureMenuItem("Full Width") { [weak self] in self?.resizeMedia(at: character, width: nil) })
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("Delete") { [weak self] in
            guard let self, let block = self.blocks.first(where: { $0.range.location == character }) else { return }
            self.apply(NoteBlockEditing.delete(block, in: self.string))
        })
        return menu
    }

    private func showMediaMenu(_ character: Int, at rect: NSRect) {
        mediaMenu(character).popUp(positioning: nil, at: NSPoint(x: rect.minX, y: rect.maxY + 2), in: self)
    }

    /// A temporary copy of an asset (never the payload itself).
    func temporaryFile(_ asset: NoteAsset) -> URL? {
        guard let data = media?.assetData(asset) else {
            onNotice?("“\(asset.name)” isn't in this library.")
            return nil
        }
        do { return try NoteAssetFiles.temporaryCopy(of: data, asset: asset) }
        catch { onNotice?("“\(asset.name)” couldn't be copied for viewing."); return nil }
    }

    func quickLook(_ asset: NoteAsset) {
        guard let url = temporaryFile(asset) else { return }
        mediaState.quickLookURL = url
        guard let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible { panel.reloadData() } else { panel.makeKeyAndOrderFront(nil) }
    }

    func openAsset(_ asset: NoteAsset) {
        guard let url = temporaryFile(asset) else { return }
        NSWorkspace.shared.open(url)
    }

    func showInFinder(_ asset: NoteAsset) {
        guard let url = temporaryFile(asset) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func downloadAsset(_ asset: NoteAsset) {
        guard let data = media?.assetData(asset) else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = asset.name
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try data.write(to: url, options: .atomic) } catch { onNotice?("“\(asset.name)” couldn't be saved.") }
    }

    private func copyAsset(_ asset: NoteAsset) {
        guard let data = media?.assetData(asset) else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if let image = NSImage(data: data) { pasteboard.writeObjects([image]) }
        if let type = UTType(mimeType: asset.mediaType) { pasteboard.setData(data, forType: NSPasteboard.PasteboardType(type.identifier)) }
    }

    // MARK: Import

    /// Reads a file, removes a photo's location, stores it and returns the asset (or reports why not).
    @discardableResult
    func importFile(_ url: URL) -> NoteAsset? {
        let name = url.lastPathComponent
        do {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size <= NoteAssetImport.maximumBytes else { throw NoteAssetImport.Failure.tooLarge(name: name, bytes: size) }
            let data = try Data(contentsOf: url)
            return try importData(data, name: name, mediaType: nil)
        } catch {
            onNotice?(error.localizedDescription)
            return nil
        }
    }

    func importData(_ data: Data, name: String, mediaType: String?) throws -> NoteAsset {
        guard let media else { throw DesktopUIError.message("Open the local library before adding media.") }
        let prepared = try NoteAssetImport.prepare(data, name: name, mediaType: mediaType)
        var asset = try media.store(prepared)
        asset.byteCount = UInt64(prepared.data.count)
        if prepared.removedLocation { onNotice?("Location data was removed from “\(prepared.name)”.") }
        return asset
    }

    /// Inserts media on a line of its own at `location`, as one undoable edit.
    func insertMedia(_ blocks: [NoteMedia.Block], at location: Int) {
        guard !blocks.isEmpty else { return }
        let markdown = blocks.map(NoteMedia.markdown).joined(separator: "\n")
        let place = NoteMedia.insertion(markdown, at: location, in: string)
        apply(NoteEdit(range: place.range, replacement: place.replacement, selection: NSRange(location: place.caret, length: 0)))
    }

    /// Files from Finder (or a drop): images, audio and video inline, everything else as a card.
    func importFiles(_ urls: [URL], at location: Int) {
        let assets = urls.prefix(ChatAttachment.maximumCount).compactMap { importFile($0) }
        insertMedia(assets.map(NoteMedia.block(for:)), at: location)
    }

    /// Image data on a pasteboard (a screenshot, an image copied in a browser).
    static func pastedImage(_ pasteboard: NSPasteboard) -> (Data, String, String)? {
        let candidates: [(NSPasteboard.PasteboardType, String, String)] = [
            (NSPasteboard.PasteboardType(UTType.heic.identifier), "Pasted image.heic", "image/heic"),
            (.png, "Pasted image.png", "image/png"),
            (NSPasteboard.PasteboardType(UTType.jpeg.identifier), "Pasted image.jpg", "image/jpeg"),
            (NSPasteboard.PasteboardType(UTType.gif.identifier), "Pasted image.gif", "image/gif"),
        ]
        for (type, name, mime) in candidates { if let data = pasteboard.data(forType: type) { return (data, name, mime) } }
        if let tiff = pasteboard.data(forType: .tiff), let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) {
            return (png, "Pasted image.png", "image/png")
        }
        return nil
    }

    static func fileURLs(_ pasteboard: NSPasteboard) -> [URL] {
        (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    /// Paste or drop: files and images become media; returns false for text.
    func importMedia(from pasteboard: NSPasteboard, at location: Int) -> Bool {
        let files = Self.fileURLs(pasteboard)
        if !files.isEmpty { importFiles(files, at: location); return true }
        if let (data, name, type) = Self.pastedImage(pasteboard) {
            let text = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // Rich text that happens to carry a picture stays text; a copied image (with at most its URL) is an image.
            if text.isEmpty || URL(string: text)?.scheme?.hasPrefix("http") == true || pasteboard.data(forType: .rtf) == nil {
                do { insertMedia([.embed(try importData(data, name: name, mediaType: type), caption: "")], at: location) }
                catch { onNotice?(error.localizedDescription) }
                return true
            }
        }
        return false
    }

    // MARK: Bookmarks

    /// After a bare web link is pasted on a line of its own: offer a bookmark. Nothing is fetched yet.
    func offerBookmark(for range: NSRange) {
        let text = (string as NSString).substring(with: range)
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return }
        mediaState.bookmarkOffer = (range, url)
        let anchor = firstRect(forCharacterRange: NSRange(location: range.location, length: min(1, range.length)), actualRange: nil)
        popup.show(items: [NotePopupItem(id: "bookmark", title: "Create bookmark", detail: "Fetch the page's title and description",
                                         symbol: "bookmark", accessibilityLabel: "Create bookmark"),
                           NotePopupItem(id: "link", title: "Keep as link", detail: "Leave the link as it is", symbol: "link",
                                         accessibilityLabel: "Keep as link")],
                   title: "Paste", below: anchor, in: window) { [weak self] item in
            guard let self else { return }
            self.popup.hide()
            if item.id == "bookmark" { self.createBookmark() } else { self.mediaState.bookmarkOffer = nil }
        }
    }

    var isBookmarkOfferShown: Bool { mediaState.bookmarkOffer != nil && popup.isVisible }

    /// "Create bookmark": fetch the title, description and icon, then replace the link. Offline (or
    /// any failure) keeps the bare link.
    func createBookmark(completion: (() -> Void)? = nil) {
        guard let offer = mediaState.bookmarkOffer, let media else { completion?(); return }
        mediaState.bookmarkOffer = nil
        mediaState.bookmarkFetches += 1
        let fetcher = media.fetcher
        let url = offer.url
        Task { @MainActor [weak self] in
            defer { completion?() }
            let page: NoteBookmarkPage
            do { page = try await fetcher.fetch(url) } catch {
                self?.onNotice?("Couldn't reach \(url.host ?? "the page"), so the link is kept as it is.")
                return
            }
            guard let self, NSMaxRange(offer.range) <= (self.string as NSString).length,
                  (self.string as NSString).substring(with: offer.range) == url.absoluteString else { return }
            var icon: NoteAsset?
            if let data = page.icon, NSImage(data: data) != nil {
                icon = try? self.importData(data, name: page.iconName, mediaType: nil)
            }
            let bookmark = NoteBookmark(title: page.title, url: url.absoluteString, description: page.description, icon: icon)
            let markdown = bookmark.markdown
            // The link alone on its line becomes the bookmark; otherwise the bookmark goes below it.
            let ns = self.string as NSString
            let line = ns.lineRange(for: offer.range)
            var content = line
            while content.length > 0, [10, 13].contains(ns.character(at: NSMaxRange(content) - 1)) { content.length -= 1 }
            if ns.substring(with: content).trimmingCharacters(in: .whitespaces) == url.absoluteString {
                self.apply(NoteEdit(range: content, replacement: markdown, selection: NSRange(location: content.location + (markdown as NSString).length, length: 0)))
            } else {
                self.insertMedia([.bookmark(bookmark)], at: offer.range.location)
            }
        }
    }

    // MARK: Pickers

    func chooseFiles(types: [UTType], multiple: Bool, then done: @escaping ([URL]) -> Void) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = types
        panel.allowsMultipleSelection = multiple
        panel.canChooseDirectories = false
        if let window { panel.beginSheetModal(for: window) { response in if response == .OK { done(panel.urls) } } }
        else if panel.runModal() == .OK { done(panel.urls) }
    }

    /// "/" Image: Upload or Link, as in Notion.
    func openImagePicker(at location: Int) {
        mediaState.picker?.close()
        let popover = NSPopover()
        popover.behavior = .transient
        let picker = NoteImagePicker(upload: { [weak self, weak popover] in
            popover?.close()
            self?.chooseFiles(types: [.image, .pdf], multiple: false) { urls in self?.importFiles(urls, at: location) }
        }, embed: { [weak self, weak popover] link in
            popover?.close()
            self?.embedImage(from: link, at: location)
        })
        popover.contentViewController = NSHostingController(rootView: picker)
        popover.contentSize = NSSize(width: 360, height: 132)
        mediaState.picker = popover
        let anchor = firstRect(forCharacterRange: NSRange(location: max(0, min(location, (string as NSString).length - 1)), length: 0), actualRange: nil)
        let local = window.map { convert($0.convertFromScreen(anchor), from: nil) } ?? .zero
        popover.show(relativeTo: NSRect(x: local.minX, y: local.minY, width: 2, height: max(2, local.height)), of: self, preferredEdge: .maxY)
    }

    var isImagePickerShown: Bool { mediaState.picker?.isShown == true }

    /// "/" Image → Link: fetches the image when the student clicks Embed.
    func embedImage(from link: String, at location: Int) {
        guard let url = URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)), let media else { return }
        Task { @MainActor [weak self] in
            do {
                let fetched = try await media.fetcher.fetchData(url, limit: NoteAssetImport.maximumBytes)
                guard let self else { return }
                let asset = try self.importData(fetched.data, name: fetched.name, mediaType: fetched.mediaType?.hasPrefix("image/") == true ? fetched.mediaType : nil)
                self.insertMedia([.embed(asset, caption: "")], at: location)
            } catch {
                self?.onNotice?("The image couldn't be fetched. \(error.localizedDescription)")
            }
        }
    }

    /// "/" File, "/" Audio or video.
    func openFilePicker(at location: Int, audiovisual: Bool) {
        chooseFiles(types: audiovisual ? [.audiovisualContent, .audio, .movie] : [.item], multiple: true) { [weak self] urls in
            self?.importFiles(urls, at: location)
        }
    }

    /// "/" Lecture: the class's recordings, embedded by reference.
    func openLecturePicker(at location: Int) {
        let lectures = media?.lectures() ?? []
        guard !lectures.isEmpty else { onNotice?("This class has no recordings to embed yet."); return }
        let anchor = firstRect(forCharacterRange: NSRange(location: max(0, location - 1), length: 1), actualRange: nil)
        popup.show(items: lectures.map { NotePopupItem(id: $0.id.uuidString, title: $0.title, detail: $0.detail, symbol: "waveform",
                                                       accessibilityLabel: $0.title + ", " + $0.detail) },
                   title: "Embed a lecture", below: anchor, in: window) { [weak self] item in
            guard let self, let id = UUID(uuidString: item.id), let lecture = lectures.first(where: { $0.id == id }) else { return }
            self.popup.hide()
            self.insertMedia([.lecture(id, title: lecture.title)], at: location)
        }
    }
}

/// The "/" Image picker: Upload (choose a file) or Link (embed an image from a web address).
struct NoteImagePicker: View {
    enum Tab: String, CaseIterable { case upload = "Upload", link = "Link" }
    let upload: () -> Void
    let embed: (String) -> Void
    @State var tab: Tab = .upload
    @State private var link = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("", selection: $tab) { ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            switch tab {
            case .upload:
                Button(action: upload) { Text("Upload file").frame(maxWidth: .infinity) }
                    .controlSize(.large)
                Text("Or paste or drop an image into the note. Photos lose their location data.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            case .link:
                HStack {
                    TextField("Paste the image link…", text: $link).textFieldStyle(.roundedBorder).onSubmit { if !link.isEmpty { embed(link) } }
                    Button("Embed image") { embed(link) }.disabled(URL(string: link)?.scheme?.hasPrefix("http") != true)
                }
                Text("The image is fetched once, when you click Embed, and kept in the library.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(width: 360)
    }
}
