import AppKit
import AVFoundation
import ImageIO
import PDFKit
import Quartz
import UniformTypeIdentifiers
import XCTest
import LCPContextCore
import LCPContextServices
@testable import LCPDesktop

/// A fictional page for bookmarks; counts fetches, and can be "offline".
final class FakeBookmarkFetcher: NoteBookmarkFetching, @unchecked Sendable {
    var calls: [URL] = []
    var offline = false
    func fetch(_ url: URL) async throws -> NoteBookmarkPage {
        calls.append(url)
        if offline { throw URLError(.notConnectedToInternet) }
        return NoteBookmarkPage(title: "Fictional Wave Society", description: "Standing waves, explained for a fictional course.",
                                icon: NoteMediaEditorTests.png(width: 16, height: 16), iconName: "favicon.png")
    }
    func fetchData(_ url: URL, limit: Int) async throws -> (data: Data, name: String, mediaType: String?) {
        calls.append(url)
        if offline { throw URLError(.notConnectedToInternet) }
        return (NoteMediaEditorTests.png(width: 30, height: 30), "linked.png", "image/png")
    }
}

/// The editor's media source over a temporary library.
@MainActor
final class TestMediaSource: NoteMediaSource {
    let repository: ContextRepository
    let lectureID = UUID()
    var lectureURL: URL?
    let fake = FakeBookmarkFetcher()
    var fetcher: NoteBookmarkFetching { fake }
    init(repository: ContextRepository) { self.repository = repository }
    func assetData(_ asset: NoteAsset) -> Data? {
        try? repository.payloadData(PayloadReference(sha256: asset.sha256, byteCount: asset.byteCount ?? 0, mediaType: asset.mediaType))
    }
    func store(_ prepared: NoteAssetImport.Prepared) throws -> NoteAsset { try NoteAssetImport.store(prepared, in: repository) }
    func lectures() -> [(id: UUID, title: String, detail: String)] { [(lectureID, "Lecture · Fictional Waves", "Dec 2")] }
    func lectureTitle(_ id: UUID) -> String? { id == lectureID ? "Lecture · Fictional Waves" : nil }
    func lectureAudioURL(_ id: UUID) -> URL? { id == lectureID ? lectureURL : nil }
    func cueStart(_ citation: SourceCitation) -> Double? { citation.sourceID == lectureID ? 3.5 : nil }
}

/// Build 131: media in the editor and in print. Generated media only.
@MainActor
final class NoteMediaEditorTests: XCTestCase {
    private var windows: [NSWindow] = []
    private var roots: [URL] = []
    private var notices: [String] = []
    override func tearDown() {
        windows.forEach { $0.close() }; windows = []
        roots.forEach { try? FileManager.default.removeItem(at: $0) }; roots = []
        super.tearDown()
    }

