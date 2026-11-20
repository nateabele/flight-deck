import Foundation

/// What a Revise round's patch may touch (spec §7.5): the tasks the reviewer sent back and the
/// edges that name them — nothing the reviewer edited (`Revision.locked`), and nothing the
/// reviewer dropped added back. New tasks and edges are free, so a chosen task can be split; an
/// added op that changes an existing task is held to the same scope (spec: the round "may not
/// touch anything the reviewer dropped or edited").
///
/// Checked before the patch is applied, so a refusal goes through the same single correction
/// turn a polish patch that names a missing op gets (`RoundExecutor.patchSeat`). An index outside
/// the change set is left to `ChangeSetPatch.apply`, which already reports it.
public struct ReviseScope: Equatable, Sendable {
    public let revision: Revision
    public let base: ChangeSet

    public init(revision: Revision, base: ChangeSet) {
        self.revision = revision
        self.base = base
    }

    /// One reason a patch is outside the scope, in two voices: `message` is precise (op indices,
    /// ids) for the agent's correction turn, `userMessage` names tasks by title and speaks to the
    /// human as "you", for the review bar.
    public struct Problem: Equatable, Sendable {
        public let message: String
        public let userMessage: String
    }

    /// Why `patch` is outside the scope, one entry per offending entry; empty when it is allowed.
    public func problems(_ patch: ChangeSetPatch) -> [Problem] {
        let chosen = Set(revision.chosen)
        func inScope(_ op: ChangeOp) -> Bool {
            if case .addEdge(let from, let to, _) = op { return chosen.contains(from.wireValue) || chosen.contains(to.wireValue) }
            return Self.node(of: op).map(chosen.contains) ?? false
        }
        func named(_ i: Int, _ verb: String) -> Problem? {
            guard base.ops.indices.contains(i) else { return nil }
            let title = label(base.ops[i])
            if revision.locked.contains(i) {
                return Problem(message: "index \(i) was edited by the reviewer and is locked; it may not be \(verb)",
                               userMessage: "the planner tried to change \(title), which you edited")
            }
            guard inScope(base.ops[i]) else {
                return Problem(message: "index \(i) (\(Self.describe(base.ops[i]))) is not one of the tasks the reviewer sent back; it may not be \(verb)",
                               userMessage: "the planner tried to change \(title), which you did not send back")
            }
            return nil
        }
        var out: [Problem] = []
        out += patch.remove.compactMap { named($0, "removed") }
        for r in patch.replace {
            if let problem = named(r.index, "replaced") { out.append(problem) }
            else if base.ops.indices.contains(r.index), !inScope(r.op) {
                out.append(Problem(message: "index \(r.index) may only be replaced by an op for a task the reviewer sent back, "
                                            + "not \(Self.describe(r.op))",
                                   userMessage: "the planner tried to swap \(label(base.ops[r.index])) for \(label(r.op)), "
                                                + "which you did not send back"))
            }
        }
        // The tasks a locked op is about: its own task, or both ends of a locked link.
        let lockedTasks = Set(revision.locked.filter(base.ops.indices.contains).flatMap { i -> [String] in
            if case .addEdge(let from, let to, _) = base.ops[i] { return [from.wireValue, to.wireValue] }
            return Self.node(of: base.ops[i]).map { [$0] } ?? []
        })
        for op in patch.add {
            if revision.droppedSignatures.contains(op) {
                out.append(Problem(message: "the reviewer dropped \(Self.describe(op)); it may not be added back",
                                   userMessage: "the planner tried to add back \(label(op)), which you dropped"))
            } else if let target = Self.existingTarget(of: op) {
                // An added edit, reopen or follow-up changes an existing task as surely as a replace.
                if !chosen.contains(target) {
                    out.append(Problem(message: "an added op for `\(target)` changes a task the reviewer did not send back",
                                       userMessage: "the planner tried to change \(label(id: target)), which you did not send back"))
                } else if lockedTasks.contains(target) {
                    out.append(Problem(message: "an added op for `\(target)` changes a task the reviewer edited, which is locked",
                                       userMessage: "the planner tried to change \(label(id: target)), which you edited"))
                }
            }
        }
        for r in patch.redirect {
            if !chosen.contains(r.from) {
                out.append(Problem(message: "`\(r.from)` is not one of the tasks the reviewer sent back; it may not be merged away",
                                   userMessage: "the planner tried to merge away \(label(id: r.from)), which you did not send back"))
            } else if lockedTasks.contains(r.from) {
                // A redirect rewrites every link naming `from`, the locked ones included.
                out.append(Problem(message: "`\(r.from)` has an op the reviewer edited, which is locked; it may not be merged away",
                                   userMessage: "the planner tried to merge away \(label(id: r.from)), which you edited"))
            }
        }
        return out
    }

    /// The locked ops `result` no longer has exactly as the reviewer left them — the check after
    /// the patch is applied, which catches whatever the per-entry rules in `problems` miss.
    public func lockedChanges(in result: ChangeSet) -> [Problem] {
        var remaining = result.ops
        return revision.locked.sorted().filter(base.ops.indices.contains).compactMap { i in
            if let found = remaining.firstIndex(of: base.ops[i]) { remaining.remove(at: found); return nil }
            return Problem(message: "index \(i) (\(Self.describe(base.ops[i]))) was edited by the reviewer and is locked, but the patch changed it",
                           userMessage: "the planner changed \(label(base.ops[i])), which you edited")
        }
    }

    /// A task as a person knows it: its title in curly quotes, from the create, follow-up or
    /// edit that names it in `base`; the id (without `new:`) when no op carries a title.
    private func label(id: String) -> String {
        let title = base.ops.lazy.compactMap { op -> String? in
            switch op {
            case .createBead(let b) where "new:\(b.tempId)" == id: b.title
            case .followUp(let tempId, _, let title, _, _, _) where "new:\(tempId)" == id: title
            case .editBead(let existing, let set, _, _) where existing == id: set.title
            default: nil
            }
        }.first
        return "\u{201C}\(title ?? (id.hasPrefix("new:") ? String(id.dropFirst(4)) : id))\u{201D}"
    }

    /// An op as a person knows it: its task, or "the link between X and Y".
    private func label(_ op: ChangeOp) -> String {
        if case .addEdge(let from, let to, _) = op { return "the link between \(label(id: from.wireValue)) and \(label(id: to.wireValue))" }
        return Self.node(of: op).map { label(id: $0) } ?? "a task"
    }

    /// The existing task an op changes: an edit's or reopen's id, a follow-up's `of`.
    private static func existingTarget(of op: ChangeOp) -> String? {
        switch op {
        case .editBead(let id, _, _, _), .reopen(let id, _, _): id
        case .followUp(_, let of, _, _, _, _): of
        case .createBead, .addEdge: nil
        }
    }

    /// The task an op is about: `new:<tempId>` for a create or follow-up, the id for an existing
    /// task's edit or reopen, nil for an edge.
    static func node(of op: ChangeOp) -> String? {
        switch op {
        case .createBead(let b): "new:\(b.tempId)"
        case .followUp(let tempId, _, _, _, _, _): "new:\(tempId)"
        case .editBead(let id, _, _, _), .reopen(let id, _, _): id
        case .addEdge: nil
        }
    }

    private static func describe(_ op: ChangeOp) -> String {
        if case .addEdge(let from, let to, let kind) = op { return "the \(kind.rawValue) link `\(from.wireValue)` → `\(to.wireValue)`" }
        return node(of: op).map { "`\($0)`" } ?? "an op"
    }
}
