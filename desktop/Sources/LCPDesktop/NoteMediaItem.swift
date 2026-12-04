import AppKit
import LCPContextCore
import LCPContextServices
import UniformTypeIdentifiers

// Build 131: media blocks in notes, as drawn by the editor, read views and print.

/// What the editor needs from the library for media: asset bytes, lectures, and storing imports.
@MainActor
protocol NoteMediaSource: AnyObject {
    func assetData(_ asset: NoteAsset) -> Data?
    func store(_ prepared: NoteAssetImport.Prepared) throws -> NoteAsset
    /// The class's recordings that can be embedded: (id, title, detail).
    func lectures() -> [(id: UUID, title: String, detail: String)]
    func lectureTitle(_ id: UUID) -> String?
    func lectureAudioURL(_ id: UUID) -> URL?
    /// Where a transcript-moment citation starts, in seconds, when the note can play its lecture.
    func cueStart(_ citation: SourceCitation) -> Double?
    var fetcher: NoteBookmarkFetching { get }
}

/// The library's media for one class's notes.
@MainActor
final class NoteMediaLibrary: NoteMediaSource {
    weak var model: WorkspaceModel?
    let classID: UUID
    let fetcher: NoteBookmarkFetching

    static var shared: [UUID: NoteMediaLibrary] = [:]
    /// Synthetic previews only: a fictional page instead of the network.
    static var previewFetcher: NoteBookmarkFetching?

    init(model: WorkspaceModel, classID: UUID, fetcher: NoteBookmarkFetching = NoteBookmarkFetcher()) {
        self.model = model; self.classID = classID; self.fetcher = fetcher
    }

    func assetData(_ asset: NoteAsset) -> Data? {
        if let cached = NoteMediaCache.data[asset.sha256] { return cached }
        guard let repository = model?.repository else { return nil }
        let reference = repository.state.activityRevisions.lazy.flatMap { $0.assets ?? [] }.first { $0.sha256 == asset.sha256 }
            ?? asset.byteCount.map { PayloadReference(sha256: asset.sha256, byteCount: $0, mediaType: asset.mediaType) }
        guard let reference, let data = try? repository.payloadData(reference) else { return nil }
        NoteMediaCache.remember(data, for: asset.sha256)
        return data
    }

    func store(_ prepared: NoteAssetImport.Prepared) throws -> NoteAsset {
        guard let repository = model?.repository else { throw DesktopUIError.message("Open the local library before adding media.") }
        let asset = try NoteAssetImport.store(prepared, in: repository)
        NoteMediaCache.remember(prepared.data, for: asset.sha256)
        return asset
    }

    func lectures() -> [(id: UUID, title: String, detail: String)] {
        guard let state = model?.state else { return [] }
        return state.recordings.filter { $0.classID == classID && !$0.retired && !$0.isRemovedByUser }
            .sorted { ($0.capturedAt ?? .distantPast) > ($1.capturedAt ?? .distantPast) }
            .map { ($0.id, Self.title($0), $0.capturedAt?.formatted(date: .abbreviated, time: .shortened) ?? "Lecture") }
    }

    static func title(_ recording: LectureRecording) -> String {
        if let date = recording.capturedAt { return "Lecture · " + date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()) }
        return "Lecture · " + (recording.filename as NSString).deletingPathExtension
    }

    func lectureTitle(_ id: UUID) -> String? { model?.state.recordings.first { $0.id == id }.map(Self.title) }

    func lectureAudioURL(_ id: UUID) -> URL? {
        guard let path = model?.state.recordings.first(where: { $0.id == id })?.localAudioPath, path.hasPrefix("/"),
              FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    func cueStart(_ citation: SourceCitation) -> Double? {
        guard citation.sourceKind == "transcript", case .cues(let start, _) = citation.locator,
              let revision = model?.state.transcriptRevisions.first(where: { $0.id == citation.revisionID }),
              revision.cues.indices.contains(start) else { return nil }
        return revision.cues[start].start
    }
}

/// Decoded media, shared by every editor (small; assets are content-addressed, so never stale).
@MainActor
enum NoteMediaCache {
    static var data: [String: Data] = [:]
    static var images: [String: NSImage] = [:]
    private static var bytes = 0

