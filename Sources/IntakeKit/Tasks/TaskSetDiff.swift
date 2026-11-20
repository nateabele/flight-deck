import Foundation

/// One round's task changes against the round before it: the tasks it added and removed, and
/// for each task it changed, which fields and dependencies — what the Task Changes tab colours,
/// and (through `overlay`) what a Revise round marks "revised".
public struct TaskSetDiff: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case added, removed, changed }

    public struct FieldChange: Equatable, Sendable {
        public var field: String
        public var old: String?
        public var new: String?
        public init(field: String, old: String?, new: String?) { self.field = field; self.old = old; self.new = new }
    }

    /// Dependencies are compared on the side that names them (the edge's `from`), so an edge
    /// is one change, not one on each task it joins. `added` and `removed` are task ids.
    public struct LinkChange: Equatable, Sendable {
        public var relation: String
        public var added: [String]
        public var removed: [String]
        public init(relation: String, added: [String], removed: [String]) {
            self.relation = relation; self.added = added; self.removed = removed
        }
    }

    public struct Entry: Equatable, Identifiable, Sendable {
        public var id: String
        public var kind: Kind
        /// The task's title as it is now; as it was, for a removed one.
        public var title: String
        public var fields: [FieldChange]
        public var links: [LinkChange]
        public init(id: String, kind: Kind, title: String, fields: [FieldChange] = [], links: [LinkChange] = []) {
            self.id = id; self.kind = kind; self.title = title; self.fields = fields; self.links = links
        }
    }

    public var entries: [Entry]
    public var unchangedCount: Int
    /// The removed tasks as they were, for `overlay`'s ghosts.
    private var removedNodes: [TaskSet.Node]

    /// Tasks an edge merely names (`.existing`) are never added or removed — the plan didn't
    /// make them — but a dependency one of them gained or lost is still a change. Compare to an
    /// empty set for the first task set (Encode's): every task is added.
    public init(from old: TaskSet, to new: TaskSet) {
        var entries: [Entry] = []
        var unchanged = 0
        for node in new.nodes {
            guard let was = old.node(node.id) else {
                if node.origin != .existing { entries.append(Entry(id: node.id, kind: .added, title: node.title)) }
                continue
            }
            let fields = Self.fieldChanges(was, node), links = Self.linkChanges(old, new, id: node.id)
            if fields.isEmpty && links.isEmpty {
                if node.origin != .existing { unchanged += 1 }
            } else {
                entries.append(Entry(id: node.id, kind: .changed, title: node.title, fields: fields, links: links))
            }
        }
        let removed = old.nodes.filter { new.node($0.id) == nil && $0.origin != .existing }
        entries += removed.map { Entry(id: $0.id, kind: .removed, title: $0.title) }
        self.entries = entries
        self.unchangedCount = unchanged
        self.removedNodes = removed
    }

    /// `set` with its tones from this diff: added, `changedTone` for a changed task (`.revised`
    /// when the diff is a Revise round's), and each removed task appended as a ghost with tone
    /// `.removed`. A ghost is not `isDropped` (that is only "dropped in review"), carries no
    /// edges, and keeps the wave it had in the old set, clamped to the new set's last wave so it never adds a column.
    public func overlay(_ set: TaskSet, changedTone: TaskSet.Tone = .changed) -> TaskSet {
        var out = set
        let tones = Dictionary(entries.compactMap { entry -> (String, TaskSet.Tone)? in
            switch entry.kind {
            case .added: (entry.id, .added)
            case .changed: (entry.id, changedTone)
            case .removed: nil
            }
        }, uniquingKeysWith: { a, _ in a })
        out.nodes = out.nodes.map { node in
            var node = node
            node.tone = tones[node.id] ?? .none
            return node
        }
        let lastWave = max(set.waveCount - 1, 0)
        out.nodes += removedNodes.map { node in
            var ghost = node
            ghost.tone = .removed
            ghost.wave = min(node.wave, lastWave)
            ghost.isDropped = false
            return ghost
        }
        return out
    }

    static func fieldChanges(_ a: TaskSet.Node, _ b: TaskSet.Node) -> [FieldChange] {
        var out: [FieldChange] = []
        func check(_ field: String, _ x: String?, _ y: String?) {
            let x = x.flatMap { $0.isEmpty ? nil : $0 }, y = y.flatMap { $0.isEmpty ? nil : $0 }
            if x != y { out.append(FieldChange(field: field, old: x, new: y)) }
        }
        check("Title", a.title, b.title)
        check("Kind of change", origin(a.origin), origin(b.origin))
        check("Type", a.type, b.type)
        check("Priority", a.priority.map { "P\($0)" }, b.priority.map { "P\($0)" })
        // An edit's new estimate is its "New estimate" line; the same change is not said twice.
        if a.edits?.estimateMinutes == b.edits?.estimateMinutes {
            check("Estimate", a.estimateMinutes.map { "\($0) min" }, b.estimateMinutes.map { "\($0) min" })
        }
        check("Labels", a.labels.joined(separator: ", "), b.labels.joined(separator: ", "))
        check("Task kind", a.taskKind, b.taskKind)
        check("Description", a.description, b.description)
        check("Acceptance", a.acceptance, b.acceptance)
        check("New title", a.edits?.title, b.edits?.title)
        check("New description", a.edits?.description, b.edits?.description)
        check("New acceptance", a.edits?.acceptance, b.edits?.acceptance)
        check("New priority", a.edits?.priority.map { "P\($0)" }, b.edits?.priority.map { "P\($0)" })
        check("New estimate", a.edits?.estimateMinutes.map { "\($0) min" }, b.edits?.estimateMinutes.map { "\($0) min" })
        check("Delivery", a.delivery.map(delivery), b.delivery.map(delivery))
        check("Reopen reason", a.reason, b.reason)
        return out
    }

    static func linkChanges(_ old: TaskSet, _ new: TaskSet, id: String) -> [LinkChange] {
        func targets(_ set: TaskSet, _ kind: EdgeKind) -> [String] {
            set.edges.filter { $0.from == id && $0.kind == kind && !$0.isDropped }.map(\.to)
        }
        return [("Depends on", EdgeKind.blocks), ("Child of", .parentChild), ("Related to", .related)].compactMap { name, kind in
            let x = targets(old, kind), y = targets(new, kind)
            let added = y.filter { !x.contains($0) }, removed = x.filter { !y.contains($0) }
            return added.isEmpty && removed.isEmpty ? nil : LinkChange(relation: name, added: added, removed: removed)
        }
    }

    static func origin(_ o: TaskSet.Origin) -> String {
        switch o {
        case .new: "New task"
        case .followUp(let of): "Follow-up on \(of)"
        case .edit: "Edit to an existing task"
        case .reopen: "Reopen"
        case .existing: "Existing task"
        }
    }

    static func delivery(_ d: Delivery) -> String {
        let rating = switch d.rating {
        case .clarifying: "Clarifying"
        case .scopeChange: "Scope change"
        case .invalidating: "Invalidating"
        }
        return "\(rating): \(d.reason)"
    }
}

