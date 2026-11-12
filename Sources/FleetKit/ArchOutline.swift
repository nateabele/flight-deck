import Foundation

/// The plan architecture view's model: the parsed `fd-arch` block (spec
/// `2026-11-12-plan-architecture-view-design.md` §2). A hierarchical diff of the code a plan
/// changes. The Mac's plan editor, the task inspector and the phone's plan reader all draw one
/// view from this, so none of them re-parses a string (a move's two sides, a changed type, a
/// signature with its parameter changes folded in are all fields here).
///
/// **In `FleetKit` so the Mac and the phone share it**, Foundation only. IntakeKit cannot import
/// FleetKit and keeps a small copy of the entry-key rule (`PlanArchKeys`); `ArchOutlineCrossCheckTests`
/// pins the two to the same keys.
///
/// The parser never throws: a line it cannot place becomes a context entry and the block still
/// draws. Its behaviour follows the approved mockup's JavaScript (`parse`, `keyOf`, `counts`,
/// `Viewer.visible`), extended to everything the spec states; the differences are listed in the
/// spec's "Errata: implementation".
public struct ArchOutline: Equatable, Sendable {
    /// What a line says happened to its entry. A line with no mark is `context`.
    public enum Mark: String, Sendable, CaseIterable {
        case added, removed, modified, moved, context

        /// The four marks that count as changes (the tally, the filter chips).
        public static let changes: [Mark] = [.added, .removed, .modified, .moved]

        /// The badge glyph: `+ − ● → ·`.
        public var glyph: String {
            switch self {
            case .added: "+"
            case .removed: "\u{2212}"
            case .modified: "\u{25CF}"
            case .moved: "\u{2192}"
            case .context: "\u{00B7}"
            }
        }

        init?(written c: Character) {
            switch c {
            case "+": self = .added
            case "-": self = .removed
            case "*": self = .modified
            case ">": self = .moved
            default: return nil
            }
        }
    }

    /// What an entry is. The keyword kinds carry the word as written (`function` is `func`).
    public enum Kind: String, Sendable {
        case package, module
        case `class`, `struct`, `enum`, interface, `protocol`, type
        case function = "func"
        case method
        case initializer = "init"
        case const, `let`, `var`, field, `case`, `extension`, trait, impl
        /// Keyword-less line under a type, module or parameter: `name: Type`.
        case member
        /// One line under `params:`.
        case param
        /// A call that leaves the module.
        case call
        /// Only ever a label; a `returns:` line is `Entry.returnChange`, never an entry.
        case returns

        /// The word that makes a line this kind, nil for the kinds no keyword spells.
        init?(keyword: String) {
            switch keyword {
            case "class", "struct", "enum", "interface", "protocol", "type", "method", "const", "let", "var", "field",
                 "case", "extension", "trait", "impl":
                self.init(rawValue: keyword)
            case "func", "function": self = .function
            case "init": self = .initializer
            default: return nil
            }
        }

        /// The small grey kind label on a row: `pkg`, `module`, the keyword; empty for a member or
        /// parameter, which have none.
        public var label: String {
            switch self {
            case .package: "pkg"
            case .member, .param: ""
            default: rawValue
            }
        }

        /// A function, method or initializer: the kinds that own `params:`, `returns:` and calls.
        public var isFunctionLike: Bool { self == .function || self == .method || self == .initializer }

        /// Kinds a method nests in; they qualify the key of what is under them (`Class.method`).
        var isTypeLike: Bool {
            switch self {
            case .class, .struct, .enum, .interface, .protocol, .type, .extension, .trait, .impl: true
            default: false
            }
        }

        /// A symbol: any keyword kind, which tasks may cite by key.
        var isSymbol: Bool {
            switch self {
            case .package, .module, .member, .param, .call, .returns: false
            default: true
            }
        }
    }

