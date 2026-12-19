import Foundation

/// Turns an agent's markdown into text that sounds right through iOS TTS, plus the few small
/// speech helpers the phone's voice mode needs. Pure: no audio, no UI, so the macOS test target
/// covers it (spec §6.3).
///
/// `clean` is a port of the cleaning in the desktop `voice-speak.sh` hook, plus two additions
/// (paths, hex ids). The passes run in a fixed order because several depend on it; each says why.
public enum SpokenText {
    private static let briefSentences = 2
    private static let briefWords = 40
    private static let chunkWords = 40

    // MARK: Cleaning

    public static func clean(_ markdown: String) -> String {
        var s = markdown

        // 1. Fenced code goes first, whole: its contents are never speakable, and the later
        //    passes (bullets, pipes, emphasis) would mangle it into fragments otherwise. An
        //    unterminated fence (a reply cut off mid-block) drops to the end.
        s = sub(s, "```.*?(?:```|\\z)", "", [.dotMatchesLineSeparators])

        // 2. Inline code becomes its words. The shell hook deleted it; the spec speaks it,
        //    because "run `git push`" is meaningless with the command removed.
        s = sub(s, "`([^`\\n]*)`", "$1")

        // 3. Links become their text. Done before emphasis so `[**a**](u)` is handled, and
        //    before paths so a link's URL is gone rather than shortened.
        s = sub(s, "!?\\[([^\\]]*)\\]\\([^)]*\\)", "$1")

        // 4. Headers and bullets are line-anchored. Bullets go before emphasis so that a
        //    "* item" marker is not mistaken for an opening italic star.
        s = sub(s, "^[ \\t]*#{1,6}[ \\t]+", "", [.anchorsMatchLines])
        s = sub(s, "^[ \\t]*[-*+][ \\t]+", "", [.anchorsMatchLines])
        //    Numbered-list markers ("1. ", "2) ") too: left in, each "1." splits off as a
        //    one-word sentence and takes one of `brief`'s two sentence slots.
        s = sub(s, "^[ \\t]*\\d+[.)][ \\t]+", "", [.anchorsMatchLines])

        // 5. Emphasis.
        s = sub(s, "(\\*\\*|__)(.+?)\\1", "$2")
        s = sub(s, "\\*([^*\\n]+)\\*", "$1")

        // 6. Table pipes. A separator row such as `|---|---|` loses its pipes and keeps dashes,
        //    so drop a row made only of dashes, colons and spaces first.
        s = sub(s, "^[ \\t|:\\-]*-[ \\t|:\\-]*$", "", [.anchorsMatchLines])
        s = s.replacingOccurrences(of: "|", with: " ")

        // 7. Paths keep their last two components. Needs a leading slash (or ~/) that does not
        //    follow a word character, so "and/or" and the tail of a URL are left alone.
        s = sub(s, "(?<![\\w:/.])(?:~|\\.{1,2})?(?:/[\\w.@+\\-]+){3,}") { match in
            let parts = match.split(separator: "/").map(String.init)
            return parts.suffix(2).joined(separator: "/")
        }

        // 8. Hex ids. UUID first (otherwise its first group would read as a commit). A bare
        //    token needs a digit AND a letter, so "added", "facade" and "deadbeef" survive and
        //    so does a long plain number.
        s = sub(s, "\\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\\b", "an id", [.caseInsensitive])
        s = sub(s, "\\b(?=[0-9a-f]*[0-9])(?=[0-9a-f]*[a-f])[0-9a-f]{7,40}\\b", "a commit", [.caseInsensitive])

        // 9. Flatten whitespace last, so every earlier pass could still see line structure.
        s = sub(s, "\\s+", " ")
        return s.trimmingCharacters(in: .whitespaces)
    }

    // MARK: Brief and chunks

