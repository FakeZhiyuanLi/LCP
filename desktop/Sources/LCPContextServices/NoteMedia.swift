import Foundation
import LCPContextCore

// Build 131: media in notes. Every form is ordinary Markdown on a line of its own, so search,
// agents and other tools read it as an image, a link or a quote:
//
//   ![caption](lcp-asset:<sha256>?name=photo.jpg&type=image/jpeg&size=48213&width=320)   image, audio, video
//   [notes.pdf](lcp-asset:<sha256>?name=notes.pdf&type=application/pdf&size=90210)        file card
//   [Lecture: Waves, Dec 2](lcp://recording/<recording UUID>)                              lecture, by reference
//   [12:34]                                                                                timestamp in a lecture
//   > [!BOOKMARK] [Page title](https://example.org/page)                                   web bookmark
//   > Description from the page.
//   > ![](lcp-asset:<sha256>?name=favicon.png&type=image/png&size=512)                     (its icon, optional)
//
// The bytes are content-addressed payloads in the library; the Markdown never holds a path.

/// A media payload linked from a note.
public struct NoteAsset: Equatable, Sendable {
    public var sha256: String
    public var name: String
    public var mediaType: String
    public var byteCount: UInt64?
    /// The width an image is shown at, in points (nil: the column width).
    public var width: Int?

    public init(sha256: String, name: String, mediaType: String, byteCount: UInt64? = nil, width: Int? = nil) {
        self.sha256 = sha256; self.name = name; self.mediaType = mediaType; self.byteCount = byteCount; self.width = width
    }

    public var isImage: Bool { mediaType.hasPrefix("image/") }
    public var isAudio: Bool { mediaType.hasPrefix("audio/") }
    public var isVideo: Bool { mediaType.hasPrefix("video/") }
    public var isPDF: Bool { mediaType == "application/pdf" }

    /// `lcp-asset:<sha256>?name=…&type=…&size=…&width=…`, with the parameters percent-encoded
    /// (everything but letters, digits and `-._~/` is escaped, so the link never ends early).
    public var url: String {
        var allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        func encode(_ value: String, slash: Bool = false) -> String {
            if slash { allowed.insert("/") } else { allowed.remove("/") }
            return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        }
        var query = "name=\(encode(name))&type=\(encode(mediaType, slash: true))"
        if let byteCount { query += "&size=\(byteCount)" }
        if let width { query += "&width=\(width)" }
        return "lcp-asset:\(sha256)?\(query)"
    }

    public init?(url: String) {
        guard url.hasPrefix("lcp-asset:") else { return nil }
        let rest = url.dropFirst("lcp-asset:".count)
        let parts = rest.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let sha = String(parts[0])
        guard sha.count == 64, sha.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        let items = parts.count > 1 ? (URLComponents(string: "x:?" + parts[1])?.queryItems ?? []) : []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        self.init(sha256: sha, name: value("name") ?? "file", mediaType: value("type") ?? "application/octet-stream",
                  byteCount: value("size").flatMap(UInt64.init), width: value("width").flatMap(Int.init).map { max(40, min(4_000, $0)) })
    }
}

/// A web bookmark's stored fields.
public struct NoteBookmark: Equatable, Sendable {
    public var title: String
    public var url: String
    public var description: String
    public var icon: NoteAsset?

    public init(title: String, url: String, description: String = "", icon: NoteAsset? = nil) {
        self.title = title; self.url = url; self.description = description; self.icon = icon
    }

    /// One-line text safe inside a Markdown link label or a quote line.
    static func clean(_ text: String, limit: Int) -> String {
        let flat = text.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "[", with: "(").replacingOccurrences(of: "]", with: ")")
            .trimmingCharacters(in: .whitespaces)
        return String(flat.prefix(limit))
    }

    public var markdown: String {
        let label = Self.clean(title.isEmpty ? url : title, limit: 200)
        var lines = ["> [!BOOKMARK] [\(label)](\(url))"]
        let about = Self.clean(description, limit: 400)
        if !about.isEmpty { lines.append("> " + about) }
        if let icon { lines.append("> ![](\(icon.url))") }
        return lines.joined(separator: "\n")
    }
}