/// Word by word, what was kept, dropped and added between two versions of a field — so a
/// changed description shows its two new words in place, not two whole paragraphs to compare.
public enum WordDiff {
    public enum Kind: Equatable, Sendable { case same, removed, added }
    public struct Run: Equatable, Sendable {
        public var text: String
        public var kind: Kind
        public init(text: String, kind: Kind) { self.text = text; self.kind = kind }
    }

    public static func runs(_ old: String, _ new: String) -> [Run] {
        let a = tokens(old), b = tokens(new)
        let diff = b.difference(from: a)
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in diff {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var out: [Run] = []
        func emit(_ text: String, _ kind: Kind) {
            if let last = out.last, last.kind == kind { out[out.count - 1].text += text } else { out.append(Run(text: text, kind: kind)) }
        }
        var i = 0, j = 0
        while i < a.count || j < b.count {
            if i < a.count, removed.contains(i) { emit(a[i], .removed); i += 1 }
            else if j < b.count, inserted.contains(j) { emit(b[j], .added); j += 1 }
            else if i < a.count, j < b.count { emit(b[j], .same); i += 1; j += 1 }
            else if i < a.count { emit(a[i], .removed); i += 1 }
            else { emit(b[j], .added); j += 1 }
        }
        return out
    }

    /// Words with the whitespace after each, so joining the runs gives the text back.
    static func tokens(_ s: String) -> [String] {
        var out: [String] = [], current = ""
        var inSpace = false
        for ch in s {
            if ch.isWhitespace { inSpace = true; current.append(ch) }
            else {
                if inSpace { out.append(current); current = ""; inSpace = false }
                current.append(ch)
            }
        }
        if !current.isEmpty { out.append(current) }
        return out
    }
}
