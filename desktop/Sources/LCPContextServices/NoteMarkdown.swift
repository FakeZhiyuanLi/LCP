import Foundation
import LCPContextCore

// Build 128: the note format. A note body is Markdown text, stored exactly as typed: CommonMark,
// GFM task lists and pipe tables, GitHub-style callouts, a foldable callout for toggles, and TeX
// math. Nothing here rewrites a body; these types only describe it, for the editor, the read
// renderer and PDF export. See docs/desktop-contracts.md ("Note format").

// MARK: Math

/// TeX math spans in Markdown text, by pandoc's rules for `$`.
///
/// - `$$…$$` and `\[…\]` are display math; `$…$` and `\(…\)` are inline.
/// - An opening `$` must be followed by a non-space; a closing `$` must be preceded by a
///   non-space and not followed by a digit. So "$5 and $10" stays text.
/// - `\$` is a literal dollar sign. Nothing inside code spans or fenced code is math.
/// - A span never crosses a blank line, and only closed spans are returned, so text that is
///   still streaming in shows its source until the closing delimiter arrives.
public enum NoteMath {
    public enum Delimiter: Equatable, Sendable { case dollar, doubleDollar, parenthesis, bracket }

    public struct Span: Equatable, Sendable {
        /// The whole span, delimiters included (UTF-16 offsets into the text).
        public var range: NSRange
        /// The TeX source between the delimiters.
        public var contentRange: NSRange
        public var latex: String
        public var display: Bool
        public var delimiter: Delimiter
    }

    private static let dollar = UInt16(UInt8(ascii: "$")), backslash = UInt16(UInt8(ascii: "\\"))
    private static let backtick = UInt16(UInt8(ascii: "`")), newline = UInt16(UInt8(ascii: "\n"))
    private static let space = UInt16(UInt8(ascii: " ")), tab = UInt16(UInt8(ascii: "\t")), cr = UInt16(UInt8(ascii: "\r"))
    private static let openParen = UInt16(UInt8(ascii: "(")), closeParen = UInt16(UInt8(ascii: ")"))
    private static let openBracket = UInt16(UInt8(ascii: "[")), closeBracket = UInt16(UInt8(ascii: "]"))

    private static func isSpace(_ c: UInt16) -> Bool { c == space || c == tab || c == newline || c == cr }
    private static func isDigit(_ c: UInt16) -> Bool { c >= 48 && c <= 57 }

