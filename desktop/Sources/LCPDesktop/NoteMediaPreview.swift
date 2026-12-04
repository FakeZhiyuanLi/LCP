import AppKit
import AVFoundation
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
import LCPContextCore
import LCPContextServices

/// Synthetic previews only (`--demo` with a temporary profile): a fictional page for bookmarks, so
/// a preview never reaches the network.
struct PreviewBookmarkFetcher: NoteBookmarkFetching {
    func fetch(_ url: URL) async throws -> NoteBookmarkPage {
        NoteBookmarkPage(title: "Fictional Wave Society — Standing waves", description: "A fictional explainer on nodes, antinodes and harmonics.",
                         icon: SyntheticMedia.icon(), iconName: "favicon.png")
    }
    func fetchData(_ url: URL, limit: Int) async throws -> (data: Data, name: String, mediaType: String?) {
        (SyntheticMedia.rippleTank(width: 480, height: 270), "linked-image.png", "image/png")
    }
}

/// Generated, fictional media for previews (never a camera, microphone or real file).
enum SyntheticMedia {
    static func png(width: Int, height: Int, draw: (CGContext) -> Void) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        draw(context)
        let out = NSMutableData()
        let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return out as Data
    }

    /// A drawn "ripple tank": concentric waves from two sources.
    static func rippleTank(width: Int = 1200, height: Int = 675) -> Data {
        png(width: width, height: height) { context in
            let colors = [CGColor(red: 0.05, green: 0.22, blue: 0.38, alpha: 1), CGColor(red: 0.10, green: 0.48, blue: 0.62, alpha: 1)] as CFArray
            let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1])!
            context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
            for (cx, cy) in [(0.35, 0.5), (0.65, 0.5)] {
                for ring in 1...18 {
                    let r = CGFloat(ring) * CGFloat(width) * 0.028
                    context.setStrokeColor(CGColor(red: 0.7, green: 0.92, blue: 1, alpha: max(0.06, 0.55 - CGFloat(ring) * 0.028)))
                    context.setLineWidth(CGFloat(width) / 400)
                    context.strokeEllipse(in: CGRect(x: CGFloat(width) * cx - r, y: CGFloat(height) * cy - r, width: r * 2, height: r * 2))
                }
                context.setFillColor(CGColor(red: 1, green: 0.85, blue: 0.3, alpha: 1))
                context.fillEllipse(in: CGRect(x: CGFloat(width) * cx - 8, y: CGFloat(height) * cy - 8, width: 16, height: 16))
            }
        }
    }

    static func icon() -> Data {
        png(width: 32, height: 32) { context in
            context.setFillColor(CGColor(red: 0.15, green: 0.45, blue: 0.85, alpha: 1))
            context.fillEllipse(in: CGRect(x: 0, y: 0, width: 32, height: 32))
            context.setStrokeColor(.white); context.setLineWidth(3)
            context.move(to: CGPoint(x: 5, y: 16))
            for x in stride(from: 5, through: 27, by: 1) { context.addLine(to: CGPoint(x: CGFloat(x), y: 16 + 7 * sin(CGFloat(x - 5) / 22 * 2 * .pi))) }
            context.strokePath()
        }
    }

    /// A one-page fictional handout as PDF.
    @MainActor static func handout() -> Data {
        NotePDF.render(title: "Fictional Lab 4: Standing Waves", subtitle: "*PHY 1 · Fictional handout*",
                       body: "## Goal\nMeasure the wavelength of a fictional standing wave.\n\n## Steps\n1. Set the generator to 60 Hz.\n2. Mark the nodes.\n3. Record $\\lambda = 2L/n$.\n\n| Harmonic | Nodes |\n| --- | --- |\n| 1 | 2 |\n| 2 | 3 |")
    }

    /// A short generated tone (never a microphone).
    static func tone(seconds: Double, to url: URL) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 22_050, channels: 1)!
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 22_050, AVNumberOfChannelsKey: 1]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames = AVAudioFrameCount(22_050 * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for i in 0..<Int(frames) {
            let t = Double(i) / 22_050
            buffer.floatChannelData![0][i] = Float(sin(t * 2 * .pi * 220) * 0.15 * (0.6 + 0.4 * sin(t * 2 * .pi * 0.5)))
        }
        try file.write(from: buffer)
    }

    /// A short generated video: a wave moving across the frame.
    static func video(to url: URL, seconds: Int = 3) async throws {
        let width = 480, height = 270, fps: Int32 = 15
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<(Int(fps) * seconds) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            guard let buffer else { continue }
            CVPixelBufferLockBaseAddress(buffer, [])
            let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                                    bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)!
            context.setFillColor(CGColor(red: 0.06, green: 0.12, blue: 0.22, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.setStrokeColor(CGColor(red: 0.45, green: 0.85, blue: 1, alpha: 1))
            context.setLineWidth(4)
            let phase = Double(frame) / Double(fps) * 2 * .pi
            context.move(to: CGPoint(x: 0, y: Double(height) / 2))
            for x in stride(from: 0, through: width, by: 4) {
                context.addLine(to: CGPoint(x: Double(x), y: Double(height) / 2 + 60 * sin(Double(x) / Double(width) * 4 * .pi - phase)))
            }
            context.strokePath()
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: fps))
        }
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }
}