    static func remember(_ value: Data, for sha: String) {
        guard value.count <= 8 * 1_024 * 1_024 else { return }
        if bytes + value.count > 96 * 1_024 * 1_024 { data.removeAll(); images.removeAll(); bytes = 0 }
        data[sha] = value
        bytes += value.count
    }

    static func image(_ asset: NoteAsset, source: NoteMediaSource?) -> NSImage? {
        if let image = images[asset.sha256] { return image }
        guard let data = source?.assetData(asset) else { return nil }
        let image: NSImage?
        if asset.isPDF, let rep = NSPDFImageRep(data: data) {
            rep.currentPage = 0
            let page = NSImage(size: rep.bounds.size)
            page.addRepresentation(rep)
            image = page
        } else {
            image = NSImage(data: data)
        }
        if let image { images[asset.sha256] = image }
        return image
    }
}

/// Copies of assets for Quick Look, Open, Show in Finder and the players: in a private temporary
/// folder, never the library's payload store, so nothing outside LCP can change a payload.
enum NoteAssetFiles {
    static var folder: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("LCP Note Media", isDirectory: true)
    }

    static func temporaryCopy(of data: Data, asset: NoteAsset) throws -> URL {
        let directory = folder.appendingPathComponent(asset.sha256, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var name = NoteAssetImport.cleanName(asset.name, fallback: "File")
        if (name as NSString).pathExtension.isEmpty, let ext = UTType(mimeType: asset.mediaType)?.preferredFilenameExtension { name += "." + ext }
        let url = directory.appendingPathComponent(name)
        if let existing = try? Data(contentsOf: url), existing == data { return url }
        try? FileManager.default.removeItem(at: url)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: url.path)
        return url
    }
}

/// One media block as drawn: its size for a column width, and how it draws there.
final class NoteMediaItem: @unchecked Sendable {
    enum Content {
        case image(NoteAsset, caption: String, image: NSImage?)
        case file(NoteAsset, label: String, expanded: Bool)
        case audio(NoteAsset, caption: String)
        case video(NoteAsset, caption: String)
        case lecture(UUID, title: String, available: Bool)
        case bookmark(NoteBookmark, icon: NSImage?)
    }

    let content: Content
    let block: NoteMedia.Block
    /// The editor shows players and buttons; read views and print draw labelled boxes.
    let interactive: Bool
    /// Room for a caption being added (an empty caption takes no space otherwise).
    let reservesCaption: Bool
    /// A width being dragged (the stored width changes on release).
    let liveWidth: CGFloat?
    let font: NSFont

    static let cardHeight: CGFloat = 54
    static let audioHeight: CGFloat = 82
    static let lectureHeight: CGFloat = 112
    static let pdfPreviewHeight: CGFloat = 440
    static let bookmarkHeight: CGFloat = 78

    init(content: Content, block: NoteMedia.Block, interactive: Bool, reservesCaption: Bool = false, liveWidth: CGFloat? = nil, font: NSFont) {
        self.content = content; self.block = block; self.interactive = interactive
        self.reservesCaption = reservesCaption; self.liveWidth = liveWidth; self.font = font
    }

    var captionFont: NSFont { .systemFont(ofSize: max(10, font.pointSize - 2)) }

    var caption: String {
        switch content {
        case .image(_, let caption, _), .audio(_, let caption), .video(_, let caption): caption
        default: ""
        }
    }

    private var captionHeight: CGFloat {
        caption.isEmpty && !reservesCaption ? 0 : ceil(captionFont.ascender - captionFont.descender) + 8
    }

    /// The image's drawn size in a column.
    func imageSize(width column: CGFloat) -> CGSize {
        guard case .image(let asset, _, let image) = content else { return .zero }
        let natural = image?.size ?? CGSize(width: 320, height: 180)
        var width = liveWidth ?? asset.width.map(CGFloat.init) ?? min(column, max(40, natural.width))
        width = max(40, min(column, width))
        let ratio = natural.width > 0 ? natural.height / natural.width : 0.5625
        return CGSize(width: width.rounded(), height: (width * ratio).rounded())
    }