    /// `old → new`, the two sides of a move (`> a → b`) or a changed return type. `old` is empty
    /// when the line gave no old side.
    public struct Change: Equatable, Sendable {
        public var old: String
        public var new: String
        public init(old: String, new: String) { self.old = old; self.new = new }
    }

    /// A changed member or parameter type, `name: Old → New`: the view draws `prefix` plain, `old`
    /// struck through and grey, `→`, then `new` in orange.
    public struct TypeChange: Equatable, Sendable {
        /// Everything up to and including the colon and its space (`timeout: `).
        public var prefix: String
        public var old: String
        public var new: String
    }

    /// A function's `returns: Old → New` line.
    public struct ReturnChange: Equatable, Sendable {
        public var old: String
        public var new: String
        public var comment: String?
    }

    /// One piece of a modified function's signature (spec §3).
    public enum Segment: Equatable, Sendable {
        case text(String)
        /// A parameter, drawn green (`added`), red and struck through (`removed`) or orange
        /// (`modified`; a moved or context parameter line reads as modified).
        case param(String, Mark)
    }

    /// The function's signature with its parameter changes folded in. Present only on a function,
    /// method or initializer that has `params:` lines or a `returns:` line; any other entry draws
    /// `Entry.text`.
    public struct Signature: Equatable, Sendable {
        /// `name(`, the parameters and the separators, `)` and any written tail, in order. When
        /// `returnChange` is set the written return tail is left out: draw `returnChange` after.
        public var segments: [Segment]
        public var returnChange: ReturnChange?
    }

    /// How many entries under another carry each change mark (`+3 −2 ●1 →1`).
    public struct Counts: Equatable, Sendable {
        public var added = 0, removed = 0, modified = 0, moved = 0
        public init(added: Int = 0, removed: Int = 0, modified: Int = 0, moved: Int = 0) {
            self.added = added; self.removed = removed; self.modified = modified; self.moved = moved
        }
        public var total: Int { added + removed + modified + moved }
        public var isEmpty: Bool { total == 0 }
        public subscript(mark: Mark) -> Int {
            switch mark {
            case .added: added
            case .removed: removed
            case .modified: modified
            case .moved: moved
            case .context: 0
            }
        }
        mutating func add(_ mark: Mark) {
            switch mark {
            case .added: added += 1
            case .removed: removed += 1
            case .modified: modified += 1
            case .moved: moved += 1
            case .context: break
            }
        }
        static func + (a: Counts, b: Counts) -> Counts {
            Counts(added: a.added + b.added, removed: a.removed + b.removed,
                   modified: a.modified + b.modified, moved: a.moved + b.moved)
        }
    }

    public struct Entry: Equatable, Identifiable, Sendable {
        /// The entry's line number among the block's non-blank lines (0-based): unique and stable
        /// for one parse, in source order. A `params:`, `calls:` or `returns:` line takes a number
        /// too, so ids are not contiguous.
        public let id: Int
        public var mark: Mark
        public var kind: Kind
        /// What the line says after the mark, the keyword and the comment. For a move or a changed
        /// type the arrow is normalised to ` → `.
        public var text: String
        public var comment: String?
        /// The entry key tasks cite (spec §2), where one is defined: a package, a module or a symbol.
        public var key: String?
        /// A moved entry's two sides, when its text had an arrow.
        public var move: Change?
        /// A member's or parameter's changed type.
        public var typeChange: TypeChange?
        /// Nil unless the entry is a function with parameter changes or a changed return type.
        public var signature: Signature?
        /// The parameter lines under `params:`, in order.
        public var paramChanges: [Entry]
        /// A `returns:` line under this entry.
        public var returnChange: ReturnChange?
        /// Everything under the entry that is neither a parameter change nor a call.
        public var children: [Entry]
        /// Calls that leave the module: the `calls:` lines, and (under a function or method) every
        /// keyword-less line, with or without `calls:`.
        public var calls: [Entry]
        /// The changes under this entry (not itself): parameter changes and calls included.
        public var counts: Counts

