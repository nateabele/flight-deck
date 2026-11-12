import Foundation

extension ArchOutline {
    /// What the viewer's filter field, chips and the inspector's task scope ask for (spec §3, §4).
    public struct Filter: Equatable, Sendable {
        /// The filter text; matches an entry's name or signature and its comment, case-insensitive.
        public var query: String
        /// The chips that are on. Empty shows every kind of entry; otherwise only entries with one of these marks.
        public var marks: Set<Mark>
        /// The keys the selected task cites. nil is no scope. An empty set is a scope that shows
        /// nothing (a task that cites no entries). An entry shows when it or an ancestor is cited.
        public var scope: Set<String>?

        public init(query: String = "", marks: Set<Mark> = [], scope: Set<String>? = nil) {
            self.query = query; self.marks = marks; self.scope = scope
        }

        /// Whether any of the three narrows the tree. The tally counts everything when it does not.
        public var isActive: Bool { !trimmedQuery.isEmpty || !marks.isEmpty || scope != nil }

        /// The query as matched: without the spaces around it, so a lone space is no filter.
        public var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// Which entries a `Filter` shows (the mockup's `Viewer.visible`).
    public struct Visibility: Equatable, Sendable {
        public let filter: Filter
        /// The top-level entries that are shown.
        public let roots: [Entry]
        /// Ids of the entries that are drawn: every match and each ancestor of a match.
        public let shown: Set<Int>
        /// Ids of the entries that satisfy the filter themselves. A shown entry that is not a
        /// match is an ancestor, drawn as greyed context.
        public let matches: Set<Int>
        /// Ids of the entries that open because a shown entry is under them. Empty with no filter:
        /// the default opening applies (`Entry.opensByDefault`).
        public let opened: Set<Int>
        /// The changes among the entries shown: all of them with no filter, the matches with one.
        public let tally: Counts

        /// Nothing matches: say `Nothing matches "<text>".` with a "Clear the filter" button.
        public var isEmpty: Bool { roots.isEmpty }

        public func isShown(_ e: Entry) -> Bool { shown.contains(e.id) }
        public func isMatch(_ e: Entry) -> Bool { matches.contains(e.id) }
        public func isOpened(_ e: Entry) -> Bool { opened.contains(e.id) }

        /// The shown parameter changes, children and calls of `e`.
        public func params(of e: Entry) -> [Entry] { e.paramChanges.filter(isShown) }
        public func children(of e: Entry) -> [Entry] { e.children.filter(isShown) }
        public func calls(of e: Entry) -> [Entry] { e.calls.filter(isShown) }
        /// Whether `e` has anything shown under it, so gets a disclosure triangle.
        public func hasContent(_ e: Entry) -> Bool { e.contents.contains(where: isShown) }
    }

    /// The entries `filter` shows. Semantics (spec §3, §4): an entry matches when it is in scope
    /// (it or an ancestor is cited), its name or comment contains the query, and its mark is one
    /// of the chips on. Every match is shown with its ancestors, which open. Parameter changes and
    /// calls are entries like any other here.
    public func visibility(_ filter: Filter) -> Visibility {
        var shown = Set<Int>(), matches = Set<Int>(), opened = Set<Int>()
        var tally = Counts()
        let query = filter.trimmedQuery

        func visit(_ e: Entry, cited parentCited: Bool) -> Bool {
            let cited = parentCited || (filter.scope.map { scope in e.key.map(scope.contains) ?? false } ?? false)
            let isMatch = (filter.scope == nil || cited)
                && (query.isEmpty || Self.matches(e, query: query))
                && (filter.marks.isEmpty || filter.marks.contains(e.mark))
            var anyChild = false
            for child in e.contents where visit(child, cited: cited) { anyChild = true }
            if isMatch {
                matches.insert(e.id)
                tally.add(e.mark)
            }
            if isMatch || anyChild { shown.insert(e.id) }
            if anyChild, filter.isActive { opened.insert(e.id) }
            return isMatch || anyChild
        }
        let roots = self.roots.filter { visit($0, cited: false) }
        return Visibility(filter: filter, roots: roots, shown: shown, matches: matches, opened: opened, tally: tally)
    }

    /// Whether `query` is in the entry's text, comment or (for a function) return types.
    static func matches(_ e: Entry, query: String) -> Bool {
        func has(_ s: String?) -> Bool { s?.range(of: query, options: .caseInsensitive) != nil }
        return has(e.text) || has(e.comment) || has(e.returnChange?.old) || has(e.returnChange?.new)
    }

    /// Where `query` is in `text`, case-insensitive, for highlighting. Empty for an empty query.
    public static func ranges(of query: String, in text: String) -> [Range<String.Index>] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        var out: [Range<String.Index>] = []
        var from = text.startIndex
        while from < text.endIndex, let hit = text.range(of: query, options: .caseInsensitive, range: from..<text.endIndex) {
            out.append(hit)
            from = hit.upperBound
        }
        return out
    }
}

extension ArchOutline.Entry {
    /// Where `query` is in `text`.
    public func textRanges(of query: String) -> [Range<String.Index>] { ArchOutline.ranges(of: query, in: text) }
    /// Where `query` is in `comment`.
    public func commentRanges(of query: String) -> [Range<String.Index>] { comment.map { ArchOutline.ranges(of: query, in: $0) } ?? [] }
}