    /// The first two sentences or 40 words of already-cleaned text, whichever is shorter.
    /// `truncated` is true when anything was left out, so the caller can add "Say read more".
    public static func brief(_ cleaned: String) -> (text: String, truncated: Bool) {
        let sentences = sentences(of: cleaned)
        var kept: [String] = []
        var words = 0
        var truncated = sentences.count > briefSentences
        for sentence in sentences.prefix(briefSentences) {
            let w = sentence.split(separator: " ")
            if words + w.count > briefWords {
                let room = briefWords - words
                if room > 0 { kept.append(w.prefix(room).joined(separator: " ")) }
                truncated = true
                break
            }
            kept.append(sentence)
            words += w.count
        }
        return (kept.joined(separator: " "), truncated)
    }

    /// Chunks of about 40 words for "read it" / "read more". Whole sentences are packed together
    /// while they fit; a single sentence longer than a chunk is split at the word limit.
    public static func chunks(_ cleaned: String) -> [String] {
        var out: [String] = []
        var current: [String] = []
        var count = 0
        func flush() {
            if !current.isEmpty { out.append(current.joined(separator: " ")) }
            current = []
            count = 0
        }
        for sentence in sentences(of: cleaned) {
            let w = sentence.split(separator: " ").map(String.init)
            if w.count > chunkWords {
                flush()
                var i = 0
                while i < w.count {
                    out.append(w[i..<min(i + chunkWords, w.count)].joined(separator: " "))
                    i += chunkWords
                }
                continue
            }
            if count + w.count > chunkWords { flush() }
            current.append(sentence)
            count += w.count
        }
        flush()
        return out
    }

    // MARK: Plans

    /// The sentence a fenced code block is spoken as. `clean` drops fences whole, which suits a
    /// reply but would have a plan's code vanish silently; a listener should know it is there.
    static let codeExampleLine = "There's a code example on screen."