extension WorkspaceModel {
    /// Synthetic previews only: a fictional note with every kind of media, in this temporary library.
    func seedSyntheticMediaNote(for course: ClassEnrollment) async -> ActivityEntry? {
        guard allowsSyntheticDiagnostics, let repository else { return nil }
        if let existing = state.activities.first(where: { $0.classID == course.id && $0.title == "🎞️ Fictional Wave Lab" }) { return existing }
        NoteMediaLibrary.previewFetcher = PreviewBookmarkFetcher()
        do {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-synthetic-media-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            func store(_ data: Data, _ name: String) throws -> NoteAsset {
                try NoteAssetImport.store(try NoteAssetImport.prepare(data, name: name), in: repository)
            }
            var tank = try store(SyntheticMedia.rippleTank(), "ripple-tank.png")
            tank.width = 420
            let handout = try store(SyntheticMedia.handout(), "Fictional Lab 4 handout.pdf")
            let toneURL = folder.appendingPathComponent("fictional-tone.m4a")
            try SyntheticMedia.tone(seconds: 12, to: toneURL)
            let tone = try store(Data(contentsOf: toneURL), "Fictional tone, 220 Hz.m4a")
            let videoURL = folder.appendingPathComponent("wave.mov")
            try await SyntheticMedia.video(to: videoURL)
            let video = try store(Data(contentsOf: videoURL), "Fictional travelling wave.mov")
            let icon = try store(SyntheticMedia.icon(), "favicon.png")
            let lectureID = try seedSyntheticTranscript(for: course, approximate: false, daysAgo: 1)
            let lectureTitle = state.recordings.first { $0.id == lectureID }.map(NoteMediaLibrary.title) ?? "Lecture"
            let bookmark = NoteBookmark(title: "Fictional Wave Society — Standing waves", url: "https://example.org/fictional-waves",
                                        description: "A fictional explainer on nodes, antinodes and harmonics.", icon: icon)
            let body = [
                "Notes from the fictional wave lab, with the handout, a recording and a photo.",
                "",
                NoteMedia.markdown(.embed(tank, caption: "Ripple tank: two sources, interference fringes (fictional)")),
                "",
                "## Handout",
                NoteMedia.markdown(.file(handout, label: handout.name)),
                "",
                "## Sound and video",
                NoteMedia.markdown(.embed(tone, caption: "The generator's tone")),
                "",
                NoteMedia.markdown(.embed(video, caption: "A travelling wave, slowed down")),
                "",
                "## Lecture",
                NoteMedia.markdown(.lecture(lectureID, title: lectureTitle)),
                "- [0:03] Welcome back; binary heaps recap",
                "- [0:12] Heapify builds a heap in linear time",
                "- [1:05] Priority queues for the fictional print jobs",
                "",
                "## Reading",
                bookmark.markdown,
                "",
                "Paste a link here to bookmark it:",
                "",
                "",
                "## Next week",
                "Bring the fictional data sheet and the ripple tank photo.",
                "",
                "",
                "",
            ].joined(separator: "\n")
            let note = ActivityEntry(classID: course.id, title: "🎞️ Fictional Wave Lab", body: body, eventAt: Date(), recordedAt: Date())
            try repository.update { $0.activities.append(note) }
            adoptRepositoryState()
            return state.activities.first { $0.id == note.id }
        } catch {
            FileHandle.standardError.write(Data("LCP synthetic media note failed: \(error)\n".utf8))
            return nil
        }
    }