        /// Parameters, then children, then calls: the order a row lists them when open.
        public var contents: [Entry] { paramChanges + children + calls }
        public var hasContent: Bool { !paramChanges.isEmpty || !children.isEmpty || !calls.isEmpty }
        /// Inline in the plan, packages and modules open and symbols stay closed (spec §3).
        public var opensByDefault: Bool { kind == .package || kind == .module }
        /// This entry and every descendant that has something to open (⌥-click, expand all).
        public var branchIDs: [Int] {
            (hasContent ? [id] : []) + contents.flatMap(\.branchIDs)
        }
    }

    /// How deep the tree goes. A line indented past it attaches at this depth, as a child of the
    /// deepest open entry, so no walk over the tree (here, in the filter, or in a view) can
    /// recurse past it: a pasted or hostile block cannot overflow a small thread stack.
    public static let maxDepth = 64

    /// The top-level entries, in source order.
    public let roots: [Entry]
    /// Every entry key in the block (spec §2).
    public let keys: Set<String>
    /// The changes in the whole block.
    public let counts: Counts

    /// Every entry with something to open, for expand all.
    public var expandableIDs: [Int] { roots.flatMap(\.branchIDs) }

    public var isEmpty: Bool { roots.isEmpty }

    /// The entry with `id`, nil when there is none.
    public func entry(id: Int) -> Entry? {
        func find(_ entries: [Entry]) -> Entry? {
            for e in entries {
                if e.id == id { return e }
                if let hit = find(e.contents) { return hit }
            }
            return nil
        }
        return find(roots)
    }

    /// The keys of every `fd-arch` block in `plan` (what a task may cite). Empty for a plan with none.
    public static func keys(inPlan plan: String) -> Set<String> {
        ArchBlock.blocks(in: plan).reduce(into: Set<String>()) { $0.formUnion(parse($1.body).keys) }
    }

    // MARK: - Parsing

    /// The tree for a block's body. Never throws.
    public static func parse(_ text: String) -> ArchOutline {
        let root = Node(seq: -1, mark: .context, kind: .package, text: "")
        var stack: [(node: Node, indent: Int)] = [(root, -1)]
        var seq = 0
        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            var indent = 0
            var body = Substring(line)
            while let c = body.first, c == " " || c == "\t" { indent += c == "\t" ? 4 : 1; body = body.dropFirst() }
            let trimmed = body.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }

            var s = trimmed
            var mark = Mark.context
            if s.count >= 2, let m = Mark(written: s[s.startIndex]), s[s.index(after: s.startIndex)] == " " {
                mark = m
                s = s.dropFirst(2).trimmingCharacters(in: .whitespaces)
            }
            var comment: String?
            if let cut = commentStart(in: s) {
                comment = s[cut.upperBound...].trimmingCharacters(in: .whitespaces)
                s = s[..<cut.lowerBound].trimmingCharacters(in: .whitespaces)
                if comment?.isEmpty == true { comment = nil }
            }

            while stack.count > 1, stack[stack.count - 1].indent >= indent { stack.removeLast() }
            var parent = stack[stack.count - 1].node
            // Nothing can sit under a `returns:` line, so what is indented under one belongs to its function.
            if parent.group == .returns, let up = parent.parent { parent = up }