    func videoSize(width column: CGFloat) -> CGSize {
        let width = min(column, 640)
        return CGSize(width: width.rounded(), height: (width * 9 / 16).rounded())
    }

    func height(width: CGFloat) -> CGFloat {
        switch content {
        case .image: imageSize(width: width).height + captionHeight
        case .file(let asset, _, let expanded): Self.cardHeight + (asset.isPDF && expanded && interactive ? Self.pdfPreviewHeight + 8 : 0)
        case .audio: (interactive ? Self.audioHeight : Self.cardHeight) + captionHeight
        case .video: (interactive ? videoSize(width: width).height : Self.cardHeight) + captionHeight
        case .lecture: Self.lectureHeight
        case .bookmark: Self.bookmarkHeight
        }
    }

    // MARK: Geometry (relative to the block's top-left)

    func imageRect(in rect: NSRect) -> NSRect {
        let size = imageSize(width: rect.width)
        return NSRect(x: rect.minX, y: rect.minY, width: size.width, height: size.height)
    }

    /// Where a live player (or the PDF preview) sits.
    func playerRect(in rect: NSRect) -> NSRect? {
        switch content {
        case .audio: return NSRect(x: rect.minX + 10, y: rect.minY + 28, width: min(rect.width, 560) - 20, height: 44)
        case .video: let size = videoSize(width: rect.width); return NSRect(x: rect.minX, y: rect.minY, width: size.width, height: size.height)
        case .lecture: return NSRect(x: rect.minX + 12, y: rect.minY + 56, width: min(rect.width, 620) - 24, height: 44)
        case .file(let asset, _, let expanded) where asset.isPDF && expanded:
            return NSRect(x: rect.minX, y: rect.minY + Self.cardHeight + 8, width: rect.width, height: Self.pdfPreviewHeight)
        default: return nil
        }
    }

    enum CardButton: String, CaseIterable { case quickLook = "Quick Look", open = "Open", showInFinder = "Show in Finder", preview = "Preview" }

    /// A file card's buttons, right-aligned.
    func cardButtons(in rect: NSRect) -> [(CardButton, NSRect)] {
        guard interactive, case .file(let asset, _, let expanded) = content else { return [] }
        var buttons: [CardButton] = [.quickLook, .open, .showInFinder]
        if asset.isPDF { buttons.insert(.preview, at: 0) }
        var x = rect.minX + min(rect.width, 9_999) - 10
        var out: [(CardButton, NSRect)] = []
        for button in buttons.reversed() {
            let title = button == .preview ? (expanded ? "Hide Preview" : "Preview") : button.rawValue
            let width = ceil((title as NSString).size(withAttributes: [.font: Self.buttonFont]).width) + 16
            x -= width
            out.insert((button, NSRect(x: x, y: rect.minY + (Self.cardHeight - 24) / 2, width: width, height: 24)), at: 0)
            x -= 6
        }
        return out
    }

    func captionRect(in rect: NSRect) -> NSRect {
        let top: CGFloat
        let width: CGFloat
        switch content {
        case .image: let size = imageSize(width: rect.width); top = size.height; width = size.width
        case .audio: top = interactive ? Self.audioHeight : Self.cardHeight; width = min(rect.width, 560)
        case .video: top = interactive ? videoSize(width: rect.width).height : Self.cardHeight; width = videoSize(width: rect.width).width
        default: return .zero
        }
        return NSRect(x: rect.minX, y: rect.minY + top + 3, width: max(120, width), height: ceil(captionFont.ascender - captionFont.descender) + 4)
    }