    public static func spans(in text: String) -> [Span] {
        let ns = text as NSString
        let u = Array(text.utf16)
        let code = codeRanges(in: text)
        var spans: [Span] = []
        var i = 0
        var codeIndex = 0
        func inCode(_ position: Int) -> Int? {
            while codeIndex < code.count, NSMaxRange(code[codeIndex]) <= position { codeIndex += 1 }
            if codeIndex < code.count, code[codeIndex].location <= position { return NSMaxRange(code[codeIndex]) }
            return nil
        }
        /// The index of a blank line (two newlines with only spaces between) in u[from..<to], if any.
        func crossesBlankLine(_ from: Int, _ to: Int) -> Bool {
            var sawNewline = false
            var j = from
            while j < to {
                let c = u[j]
                if c == newline { if sawNewline { return true }; sawNewline = true }
                else if c != space && c != tab && c != cr { sawNewline = false }
                j += 1
            }
            return false
        }
        func add(_ start: Int, _ end: Int, open: Int, close: Int, display: Bool, delimiter: Delimiter) {
            let content = NSRange(location: start + open, length: end - start - open - close)
            let latex = ns.substring(with: content)
            guard !latex.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            spans.append(Span(range: NSRange(location: start, length: end - start), contentRange: content,
                              latex: latex, display: display, delimiter: delimiter))
        }
        while i < u.count {
            if let skip = inCode(i) { i = max(skip, i + 1); continue }
            let c = u[i]
            if c == backslash, i + 1 < u.count {
                let next = u[i + 1]
                if next == openParen || next == openBracket {
                    let closer = next == openParen ? closeParen : closeBracket
                    var j = i + 2
                    var found: Int?
                    while j + 1 < u.count {
                        if u[j] == backslash && u[j + 1] == closer { found = j; break }
                        if u[j] == backslash { j += 2; continue }
                        j += 1
                    }
                    if let found, !crossesBlankLine(i, found), inCode(found) == nil {
                        add(i, found + 2, open: 2, close: 2, display: next == openBracket,
                            delimiter: next == openBracket ? .bracket : .parenthesis)
                        i = found + 2
                        continue
                    }
                }
                i += 2   // an escaped character (\$, \\ and so on) is never a delimiter
                continue
            }
            guard c == dollar else { i += 1; continue }
            if i + 1 < u.count, u[i + 1] == dollar {
                // Display: the next unescaped $$.
                var j = i + 2
                var found: Int?
                while j + 1 < u.count {
                    if u[j] == backslash { j += 2; continue }
                    if u[j] == dollar && u[j + 1] == dollar { found = j; break }
                    j += 1
                }
                if let found, !crossesBlankLine(i, found), inCode(found) == nil {
                    add(i, found + 2, open: 2, close: 2, display: true, delimiter: .doubleDollar)
                    i = found + 2
                } else { i += 2 }
                continue
            }
            // Inline $: pandoc's rules.
            guard i + 1 < u.count, !isSpace(u[i + 1]) else { i += 1; continue }
            var j = i + 1
            var found: Int?
            while j < u.count {
                let d = u[j]
                if d == backslash { j += 2; continue }
                if d == newline {
                    var k = j + 1
                    while k < u.count, u[k] == space || u[k] == tab || u[k] == cr { k += 1 }
                    if k >= u.count || u[k] == newline { break }   // a blank line ends the paragraph
                }
                if d == dollar {
                    let before = u[j - 1]
                    let after: UInt16? = j + 1 < u.count ? u[j + 1] : nil
                    if j > i + 1, !isSpace(before), !(after.map(isDigit) ?? false) { found = j; break }
                    if after == dollar { break }  // the start of display math ends the search
                }
                j += 1
            }
            if let found, !crossesBlankLine(i, found), inCode(found) == nil {
                add(i, found + 1, open: 1, close: 1, display: false, delimiter: .dollar)
                i = found + 1
            } else { i += 1 }
        }
        return spans
    }

    /// Fenced code blocks and inline code spans (UTF-16 ranges), where nothing is math.
    public static func codeRanges(in text: String) -> [NSRange] {
        let ns = text as NSString
        var ranges: [NSRange] = []
        var fenceStart: Int?
        var fence = ""
        var location = 0
        while location < ns.length {
            let line = ns.lineRange(for: NSRange(location: location, length: 0))
            let content = ns.substring(with: line).trimmingCharacters(in: .newlines)
            let trimmed = content.drop { $0 == " " }
            if let start = fenceStart {
                if trimmed.hasPrefix(fence), trimmed.trimmingCharacters(in: .whitespaces).allSatisfy({ $0 == "`" || $0 == "~" }) {
                    ranges.append(NSRange(location: start, length: NSMaxRange(line) - start))
                    fenceStart = nil
                }
            } else if content.prefix(while: { $0 == " " }).count < 4, trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fenceStart = line.location
                fence = String(trimmed.prefix { $0 == trimmed.first })
            } else {
                ranges.append(contentsOf: inlineCode(in: ns, line: line))
            }
            location = NSMaxRange(line)
        }
        if let start = fenceStart { ranges.append(NSRange(location: start, length: ns.length - start)) }
        return ranges.sorted { $0.location < $1.location }
    }

    private static func inlineCode(in ns: NSString, line: NSRange) -> [NSRange] {
        var ranges: [NSRange] = []
        var i = line.location
        let end = NSMaxRange(line)
        while i < end {
            let c = ns.character(at: i)
            if c == backslash { i += 2; continue }
            guard c == backtick else { i += 1; continue }
            var run = 0
            while i + run < end, ns.character(at: i + run) == backtick { run += 1 }
            var j = i + run
            var closed: Int?
            while j < end {
                if ns.character(at: j) == backtick {
                    var other = 0
                    while j + other < end, ns.character(at: j + other) == backtick { other += 1 }
                    if other == run { closed = j + other; break }
                    j += other
                } else { j += 1 }
            }
            if let closed { ranges.append(NSRange(location: i, length: closed - i)); i = closed } else { i += run }
        }
        return ranges
    }
}

// MARK: Blocks

