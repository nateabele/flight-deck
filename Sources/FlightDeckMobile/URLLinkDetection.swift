import Foundation

/// Bare-URL detection, shared by every renderer that draws text MarkdownUI's own parser never
/// touches.
///
/// **Why this exists at all.** `[text](url)` is Markdown syntax, and every prose renderer here
/// already understands it — MarkdownUI parses it, and `TimelineProseText.attributed` reads
/// `run.link` off the same parse. A bare `https://…` typed inline with no brackets around it is
/// different: MarkdownUI's cmark-gfm `autolink` extension (`MarkdownParser.swift`) catches it
/// for the one renderer that runs a Markdown parser at all, and nothing catches it for the
/// other two — the attributed `NSAttributedString` path (`AttributedString(markdown:)` does not
/// autolink) and the plain-text kinds (`.thinking`, `.toolResult`, `.systemNotice`, `.prompt`,
/// `.unknown`), which never reach a Markdown parser by design (`TimelineStyle`'s own doc
/// comment) and so would never autolink even if it did.
///
/// `NSDataDetector` is Foundation's own answer to "is there a URL in this string" — it already
/// knows `www.` has no scheme, and that a sentence's trailing period is not part of the address
/// it ends. No new dependency, and no parsing rules of our own to keep in step with cmark's.
enum URLLinkDetection {
    /// Built once: `NSDataDetector` compiles its type mask into a set of NSRegularExpressions
    /// on init, and that cost has no reason to be paid per call.
    private static let detector = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.link.rawValue
    )

    /// Every URL `NSDataDetector` finds in `text`, in string order.
    ///
    /// Ranges are **UTF-16 `NSRange`s** — the coordinate space `NSAttributedString` and
    /// `NSRange(_:in:)`/`Range<AttributedString.Index>(_:in:)` all share — so a caller can hand
    /// one straight to `addAttribute(_:value:range:)` or to an `AttributedString` conversion
    /// with no offset arithmetic of its own.
    ///
    /// **A backtick ends the address.** `NSDataDetector` treats one as a URL character, so the
    /// raw text of a code span — `` `http://m5.local:8731/page.html` ``, which is what the
    /// plain-text kinds hand this — came back as a link to `page.html%60`, a page that does not
    /// exist. RFC 3986 never allows an unencoded backtick in a URL, so a match is cut at its
    /// first one and the detector is asked again about what is left, which keeps its own rules
    /// for trailing punctuation (`page.html.` before the backtick) and for `www.` with no scheme.
    static func matches(in text: String) -> [(range: NSRange, url: URL)] {
        guard let detector, !text.isEmpty else { return [] }
        let string = text as NSString
        let full = NSRange(location: 0, length: string.length)
        return detector.matches(in: text, options: [], range: full).compactMap { match in
            // `docs/x.rs` is a Rust file, not the Serbian domain `x.rs`: a scheme-less match
            // that starts right after a `/` is the last component of a path.
            if match.range.location > 0, string.character(at: match.range.location - 1) == 0x2F,
               !string.substring(with: match.range).contains("://") {
                return nil
            }
            let tick = string.range(of: "`", options: [], range: match.range)
            guard tick.location != NSNotFound else {
                return match.url.map { (match.range, $0) }
            }
            let head = NSRange(location: match.range.location, length: tick.location - match.range.location)
            guard head.length > 0,
                  let retry = detector.firstMatch(in: text, options: [], range: head),
                  let url = retry.url
            else { return nil }
            return (retry.range, url)
        }
    }

    /// `markdown` with every web address inside an inline code span made a link, the span kept
    /// as code: `` `curl http://x/y` `` becomes `` `curl `[`http://x/y`](<http://x/y>) ``.
    ///
    /// **For MarkdownUI, which cannot do it itself.** cmark-gfm never autolinks inside a code
    /// span, and a SwiftUI `Markdown` view offers no hook between parse and draw, so the only
    /// way to put a link there is to write one into the text. The attributed renderer links
    /// code-span URLs on its own (`TimelineProseText.linkifyBareURLs`) and is handed this same
    /// rewritten text without harm, since a span that is already a link is skipped there.
    /// Fenced blocks are left alone: a URL in one is part of a program, not a reference.
    static func linkingCodeSpans(_ markdown: String) -> String {
        guard markdown.contains("`"), markdown.contains("://") || markdown.contains("www.") else { return markdown }
        if let memo = spanMemo[markdown] { return memo }
        let string = markdown as NSString
        let full = NSRange(location: 0, length: string.length)
        let excluded = FilePathLinks.fencedRanges(in: markdown)
            + FilePathLinks.linkPattern.matches(in: markdown, range: full).map(\.range)
        var output = ""
        var cursor = 0
        for span in FilePathLinks.codeSpanPattern.matches(in: markdown, range: full) {
            guard !excluded.contains(where: { NSIntersectionRange($0, span.range).length > 0 }) else { continue }
            let fence = string.substring(with: span.range(at: 1))
            let content = string.substring(with: span.range(at: 2))
            let urls = matches(in: content).filter { match in
                let text = (content as NSString).substring(with: match.range)
                return text.contains("://") || text.lowercased().hasPrefix("www.")
            }
            guard !urls.isEmpty else { continue }
            output += string.substring(with: NSRange(location: cursor, length: span.range.location - cursor))
            let inner = content as NSString
            var at = 0
            for (range, url) in urls {
                if range.location > at {
                    output += fence + inner.substring(with: NSRange(location: at, length: range.location - at)) + fence
                }
                output += "[\(fence)\(inner.substring(with: range))\(fence)](<\(url.absoluteString)>)"
                at = NSMaxRange(range)
            }
            if at < inner.length { output += fence + inner.substring(from: at) + fence }
            cursor = NSMaxRange(span.range)
        }
        guard cursor > 0 else { return markdown }
        output += string.substring(from: cursor)
        if spanMemo.count >= 1_000 { spanMemo.removeAll(keepingCapacity: true) }
        spanMemo[markdown] = output
        return output
    }

    /// Main-thread only, like every caller (a view body).
    nonisolated(unsafe) private static var spanMemo: [String: String] = [:]
}
