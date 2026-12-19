import Foundation

/// Settings → Bookmarks. The patterns are kept as typed, so a half-written line survives the
/// keystroke that would otherwise reformat it.
struct BookmarkPreferences: Codable, Equatable {
    var include: String
    var exclude: String
    /// Skip a document named only in an answer to another agent's message.
    var onlyRepliesToMe: Bool
    /// nil: never falls off.
    var expiryDays: Int?

    static let defaultInclude = """
        *.html, *.pdf, *.docx, *.pptx
        **/{reports,research,specs,plans,audits,mockups,decisions}/**/*.md
        *{report,audit,review,analysis,findings,options,spike}*.md
        """
    static let defaultExclude = """
        README.md, AGENTS.md, CLAUDE.md, CHANGELOG.md
        **/memory/**, **/.superpowers/**, **/node_modules/**, ~/.*/**
        *brief*.md, *-task.md, *-reply*.md
        """
    static let defaultExpiryDays = 14

    init(include: String = Self.defaultInclude, exclude: String = Self.defaultExclude,
         onlyRepliesToMe: Bool = true, expiryDays: Int? = Self.defaultExpiryDays) {
        self.include = include; self.exclude = exclude
        self.onlyRepliesToMe = onlyRepliesToMe; self.expiryDays = expiryDays
    }
}

/// The patterns, compiled. A pattern with no `/` matches a file's name; one with a `/` matches
/// its whole path. Case never matters: `REPORT.md` is a report.
struct BookmarkRules: Sendable {
    private let include: [NSRegularExpression]
    private let exclude: [NSRegularExpression]
    /// Extensions worth looking for in a reply: the usual document kinds and any a pattern names.
    let extensions: Set<String>

    static let documentExtensions: Set<String> = [
        "md", "mdx", "markdown", "html", "htm", "pdf", "doc", "docx", "ppt", "pptx", "xls", "xlsx",
        "csv", "tsv", "txt", "rtf", "key", "pages", "numbers", "svg", "png", "jpg", "jpeg",
    ]

    init(_ preferences: BookmarkPreferences, home: String = NSHomeDirectory()) {
        let wanted = Self.patterns(in: preferences.include)
        include = wanted.compactMap { Self.compile($0, home: home) }
        exclude = Self.patterns(in: preferences.exclude).compactMap { Self.compile($0, home: home) }
        extensions = Self.documentExtensions.union(wanted.compactMap {
            let ext = ($0 as NSString).pathExtension.lowercased()
            return ext.isEmpty || ext.contains(where: { !$0.isLetter && !$0.isNumber }) ? nil : ext
        })
    }

    func matches(_ path: String) -> Bool {
        !Self.isPlanModeFile(path) && include.contains { Self.hit($0, path) } && !exclude.contains { Self.hit($0, path) }
    }

