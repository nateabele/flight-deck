import FleetKit
import Foundation

/// Markdown as a page to read: the subset agents write (headings, lists, tables, fences, quotes,
/// images, links), in the plan reader's faces. Raw HTML is shown as text, never run.
enum BookmarkMarkdown {
    static func page(_ markdown: String, folder: URL, margins: DocumentMargins = DocumentMargins()) -> String {
        """
        <!DOCTYPE html><html style="--margin:\(margins.css)"><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src file: data: https:; style-src 'unsafe-inline'">
        <base href="\(escape(folder.absoluteString))"><style>\(style)</style></head><body><main>\(body(markdown))</main></body></html>
        """
    }

    static func body(_ markdown: String) -> String {
        blocks(markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n"))
    }

    private static func blocks(_ source: [String]) -> String {
        var lines = source[...]
        var out: [String] = []
        // Front matter is metadata about the document, set apart rather than read as a rule and a heading.
        if lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---"), end < 60 {
            out.append("<pre>\(escape(lines[1..<end].joined(separator: "\n")))</pre>")
            lines = lines[(end + 1)...]
        }
        while let line = lines.first {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.isEmpty { lines.removeFirst(); continue }
            if text.hasPrefix("```") || text.hasPrefix("~~~") {
                let fence = String(text.prefix { $0 == text.first }), indent = line.prefix { $0 == " " }.count
                lines.removeFirst()
                var code: [String] = []
                while let next = lines.first {
                    lines.removeFirst()
                    if next.trimmingCharacters(in: .whitespaces).hasPrefix(fence) { break }
                    code.append(String(next.dropFirst(min(indent, next.prefix { $0 == " " }.count))))
                }
                out.append("<pre><code>\(escape(code.joined(separator: "\n")))</code></pre>")
            } else if let level = heading(text) {
                let title = text.dropFirst(level).trimmingCharacters(in: CharacterSet(charactersIn: " #"))
                out.append("<h\(level) id=\"\(anchor(title))\">\(inline(title))</h\(level)>")
                lines.removeFirst()
            } else if text.range(of: #"^([-*_])( ?\1){2,}$"#, options: .regularExpression) != nil {
                out.append("<hr>")
                lines.removeFirst()
            } else if text.hasPrefix(">") {
                var quoted: [String] = []
                while let next = lines.first?.trimmingCharacters(in: .whitespaces), next.hasPrefix(">") {
                    quoted.append(String(next.dropFirst(next.hasPrefix("> ") ? 2 : 1)))
                    lines.removeFirst()
                }
                out.append("<blockquote>\(blocks(quoted))</blockquote>")
            } else if text.contains("|"), lines.count > 1, isRule(lines[lines.startIndex + 1]) {
                out.append(table(&lines))
            } else if marker(line) != nil {
                out.append(list(&lines))
            } else {
                var paragraph = [text]
                let hard = line.hasSuffix("  ")
                lines.removeFirst()
                var breaks = [hard]
                while let next = lines.first, !startsBlock(next, following: lines.dropFirst().first) {
                    paragraph.append(next.trimmingCharacters(in: .whitespaces))
                    breaks.append(next.hasSuffix("  "))
                    lines.removeFirst()
                }
                var html = ""
                for (i, part) in paragraph.enumerated() { html += part + (i == paragraph.count - 1 ? "" : breaks[i] ? "\u{0}" : "\n") }
                out.append("<p>\(inline(html).replacingOccurrences(of: "\u{0}", with: "<br>"))</p>")
            }
        }
        return out.joined(separator: "\n")
    }

    private static func startsBlock(_ line: String, following: String?) -> Bool {
        let text = line.trimmingCharacters(in: .whitespaces)
        return text.isEmpty || text.hasPrefix("```") || text.hasPrefix("~~~") || text.hasPrefix(">") || heading(text) != nil
            || marker(line) != nil || (text.contains("|") && following.map(isRule) == true)
    }

    private static func heading(_ text: String) -> Int? {
        let level = text.prefix { $0 == "#" }.count
        return (1...6).contains(level) && text.dropFirst(level).first == " " ? level : nil
    }

    // MARK: Lists