/// GitHub-style callouts, plus the foldable callout LCP uses for toggles.
public enum NoteCalloutKind: String, CaseIterable, Sendable {
    case note = "NOTE", tip = "TIP", important = "IMPORTANT", warning = "WARNING", caution = "CAUTION", toggle = "TOGGLE"
}

/// One line of a note, classified for styling. Ranges are UTF-16 offsets into the whole text and
/// exclude the line break.
public struct NoteLine: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case blank, paragraph
        case heading(level: Int)
        /// The `---` or `===` under a paragraph, which makes that paragraph a heading (CommonMark).
        case setextUnderline
        case bullet
        case ordered(number: Int)
        case task(checked: Bool)
        case quote
        case calloutHeader(NoteCalloutKind)
        case calloutBody(NoteCalloutKind)
        case fence
        case code
        case divider
        case tableRow(delimiter: Bool)
        case mathFence
        case math
        /// `[TOC]` alone on a line: a table of contents (build 130).
        case toc
    }

    public var kind: Kind
    public var range: NSRange
    /// Leading spaces (a tab counts as four).
    public var indent: Int
    /// The syntax marker the editor dims or hides: "## ", "- ", "1. ", "> ", "> [!NOTE]", "```".
    public var markerRange: NSRange?
    /// "[ ]" or "[x]" in a to-do.
    public var checkboxRange: NSRange?
    /// The callout header line's index for its body lines (toggles fold by it), and the opening
    /// fence's index for code and math lines.
    public var blockStart: Int?
    /// A callout's or toggle's title after the `[!KIND]` marker.
    public var title: String?
}

