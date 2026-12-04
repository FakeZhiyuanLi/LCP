import Foundation

/// Build 131: the `lcp-asset:` links in a note body. A note's media (images, files, audio, video,
/// bookmark icons) are content-addressed payloads linked from its Markdown as
/// `lcp-asset:<sha256>?name=…&type=…`. The repository retains, for each revision, every payload
/// its body links; this parser is the single place that recognises the form.
public enum NoteAssetLinks {
    public struct Link: Equatable, Sendable {
        public var sha256: String
        public var mediaType: String
    }

    /// Each linked asset once, in order of first appearance.
    public static func links(in body: String) -> [Link] {
        guard body.contains("lcp-asset:") else { return [] }
        let pattern = #"\]\(lcp-asset:([0-9a-f]{64})(\?[^)\s]*)?\)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = body as NSString
        var seen = Set<String>()
        var out: [Link] = []
        for match in regex.matches(in: body, range: NSRange(location: 0, length: ns.length)) {
            let sha = ns.substring(with: match.range(at: 1))
            guard seen.insert(sha).inserted else { continue }
            var type = "application/octet-stream"
            if match.range(at: 2).location != NSNotFound,
               let items = URLComponents(string: "x:" + ns.substring(with: match.range(at: 2)))?.queryItems,
               let value = items.first(where: { $0.name == "type" })?.value, !value.isEmpty {
                type = value
            }
            out.append(Link(sha256: sha, mediaType: type))
        }
        return out
    }
}
