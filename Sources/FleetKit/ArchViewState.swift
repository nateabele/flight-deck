import Foundation

/// What the architecture viewer shows and which rows are open: the filter, the open and closed
/// overrides, and the flat list of rows the view draws (plan architecture view, spec §3).
///
/// A value type in FleetKit so the Mac's inline block, the inspector and the phone's reader all
/// follow one set of rules, and so the rules are tested without a view. The viewer holds one in an
/// observable object and never re-parses: `outline` is parsed once, and a keystroke only
/// recomputes `visibility`.
public struct ArchViewState: Equatable {
    public private(set) var outline: ArchOutline

    /// The filter text.
    public var query = "" { didSet { if query != oldValue { overrides = [:]; refresh() } } }
    /// The chips that are on.
    public var marks: Set<ArchOutline.Mark> = [] { didSet { if marks != oldValue { overrides = [:]; refresh() } } }
    /// The keys the selected task cites (the inspector's "This task"); nil is the whole plan.
    public var scope: Set<String>? { didSet { if scope != oldValue { overrides = [:]; refresh() } } }
    /// The inspector opens every row. Inline in the plan, the block opens to the module level.
    public var opensAll: Bool

    public private(set) var visibility: ArchOutline.Visibility
    /// Rows the person opened (true) or closed (false), by entry id; they win over the rules.
    private var overrides: [Int: Bool] = [:]

    public init(outline: ArchOutline, opensAll: Bool = false, scope: Set<String>? = nil) {
        self.outline = outline
        self.opensAll = opensAll
        self.scope = scope
        visibility = outline.visibility(ArchOutline.Filter(scope: scope))
    }

    public var filter: ArchOutline.Filter { ArchOutline.Filter(query: query, marks: marks, scope: scope) }

    private mutating func refresh() { visibility = outline.visibility(filter) }

    /// A new parse of an edited block: the filter stays, the opened rows reset (ids are line numbers).
    public mutating func update(outline new: ArchOutline) {
        guard new != outline else { return }
        outline = new
        overrides = [:]
        refresh()
    }

    /// Whether the filter text or a chip narrows the tree (a task scope alone does not open rows).
    public var isFiltering: Bool { !filter.trimmedQuery.isEmpty || !marks.isEmpty }

    public func isOpen(_ e: ArchOutline.Entry) -> Bool {
        guard visibility.hasContent(e) else { return false }
        if let chosen = overrides[e.id] { return chosen }
        if opensAll { return true }
        if isFiltering { return visibility.isOpened(e) }
        return e.opensByDefault
    }

    /// Opens or closes `e`; `branch` (⌥-click) does the same to everything under it.
    public mutating func toggle(_ e: ArchOutline.Entry, branch: Bool = false) {
        let open = !isOpen(e)
        overrides[e.id] = open
        if branch { for id in e.branchIDs { overrides[id] = open } }
    }

    public mutating func expandAll() { for id in outline.expandableIDs { overrides[id] = true } }
    public mutating func collapseAll() { for id in outline.expandableIDs { overrides[id] = false } }

    /// "Clear the filter": the text and the chips (a task scope is the inspector's switch, not the filter).
    public mutating func clear() { query = ""; marks = [] }

    /// Why the viewer shows no rows: the text for the empty state, nil while there are rows.
    public enum EmptyReason: Equatable {
        /// The block lists nothing.
        case noEntries
        /// The filter text matches nothing.
        case noMatch(query: String)
        /// The chips that are on match nothing.
        case noMatchingChange
        /// Only a task's scope emptied the tree: what it cites is not in the plan.
        case scopedOut
    }

    public var emptyReason: EmptyReason? {
        guard visibility.isEmpty else { return nil }
        if outline.isEmpty { return .noEntries }
        if !filter.trimmedQuery.isEmpty { return .noMatch(query: query) }
        if !marks.isEmpty { return .noMatchingChange }
        return .scopedOut
    }

    // MARK: - Rows

    /// One line of the drawn tree.
    public struct Row: Equatable, Identifiable {
        public enum Content: Equatable {
            case entry(ArchOutline.Entry, open: Bool, expandable: Bool)
            /// A small heading over a group: "PARAMETERS" or "CALLS OUT OF MODULE".
            case heading(String)
        }
        public let id: String
        public let depth: Int
        public let content: Content
    }

    public static let parametersHeading = "PARAMETERS"
    public static let callsHeading = "CALLS OUT OF MODULE"

    /// The tree as the viewer draws it, depth first: an open row lists its parameter changes under
    /// a heading, then its children, then its calls under another.
    public var rows: [Row] {
        var out: [Row] = []
        func add(_ e: ArchOutline.Entry, _ depth: Int) {
            let expandable = visibility.hasContent(e)
            let open = isOpen(e)
            out.append(Row(id: "e\(e.id)", depth: depth, content: .entry(e, open: open, expandable: expandable)))
            guard open else { return }
            let params = visibility.params(of: e), children = visibility.children(of: e), calls = visibility.calls(of: e)
            if !params.isEmpty {
                out.append(Row(id: "p\(e.id)", depth: depth + 1, content: .heading(Self.parametersHeading)))
                params.forEach { add($0, depth + 1) }
            }
            children.forEach { add($0, depth + 1) }
            if !calls.isEmpty {
                out.append(Row(id: "c\(e.id)", depth: depth + 1, content: .heading(Self.callsHeading)))
                calls.forEach { add($0, depth + 1) }
            }
        }
        visibility.roots.forEach { add($0, 0) }
        return out
    }

    /// "2 packages · 6 modules": the footer's tally of what the block touches.
    public var footer: String {
        var packages = 0, modules = 0
        func walk(_ e: ArchOutline.Entry) {
            if e.kind == .package { packages += 1 } else if e.kind == .module { modules += 1 }
            e.children.forEach(walk)
        }
        outline.roots.forEach(walk)
        func count(_ n: Int, _ word: String) -> String? { n == 0 ? nil : "\(n) \(word)\(n == 1 ? "" : "s")" }
        return [count(packages, "package"), count(modules, "module")].compactMap { $0 }.joined(separator: " \u{00B7} ")
    }
}
