import Foundation

/// The bookmarks card's search, ranked the way ⌘K ranks (`SearchRanker`): the title's match
/// quality first, then the other names, then the documents' own text.
///
/// **Tiers, not a score**, for `NameMatcher`'s reason. In order:
/// 1. the title, by `NameMatcher` tier (exact, then a word starting with the query, then the
///    letters in order);
/// 2. every word somewhere in the title, project, session or a file name (`WireBookmark.matches`);
/// 3. every word in the document's text, with a snippet of where;
/// 4. a match in a long title (`NameMatcher.isDiluted`), which holds almost any query: below the
///    text, as ⌘K puts a long first-prompt name below transcript hits.
///
/// Within a tier the list's own order holds (new and kept first, then most recent), so a
/// search never reshuffles rows that match equally well.
///
/// **Why text is the last real tier.** The text is read off the main actor after the card
/// opens; landing late, its rows can only append below the ones already drawn, so the
/// highlighted row is never pushed out from under a Return.
public enum BookmarkSearch {
    public enum Kind: Equatable, Sendable {
        case title(MatchTier)
        case name
        case text
        case longTitle
    }

    public struct Snippet: Equatable, Sendable {
        public let text: String
        /// Every query word's occurrences in `text`, for bold.
        public let ranges: [Range<String.Index>]
    }

    public struct Hit: Equatable, Sendable, Identifiable {
        public let bookmark: WireBookmark
        public let kind: Kind
        /// Where a title match matched, into `bookmark.title`.
        public let titleRanges: [Range<String.Index>]
        /// For a text match.
        public let snippet: Snippet?
        public var id: UUID { bookmark.id }
    }

    /// - Parameter texts: the documents' text by bookmark id; a bookmark with none is matched on
    ///   its names only.
    public static func rank(_ rows: [WireBookmark], query: String, texts: [UUID: String]) -> [Hit] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return rows.map { Hit(bookmark: $0, kind: .name, titleRanges: [], snippet: nil) } }
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)

        var titles: [(tier: MatchTier, hit: Hit)] = [], names: [Hit] = [], text: [Hit] = [], long: [Hit] = []
        for row in rows {
            if let match = NameMatcher.score(row.title, against: query) {
                let hit = Hit(bookmark: row, kind: match.isDiluted ? .longTitle : .title(match.tier),
                              titleRanges: match.matchedRanges, snippet: nil)
                if match.isDiluted { long.append(hit) } else { titles.append((match.tier, hit)) }
            } else if row.matches(query) {
                names.append(Hit(bookmark: row, kind: .name, titleRanges: [], snippet: nil))
            } else if let body = texts[row.id], let snippet = snippet(in: body, words: words) {
                text.append(Hit(bookmark: row, kind: .text, titleRanges: [], snippet: snippet))
            }
        }
        // Stable: equal tiers keep the list's order.
        let byTier = titles.enumerated().sorted { a, b in
            a.element.tier != b.element.tier ? a.element.tier < b.element.tier : a.offset < b.offset
        }.map(\.element.hit)
        return byTier + names + text + long
    }

    /// How much of the text before the first word a snippet keeps, so the word is read in its sentence.
    static let lead = 40
    /// A snippet's length, about one line of the card.
    static let length = 160

    /// nil unless every word is in `text`, case and diacritics ignored.
    static func snippet(in text: String, words: [String]) -> Snippet? {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        var first: String.Index?
        for word in words {
            guard let found = text.range(of: word, options: options) else { return nil }
            if first == nil || found.lowerBound < first! { first = found.lowerBound }
        }
        guard let first else { return nil }
        let start = text.index(first, offsetBy: -lead, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(start, offsetBy: length * 2, limitedBy: text.endIndex) ?? text.endIndex
        // Line breaks and runs of spaces read as one space on one line.
        var line = text[start..<end].split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        if line.count > length { line = String(line.prefix(length)) + "…" }
        if start > text.startIndex {
            // Begun mid-word, the cut-off word goes.
            if let space = line.firstIndex(of: " "), line.distance(from: line.startIndex, to: space) < 15,
               !text[text.index(before: start)].isWhitespace {
                line = String(line[line.index(after: space)...])
            }
            line = "…" + line
        }
        var ranges: [Range<String.Index>] = []
        for word in words {
            var from = line.startIndex
            while from < line.endIndex, let found = line.range(of: word, options: options, range: from..<line.endIndex) {
                ranges.append(found)
                from = found.upperBound
            }
        }
        return Snippet(text: line, ranges: ranges.sorted { $0.lowerBound < $1.lowerBound })
    }
}
