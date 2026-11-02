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

    /// Why `patch` is outside the scope, one line per offending entry; empty when it is allowed.
    /// Each line names the index or id, for the agent, in words the human can read too.
    public func problems(_ patch: ChangeSetPatch) -> [String] {
        let chosen = Set(revision.chosen)
        func inScope(_ op: ChangeOp) -> Bool {
            if case .addEdge(let from, let to, _) = op { return chosen.contains(from.wireValue) || chosen.contains(to.wireValue) }
            return Self.node(of: op).map(chosen.contains) ?? false
        }
        func named(_ i: Int, _ verb: String) -> String? {
            guard base.ops.indices.contains(i) else { return nil }
            if revision.locked.contains(i) {
                return "index \(i) was edited by the reviewer and is locked; it may not be \(verb)"
            }
            guard inScope(base.ops[i]) else {
                return "index \(i) (\(Self.describe(base.ops[i]))) is not one of the tasks the reviewer sent back; it may not be \(verb)"
            }
            return nil
        }
        var out: [String] = []
        out += patch.remove.compactMap { named($0, "removed") }
        for r in patch.replace {
            if let problem = named(r.index, "replaced") { out.append(problem) }
            else if base.ops.indices.contains(r.index), !inScope(r.op) {
                out.append("index \(r.index) may only be replaced by an op for a task the reviewer sent back, "
                           + "not \(Self.describe(r.op))")
            }
        }
        // The tasks a locked op is about: its own task, or both ends of a locked link.
        let lockedTasks = Set(revision.locked.filter(base.ops.indices.contains).flatMap { i -> [String] in
            if case .addEdge(let from, let to, _) = base.ops[i] { return [from.wireValue, to.wireValue] }
            return Self.node(of: base.ops[i]).map { [$0] } ?? []
        })
        for op in patch.add {
            if revision.droppedSignatures.contains(op) {
                out.append("the reviewer dropped \(Self.describe(op)); it may not be added back")
            } else if let target = Self.existingTarget(of: op) {
                // An added edit, reopen or follow-up changes an existing task as surely as a replace.
                if !chosen.contains(target) {
                    out.append("an added op for `\(target)` changes a task the reviewer did not send back")
                } else if lockedTasks.contains(target) {
                    out.append("an added op for `\(target)` changes a task the reviewer edited, which is locked")
                }
            }
        }
        for r in patch.redirect {
            if !chosen.contains(r.from) {
                out.append("`\(r.from)` is not one of the tasks the reviewer sent back; it may not be merged away")
            } else if lockedTasks.contains(r.from) {
                // A redirect rewrites every link naming `from`, the locked ones included.
                out.append("`\(r.from)` has an op the reviewer edited, which is locked; it may not be merged away")
            }
        }
        return out
    }

    /// The locked ops `result` no longer has exactly as the reviewer left them — the check after
    /// the patch is applied, which catches whatever the per-entry rules in `problems` miss.
    public func lockedChanges(in result: ChangeSet) -> [String] {
        var remaining = result.ops
        return revision.locked.sorted().filter(base.ops.indices.contains).compactMap { i in
            if let found = remaining.firstIndex(of: base.ops[i]) { remaining.remove(at: found); return nil }
            return "index \(i) (\(Self.describe(base.ops[i]))) was edited by the reviewer and is locked, but the patch changed it"
        }
    }

    /// The existing task an op changes: an edit's or reopen's id, a follow-up's `of`.
    private static func existingTarget(of op: ChangeOp) -> String? {
        switch op {
        case .editBead(let id, _, _, _), .reopen(let id, _, _): id
        case .followUp(_, let of, _, _, _): of
        case .createBead, .addEdge: nil
        }
    }

    /// The task an op is about: `new:<tempId>` for a create or follow-up, the id for an existing
    /// task's edit or reopen, nil for an edge.
    static func node(of op: ChangeOp) -> String? {
        switch op {
        case .createBead(let b): "new:\(b.tempId)"
        case .followUp(let tempId, _, _, _, _): "new:\(tempId)"
        case .editBead(let id, _, _, _), .reopen(let id, _, _): id
        case .addEdge: nil
        }
    }

    private static func describe(_ op: ChangeOp) -> String {
        if case .addEdge(let from, let to, let kind) = op { return "the \(kind.rawValue) link `\(from.wireValue)` → `\(to.wireValue)`" }
        return node(of: op).map { "`\($0)`" } ?? "an op"
    }
}