    /// A plan written by plan mode: the agent's own working file, shown and answered in its own
    /// review. Not a pattern, because no edit to the patterns should bring these back.
    static func isPlanModeFile(_ path: String) -> Bool {
        path.range(of: #"/\.(claude[^/]*|codex|gemini|grok|opencode)/(.*/)?plans/"#, options: .regularExpression) != nil
    }

    /// One pattern per line or between commas; a comma inside `{…}` is part of its pattern.
    static func patterns(in text: String) -> [String] {
        var out: [String] = [], current = "", depth = 0
        for ch in text + "\n" {
            if ch == "{" { depth += 1 } else if ch == "}" { depth = max(0, depth - 1) }
            if ch.isNewline || (ch == "," && depth == 0) {
                let pattern = current.trimmingCharacters(in: .whitespaces)
                if !pattern.isEmpty { out.append(pattern) }
                current = ""
                if ch.isNewline { depth = 0 }
            } else {
                current.append(ch)
            }
        }
        return out
    }

    private static func hit(_ regex: NSRegularExpression, _ path: String) -> Bool {
        regex.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil
    }

    private static func compile(_ raw: String, home: String) -> NSRegularExpression? {
        var glob = raw
        if glob.hasPrefix("~/") { glob = home + glob.dropFirst() }
        else if !glob.contains("/") { glob = "**/" + glob }
        else if !glob.hasPrefix("/"), !glob.hasPrefix("**") { glob = "**/" + glob }
        var regex = "^", depth = 0
        var rest = Substring(glob)
        while let ch = rest.first {
            if rest.hasPrefix("**/") { regex += "(?:.*/)?"; rest = rest.dropFirst(3); continue }
            if rest.hasPrefix("**") { regex += ".*"; rest = rest.dropFirst(2); continue }
            switch ch {
            case "*": regex += "[^/]*"
            case "?": regex += "[^/]"
            case "{": regex += "(?:"; depth += 1
            case "}" where depth > 0: regex += ")"; depth -= 1
            case "," where depth > 0: regex += "|"
            default: regex += NSRegularExpression.escapedPattern(for: String(ch))
            }
            rest = rest.dropFirst()
        }
        // An unclosed brace (a pattern still being typed) compiles to nothing, not to a match.
        return depth == 0 ? try? NSRegularExpression(pattern: regex + "$", options: .caseInsensitive) : nil
    }
}

/// The files a reply names: link targets, code spans and bare paths, as written.
struct BookmarkPaths {
    private let shapes: [NSRegularExpression]

    /// Compiled once per scan: a first scan reads thirteen thousand replies.
    init(extensions: Set<String>) {
        let ext = "(?:" + extensions.sorted().map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|") + ")"
        shapes = [
            #"\]\(<?([^)>\n]+?\."# + ext + #")(?:[:#][^)>\n]*)?>?\)"#,
            #"`([^`\n]+?\."# + ext + #")(?:[:#][^`\n]*)?`"#,
            #"(?<![\w/.~%-])((?:file://|~/|\.{1,2}/|/)?[\w@%+.-]+(?:/[\w@%+.-]+)*\."# + ext + #")(?![\w/])"#,
        ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }
    }

    func named(in text: String) -> [String] {
        guard text.contains(".") else { return [] }
        var seen = Set<String>(), out: [String] = []
        let rest = NSMutableString(string: text)
        for regex in shapes {
            for match in regex.matches(in: rest as String, range: NSRange(location: 0, length: rest.length)) {
                let path = Self.clean(rest.substring(with: match.range(at: 1)))
                // Blanked, so a later shape does not read `My Notes/plan.md` as a bare `Notes/plan.md`.
                rest.replaceCharacters(in: match.range, with: String(repeating: " ", count: match.range.length))
                guard !path.contains("://"), !path.contains("*"), seen.insert(path).inserted else { continue }
                out.append(path)
            }
        }
        return out
    }

    private static func clean(_ raw: String) -> String {
        if raw.hasPrefix("file://"), let url = URL(string: raw) { return url.path }
        return raw.removingPercentEncoding ?? raw
    }

    /// The file on disk `named` means: absolute, against each base, or the one the turn wrote
    /// whose path ends with it (an agent that `cd`'d names files from where it stood).
    static func resolve(_ named: String, bases: [String], written: [String],
                        exists: (String) -> Bool = isFile) -> String? {
        let expanded = (named as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            let path = (expanded as NSString).standardizingPath
            return exists(path) ? path : nil
        }
        let tail = "/" + expanded.replacingOccurrences(of: "./", with: "", options: .anchored)
        if let path = written.last(where: { $0.hasSuffix(tail) }), exists(path) { return path }
        for base in bases where !base.isEmpty {
            let path = ((base as NSString).appendingPathComponent(expanded) as NSString).standardizingPath
            if exists(path) { return path }
        }
        return nil
    }

    static func isFile(_ path: String) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && !directory.boolValue
    }
}