public enum NoteBlocks {
    private static let heading = try! NSRegularExpression(pattern: #"^ {0,3}(#{1,6})(?: +|$)"#)
    private static let task = try! NSRegularExpression(pattern: #"^([ \t]*)[-*+] (\[[ xX]\])(?: |$)"#)
    private static let bullet = try! NSRegularExpression(pattern: #"^([ \t]*)[-*+](?: |$)"#)
    private static let ordered = try! NSRegularExpression(pattern: #"^([ \t]*)(\d{1,9})[.)](?: |$)"#)
    private static let calloutPattern = try! NSRegularExpression(
        pattern: #"^ {0,3}> ?\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION|TOGGLE)\]([-+])?(?: (.*))?$"#, options: [.caseInsensitive])
    private static let quote = try! NSRegularExpression(pattern: #"^ {0,3}> ?"#)
    private static let divider = try! NSRegularExpression(pattern: #"^ {0,3}(?:(?:-[ \t]*){3,}|(?:\*[ \t]*){3,}|(?:_[ \t]*){3,})$"#)
    private static let setextH1 = try! NSRegularExpression(pattern: #"^ {0,3}=+[ \t]*$"#)
    private static let tableDelimiter = try! NSRegularExpression(pattern: #"^ {0,3}\|?[ \t]*:?-+:?[ \t]*(\|[ \t]*:?-+:?[ \t]*)*\|?[ \t]*$"#)

    public static func lines(in text: String) -> [NoteLine] {
        let ns = text as NSString
        var result: [NoteLine] = []
        var location = 0
        var fenceStart: Int?
        var fence = ""
        var mathStart: Int?
        var callout: (index: Int, kind: NoteCalloutKind)?
        repeat {
            let full = ns.lineRange(for: NSRange(location: location, length: 0))
            var range = full
            while range.length > 0, [10, 13].contains(ns.character(at: NSMaxRange(range) - 1)) { range.length -= 1 }
            let line = ns.substring(with: range)
            let index = result.count
            var item = NoteLine(kind: .paragraph, range: range, indent: indent(line))
            func match(_ regex: NSRegularExpression) -> NSTextCheckingResult? {
                regex.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length))
            }
            func shifted(_ r: NSRange) -> NSRange { NSRange(location: r.location + range.location, length: r.length) }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let start = fenceStart {
                item.blockStart = start
                if trimmed.hasPrefix(fence), trimmed.allSatisfy({ $0 == "`" || $0 == "~" }) {
                    item.kind = .fence; item.markerRange = range; fenceStart = nil
                } else { item.kind = .code }
            } else if let start = mathStart {
                item.blockStart = start
                if trimmed == "$$" { item.kind = .mathFence; item.markerRange = range; mathStart = nil } else { item.kind = .math }
            } else if item.indent < 4, trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                item.kind = .fence; item.markerRange = range; fenceStart = index; item.blockStart = index
                fence = String(trimmed.prefix { $0 == trimmed.first })
            } else if trimmed == "$$" {
                item.kind = .mathFence; item.markerRange = range; mathStart = index; item.blockStart = index
            } else if trimmed.isEmpty {
                item.kind = .blank
            } else if trimmed == "[TOC]" {
                item.kind = .toc; item.markerRange = range
            } else if let m = match(calloutPattern) {
                let kind = NoteCalloutKind(rawValue: (line as NSString).substring(with: m.range(at: 1)).uppercased()) ?? .note
                item.kind = .calloutHeader(kind)
                let titleRange = m.range(at: 3)
                item.markerRange = shifted(NSRange(location: 0, length: titleRange.location == NSNotFound ? m.range.length : titleRange.location))
                item.title = titleRange.location == NSNotFound ? "" : (line as NSString).substring(with: titleRange)
                item.blockStart = index
                callout = (index, kind)
            } else if let m = match(quote) {
                item.markerRange = shifted(m.range)
                if let open = callout, let previous = result.last,
                   [.calloutHeader(open.kind), .calloutBody(open.kind)].contains(previous.kind) {
                    item.kind = .calloutBody(open.kind); item.blockStart = open.index
                } else { item.kind = .quote; callout = nil }
            } else if let m = match(heading) {
                item.kind = .heading(level: m.range(at: 1).length); item.markerRange = shifted(m.range)
            } else if match(divider) != nil || match(setextH1) != nil {
                if let previous = result.last, previous.kind == .paragraph {
                    item.kind = .setextUnderline; item.markerRange = range
                    result[result.count - 1].kind = .heading(level: match(setextH1) != nil ? 1 : 2)
                } else if match(divider) != nil {
                    item.kind = .divider; item.markerRange = range
                }
            } else if let m = match(task) {
                let box = m.range(at: 2)
                item.kind = .task(checked: (line as NSString).substring(with: box).lowercased() == "[x]")
                item.markerRange = shifted(NSRange(location: m.range(at: 1).length, length: m.range.length - m.range(at: 1).length))
                item.checkboxRange = shifted(box)
            } else if let m = match(ordered) {
                item.kind = .ordered(number: Int((line as NSString).substring(with: m.range(at: 2))) ?? 1)
                item.markerRange = shifted(NSRange(location: m.range(at: 1).length, length: m.range.length - m.range(at: 1).length))
            } else if let m = match(bullet) {
                item.kind = .bullet
                item.markerRange = shifted(NSRange(location: m.range(at: 1).length, length: m.range.length - m.range(at: 1).length))
            } else if trimmed.hasPrefix("|") {
                item.kind = .tableRow(delimiter: match(tableDelimiter) != nil)
            } else if match(tableDelimiter) != nil, trimmed.contains("|"), let previous = result.last, case .tableRow = previous.kind {
                item.kind = .tableRow(delimiter: true)
            }
            if case .calloutHeader = item.kind {} else if case .calloutBody = item.kind {} else { callout = nil }
            result.append(item)
            location = NSMaxRange(full)
        } while location < ns.length
        if ns.length > 0, [10, 13].contains(ns.character(at: ns.length - 1)) {
            result.append(NoteLine(kind: fenceStart != nil ? .code : .blank, range: NSRange(location: ns.length, length: 0), indent: 0))
        }
        return result
    }

    static func indent(_ line: String) -> Int {
        var count = 0
        for character in line {
            if character == " " { count += 1 } else if character == "\t" { count += 4 } else { break }
        }
        return count
    }

    /// The cells of a pipe-table row (trimmed), for rendering and PDF export.
    public static func tableCells(_ row: String) -> [String] {
        var text = row.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("|") { text.removeFirst() }
        if text.hasSuffix("|") && !text.hasSuffix("\\|") { text.removeLast() }
        var cells: [String] = [], current = "", escaped = false
        for character in text {
            if escaped { current.append(character); escaped = false; continue }
            if character == "\\" { current.append(character); escaped = true; continue }
            if character == "|" { cells.append(current.trimmingCharacters(in: .whitespaces)); current = ""; continue }
            current.append(character)
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }
}

// MARK: Inline styles

/// Emphasis, code and links within a line, with the marker characters the editor dims or hides.
public struct NoteInlineSpan: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case bold, italic, strikethrough, code, link(String)
        /// Build 130: `<u>…</u>`, `==…==`, `<span data-color="name">…</span>`, `<span data-bg="name">…</span>`.
        case underline, highlight, color(String), background(String)
    }
    public var kind: Kind
    /// The whole span with its markers.
    public var range: NSRange
    /// The visible text.
    public var contentRange: NSRange
    /// Marker ranges: "**", "`", "[" and "](url)" and so on.
    public var markers: [NSRange]
}

/// The note colours (build 130): Notion's set, by name. Only these names are recognised.
public enum NoteColors {
    public static let names = ["gray", "brown", "orange", "yellow", "green", "blue", "purple", "pink", "red"]
}

public enum NoteInline {
    private static let underline = try! NSRegularExpression(pattern: #"<u>(?!\s)(.+?)</u>"#)
    private static let highlight = try! NSRegularExpression(pattern: #"(?<![=\\])==(?![\s=])(.+?)(?<![\s\\])==(?!=)"#)
    private static let colorSpan = try! NSRegularExpression(
        pattern: #"<span data-(color|bg)="("# + NoteColors.names.joined(separator: "|") + #")">(.+?)</span>"#)
    private static let link = try! NSRegularExpression(pattern: #"(?<!\\|!)\[((?:[^\[\]\\\n]|\\.)+)\]\(([^()\s]+)\)"#)
    private static let bold = try! NSRegularExpression(pattern: #"(?<![\\*])\*\*(?!\s)(.+?)(?<!\s)\*\*(?!\*)|(?<![\\\w_])__(?!\s)(.+?)(?<!\s)__(?![\w_])"#)
    private static let italic = try! NSRegularExpression(pattern: #"(?<![\\*\w])\*(?![\s*])(.+?)(?<![\s*\\])\*(?![*\w])|(?<![\\\w_])_(?![\s_])(.+?)(?<![\s_\\])_(?![\w_])"#)
    private static let strike = try! NSRegularExpression(pattern: #"(?<!\\)~~(?!\s)(.+?)(?<!\s)~~"#)

    /// The text with inline markup removed (search, word counts, plain exports).
    public static func plainText(_ text: String) -> String {
        let ns = NSMutableString(string: text)
        let spans = spans(in: text, range: NSRange(location: 0, length: ns.length))
        for marker in spans.flatMap(\.markers).sorted(by: { $0.location > $1.location }) where marker.location != NSNotFound {
            ns.replaceCharacters(in: marker, with: "")
        }
        return ns as String
    }

    /// Spans in `range` of `text`, skipping anything inside `excluded` (code and math).
    public static func spans(in text: String, range: NSRange, excluded: [NSRange] = []) -> [NoteInlineSpan] {
        var result: [NoteInlineSpan] = []
        var taken = excluded
        func free(_ r: NSRange) -> Bool { !taken.contains { NSIntersectionRange($0, r).length > 0 } }
        for code in NoteMath.codeRanges(in: text) where NSIntersectionRange(code, range).length > 0 && code.location >= range.location {
            var run = 0
            let ns = text as NSString
            while run < code.length, ns.character(at: code.location + run) == 96 { run += 1 }
            result.append(NoteInlineSpan(kind: .code, range: code,
                                         contentRange: NSRange(location: code.location + run, length: max(0, code.length - run * 2)),
                                         markers: [NSRange(location: code.location, length: run),
                                                   NSRange(location: NSMaxRange(code) - run, length: run)]))
            taken.append(code)
        }
        for m in link.matches(in: text, range: range) where free(m.range) {
            let label = m.range(at: 1)
            let url = (text as NSString).substring(with: m.range(at: 2))
            result.append(NoteInlineSpan(kind: .link(url), range: m.range, contentRange: label,
                                         markers: [NSRange(location: m.range.location, length: 1),
                                                   NSRange(location: NSMaxRange(label), length: NSMaxRange(m.range) - NSMaxRange(label))]))
            taken.append(NSRange(location: NSMaxRange(label), length: NSMaxRange(m.range) - NSMaxRange(label)))
            taken.append(NSRange(location: m.range.location, length: 1))
        }
        // Allow-listed HTML-like forms first, so their markers aren't read as emphasis.
        for m in colorSpan.matches(in: text, range: range) {
            let open = NSRange(location: m.range.location, length: m.range(at: 3).location - m.range.location)
            let close = NSRange(location: NSMaxRange(m.range(at: 3)), length: NSMaxRange(m.range) - NSMaxRange(m.range(at: 3)))
            guard free(open), free(close) else { continue }
            let name = (text as NSString).substring(with: m.range(at: 2))
            let kind: NoteInlineSpan.Kind = (text as NSString).substring(with: m.range(at: 1)) == "color" ? .color(name) : .background(name)
            result.append(NoteInlineSpan(kind: kind, range: m.range, contentRange: m.range(at: 3), markers: [open, close]))
            taken.append(open); taken.append(close)
        }
        for m in underline.matches(in: text, range: range) {
            let markers = [NSRange(location: m.range.location, length: 3), NSRange(location: NSMaxRange(m.range) - 4, length: 4)]
            guard markers.allSatisfy(free) else { continue }
            result.append(NoteInlineSpan(kind: .underline, range: m.range, contentRange: m.range(at: 1), markers: markers))
            taken.append(contentsOf: markers)
        }
        for (regex, kind, width) in [(bold, NoteInlineSpan.Kind.bold, 2), (strike, .strikethrough, 2), (highlight, .highlight, 2), (italic, .italic, 1)] {
            for m in regex.matches(in: text, range: range) {
                let markers = [NSRange(location: m.range.location, length: width), NSRange(location: NSMaxRange(m.range) - width, length: width)]
                guard markers.allSatisfy(free) else { continue }
                result.append(NoteInlineSpan(kind: kind, range: m.range,
                                             contentRange: NSRange(location: m.range.location + width, length: m.range.length - width * 2),
                                             markers: markers))
                taken.append(contentsOf: markers)
            }
        }
        return result.sorted { $0.range.location < $1.range.location }
    }
}

// MARK: Citations

/// A note's citations are the `lcp://` links in its body (build 128): `[label](lcp://citation/…)`.
public enum NoteCitations {
    public struct Mention: Equatable, Sendable {
        public var range: NSRange
        public var label: String
        public var citation: SourceCitation
    }

    private static let link = try! NSRegularExpression(pattern: #"(?<!\\|!)\[((?:[^\[\]\\\n]|\\.)*)\]\((lcp://[^()\s]+)\)"#)

    /// Every valid citation link, in order. Links that don't decode are ordinary text.
    public static func mentions(in body: String) -> [Mention] {
        let ns = body as NSString
        let code = NoteMath.codeRanges(in: body)
        return link.matches(in: body, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            guard !code.contains(where: { NSIntersectionRange($0, m.range).length > 0 }),
                  let url = URL(string: ns.substring(with: m.range(at: 2))),
                  let citation = try? CitationLink.decode(url) else { return nil }
            return Mention(range: m.range, label: unescape(ns.substring(with: m.range(at: 1))), citation: citation)
        }
    }

    /// The citations a body carries: each linked citation once, in order of first mention.
    public static func citations(in body: String) -> [SourceCitation] {
        var seen = Set<UUID>()
        return mentions(in: body).map(\.citation).filter { seen.insert($0.id).inserted }
    }

    /// The Markdown for a mention of `citation`.
    public static func link(for citation: SourceCitation, label: String? = nil) -> String {
        let text = (label ?? citation.label).isEmpty ? "Source" : (label ?? citation.label)
        return "[" + escape(text) + "](" + CitationLink.url(for: citation).absoluteString + ")"
    }

    static func escape(_ label: String) -> String {
        var out = ""
        for character in label where character != "\n" {
            if "[]\\".contains(character) { out.append("\\") }
            out.append(character)
        }
        return out
    }

    static func unescape(_ label: String) -> String {
        var out = "", escaped = false
        for character in label {
            if escaped { out.append(character); escaped = false } else if character == "\\" { escaped = true } else { out.append(character) }
        }
        return out
    }

    /// Replaces each mention's link with `replacement(mention)` (for printing and plain text).
    public static func replacingMentions(in body: String, with replacement: (Mention) -> String) -> String {
        let ns = NSMutableString(string: body)
        for mention in mentions(in: body).reversed() { ns.replaceCharacters(in: mention.range, with: replacement(mention)) }
        return ns as String
    }
}