    nonisolated static func png(width: Int, height: Int) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.1, green: 0.6, blue: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let out = NSMutableData()
        let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return out as Data
    }

    static func jpegWithLocation() -> Data {
        let image = NSBitmapImageRep(data: png(width: 24, height: 24))!.cgImage!
        let out = NSMutableData()
        let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 10.0, kCGImagePropertyGPSLatitudeRef: "N"]] as CFDictionary)
        CGImageDestinationFinalize(destination)
        return out as Data
    }

    /// A short generated tone (never a microphone).
    static func tone(seconds: Double, to url: URL) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let frames = AVAudioFrameCount(8_000 * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for i in 0..<Int(frames) { buffer.floatChannelData![0][i] = Float(sin(Double(i) * 2 * .pi * 440 / 8_000) * 0.2) }
        try file.write(from: buffer)
    }

    private func setUp(_ text: String = "") throws -> (NoteTextView, TestMediaSource, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-media-editor-\(UUID())")
        roots.append(root)
        let repository = try ContextRepository(rootURL: root.appendingPathComponent("library"))
        let source = TestMediaSource(repository: repository)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        windows.append(window)
        let view = NoteTextView.make(readOnly: false)
        view.frame = window.contentView!.bounds
        window.contentView!.addSubview(view)
        view.media = source
        view.onNotice = { [weak self] in self?.notices.append($0) }
        view.load(text)
        window.makeFirstResponder(view)
        view.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        view.restyle(force: true)
        return (view, source, root)
    }

    private func store(_ source: TestMediaSource, _ data: Data, name: String) throws -> NoteAsset {
        try NoteAssetImport.store(try NoteAssetImport.prepare(data, name: name), in: source.repository)
    }

    /// Ends the run-loop pass, so the next edit is its own undo step (as separate user actions are).
    private func settle() { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }

    private func pasteboard() -> NSPasteboard { NSPasteboard(name: NSPasteboard.Name("lcp-test-\(UUID().uuidString)")) }

    // MARK: Import

    func testPasteAndDropImportImagesAndFiles() throws {
        let (view, source, root) = try setUp("Fictional lab notes")
        // A pasted screenshot (PNG data).
        let board = pasteboard()
        board.clearContents()
        board.setData(Self.png(width: 40, height: 20), forType: .png)
        view.pasteMarkdown(from: board)
        settle()
        let lines = view.string.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 2, "The image goes on a line of its own")
        guard case .embed(let pasted, _)? = NoteMedia.block(line: lines[1]) else { return XCTFail(view.string) }
        XCTAssertEqual(pasted.name, "Pasted image.png")
        XCTAssertNotNil(source.assetData(pasted), "Stored as a payload")
        XCTAssertTrue(view.noteLayout.presentation.drawn.values.contains { if case .media = $0 { return true }; return false })
        // Dropped files from Finder: a photo (location removed) and a CSV (a card).
        let photo = root.appendingPathComponent("IMG_0042.jpg"), csv = root.appendingPathComponent("readings.csv")
        try Self.jpegWithLocation().write(to: photo)
        try Data("t,x\n0,1\n".utf8).write(to: csv)
        XCTAssertTrue(view.acceptableDragTypes.contains(.fileURL))
        let drop = pasteboard()
        drop.clearContents()
        drop.writeObjects([photo as NSURL, csv as NSURL])
        XCTAssertTrue(view.importMedia(from: drop, at: 3), "What a drop does at its location")
        settle()
        let blocks = view.string.components(separatedBy: "\n").compactMap { NoteMedia.block(line: $0) }
        XCTAssertEqual(blocks.count, 3)
        guard case .embed(let dropped, _) = blocks[0], case .file(let card, _) = blocks[1] else { return XCTFail(view.string) }
        XCTAssertEqual(card.name, "readings.csv")
        XCTAssertFalse(NoteAssetImport.hasLocation(try XCTUnwrap(source.assetData(dropped))), "The photo's location was removed")
        XCTAssertTrue(notices.contains("Location data was removed from “IMG_0042.jpg”."))
        // Over the cap: refused with a reason, nothing inserted.
        let huge = root.appendingPathComponent("huge.mov")
        FileManager.default.createFile(atPath: huge.path, contents: nil)
        let handle = try FileHandle(forWritingTo: huge)
        try handle.truncate(atOffset: UInt64(NoteAssetImport.maximumBytes + 1))
        try handle.close()
        let before = view.string
        view.importFiles([huge], at: 0)
        XCTAssertEqual(view.string, before)
        XCTAssertTrue(notices.last?.contains("32 MB") == true, notices.last ?? "")
        // One undo removes a paste.
        view.undoManager?.undo()
        XCTAssertEqual(view.string.components(separatedBy: "\n").compactMap { NoteMedia.block(line: $0) }.count, 1)
    }

    // MARK: Drawing and Markdown

    func testEveryKindDrawsAndTheMarkdownStaysAsWritten() throws {
        let (view, source, root) = try setUp()
        let image = try store(source, Self.png(width: 80, height: 40), name: "tank.png")
        let pdf = try store(source, NotePDF.render(title: "Fictional handout", subtitle: "", body: "Page one."), name: "handout.pdf")
        let toneURL = root.appendingPathComponent("tone.caf")
        try Self.tone(seconds: 1, to: toneURL)
        let audio = try store(source, try Data(contentsOf: toneURL), name: "tone.caf")
        let bookmark = NoteBookmark(title: "Fictional Wave Society", url: "https://example.org/waves", description: "Standing waves.")
        let body = [NoteMedia.markdown(.embed(image, caption: "Ripple tank")), "", NoteMedia.markdown(.file(pdf, label: "handout.pdf")), "",
                    NoteMedia.markdown(.embed(audio, caption: "")), "", NoteMedia.markdown(.lecture(source.lectureID, title: "Lecture · Fictional Waves")),
                    "", bookmark.markdown, "", "End."].joined(separator: "\n")
        view.load(body)
        view.restyle(force: true)
        XCTAssertEqual(view.string, body, "Drawing never changes the text")
        let kinds = view.mediaEntries().map { entry -> String in
            switch entry.item.content { case .image: "image"; case .file: "file"; case .audio: "audio"; case .video: "video"; case .lecture: "lecture"; case .bookmark: "bookmark" }
        }
        XCTAssertEqual(kinds, ["image", "file", "audio", "lecture", "bookmark"])
        guard case .image(_, _, let drawn)? = view.mediaEntries().first?.item.content else { return XCTFail() }
        XCTAssertNotNil(drawn, "The image is decoded from its payload")
        XCTAssertNotNil(view.mediaState.views.keys.first { $0.hasPrefix("audio-") }, "An inline audio player")
        // Block tools: each is a media block; Copy as Markdown keeps the lcp-asset link.
        let blocks = view.blocks.filter { $0.kind == .media }
        XCTAssertEqual(blocks.count, 5)
        XCTAssertEqual(NoteBlockEditing.markdown(of: blocks[0], in: body), NoteMedia.markdown(.embed(image, caption: "Ripple tank")))
        let menu = view.blockMenu(for: blocks[0], index: view.blocks.firstIndex(of: blocks[0])!)
        XCTAssertNil(menu.items.first { $0.title == "Turn into" }, "Turn into doesn't apply to media")
        XCTAssertNotNil(menu.items.first { $0.title == "Duplicate" })
        XCTAssertNotNil(menu.items.first { $0.title == "Copy as Markdown" })
        // Expand the PDF card's preview.
        view.togglePDFPreview(blocks[1].range.location, expanded: true)
        XCTAssertNotNil(view.mediaState.views.keys.first { $0.hasPrefix("pdf-") }, "An inline PDFKit preview")
        XCTAssertEqual(view.string, body)
    }

    func testMediaBlocksMoveDuplicateAndDelete() throws {
        let (view, source, _) = try setUp()
        let image = try store(source, Self.png(width: 20, height: 20), name: "dot.png")
        let line = NoteMedia.markdown(.embed(image, caption: "Dot"))
        let text = "Intro paragraph.\n\n" + line + "\n\nOutro paragraph."
        view.load(text)
        let blocks = NoteBlockEditing.blocks(in: text)
        XCTAssertEqual(blocks.map(\.kind), [.paragraph, .media, .paragraph])
        // A media line next to a paragraph is still its own block.
        XCTAssertEqual(NoteBlockEditing.blocks(in: "Text above\n" + line).map(\.kind), [.paragraph, .media])
        // Drag (the same move the handle makes) to the top.
        let moved = try XCTUnwrap(NoteBlockEditing.move(1, toGap: 0, in: text))
        view.apply(moved)
        settle()
        XCTAssertTrue(view.string.hasPrefix(line + "\n\nIntro paragraph."), view.string)
        view.undoManager?.undo()
        XCTAssertEqual(view.string, text)
        view.apply(NoteBlockEditing.duplicate(blocks[1], in: text))
        XCTAssertEqual(view.string.components(separatedBy: line).count - 1, 2)
        view.undoManager?.undo()
        view.apply(NoteBlockEditing.delete(blocks[1], in: text))
        XCTAssertEqual(view.string, "Intro paragraph.\n\nOutro paragraph.")
    }

    // MARK: Image controls

    func testResizeAndCaptionAreStoredAndUndoable() throws {
        let (view, source, _) = try setUp()
        let image = try store(source, Self.png(width: 600, height: 300), name: "wide.png")
        let line = NoteMedia.markdown(.embed(image, caption: ""))
        view.load("Above\n\n" + line)
        view.restyle(force: true)
        let start = ("Above\n\n" as NSString).length
        let before = try XCTUnwrap(view.mediaEntries().first)
        view.updateMediaHover(at: NSPoint(x: before.frame.minX + 40, y: before.frame.minY + 40))
        XCTAssertEqual(view.mediaState.hovered, start)
        XCTAssertEqual(view.mediaControls(start).map(\.0), [.resizeLeft, .resizeRight, .caption, .more])
        view.resizeMedia(at: start, width: 240)
        settle()
        XCTAssertTrue(view.string.hasSuffix("&width=240)"), view.string)
        XCTAssertEqual(view.mediaEntries().first?.item.imageRect(in: before.frame).width, 240)
        view.beginCaptionEdit(start)
        XCTAssertNotNil(view.mediaState.captionField)
        view.endCaptionEdit("A fictional wave tank")
        settle()
        XCTAssertEqual(NoteMedia.block(line: view.string.components(separatedBy: "\n").last!),
                       .embed(NoteAsset(sha256: image.sha256, name: image.name, mediaType: image.mediaType, byteCount: image.byteCount, width: 240),
                              caption: "A fictional wave tank"))
        view.undoManager?.undo()
        XCTAssertTrue(view.string.hasSuffix("&width=240)"))
        view.undoManager?.undo()
        XCTAssertEqual(view.string, "Above\n\n" + line)
        // The "⋯" menu.
        XCTAssertEqual(view.mediaMenu(start).items.map(\.title).filter { !$0.isEmpty }, ["Replace…", "Download…", "Show in Finder", "Copy", "Delete"])
    }

    func testQuickLookAndOpenUseATemporaryCopy() throws {
        let (view, source, root) = try setUp()
        let data = Self.png(width: 10, height: 10)
        let asset = try store(source, data, name: "chart.png")
        let url = try XCTUnwrap(view.temporaryFile(asset))
        XCTAssertTrue(url.path.hasPrefix(NoteAssetFiles.folder.path))
        XCTAssertFalse(url.path.hasPrefix(root.path), "Never the library's payload store")
        XCTAssertEqual(url.lastPathComponent, "chart.png")
        XCTAssertEqual(try Data(contentsOf: url), data)
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o400, "Read-only")
        view.quickLook(asset)
        XCTAssertEqual(view.mediaState.quickLookURL, url)
        QLPreviewPanelClose()
    }

    private func QLPreviewPanelClose() { if QLPreviewPanel.sharedPreviewPanelExists() { QLPreviewPanel.shared()?.orderOut(nil) } }

    // MARK: Lectures

    func testLectureEmbedByReferenceAndTimestampsSeek() throws {
        let (view, source, root) = try setUp("Fictional notes\n")
        let audio = root.appendingPathComponent("lecture.caf")
        try Self.tone(seconds: 10, to: audio)
        source.lectureURL = audio
        let payloadsBefore = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("library/payloads").path).count
        view.insertMedia([.lecture(source.lectureID, title: "Lecture · Fictional Waves")], at: 0)
        XCTAssertTrue(view.string.contains("[Lecture · Fictional Waves](lcp://recording/\(source.lectureID.uuidString))"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("library/payloads").path).count, payloadsBefore,
                       "By reference: nothing is copied into the library")
        view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
        view.insertText("\nAt [0:05] the fictional demo starts.", replacementRange: view.selectedRange())
        view.restyle(force: true)
        let player = try XCTUnwrap(view.lecturePlayer(source.lectureID), "An inline player for the recording")
        let stamp = (view.string as NSString).range(of: "[0:05]")
        XCTAssertNotNil(view.textStorage?.attribute(.link, at: stamp.location + 1, effectiveRange: nil), "The timestamp is a link")
        view.clicked(onLink: URL(string: "lcp-time:5")!, at: stamp.location + 1)
        XCTAssertEqual(view.mediaState.lastSeek?.lecture, source.lectureID)
        XCTAssertEqual(view.mediaState.lastSeek?.seconds, 5)
        let seeked = expectation(description: "seeked")
        func poll(_ n: Int) {
            if abs(player.currentTime().seconds - 5) < 0.6 || n == 0 { seeked.fulfill(); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { poll(n - 1) }
        }
        poll(30)
        wait(for: [seeked], timeout: 5)
        XCTAssertEqual(player.currentTime().seconds, 5, accuracy: 0.6)
        player.pause()
        // A transcript moment cited in the note plays the embedded lecture from its cue; the citation is unchanged.
        let citation = SourceCitation(classID: UUID(), sourceKind: "transcript", sourceID: source.lectureID, revisionID: UUID(),
                                      payloadSHA256: String(repeating: "0", count: 64), locator: .cues(start: 0, end: 0), label: "Moment")
        XCTAssertTrue(view.playCitation(citation))
        XCTAssertEqual(view.mediaState.lastSeek?.seconds, 3.5)
        // "@" on a recording embeds it.
        XCTAssertEqual(NoteMedia.lectures(in: view.string), [source.lectureID])
    }

    // MARK: Bookmarks

    func testBookmarksFetchOnlyAfterTheClickAndFallBackOffline() throws {
        let (view, source, _) = try setUp("Reading:\n")
        let board = pasteboard()
        board.clearContents()
        board.setString("https://example.org/waves", forType: .string)
        view.pasteMarkdown(from: board)
        XCTAssertEqual(view.string, "Reading:\nhttps://example.org/waves")
        XCTAssertTrue(source.fake.calls.isEmpty, "No network on paste")
        XCTAssertTrue(view.isBookmarkOfferShown, "Create bookmark is offered")
        let done = expectation(description: "bookmark")
        view.createBookmark { done.fulfill() }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(source.fake.calls.first, URL(string: "https://example.org/waves"))
        let lines = view.string.components(separatedBy: "\n")
        XCTAssertEqual(lines[1], "> [!BOOKMARK] [Fictional Wave Society](https://example.org/waves)")
        XCTAssertEqual(lines[2], "> Standing waves, explained for a fictional course.")
        XCTAssertTrue(lines[3].hasPrefix("> ![](lcp-asset:"), "The icon is stored as an asset")
        guard case .bookmark(let bookmark)? = NoteMedia.block(line: lines[1], following: Array(lines.dropFirst(2))) else { return XCTFail() }
        XCTAssertNotNil(source.assetData(try XCTUnwrap(bookmark.icon)))
        // Offline: the link stays as it was.
        source.fake.offline = true
        view.load("https://example.org/offline")
        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.offerBookmark(for: NSRange(location: 0, length: ("https://example.org/offline" as NSString).length))
        let failed = expectation(description: "offline")
        view.createBookmark { failed.fulfill() }
        wait(for: [failed], timeout: 5)
        XCTAssertEqual(view.string, "https://example.org/offline")
        XCTAssertTrue(notices.last?.contains("the link is kept") == true)
        // Text that isn't a bare link isn't offered.
        view.load("")
        let prose = pasteboard()
        prose.clearContents()
        prose.setString("See https://example.org for more", forType: .string)
        view.pasteMarkdown(from: prose)
        XCTAssertFalse(view.isBookmarkOfferShown)
    }

    // MARK: Print

    func testThePDFIncludesImagesCardsLecturesAndBookmarks() throws {
        let (_, source, _) = try setUp()
        let image = try store(source, Self.png(width: 200, height: 100), name: "tank.png")
        let file = try store(source, Data("t,x\n".utf8), name: "readings.csv")
        let body = ["Before the media.", NoteMedia.markdown(.embed(image, caption: "Fictional tank photo")),
                    NoteMedia.markdown(.file(file, label: "readings.csv")),
                    NoteMedia.markdown(.lecture(source.lectureID, title: "Lecture · Fictional Waves")),
                    NoteBookmark(title: "Fictional Wave Society", url: "https://example.org/waves", description: "Standing waves.").markdown,
                    "After the media."].joined(separator: "\n\n")
        let data = NotePDF.render(title: "Fictional media", subtitle: "", body: NotePDF.printableBody(body) { _ in nil }, media: source)
        let document = try XCTUnwrap(PDFDocument(data: data))
        let text = try XCTUnwrap(document.string)
        for expected in ["Fictional tank photo", "readings.csv", "Lecture · Fictional Waves", "Fictional Wave Society", "https://example.org/waves", "After the media."] {
            XCTAssertTrue(text.contains(expected), "\(expected) in:\n\(text)")
        }
        XCTAssertFalse(text.contains("lcp-asset"), "No asset link is printed")
        XCTAssertFalse(text.contains("lcp://"))
        // Page 1 shows the image: its colour is on the rendered page.
        let page = try XCTUnwrap(document.page(at: 0))
        let bounds = page.bounds(for: .mediaBox)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(bounds.width), pixelsHigh: Int(bounds.height),
                                                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor.white.setFill(); bounds.fill()
        page.draw(with: .mediaBox, to: NSGraphicsContext.current!.cgContext)
        NSGraphicsContext.restoreGraphicsState()
        var teal = 0
        for x in stride(from: 0, to: bitmap.pixelsWide, by: 4) {
            for y in stride(from: 0, to: bitmap.pixelsHigh, by: 4) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if color.greenComponent > 0.45, color.redComponent < 0.3, color.blueComponent > 0.35, color.blueComponent < 0.65 { teal += 1 }
            }
        }
        XCTAssertGreaterThan(teal, 100, "The image is drawn on page 1")
    }
}