    /// Synthetic previews only: media states for screenshots.
    static func driveSyntheticMediaEditor(_ state: String) {
        func find(_ view: NSView) -> NoteTextView? {
            if let text = view as? NoteTextView, text.isEditable { return text }
            return view.subviews.lazy.compactMap(find).first
        }
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.frame.width >= 900 }), let content = window.contentView,
              let editor = find(content) else { return }
        window.makeKeyAndOrderFront(nil)
        editor.restyle(force: true)
        let entries = editor.mediaEntries()
        func entry(_ match: (NoteMediaItem.Content) -> Bool) -> (character: Int, item: NoteMediaItem, frame: NSRect)? { entries.first { match($0.item.content) } }
        func scroll(to rect: NSRect, top: CGFloat = 120) {
            editor.scroll(NSPoint(x: 0, y: max(0, rect.minY - top)))
        }
        switch state {
        case "image":
            window.makeFirstResponder(nil)
            guard let image = entry({ if case .image = $0 { return true }; return false }) else { return }
            scroll(to: image.frame, top: 60)
            editor.updateMediaHover(at: NSPoint(x: image.frame.minX + 60, y: image.frame.minY + 60))
        case "pdf":
            window.makeFirstResponder(nil)
            guard let file = entry({ if case .file = $0 { return true }; return false }) else { return }
            editor.togglePDFPreview(file.character, expanded: true)
            if let frame = editor.mediaEntries().first(where: { $0.character == file.character })?.frame { scroll(to: frame, top: 40) }
        case "players":
            window.makeFirstResponder(nil)
            guard let audio = entry({ if case .audio = $0 { return true }; return false }) else { return }
            scroll(to: audio.frame, top: 60)
        case "lecture":
            window.makeFirstResponder(nil)
            guard let lecture = entry({ if case .lecture = $0 { return true }; return false }) else { return }
            scroll(to: lecture.frame, top: 80)
            let stamp = (editor.string as NSString).range(of: "[0:12]")
            if stamp.location != NSNotFound { _ = editor.playTimestamp(at: stamp.location + 1) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { editor.lecturePlayer(editor.mediaState.lastSeek?.lecture ?? UUID())?.pause() }
        case "bookmark":
            guard let bookmark = entry({ if case .bookmark = $0 { return true }; return false }) else { return }
            scroll(to: bookmark.frame, top: 140)
            // Paste a link at the end: the offer appears; nothing is fetched.
            window.makeFirstResponder(editor)
            let prompt = (editor.string as NSString).range(of: "Paste a link here to bookmark it:")
            editor.setSelectedRange(NSRange(location: NSMaxRange(prompt) + 1, length: 0))
            let board = NSPasteboard(name: NSPasteboard.Name("lcp-preview-\(UUID().uuidString)"))
            board.clearContents()
            board.setString("https://example.org/fictional-harmonics", forType: .string)
            editor.scroll(NSPoint(x: 0, y: max(0, bookmark.frame.minY - 360)))
            editor.pasteMarkdown(from: board)
        case "picker":
            window.makeFirstResponder(editor)
            let ns = editor.string as NSString
            let target = ns.range(of: "Paste a link here to bookmark it:")
            editor.scrollRangeToVisible(target)
            let end = NSMaxRange(target)
            editor.setSelectedRange(NSRange(location: end, length: 0))
            editor.insertText("\n", replacementRange: editor.selectedRange())
            if let bookmark = entry({ if case .bookmark = $0 { return true }; return false }) {
                editor.scroll(NSPoint(x: 0, y: max(0, bookmark.frame.minY - 300)))
            }
            // What "/" Image opens.
            editor.openImagePicker(at: editor.selectedRange().location)
        default: break
        }
    }
}