    /// A whole plan in reading order, in the sizes `chunks` uses. `clean` flattens a document to
    /// one line, which would run a heading into the sentence after it with no pause and read a
    /// table as a stream of cells, so the structure is turned into sentences first:
    /// a heading, list item or paragraph is one sentence; a table row is "Header: cell." per
    /// cell; a fence is `codeExampleLine`. Inside a fence a `#` or `|` line is code, not a
    /// heading or row, and an unterminated fence runs to the end (as in `clean`).
    public static func planChunks(_ markdown: String) -> [String] {
        var pieces: [String] = []
        // The paragraph or list item being built. Plain lines after it continue it: markdown
        // wraps a paragraph or item over several lines, and each line is not a sentence.
        var block: [String] = []
        var table: [String] = []
        /// The marker that opened the fence being skipped: only a line of its own character,
        /// at least as long, closes it. A ``` line inside a ~~~ fence is code. `quotes` is how
        /// many `>` the fence sits behind: its own lines carry them too, the closing one included.
        var fence: (char: Character, length: Int, quotes: Int)?

        func add(_ raw: String) {
            let text = clean(raw)
            guard !text.isEmpty else { return }
            pieces.append(endSentence(text))
        }
        func flushBlock() {
            if !block.isEmpty { add(block.joined(separator: " ")) }
            block = []
        }
        func flushTable() {
            defer { table = [] }
            guard !table.isEmpty else { return }
            let rows = table.map(tableCells)
            let hasHeader = rows.count > 1 && isTableSeparator(table[1])
            let header = hasHeader ? rows[0] : []
            for (n, row) in rows.enumerated() where !(hasHeader && n < 2) && !isTableSeparator(table[n]) {
                for (i, cell) in row.enumerated() where !clean(cell).isEmpty {
                    let label = i < header.count ? clean(header[i]) : ""
                    add(label.isEmpty ? cell : "\(label): \(clean(cell))")
                }
            }
        }

        for line in markdown.components(separatedBy: .newlines) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if let open = fence {
                if let code = unquoted(t, open.quotes) {
                    if code.count >= open.length, code.allSatisfy({ $0 == open.char }) { fence = nil }
                    continue
                }
                // The quote ended, and its unclosed fence with it: this line is plan text.
                fence = nil
            }
            if let opened = fenceOpened(by: t) {
                fence = opened
                flushBlock(); flushTable()
                if pieces.last != codeExampleLine { pieces.append(codeExampleLine) }
                continue
            }
            if t.isEmpty { flushBlock(); flushTable(); continue }
            if t.hasPrefix("|") {
                flushBlock()
                table.append(t)
                continue
            }
            flushTable()
            if match(t, "^([-*_][ \\t]*){3,}$") != nil {
                flushBlock()
            } else if let heading = match(t, "^#{1,6}[ \\t]+(.*?)(?:[ \\t]+#+)?$") {
                flushBlock(); add(heading)
            } else if let item = match(t, "^(?:[-*+]|\\d+[.)])[ \\t]+(.*)$") {
                flushBlock(); block = [item]
            } else {
                block.append(match(t, "^>[ \\t]?(.*)$") ?? t)
            }
        }
        flushBlock(); flushTable()
        return chunks(pieces.joined(separator: " "))
    }

    /// The fence `line` opens, looking past the list and quote markers in front of it: in
    /// "- ```sh" the fence opens on the item's own line. Missed there, its closing line would
    /// read as an opening one and swallow the rest of the plan.
    private static func fenceOpened(by line: String) -> (char: Character, length: Int, quotes: Int)? {
        var text = line
        var quotes = 0
        while true {
            if let marker = fenceMarker(text) { return (marker.char, marker.length, quotes) }
            if let quoted = match(text, "^>[ \\t]*(.*)$") {
                quotes += 1
                text = quoted
            } else if let item = match(text, "^(?:[-*+]|\\d+[.)])[ \\t]+(.*)$") {
                text = item
            } else {
                return nil
            }
        }
    }

    /// `line` without its first `depth` quote markers, or nil when it has fewer.
    private static func unquoted(_ line: String, _ depth: Int) -> String? {
        var text = line
        for _ in 0..<depth {
            guard let quoted = match(text, "^>[ \\t]*(.*)$") else { return nil }
            text = quoted
        }
        return text
    }

    /// The fence a line opens, or nil. A run of three or more backticks or tildes; a backtick
    /// fence whose own line holds another backtick is inline code (```code```), not a fence,
    /// and would otherwise swallow the rest of the plan.
    private static func fenceMarker(_ line: String) -> (char: Character, length: Int)? {
        guard let char = line.first, char == "`" || char == "~" else { return nil }
        let length = line.prefix { $0 == char }.count
        guard length >= 3 else { return nil }
        if char == "`", line.dropFirst(length).contains("`") { return nil }
        return (char, length)
    }

    /// Ends `text` with a full stop unless it already ends a sentence. A trailing colon or
    /// comma ("Steps:") becomes the stop rather than getting one after it.
    private static func endSentence(_ text: String) -> String {
        guard let last = text.last else { return text }
        // A sentence closed inside quotes or brackets (`done."`, `ready?)`) is already ended.
        let closers: Set<Character> = ["\"", "'", ")", "]", "\u{201D}", "\u{2019}"]
        if let end = text.last(where: { !closers.contains($0) }), ".!?".contains(end) { return text }
        if ":;,".contains(last) { return String(text.dropLast()) + "." }
        return text + "."
    }

    private static func tableCells(_ row: String) -> [String] {
        var cells = row.split(separator: "|", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        if cells.first == "" { cells.removeFirst() }
        if cells.last == "" { cells.removeLast() }
        return cells
    }

    private static func isTableSeparator(_ row: String) -> Bool {
        row.contains("-") && row.allSatisfy { "|:- \t".contains($0) }
    }

    /// The first capture group of `pattern` in `text`, else nil.
    private static func match(_ text: String, _ pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let m = re.firstMatch(in: text, range: range) else { return nil }
        guard m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text) else { return "" }
        return String(text[r])
    }

    // MARK: Small helpers

    /// A tab title cut to its first four words, so an announcement names a session briefly.
    public static func shortTitle(_ title: String) -> String {
        // Words with no letter or digit (emoji, lone punctuation) are dropped: TTS reads them as
        // noise or their long Unicode names. An emoji-only title therefore falls back too.
        let words = title.split(whereSeparator: { $0.isWhitespace })
            .filter { $0.contains(where: { $0.isLetter || $0.isNumber }) }
        guard !words.isEmpty else { return "A session" }
        return words.prefix(4).joined(separator: " ")
    }

    /// The text of the agent's last answer: the last non-empty `.assistantText` after the last
    /// `.userTurn` (items are oldest first), per spec §6.2. Only the last one: in a tool-using
    /// turn the earlier text items are narration ("I'll check the tests." … "Running them
    /// now."), and reading them aloud is the chatter voice mode exists to avoid. Nil when the
    /// agent has said nothing since, e.g. only tool calls.
    public static func lastReply(in items: [TimelineItem]) -> String? {
        let start = items.lastIndex(where: { $0.kind == .userTurn }).map { $0 + 1 } ?? 0
        return items[start...]
            .filter { $0.kind == .assistantText }
            .map { $0.body.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .last { !$0.isEmpty }
    }

    /// Already-cleaned text cut for a first read: its `brief`, and the rest in `chunks` for
    /// "read more". When the brief is all of it, `rest` is empty. Shared by the announced voice
    /// reply and "read it", so "read more" continues from where either one stopped.
    public static func briefAndRest(_ cleaned: String) -> (brief: String, rest: [String]) {
        let brief = brief(cleaned)
        guard brief.truncated else { return (brief.text, []) }
        let rest = cleaned.hasPrefix(brief.text)
            ? String(cleaned.dropFirst(brief.text.count)).trimmingCharacters(in: .whitespaces)
            : cleaned
        return (brief.text, chunks(rest))
    }

    /// Words in already-cleaned text, as `brief` and `chunks` count them.
    public static func wordCount(_ cleaned: String) -> Int {
        cleaned.split(separator: " ").count
    }

    /// The text of a plan's first markdown heading, spoken ("Seed has a plan ready: ..."), else "a plan".
    public static func planTitle(_ plan: String?) -> String {
        guard let plan else { return "a plan" }
        let noFences = sub(plan, "```.*?(?:```|\\z)", "", [.dotMatchesLineSeparators])
        for line in noFences.split(whereSeparator: \.isNewline) {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("#") else { continue }
            let text = clean(sub(t, "^#{1,6}[ \\t]*", "").replacingOccurrences(of: "#", with: ""))
            if !text.isEmpty { return text }
        }
        return "a plan"
    }

    // MARK: Regex plumbing

    /// Splits at `.`, `!` or `?` followed by whitespace (or the end). A period inside
    /// "Sources/Foo.swift" has no space after it, so it does not split.
    private static func sentences(of text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var out: [String] = []
        var current = ""
        let chars = Array(text)
        for (i, c) in chars.enumerated() {
            current.append(c)
            guard ".!?".contains(c) else { continue }
            if i + 1 == chars.count || chars[i + 1] == " " {
                let t = current.trimmingCharacters(in: .whitespaces)
                if !t.isEmpty { out.append(t) }
                current = ""
            }
        }
        let t = current.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty { out.append(t) }
        return out
    }

    private static func sub(
        _ s: String, _ pattern: String, _ template: String,
        _ options: NSRegularExpression.Options = []
    ) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern, options: options) else { return s }
        return re.stringByReplacingMatches(
            in: s, range: NSRange(s.startIndex..., in: s), withTemplate: template)
    }

    private static func sub(_ s: String, _ pattern: String, transform: (String) -> String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return s }
        var out = ""
        var last = s.startIndex
        for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
            guard let r = Range(m.range, in: s) else { continue }
            out += s[last..<r.lowerBound] + transform(String(s[r]))
            last = r.upperBound
        }
        return out + s[last...]
    }
}