    static let buttonFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)

    // MARK: Drawing

    func draw(in rect: NSRect) {
        switch content {
        case .image(let asset, _, let image):
            let box = imageRect(in: rect)
            if let image {
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).addClip()
                if asset.isPDF { NSColor.white.setFill(); box.fill() }
                image.draw(in: box, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
                NSGraphicsContext.restoreGraphicsState()
            } else {
                placeholder(box, symbol: "photo", text: "This image isn't in this library.")
            }
            drawCaption(in: rect)
        case .file(let asset, let label, _):
            drawCard(NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: Self.cardHeight),
                     icon: NSWorkspace.shared.icon(for: UTType(mimeType: asset.mediaType) ?? .data),
                     title: label.isEmpty ? asset.name : label, detail: Self.detail(asset, kind: asset.isPDF ? "PDF" : "File"))
            for (button, frame) in cardButtons(in: rect) {
                let expanded: Bool = { if case .file(_, _, let e) = content { return e }; return false }()
                pill(button == .preview ? (expanded ? "Hide Preview" : "Preview") : button.rawValue, in: frame)
            }
            if case .file(_, _, true) = content, asset.isPDF, interactive, let preview = playerRect(in: rect) {
                NSColor.textColor.withAlphaComponent(0.04).setFill()
                NSBezierPath(roundedRect: preview, xRadius: 6, yRadius: 6).fill()
            }
        case .audio(let asset, _) where !interactive:
            drawCard(NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: Self.cardHeight),
                     icon: NSWorkspace.shared.icon(for: UTType(mimeType: asset.mediaType) ?? .audio),
                     title: asset.name, detail: Self.detail(asset, kind: "Audio"))
            drawCaption(in: rect)
        case .audio(let asset, _):
            let card = NSRect(x: rect.minX, y: rect.minY, width: min(rect.width, 560), height: Self.audioHeight)
            cardBackground(card)
            let title = NSAttributedString(string: asset.name, attributes: [.font: NSFont.systemFont(ofSize: font.pointSize - 2, weight: .semibold), .foregroundColor: NSColor.labelColor])
            symbol("waveform", in: NSRect(x: card.minX + 10, y: card.minY + 6, width: 14, height: 14))
            title.draw(with: NSRect(x: card.minX + 30, y: card.minY + 5, width: card.width - 40, height: 18), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            if !interactive {
                NSAttributedString(string: "Audio · " + Self.detail(asset, kind: "Audio"), attributes: [.font: captionFont, .foregroundColor: NSColor.secondaryLabelColor])
                    .draw(at: NSPoint(x: card.minX + 30, y: card.minY + 30))
            }
            drawCaption(in: rect)
        case .video(let asset, _):
            if interactive {
                let box = playerRect(in: rect) ?? rect
                NSColor.black.setFill()
                NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
            } else {
                drawCard(NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: Self.cardHeight),
                         icon: NSWorkspace.shared.icon(for: UTType(mimeType: asset.mediaType) ?? .movie),
                         title: asset.name, detail: Self.detail(asset, kind: "Video"))
            }
            drawCaption(in: rect)
        case .lecture(_, let title, let available):
            let card = NSRect(x: rect.minX, y: rect.minY, width: min(rect.width, 620), height: Self.lectureHeight)
            cardBackground(card)
            let disc = NSRect(x: card.minX + 12, y: card.minY + 12, width: 26, height: 26)
            NSColor.controlAccentColor.setFill()
            NSBezierPath(ovalIn: disc).fill()
            let play = NSBezierPath()
            play.move(to: NSPoint(x: disc.minX + 10, y: disc.minY + 7)); play.line(to: NSPoint(x: disc.minX + 19, y: disc.midY))
            play.line(to: NSPoint(x: disc.minX + 10, y: disc.maxY - 7)); play.close()
            NSColor.white.setFill(); play.fill()
            NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: font.pointSize, weight: .semibold), .foregroundColor: NSColor.labelColor])
                .draw(with: NSRect(x: card.minX + 46, y: card.minY + 10, width: card.width - 58, height: 20), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            let detail = available ? "Class recording · embedded by reference" : "Class recording · not on this Mac"
            NSAttributedString(string: detail, attributes: [.font: captionFont, .foregroundColor: NSColor.secondaryLabelColor])
                .draw(at: NSPoint(x: card.minX + 46, y: card.minY + 31))
            if !interactive || !available {
                NSAttributedString(string: interactive ? "The recording's audio isn't available here." : "Plays in LCP: timestamps in this note start it at that moment.",
                                   attributes: [.font: captionFont, .foregroundColor: NSColor.tertiaryLabelColor])
                    .draw(at: NSPoint(x: card.minX + 14, y: card.minY + 60))
            }
        case .bookmark(let bookmark, let icon):
            let card = NSRect(x: rect.minX, y: rect.minY, width: min(rect.width, 620), height: Self.bookmarkHeight)
            cardBackground(card)
            var x = card.minX + 14
            if let icon {
                icon.draw(in: NSRect(x: x, y: card.minY + 12, width: 16, height: 16), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                x += 24
            }
            NSAttributedString(string: bookmark.title.isEmpty ? bookmark.url : bookmark.title,
                               attributes: [.font: NSFont.systemFont(ofSize: font.pointSize - 1, weight: .semibold), .foregroundColor: NSColor.labelColor])
                .draw(with: NSRect(x: x, y: card.minY + 10, width: card.maxX - x - 14, height: 20), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            NSAttributedString(string: bookmark.description, attributes: [.font: captionFont, .foregroundColor: NSColor.secondaryLabelColor])
                .draw(with: NSRect(x: card.minX + 14, y: card.minY + 32, width: card.width - 28, height: 18), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            NSAttributedString(string: bookmark.url, attributes: [.font: captionFont, .foregroundColor: interactive ? NSColor.tertiaryLabelColor : NSColor.secondaryLabelColor])
                .draw(with: NSRect(x: card.minX + 14, y: card.minY + 52, width: card.width - 28, height: 18), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }

    static func detail(_ asset: NoteAsset, kind: String) -> String {
        let size = asset.byteCount.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }
        let type = UTType(mimeType: asset.mediaType)?.localizedDescription ?? kind
        return [type, size].compactMap { $0 }.joined(separator: " · ")
    }

    private func drawCaption(in rect: NSRect) {
        guard !caption.isEmpty else { return }
        let box = captionRect(in: rect)
        NSAttributedString(string: caption, attributes: [.font: captionFont, .foregroundColor: NSColor.secondaryLabelColor])
            .draw(with: box, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    private func cardBackground(_ card: NSRect) {
        let path = NSBezierPath(roundedRect: card.insetBy(dx: 0.5, dy: 0.5), xRadius: 7, yRadius: 7)
        NSColor.textColor.withAlphaComponent(0.03).setFill(); path.fill()
        NSColor.separatorColor.setStroke(); path.lineWidth = 1; path.stroke()
    }

    private func drawCard(_ card: NSRect, icon: NSImage, title: String, detail: String) {
        cardBackground(card)
        icon.draw(in: NSRect(x: card.minX + 10, y: card.minY + 11, width: 32, height: 32), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: font.pointSize - 1, weight: .semibold), .foregroundColor: NSColor.labelColor])
            .draw(with: NSRect(x: card.minX + 52, y: card.minY + 9, width: card.width - 52 - (interactive ? 330 : 12), height: 20), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        NSAttributedString(string: detail, attributes: [.font: captionFont, .foregroundColor: NSColor.secondaryLabelColor])
            .draw(with: NSRect(x: card.minX + 52, y: card.minY + 29, width: card.width - 52 - (interactive ? 330 : 12), height: 18), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    private func pill(_ title: String, in frame: NSRect) {
        NSColor.textColor.withAlphaComponent(0.06).setFill()
        NSBezierPath(roundedRect: frame, xRadius: 6, yRadius: 6).fill()
        let text = NSAttributedString(string: title, attributes: [.font: Self.buttonFont, .foregroundColor: NSColor.labelColor])
        let size = text.size()
        text.draw(at: NSPoint(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2))
    }

    private func placeholder(_ box: NSRect, symbol name: String, text: String) {
        NSColor.textColor.withAlphaComponent(0.05).setFill()
        NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
        NSAttributedString(string: text, attributes: [.font: captionFont, .foregroundColor: NSColor.secondaryLabelColor])
            .draw(at: NSPoint(x: box.minX + 12, y: box.midY - 8))
    }

    private func symbol(_ name: String, in box: NSRect, tint: NSColor = .secondaryLabelColor) {
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: box.height, weight: .regular).applying(.init(paletteColors: [tint]))) else { return }
        image.draw(in: box, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}
