import AppKit

/// Build 130: syntax highlighting for code blocks — keywords, strings, comments, numbers and types —
/// by small per-language rules, with no extra dependency. The fence's info string names the language.
enum NoteCodeHighlighter {
    enum Token: Equatable { case keyword, string, comment, number, type }

    /// The languages the picker offers: (fence name, title).
    static let languages: [(String, String)] = [
        ("", "Plain text"), ("swift", "Swift"), ("python", "Python"), ("c", "C"), ("cpp", "C++"), ("java", "Java"),
        ("javascript", "JavaScript"), ("typescript", "TypeScript"), ("sql", "SQL"), ("bash", "Shell"), ("markdown", "Markdown"), ("latex", "LaTeX"),
    ]

    /// A fence's language, normalised (`py` → python, `sh`/`zsh` → bash, `tex` → latex …).
    static func language(_ info: String) -> String {
        let name = info.trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init)?.lowercased() ?? ""
        switch name {
        case "py", "python3": return "python"
        case "js", "jsx", "mjs": return "javascript"
        case "ts", "tsx": return "typescript"
        case "sh", "shell", "zsh", "console": return "bash"
        case "c++", "cc", "cxx", "hpp", "h++": return "cpp"
        case "h": return "c"
        case "md": return "markdown"
        case "tex": return "latex"
        default: return name
        }
    }

    static func title(_ language: String) -> String { languages.first { $0.0 == language }?.1 ?? (language.isEmpty ? "Plain text" : language) }

    private static let keywords: [String: [String]] = [
        "swift": ["let", "var", "func", "if", "else", "guard", "return", "for", "in", "while", "struct", "class", "enum", "case", "switch",
                  "import", "protocol", "extension", "init", "self", "nil", "true", "false", "try", "throw", "throws", "async", "await", "static", "private", "public"],
        "python": ["def", "class", "return", "if", "elif", "else", "for", "while", "in", "import", "from", "as", "with", "try", "except",
                   "finally", "raise", "lambda", "None", "True", "False", "and", "or", "not", "is", "pass", "yield", "async", "await"],
        "c": ["int", "char", "float", "double", "void", "if", "else", "for", "while", "return", "struct", "typedef", "const", "static", "sizeof", "switch", "case", "break", "unsigned", "long"],
        "cpp": ["int", "char", "float", "double", "void", "bool", "if", "else", "for", "while", "return", "class", "struct", "public", "private",
                "const", "auto", "template", "typename", "namespace", "using", "new", "delete", "true", "false", "nullptr", "std"],
        "java": ["public", "private", "protected", "class", "interface", "static", "void", "int", "double", "boolean", "if", "else", "for",
                 "while", "return", "new", "this", "extends", "implements", "import", "package", "true", "false", "null", "final"],
        "javascript": ["const", "let", "var", "function", "return", "if", "else", "for", "while", "class", "new", "this", "import", "export",
                       "from", "async", "await", "true", "false", "null", "undefined", "of", "in"],
        "typescript": ["const", "let", "var", "function", "return", "if", "else", "for", "while", "class", "new", "this", "import", "export",
                       "from", "async", "await", "true", "false", "null", "undefined", "interface", "type", "number", "string", "boolean"],
        "sql": ["select", "from", "where", "join", "left", "right", "inner", "outer", "on", "group", "by", "order", "having", "insert",
                "into", "values", "update", "set", "delete", "create", "table", "as", "and", "or", "not", "null", "limit", "distinct"],
        "bash": ["if", "then", "else", "fi", "for", "in", "do", "done", "while", "case", "esac", "function", "echo", "export", "local", "return", "cd"],
    ]

    static func highlight(_ code: String, language: String) -> [(NSRange, Token)] {
        let ns = code as NSString
        let full = NSRange(location: 0, length: ns.length)
        var out: [(NSRange, Token)] = []
        var taken = IndexSet()
        func add(_ pattern: String, _ token: Token, options: NSRegularExpression.Options = []) {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return }
            for match in regex.matches(in: code, range: full) {
                let r = match.range(at: match.numberOfRanges > 1 && match.range(at: 1).location != NSNotFound ? 1 : 0)
                guard r.length > 0, !taken.intersects(integersIn: r.location..<NSMaxRange(r)) else { continue }
                taken.insert(integersIn: r.location..<NSMaxRange(r))
                out.append((r, token))
            }
        }
        switch language {
        case "latex":
            add(#"(?<!\\)%.*$"#, .comment, options: .anchorsMatchLines)
            add(#"\\[a-zA-Z]+"#, .keyword)
            add(#"[{}\[\]]"#, .type)
            add(#"\$[^$]*\$"#, .string)
        case "markdown":
            add(#"^#{1,6} .*$"#, .keyword, options: .anchorsMatchLines)
            add(#"`[^`]*`"#, .string)
            add(#"\*\*[^*]+\*\*|\*[^*]+\*"#, .type)
            add(#"^\s*([-*+]|\d+\.) "#, .number, options: .anchorsMatchLines)
        default:
            guard let words = keywords[language] else { return [] }
            // Comments and strings first, so keywords inside them aren't coloured.
            let lineComment = ["python": "#", "bash": "#", "sql": "--"][language] ?? "//"
            add(NSRegularExpression.escapedPattern(for: lineComment) + ".*$", .comment, options: .anchorsMatchLines)
            if ["c", "cpp", "java", "javascript", "typescript", "swift", "sql"].contains(language) { add(#"/\*[\s\S]*?\*/"#, .comment) }
            add(#""(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*'"#, .string)
            if ["javascript", "typescript"].contains(language) { add(#"`(?:[^`\\]|\\.)*`"#, .string) }
            add(#"\b\d+(?:\.\d+)?\b"#, .number)
            add(#"\b(?:"# + words.joined(separator: "|") + #")\b"#, .keyword, options: language == "sql" ? [.caseInsensitive] : [])
            add(#"\b[A-Z][A-Za-z0-9_]*\b"#, .type)
        }
        return out.sorted { $0.0.location < $1.0.location }
    }

    static func color(_ token: Token) -> NSColor {
        switch token {
        case .keyword: .systemPink
        case .string: .systemRed
        case .comment: .secondaryLabelColor
        case .number: .systemPurple
        case .type: .systemTeal
        }
    }
}