    private static func marker(_ line: String) -> (indent: Int, width: Int, number: Int?)? {
        guard let match = line.range(of: #"^\s*([-*+]|\d{1,9}[.)])\s+\S"#, options: .regularExpression) else { return nil }
        let head = line[match].dropLast()
        let indent = head.prefix { $0 == " " || $0 == "\t" }.count
        return (indent, head.count, Int(head.dropFirst(indent).prefix { $0.isNumber }))
    }

    /// One list: each item is its first line and everything indented under it, read again as blocks.
    private static func list(_ lines: inout ArraySlice<String>) -> String {
        guard let first = marker(lines.first ?? "") else { return "" }
        var items: [[String]] = []
        var loose = false
        while let line = lines.first {
            if let found = marker(line), found.indent <= first.indent + 1 {
                guard found.indent >= first.indent, (found.number == nil) == (first.number == nil) else { break }
                items.append([String(line.dropFirst(found.width))])
                lines.removeFirst()
            } else if line.trimmingCharacters(in: .whitespaces).isEmpty {
                guard let next = lines.dropFirst().first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { break }
                let indent = next.prefix { $0 == " " }.count
                guard indent > first.indent || (marker(next).map { $0.indent >= first.indent && ($0.number == nil) == (first.number == nil) } ?? false) else { break }
                loose = true
                items[items.count - 1].append("")
                lines.removeFirst()
            } else {
                let indent = line.prefix { $0 == " " }.count
                if indent <= first.indent, startsBlock(line, following: nil) { break }
                items[items.count - 1].append(String(line.dropFirst(min(indent, first.width))))
                lines.removeFirst()
            }
        }
        let html = items.map { item -> String in
            var item = item, box = ""
            for (mark, state) in [("[ ] ", ""), ("[x] ", " checked"), ("[X] ", " checked")] where item[0].hasPrefix(mark) {
                item[0].removeFirst(4)
                box = "<input type=\"checkbox\" disabled\(state)> "
            }
            var inner = blocks(item)
            if !loose { inner = inner.replacingOccurrences(of: #"^<p>([\s\S]*?)</p>"#, with: "$1", options: .regularExpression) }
            return "<li>\(box)\(inner)</li>"
        }.joined(separator: "\n")
        guard let number = first.number else { return "<ul>\(html)</ul>" }
        return number == 1 ? "<ol>\(html)</ol>" : "<ol start=\"\(number)\">\(html)</ol>"
    }

    // MARK: Tables

    private static func isRule(_ line: String) -> Bool {
        line.contains("-") && line.range(of: #"^\s*\|?\s*:?-+:?\s*(\|\s*:?-+:?\s*)*\|?\s*$"#, options: .regularExpression) != nil
    }

    private static func cells(_ line: String) -> [String] {
        var text = line.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("|") { text.removeFirst() }
        if text.hasSuffix("|"), !text.hasSuffix("\\|") { text.removeLast() }
        var out = [""], inCode = false, escaped = false
        for ch in text {
            if ch == "`" { inCode.toggle() }
            if ch == "|", !inCode, !escaped { out.append("") }
            else if ch == "|", escaped { out[out.count - 1].removeLast(); out[out.count - 1].append("|") }
            else { out[out.count - 1].append(ch) }
            escaped = ch == "\\"
        }
        return out.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func table(_ lines: inout ArraySlice<String>) -> String {
        let head = cells(lines.removeFirst())
        let align = cells(lines.removeFirst()).map { rule in
            rule.hasSuffix(":") ? (rule.hasPrefix(":") ? " style=\"text-align:center\"" : " style=\"text-align:right\"") : ""
        }
        func row(_ cells: [String], _ tag: String) -> String {
            "<tr>" + head.indices.map { i in
                "<\(tag)\(i < align.count ? align[i] : "")>\(inline(i < cells.count ? cells[i] : ""))</\(tag)>"
            }.joined() + "</tr>"
        }
        var html = row(head, "th")
        while let line = lines.first, line.contains("|") { html += row(cells(line), "td"); lines.removeFirst() }
        return "<div class=\"table\"><table>\(html)</table></div>"
    }

    // MARK: Inline

    static func inline(_ raw: String) -> String {
        // Code spans and link targets are lifted out first, so nothing inside them reads as emphasis.
        var held: [String] = []
        func hold(_ html: String) -> String { held.append(html); return "\u{1}\(held.count - 1)\u{2}" }
        func replace(_ pattern: String, in text: String, _ make: ([String]) -> String) -> String {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
            var out = "", last = text.startIndex
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range, in: text) else { continue }
                let groups = (0..<match.numberOfRanges).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } ?? "" }
                out += text[last..<range.lowerBound] + make(groups)
                last = range.upperBound
            }
            return out + text[last...]
        }
        var text = replace(#"(`+)(.+?)\1(?!`)"#, in: raw) { hold("<code>\(escape($0[2].trimmingCharacters(in: .whitespaces)))</code>") }
        text = replace(#"\\([\\`*_{}\[\]()#+.!|<>~-])"#, in: text) { hold(escape($0[1])) }
        text = replace(#"!\[([^\]]*)\]\(<?([^)\s>]+)>?(?:\s+"[^"]*")?\)"#, in: text) { hold("<img alt=\"\(escape($0[1]))\" src=\"\(escape($0[2]))\">") }
        text = replace(#"(?i)<br\s*/?>"#, in: text) { _ in hold("<br>") }
        text = replace(#"<(https?://[^>\s]+)>"#, in: text) { hold("<a href=\"\(escape($0[1]))\">\(escape($0[1]))</a>") }
        text = replace(#"\]\(<?([^)\s>]+)>?(?:\s+"[^"]*")?\)"#, in: text) { m in
            let safe = m[1].range(of: #"^(?i)(javascript|data|vbscript):"#, options: .regularExpression) == nil
            return "]" + hold(safe ? escape(m[1]) : "#")
        }
        text = replace(#"(?<![\w"(/])https?://[^\s<>)\u0001]+[^\s<>).,;:!?\u0001]"#, in: text) { hold("<a href=\"\(escape($0[0]))\">\(escape($0[0]))</a>") }
        text = escape(text)
        text = replace(#"\[([^\[\]]+)\]\u0001(\d+)\u0002"#, in: text) { "<a href=\"\(held[Int($0[2]) ?? 0])\">\($0[1])</a>" }
        text = replace(#"\*\*(\S(?:.*?\S)?)\*\*"#, in: text) { "<strong>\($0[1])</strong>" }
        text = replace(#"(?<!\w)__(\S(?:.*?\S)?)__(?!\w)"#, in: text) { "<strong>\($0[1])</strong>" }
        text = replace(#"(?<![\w*])\*(\S(?:[^*]*?\S)?)\*(?!\w)"#, in: text) { "<em>\($0[1])</em>" }
        text = replace(#"(?<!\w)_(\S(?:[^_]*?\S)?)_(?!\w)"#, in: text) { "<em>\($0[1])</em>" }
        text = replace(#"~~(\S(?:.*?\S)?)~~"#, in: text) { "<del>\($0[1])</del>" }
        // Twice: a held link's text may itself hold a code span.
        for _ in 0..<2 { text = replace(#"\u0001(\d+)\u0002"#, in: text) { held[Int($0[1]) ?? 0] } }
        return text
    }

    private static func anchor(_ title: String) -> String {
        String(title.lowercased().compactMap { $0 == " " ? "-" : $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : nil })
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static let style = """
        :root{color-scheme:light dark;--ink:rgba(0,0,0,.86);--soft:rgba(0,0,0,.56);--rule:rgba(0,0,0,.13);--code:rgba(0,0,0,.06);--link:#0a66e0}
        @media(prefers-color-scheme:dark){:root{--ink:rgba(255,255,255,.88);--soft:rgba(255,255,255,.56);--rule:rgba(255,255,255,.14);--code:rgba(255,255,255,.08);--link:#6aa6ff}}
        body{margin:0;color:var(--ink);font:17px/1.7 ui-serif,"New York",Georgia,serif;-webkit-font-smoothing:antialiased}
        main{padding:56px var(--margin) 96px;overflow-wrap:break-word}
        h1,h2,h3,h4,h5,h6{font-family:-apple-system,sans-serif;line-height:1.3;margin:2em 0 .7em}h1{font-size:30px;margin:0 0 .8em}h2{font-size:23px}h3{font-size:19px}h4,h5,h6{font-size:16px}
        p,ul,ol,blockquote,pre,.table{margin:0 0 20px}ul,ol{padding-left:28px}li{margin:8px 0}li>ul,li>ol{margin:8px 0}li>p{margin-bottom:10px}
        a{color:var(--link)}img{max-width:100%}hr{border:0;border-top:1px solid var(--rule);margin:40px 0}
        code,pre{font:14px/1.6 ui-monospace,Menlo,monospace}code{background:var(--code);border-radius:4px;padding:2px 5px}
        pre{background:var(--code);border-radius:8px;padding:16px 20px;overflow-x:auto}pre code{background:none;padding:0}
        blockquote{border-left:3px solid var(--rule);padding-left:20px;color:var(--soft)}blockquote>:last-child{margin-bottom:0}
        .table{overflow-x:auto;margin:28px 0}table{border-collapse:collapse;font:14.5px/1.55 -apple-system,sans-serif;width:100%}td,th{border-bottom:1px solid var(--rule);padding:11px 24px 11px 0;text-align:left;vertical-align:top}td:last-child,th:last-child{padding-right:0}
        """
}