public enum NoteMedia {
    /// What a single line (or a bookmark block's header) holds.
    public enum Block: Equatable, Sendable {
        /// `![caption](lcp-asset:…)`: an image (or PDF page), audio or video shown inline.
        case embed(NoteAsset, caption: String)
        /// `[name](lcp-asset:…)`: a file card.
        case file(NoteAsset, label: String)
        /// `[title](lcp://recording/<id>)`: a class recording embedded by reference.
        case lecture(UUID, title: String)
        case bookmark(NoteBookmark)
    }

    private static let embedLine = try! NSRegularExpression(pattern: #"^!\[([^\]\n]*)\]\((lcp-asset:[0-9a-f]{64}(?:\?[^)\s]*)?)\)$"#)
    private static let fileLine = try! NSRegularExpression(pattern: #"^\[([^\]\n]+)\]\((lcp-asset:[0-9a-f]{64}(?:\?[^)\s]*)?)\)$"#)
    private static let lectureLine = try! NSRegularExpression(pattern: #"^\[([^\]\n]+)\]\(lcp://recording/([0-9A-Fa-f-]{36})\)$"#)
    private static let bookmarkHeader = try! NSRegularExpression(pattern: #"^> \[!BOOKMARK\] \[([^\]\n]*)\]\((https?://[^)\s]+)\)$"#)
    private static let iconLine = try! NSRegularExpression(pattern: #"^> !\[\]\((lcp-asset:[0-9a-f]{64}(?:\?[^)\s]*)?)\)$"#)
    private static let timestamp = try! NSRegularExpression(pattern: #"(?<![\]\w!])\[((?:(\d{1,2}):)?(\d{1,2}):(\d{2}))\](?!\()"#)

    private static func groups(_ regex: NSRegularExpression, _ line: String) -> [String]? {
        let ns = line as NSString
        guard let m = regex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (1..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? "" : ns.substring(with: m.range(at: $0)) }
    }

    /// The media block a line holds (a bookmark is read from its header and the lines after it).
    public static func block(line: String, following: [String] = []) -> Block? {
        let line = line.trimmingCharacters(in: .whitespaces)
        guard line.contains("](") else { return nil }
        if let g = groups(embedLine, line), let asset = NoteAsset(url: g[1]) { return .embed(asset, caption: g[0]) }
        if let g = groups(fileLine, line), let asset = NoteAsset(url: g[1]) { return .file(asset, label: g[0]) }
        if let g = groups(lectureLine, line), let id = UUID(uuidString: g[1]) { return .lecture(id, title: g[0]) }
        if let g = groups(bookmarkHeader, line) {
            var bookmark = NoteBookmark(title: g[0], url: g[1])
            for next in bookmarkBody(following) {
                if let icon = groups(iconLine, next).flatMap({ NoteAsset(url: $0[0]) }) { bookmark.icon = icon }
                else { bookmark.description += (bookmark.description.isEmpty ? "" : " ") + next.dropFirst(2) }
            }
            return .bookmark(bookmark)
        }
        return nil
    }

    /// The quote lines after a bookmark header that belong to it (description and icon).
    public static func bookmarkBody(_ following: [String]) -> [String] {
        Array(following.prefix { $0.hasPrefix("> ") && !$0.hasPrefix("> [!") }.prefix(2))
    }

    // MARK: Markdown

    public static func markdown(_ block: Block) -> String {
        switch block {
        case .embed(let asset, let caption): "![\(NoteBookmark.clean(caption, limit: 500))](\(asset.url))"
        case .file(let asset, let label): "[\(NoteBookmark.clean(label.isEmpty ? asset.name : label, limit: 500))](\(asset.url))"
        case .lecture(let id, let title): "[\(NoteBookmark.clean(title, limit: 300))](lcp://recording/\(id.uuidString))"
        case .bookmark(let bookmark): bookmark.markdown
        }
    }

    /// How media is added: images, audio and video show inline; other files (and PDFs) as cards.
    public static func block(for asset: NoteAsset) -> Block {
        asset.isImage || asset.isAudio || asset.isVideo ? .embed(asset, caption: "") : .file(asset, label: asset.name)
    }

    // MARK: Timestamps

    /// `[12:34]` and `[1:02:03]` in a note: their ranges and the moment in seconds.
    public static func timestamps(in text: String) -> [(range: NSRange, seconds: Double)] {
        let ns = text as NSString
        return timestamp.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            func int(_ i: Int) -> Int? { m.range(at: i).location == NSNotFound ? nil : Int(ns.substring(with: m.range(at: i))) }
            guard let minutes = int(3), let seconds = int(4), seconds < 60 else { return nil }
            let hours = int(2) ?? 0
            if hours == 0 && m.range(at: 2).location == NSNotFound && minutes > 599 { return nil }
            return (m.range, Double(hours * 3600 + minutes * 60 + seconds))
        }
    }

    public static func timestampLabel(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// The lecture a timestamp plays: the nearest lecture embedded above it, else the first in the note.
    public static func lecture(forTimestampAt location: Int, in text: String) -> UUID? {
        var above: UUID?, first: UUID?
        let ns = text as NSString
        var lineStart = 0
        for line in text.components(separatedBy: "\n") {
            if case .lecture(let id, _)? = block(line: line) {
                if first == nil { first = id }
                if lineStart <= location { above = id }
            }
            lineStart += (line as NSString).length + 1
            if lineStart > ns.length + 1 { break }
        }
        return above ?? first
    }

    /// Lecture IDs embedded in a note.
    public static func lectures(in text: String) -> [UUID] {
        text.components(separatedBy: "\n").compactMap { if case .lecture(let id, _)? = block(line: $0) { return id }; return nil }
    }

    // MARK: Editing

    /// Replaces a media line's Markdown (a caption or width change) as one edit: the line's new text.
    public static func setCaption(_ caption: String, of block: Block) -> Block {
        switch block {
        case .embed(let asset, _): .embed(asset, caption: caption)
        case .file(let asset, _): .file(asset, label: caption)
        default: block
        }
    }

    public static func setWidth(_ width: Int?, of block: Block) -> Block {
        guard case .embed(var asset, let caption) = block else { return block }
        asset.width = width.map { max(40, min(4_000, $0)) }
        return .embed(asset, caption: caption)
    }

    /// Where a media block goes when inserted at `location`: on its own line, after the caret's line
    /// (or in place of an empty line). Returns the range to replace and the text to insert.
    public static func insertion(_ markdown: String, at location: Int, in text: String) -> (range: NSRange, replacement: String, caret: Int) {
        let ns = text as NSString
        let location = max(0, min(location, ns.length))
        let line = ns.lineRange(for: NSRange(location: location, length: 0))
        var content = line
        while content.length > 0, [10, 13].contains(ns.character(at: NSMaxRange(content) - 1)) { content.length -= 1 }
        if ns.substring(with: content).trimmingCharacters(in: .whitespaces).isEmpty {
            return (content, markdown, content.location + (markdown as NSString).length)
        }
        let end = NSMaxRange(content)
        let insert = "\n" + markdown
        return (NSRange(location: end, length: 0), insert, end + (insert as NSString).length)
    }

    /// Plain text for a media block (search snippets, read-aloud).
    public static func plainText(_ block: Block) -> String {
        switch block {
        case .embed(let asset, let caption): caption.isEmpty ? asset.name : caption
        case .file(let asset, let label): label.isEmpty ? asset.name : label
        case .lecture(_, let title): title
        case .bookmark(let bookmark): bookmark.title + " " + bookmark.url
        }
    }
}
