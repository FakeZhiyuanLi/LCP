import Foundation

/// Build 131: a web bookmark's title, description and icon. Fetched only when the student clicks
/// "Create bookmark" after pasting a link — never on paste, and never in the background.
public struct NoteBookmarkPage: Equatable, Sendable {
    public var title: String
    public var description: String
    public var icon: Data?
    public var iconName: String

    public init(title: String, description: String = "", icon: Data? = nil, iconName: String = "favicon.png") {
        self.title = title; self.description = description; self.icon = icon; self.iconName = iconName
    }
}

public protocol NoteBookmarkFetching: Sendable {
    func fetch(_ url: URL) async throws -> NoteBookmarkPage
    /// An image linked by URL ("/" Image → Link), fetched when the student clicks Embed.
    func fetchData(_ url: URL, limit: Int) async throws -> (data: Data, name: String, mediaType: String?)
}

public enum NoteBookmarkError: Error, LocalizedError {
    case unreachable, notWeb, tooLarge
    public var errorDescription: String? {
        switch self {
        case .unreachable: "The page couldn't be reached."
        case .notWeb: "Only http and https links can be bookmarked."
        case .tooLarge: "The file is larger than 32 MB."
        }
    }
}

/// The URLSession fetcher: an ephemeral session (no cookies or cache), short timeouts, bounded reads.
public struct NoteBookmarkFetcher: NoteBookmarkFetching {
    public init() {}

    private static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 20
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }

    public func fetchData(_ url: URL, limit: Int) async throws -> (data: Data, name: String, mediaType: String?) {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { throw NoteBookmarkError.notWeb }
        let (data, response) = try await Self.session().data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw NoteBookmarkError.unreachable }
        guard data.count <= limit else { throw NoteBookmarkError.tooLarge }
        let name = url.lastPathComponent.isEmpty || url.lastPathComponent == "/" ? (url.host ?? "image") : url.lastPathComponent
        return (data, name, http.mimeType)
    }

    public func fetch(_ url: URL) async throws -> NoteBookmarkPage {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { throw NoteBookmarkError.notWeb }
        let data = try await fetchData(url, limit: 2 * 1_024 * 1_024).data
        let html = String(decoding: data.prefix(512 * 1_024), as: UTF8.self)
        let parsed = Self.parse(html: html, baseURL: url)
        var page = NoteBookmarkPage(title: parsed.title.isEmpty ? (url.host ?? url.absoluteString) : parsed.title, description: parsed.description)
        let iconURL = parsed.icon ?? URL(string: "/favicon.ico", relativeTo: url)?.absoluteURL
        if let iconURL, let icon = try? await fetchData(iconURL, limit: 256 * 1_024), !icon.data.isEmpty {
            page.icon = icon.data
            page.iconName = icon.name
        }
        return page
    }

    /// The page's title, description and icon link from its HTML head.
    public static func parse(html: String, baseURL: URL) -> (title: String, description: String, icon: URL?) {
        func meta(_ names: [String]) -> String? {
            for name in names {
                let pattern = #"<meta[^>]+(?:name|property)\s*=\s*["']"# + NSRegularExpression.escapedPattern(for: name) + #"["'][^>]*content\s*=\s*["']([^"']*)["']"#
                let reversed = #"<meta[^>]+content\s*=\s*["']([^"']*)["'][^>]*(?:name|property)\s*=\s*["']"# + NSRegularExpression.escapedPattern(for: name) + #"["']"#
                for p in [pattern, reversed] {
                    if let value = first(p, in: html), !value.isEmpty { return value }
                }
            }
            return nil
        }
        let title = meta(["og:title", "twitter:title"]) ?? first(#"<title[^>]*>([^<]*)</title>"#, in: html) ?? ""
        let description = meta(["og:description", "description", "twitter:description"]) ?? ""
        let iconHref = first(#"<link[^>]+rel\s*=\s*["'][^"']*icon[^"']*["'][^>]*href\s*=\s*["']([^"']+)["']"#, in: html)
            ?? first(#"<link[^>]+href\s*=\s*["']([^"']+)["'][^>]*rel\s*=\s*["'][^"']*icon[^"']*["']"#, in: html)
        let icon = iconHref.flatMap { URL(string: decode($0), relativeTo: baseURL)?.absoluteURL }
        return (decode(title).trimmingCharacters(in: .whitespacesAndNewlines), decode(description).trimmingCharacters(in: .whitespacesAndNewlines),
                icon.flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil })
    }

    private static func first(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)),
              match.numberOfRanges > 1, match.range(at: 1).location != NSNotFound else { return nil }
        return (text as NSString).substring(with: match.range(at: 1))
    }

    private static func decode(_ text: String) -> String {
        var out = text
        for (entity, value) in [("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&#x27;", "'"), ("&nbsp;", " ")] {
            out = out.replacingOccurrences(of: entity, with: value)
        }
        return out
    }
}