            let node = Node(seq: seq, mark: mark, kind: .member, text: s)
            seq += 1
            node.comment = comment
            node.parent = parent
            classify(node, parent: parent, root: root)
            parent.children.append(node)
            // Past the cap a node stays a leaf: what is indented under it attaches to its parent.
            if stack.count < maxDepth { stack.append((node, indent)) }
        }
        let roots = root.children.map { entry(from: $0, module: nil, owner: nil) }
        var keys = Set<String>()
        var counts = Counts()
        func gather(_ e: Entry) {
            if let k = e.key { keys.insert(k) }
            for c in e.contents { gather(c) }
        }
        for r in roots {
            gather(r)
            if r.mark != .context { counts.add(r.mark) }
            counts = counts + r.counts
        }
        return ArchOutline(roots: roots, keys: keys, counts: counts)
    }

    /// The first ` — ` or ` -- ` in `s`, whichever comes first.
    private static func commentStart(in s: String) -> Range<String.Index>? {
        [" \u{2014} ", " -- "].compactMap { s.range(of: $0) }.min { $0.lowerBound < $1.lowerBound }
    }

    /// `old → new` (or `old -> new` where `ascii`), split at the first arrow.
    private static func splitArrow(_ s: String, ascii: Bool) -> (old: String, new: String)? {
        var cut = s.range(of: " \u{2192} ")
        if cut == nil, ascii { cut = s.range(of: " -> ") }
        guard let cut else { return nil }
        return (String(s[..<cut.lowerBound]).trimmingCharacters(in: .whitespaces),
                String(s[cut.upperBound...]).trimmingCharacters(in: .whitespaces))
    }

    /// Whether the last path component has a file extension (`src/client.mts`), which makes a
    /// top-level line a module rather than a package.
    private static func isFilePath(_ path: String) -> Bool {
        let last = path.split(separator: "/").last.map(String.init) ?? path
        guard let dot = last.lastIndex(of: "."), dot != last.startIndex else { return false }
        return last.index(after: dot) != last.endIndex
    }

    /// Everything the key rule needs from the parser: a line's group, kind and move or type change.
    private static func classify(_ node: Node, parent: Node, root: Node) {
        let s = node.text
        let inGroup = parent.group == .params || parent.group == .calls
        if parent !== root, !inGroup {
            if s == "params:" { node.group = .params; return }
            if s == "calls:" { node.group = .calls; return }
            if s.hasPrefix("returns:") {
                let rest = s.dropFirst("returns:".count).trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty {
                    node.group = .returns
                    node.kind = .returns
                    if let (old, new) = splitArrow(rest, ascii: true) { node.change = Change(old: old, new: new) }
                    else { node.change = Change(old: "", new: rest) }
                    return
                }
            }
        }
        let word = String(s.prefix { $0 != " " })
        if let kind = Kind(keyword: word) {
            node.kind = kind
            node.text = String(s.dropFirst(word.count)).trimmingCharacters(in: .whitespaces)
        } else if parent === root {
            let path = node.mark == .moved ? (splitArrow(s, ascii: true)?.new ?? s) : s
            node.kind = isFilePath(path) ? .module : .package
        } else if parent.kind == .package {
            node.kind = .module
        } else if parent.group == .params {
            node.kind = .param
        } else if parent.group == .calls || parent.kind.isFunctionLike || parent.kind == .call {
            node.kind = .call
        } else {
            node.kind = .member
        }
        if node.mark == .moved {
            if let (old, new) = splitArrow(node.text, ascii: true) {
                node.change = Change(old: old, new: new)
                node.text = "\(old) \u{2192} \(new)"
            }
        } else if node.kind == .member || node.kind == .param, let change = typeChange(node.text, ascii: node.mark == .modified) {
            node.typeChange = change
            node.text = "\(change.prefix)\(change.old) \u{2192} \(change.new)"
        }
    }

    /// `name: Old → New`: the name ends at the first top-level `": "`, the arrow is the first
    /// top-level one after it (so `{ a: number }` and `Map<K, V>` stay whole). A function type
    /// (`cb: (x: X) -> void`) is a type, not a change.
    private static func typeChange(_ text: String, ascii: Bool) -> TypeChange? {
        guard let colon = topLevel(": ", in: text, from: text.startIndex), colon.lowerBound != text.startIndex else { return nil }
        var arrow = topLevel(" \u{2192} ", in: text, from: colon.upperBound)
        if arrow == nil, ascii { arrow = topLevel(" -> ", in: text, from: colon.upperBound) }
        guard let arrow else { return nil }
        let old = text[colon.upperBound..<arrow.lowerBound].trimmingCharacters(in: .whitespaces)
        let new = text[arrow.upperBound...].trimmingCharacters(in: .whitespaces)
        guard !old.isEmpty, !old.hasPrefix("(") else { return nil }
        return TypeChange(prefix: String(text[..<colon.upperBound]), old: old, new: new)
    }

    /// The first `pattern` at bracket depth 0, searching from `start`. Depth counts `( [ { <`; the `>`
    /// of `->` and `=>` closes nothing.
    private static func topLevel(_ pattern: String, in s: String, from start: String.Index) -> Range<String.Index>? {
        var depth = 0
        var previous: Character = " "
        var i = start
        if start > s.startIndex { previous = s[s.index(before: start)] }
        while i < s.endIndex {
            let c = s[i]
            if depth == 0, s[i...].hasPrefix(pattern) { return i..<s.index(i, offsetBy: pattern.count) }
            switch c {
            case "(", "[", "{", "<": depth += 1
            case ")", "]", "}": depth = max(0, depth - 1)
            case ">": if previous != "-" && previous != "=" { depth = max(0, depth - 1) }
            default: break
            }
            previous = c
            i = s.index(after: i)
        }
        return nil
    }

    /// The parse tree before it is frozen into `Entry` values.
    private final class Node {
        enum Group { case params, calls, returns }
        let seq: Int
        var mark: Mark
        var kind: Kind
        var text: String
        var comment: String?
        var group: Group?
        /// A move's two sides, or a `returns:` line's.
        var change: Change?
        var typeChange: TypeChange?
        var children: [Node] = []
        weak var parent: Node?
        init(seq: Int, mark: Mark, kind: Kind, text: String) {
            self.seq = seq; self.mark = mark; self.kind = kind; self.text = text
        }
    }

    // MARK: - Keys

    /// `package` + `/` + `path`, with the slashes at the join collapsed to one.
    private static func join(_ package: String, _ path: String) -> String {
        let head = package.reversed().drop { $0 == "/" }.reversed()
        let tail = path.drop { $0 == "/" }
        if head.isEmpty { return String(tail) }
        return tail.isEmpty ? String(head) : String(head) + "/" + tail
    }

    /// The first identifier of `s`: letters, digits, `_`, `$` and `.` (so `Client.list` is one).
    static func firstIdentifier(_ s: String) -> String {
        String(s.prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" || $0 == "." })
    }

    /// `owner` is the nearest enclosing type's qualified name, so a method in a class is
    /// `Class.method`; `module` the nearest enclosing module's path.
    /// `package` is the path of the package this node sits directly under: a module's key is its
    /// path from the repo root, `<package>/<module path>`, so the same relative path in two
    /// packages is two keys.
    private static func entry(from node: Node, module: String?, owner: String?, package: String? = nil) -> Entry {
        // A moved entry is named by its new side (spec §2).
        let named = node.change?.new ?? node.text
        var childModule = module
        var childOwner = owner
        var childPackage: String?
        var key: String?
        switch node.kind {
        case .package:
            if !named.isEmpty { key = named; childPackage = named }
        case .module:
            if !named.isEmpty {
                key = package.map { join($0, named) } ?? named
                childModule = key; childOwner = nil
            }
        case let k where k.isSymbol:
            let ident = firstIdentifier(named)
            if let module, !ident.isEmpty {
                let name = owner.map { ident.hasPrefix($0 + ".") ? ident : $0 + "." + ident } ?? ident
                key = module + "#" + name
                if k.isTypeLike { childOwner = name }
            }
        default: break
        }

        var params: [Entry] = []
        var children: [Entry] = []
        var calls: [Entry] = []
        var returnChange: ReturnChange?
        let functionLike = node.kind.isFunctionLike
        for child in node.children {
            switch child.group {
            case .params?:
                params += child.children.map { entry(from: $0, module: childModule, owner: childOwner) }
            case .calls?:
                calls += child.children.map { entry(from: $0, module: childModule, owner: childOwner) }
            case .returns?:
                returnChange = ReturnChange(old: child.change?.old ?? "", new: child.change?.new ?? child.text, comment: child.comment)
            case nil:
                let e = entry(from: child, module: childModule, owner: childOwner, package: childPackage)
                if functionLike, child.kind == .call { calls.append(e) } else { children.append(e) }
            }
        }

        var counts = Counts()
        for e in params + children + calls {
            counts.add(e.mark)
            counts = counts + e.counts
        }
        let signature = functionLike && (!params.isEmpty || returnChange != nil)
            ? signature(text: node.text, params: params, returnChange: returnChange) : nil
        return Entry(id: node.seq, mark: node.mark, kind: node.kind, text: node.text, comment: node.comment, key: key,
                     move: node.change, typeChange: node.typeChange, signature: signature, paramChanges: params,
                     returnChange: returnChange, children: children, calls: calls, counts: counts)
    }

    // MARK: - Signature

    private static func signature(text: String, params: [Entry], returnChange: ReturnChange?) -> Signature {
        var name = text, args = "", rest = ""
        if let open = text.firstIndex(of: "("), open != text.startIndex {
            name = String(text[..<open])
            let afterOpen = text.index(after: open)
            if let close = text.lastIndex(of: ")"), close >= afterOpen {
                args = String(text[afterOpen..<close])
                rest = String(text[text.index(after: close)...])
            } else {
                args = String(text[afterOpen...])
            }
        }
        var changed: [(name: String, entry: Entry)] = params.map { (paramName($0.text), $0) }
        // Text is gathered in one buffer and flushed when a parameter arrives, so a very long
        // argument list folds in linear time.
        var segments: [Segment] = []
        var buffer = name + "("
        var first = true
        func separate() { if !first { buffer += ", " }; first = false }
        func param(_ text: String, _ mark: Mark) {
            if !buffer.isEmpty { segments.append(.text(buffer)); buffer = "" }
            segments.append(.param(text, mark))
        }
        for arg in splitArguments(args) {
            separate()
            let argName = paramName(arg)
            if !argName.isEmpty, let hit = changed.firstIndex(where: { $0.name == argName }) {
                param(arg, paramMark(changed[hit].entry.mark))
                changed.remove(at: hit)
            } else {
                buffer += arg
            }
        }
        // A parameter the written signature does not show (a removed one, or a new one the line left out).
        for (_, e) in changed {
            separate()
            let shown = e.text.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? e.text
            param(shown.trimmingCharacters(in: .whitespaces), paramMark(e.mark))
        }
        buffer += ")" + (returnChange == nil ? rest : "")
        segments.append(.text(buffer))
        let merged = segments
        return Signature(segments: merged, returnChange: returnChange)
    }

    private static func paramMark(_ mark: Mark) -> Mark {
        mark == .added || mark == .removed ? mark : .modified
    }

    /// A parameter's name: its leading identifier, without a trailing `?` or `:` and type.
    private static func paramName(_ s: String) -> String {
        String(s.drop { $0 == "." || $0 == " " }.prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "$" || $0 == "@" })
    }

    /// `a, b: Record<x, y>, {c, d}` split at the commas outside brackets, braces, parentheses and
    /// angle brackets.
    private static func splitArguments(_ s: String) -> [String] {
        var out: [String] = []
        var depth = 0
        var current = ""
        var previous: Character = " "
        for c in s {
            switch c {
            case "(", "[", "{", "<": depth += 1
            case ")", "]", "}": depth = max(0, depth - 1)
            case ">": if previous != "-" && previous != "=" { depth = max(0, depth - 1) }
            default: break
            }
            if c == ",", depth == 0 {
                out.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(c)
            }
            previous = c
        }
        let last = current.trimmingCharacters(in: .whitespaces)
        if !last.isEmpty || !out.isEmpty { out.append(last) }
        return out.filter { !$0.isEmpty }
    }
}
