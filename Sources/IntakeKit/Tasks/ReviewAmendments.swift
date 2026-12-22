import Foundation

/// A human's review edits to a plan, held as a `ChangeSetPatch` on the checkpoint's change set
/// (the same shape a polish round hands back), so the change set itself is never rewritten.
///
/// Every op has a stable index: base op *i* keeps *i*, whatever is dropped before it; the op at
/// `patch.add[k]` is `base.ops.count + k`. A `replace` keeps its index, and a `remove` keeps it
/// too (the op becomes a dropped ghost). Review state keyed by op (`confirmedDrift`,
/// `ratingOverrides`) uses these indices.
///
/// Every mutating method leaves the patch valid, so `amended` always applies. Review never
/// writes `patch.redirect`.
public struct ReviewAmendments: Equatable, Sendable {
    public var base: ChangeSet
    public var patch: ChangeSetPatch
    /// What each drop newly removed, keyed by the stable index of the op the user dropped, so
    /// `restore` can undo exactly that and nothing else.
    public var drops: [Int: ReviewDrop]

    /// A patch from disk that no longer fits `base` (an index past the end, one named twice) is
    /// trimmed to the part that does, so `amended` can never trap on a stale file.
    public init(base: ChangeSet, patch: ChangeSetPatch?, drops: [Int: ReviewDrop] = [:]) {
        self.base = base
        self.drops = drops
        var p = patch ?? ChangeSetPatch()
        var seen = Set<Int>()
        p.remove = p.remove.filter { base.ops.indices.contains($0) && seen.insert($0).inserted }
        p.replace = p.replace.filter { base.ops.indices.contains($0.index) && seen.insert($0.index).inserted }
        // Review never writes a redirect, and one can delete edges in `apply`, breaking the
        // parallel between `amended.ops` and `stableIndices`.
        p.redirect = []
        self.patch = p
    }

    /// The patch applied to the base.
    public var amended: ChangeSet {
        switch patch.apply(to: base) {
        case .success(let changeSet): return changeSet
        case .failure(let problems):
            preconditionFailure("review patch no longer applies: \(problems.problems.map(\.message))")
        }
    }

    /// Parallel to `amended.ops`.
    public var stableIndices: [Int] {
        let removed = Set(patch.remove)
        return base.ops.indices.filter { !removed.contains($0) } + patch.add.indices.map { base.ops.count + $0 }
    }

    /// Ops the review dropped, by stable index.
    public var dropped: TaskSet.Dropped {
        TaskSet.Dropped(ops: Dictionary(uniqueKeysWithValues: patch.remove.map { ($0, base.ops[$0]) }))
    }

    /// The fields each replaced op now differs from the base in.
    public var editedFields: [Int: Set<TaskSet.Field>] {
        var out: [Int: Set<TaskSet.Field>] = [:]
        for r in patch.replace {
            let fields = Set(TaskSet.Field.allCases.filter { Self.carry($0, from: base.ops[r.index], to: r.op) != r.op })
            if !fields.isEmpty { out[r.index] = fields }
        }
        return out
    }

    /// Ops Revise must not touch: the ones the human replaced or dropped.
    public var lockedIndices: Set<Int> { Set(patch.replace.map(\.index)).union(patch.remove) }

    // MARK: - Drop and restore

    private var allOps: [ChangeOp] { base.ops + patch.add }

    /// The task, every edge (base or added) naming it, and every follow-up of it, transitively
    /// (a follow-up is a task too). An edge, an edit or a reopen drops alone.
    public func cascade(dropping index: Int) -> [Int] {
        let ops = allOps
        guard ops.indices.contains(index) else { return [] }
        var out: Set<Int> = [index]
        var queue = [index]
        while let i = queue.popLast() {
            guard let ref = Self.newRef(of: ops[i]) else { continue }
            for (j, op) in ops.enumerated() where !out.contains(j) {
                let names: Bool
                switch op {
                case .addEdge(let from, let to, _): names = from.wireValue == ref || to.wireValue == ref
                case .followUp(_, let of, _, _, _, _): names = of == ref
                default: names = false
                }
                if names { out.insert(j); queue.append(j) }
            }
        }
        return out.sorted()
    }

    /// Drops the task and its cascade; returns what this drop newly removed (also kept in
    /// `drops`, for `restore`). An added edge in the cascade is deleted from the patch, so later
    /// added indices shift; the drop holds it by value. Field edits on dropped ops are stashed.
    @discardableResult
    public mutating func drop(_ index: Int) -> ReviewDrop {
        let cascade = cascade(dropping: index)
        let alreadyRemoved = Set(patch.remove)
        var delta = ReviewDrop(
            removedBase: cascade.filter { base.ops.indices.contains($0) && !alreadyRemoved.contains($0) },
            removedAdded: cascade.filter { $0 >= base.ops.count }.map { patch.add[$0 - base.ops.count] },
            stashedReplacements: patch.replace.filter { cascade.contains($0.index) })
        patch.replace.removeAll { cascade.contains($0.index) }
        patch.remove = (patch.remove + delta.removedBase).sorted()
        for i in cascade.reversed() where i >= base.ops.count { patch.add.remove(at: i - base.ops.count) }
        if let earlier = drops[index] {
            delta.removedBase = earlier.removedBase + delta.removedBase
            delta.removedAdded = earlier.removedAdded + delta.removedAdded
            delta.stashedReplacements = earlier.stashedReplacements + delta.stashedReplacements
        }
        if delta != ReviewDrop() { drops[index] = delta }
        return delta
    }

    /// Undoes exactly what `drop(index)` removed, field edits and added edges included (added
    /// edges come back at the end, under new stable indices). An edge stays dropped while a task
    /// it names is still dropped, so the plan never names a task it does not create. An index
    /// dropped without a record (a legacy `droppedOps`) restores just that op.
    public mutating func restore(_ index: Int) {
        let drop = drops.removeValue(forKey: index)
            ?? ReviewDrop(removedBase: patch.remove.contains(index) ? [index] : [])
        let (edges, others) = (drop.removedBase.filter { Self.isEdge(base.ops[$0]) }, drop.removedBase.filter { !Self.isEdge(base.ops[$0]) })
        patch.remove.removeAll { others.contains($0) }
        /// The still-dropped task an edge names, as its base index.
        func blocker(_ op: ChangeOp) -> Int? {
            guard case .addEdge(let from, let to, _) = op else { return nil }
            return patch.remove.first { i in
                guard let ref = Self.newRef(of: base.ops[i]) else { return false }
                return ref == from.wireValue || ref == to.wireValue
            }
        }
        /// An edge that stays dropped moves into the record of the task still holding it, so
        /// restoring that task brings it back.
        func hand(_ blocked: Int, _ move: (inout ReviewDrop) -> Void) {
            let key = drops.first { $0.value.removedBase.contains(blocked) }?.key ?? blocked
            move(&drops[key, default: ReviewDrop(removedBase: [blocked])])
        }
        for i in edges {
            if let b = blocker(base.ops[i]) { hand(b) { $0.removedBase.append(i) } } else { patch.remove.removeAll { $0 == i } }
        }
        for r in drop.stashedReplacements where !patch.remove.contains(r.index) && !patch.replace.contains(where: { $0.index == r.index }) {
            patch.replace.append(r)
        }
        patch.replace.sort { $0.index < $1.index }
        for edge in drop.removedAdded {
            if let b = blocker(edge) { hand(b) { $0.removedAdded.append(edge) } }
            else if !amended.ops.contains(edge) { patch.add.append(edge) }
        }
    }

    // MARK: - Fields

    public mutating func set(_ field: TaskSet.Field, to value: String?, at index: Int) throws(ReviewEditError) {
        guard base.ops.indices.contains(index), !patch.remove.contains(index) else { throw .notEditable }
        var op = current(index)
        try Self.assign(field, value, to: &op, at: index)
        store(op, at: index)
    }

    /// Puts a field back to the plan's own value.
    public mutating func revert(_ field: TaskSet.Field, at index: Int) {
        guard base.ops.indices.contains(index), patch.replace.contains(where: { $0.index == index }) else { return }
        store(Self.carry(field, from: base.ops[index], to: current(index)), at: index)
    }

    private func current(_ index: Int) -> ChangeOp {
        patch.replace.first { $0.index == index }?.op ?? base.ops[index]
    }

    /// A replacement equal to the base op is no replacement.
    private mutating func store(_ op: ChangeOp, at index: Int) {
        patch.replace.removeAll { $0.index == index }
        if op != base.ops[index] {
            patch.replace.append(.init(index: index, op: op))
            patch.replace.sort { $0.index < $1.index }
        }
    }

    // MARK: - Edges

    /// Adding back an edge the review removed un-removes it. Refuses only what the add itself
    /// breaks: an error the plan already had is not the human's to answer for.
    public mutating func addEdge(from: BeadRef, to: BeadRef, kind: EdgeKind, graph: GraphSnapshot) throws(ReviewEditError) {
        let edge = ChangeOp.addEdge(from: from, to: to, kind: kind)
        guard !amended.ops.contains(edge) else { throw .duplicateEdge }
        var trial = self
        if let i = base.ops.indices.first(where: { patch.remove.contains($0) && base.ops[$0] == edge }) {
            trial.patch.remove.removeAll { $0 == i }
        } else {
            trial.patch.add.append(edge)
        }
        func errors(_ r: ReviewAmendments) -> [ValidationError] {
            if case .failure(let f) = ChangeSetValidator.validate(r.amended, against: graph) { f.errors } else { [] }
        }
        let before = errors(self)
        if let new = errors(trial).first(where: { !before.contains($0) }) { throw .invalid(new) }
        self = trial
    }

    /// A base edge is dropped; an added edge is deleted from the patch (later added indices shift).
    public mutating func removeEdge(at index: Int) {
        if base.ops.indices.contains(index) {
            guard Self.isEdge(base.ops[index]), !patch.remove.contains(index) else { return }
            patch.remove.append(index)
            patch.remove.sort()
        } else if patch.add.indices.contains(index - base.ops.count), Self.isEdge(patch.add[index - base.ops.count]) {
            patch.add.remove(at: index - base.ops.count)
        }
    }

    // MARK: - Needs

    /// Marks the need the op at `index` creates as met. A need's JSON travels on the op itself
    /// (`NewBead.need`), so this is a replacement like any field edit.
    public mutating func setNeedMet(at index: Int, resolution: NeedResolution) throws(ReviewEditError) {
        guard base.ops.indices.contains(index), !patch.remove.contains(index),
              case .createBead(var bead) = current(index), var need = bead.need else { throw .notEditable }
        need.met = resolution
        bead.need = need
        store(.createBead(bead), at: index)
    }

    /// Folds the need at `index` into `target`: each of `dependents` gets its own edge to `target`
    /// (a task depends on its need, so the edge runs from the task), then the need is dropped with
    /// the edges that named it. Never writes a redirect. An edge the plan already has is not doubled.
    public mutating func merge(need index: Int, into target: BeadRef, dependents: [BeadRef]) {
        for dependent in dependents {
            let edge = ChangeOp.addEdge(from: dependent, to: target, kind: .blocks)
            if !amended.ops.contains(edge) { patch.add.append(edge) }
        }
        drop(index)
    }

    // MARK: - Resuming a partial release

    /// The first task in `created` (tempId → the id a partial release gave it) that `self`
    /// changes or drops relative to `before`, as `.alreadyCreated`; nil when none is touched.
    /// Such a task is in the task tracker already: the resumed release reuses it by tempId and
    /// writes nothing to it, so an edit here would be shown in review and never land.
    public func touchedCreated(since before: ReviewAmendments, created: [String: String]) -> ReviewEditError? {
        guard !created.isEmpty else { return nil }
        let was = Self.creates(before.amended.ops), now = Self.creates(amended.ops)
        for (tempId, op) in was.sorted(by: { $0.key < $1.key }) where created[tempId] != nil && now[tempId] != op {
            return .alreadyCreated(title: Self.title(of: op), id: created[tempId] ?? tempId)
        }
        return nil
    }

    private static func creates(_ ops: [ChangeOp]) -> [String: ChangeOp] {
        var out: [String: ChangeOp] = [:]
        for op in ops {
            switch op {
            case .createBead(let b): out[b.tempId] = op
            case .followUp(let tempId, _, _, _, _, _): out[tempId] = op
            default: break
            }
        }
        return out
    }

    private static func title(of op: ChangeOp) -> String {
        switch op {
        case .createBead(let b): b.title
        case .followUp(_, _, let title, _, _, _): title
        default: ""
        }
    }

    // MARK: - Op helpers

    private static func isEdge(_ op: ChangeOp) -> Bool { if case .addEdge = op { true } else { false } }

    /// `new:<tempId>` for an op that creates a task.
    private static func newRef(of op: ChangeOp) -> String? {
        switch op {
        case .createBead(let b): "new:\(b.tempId)"
        case .followUp(let tempId, _, _, _, _, _): "new:\(tempId)"
        default: nil
        }
    }

    private static func title(_ value: String?) throws(ReviewEditError) -> String {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { throw .emptyTitle }
        if let problem = BeadFieldRules.titleProblem(value ?? "") { throw .refusedByTracker(problem) }
        return value ?? ""
    }

    /// The comma-separated labels a person typed, each held to br's rule (`BeadFieldRules`): a
    /// label release would fail on is refused here, with the reason, rather than at step 2 of 120.
    private static func labels(_ value: String?) throws(ReviewEditError) -> [String] {
        let labels = (value ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        for label in labels { if let problem = BeadFieldRules.labelProblem(label) { throw .refusedByTracker(problem) } }
        return labels
    }

    private static func type(_ value: String?) throws(ReviewEditError) -> String {
        let type = value?.trimmingCharacters(in: .whitespaces) ?? ""
        if let problem = BeadFieldRules.typeProblem(type) { throw .refusedByTracker(problem) }
        return type
    }

    private static func assign(_ field: TaskSet.Field, _ value: String?, to op: inout ChangeOp, at index: Int) throws(ReviewEditError) {
        func priority() throws(ReviewEditError) -> Int {
            guard let value, let p = Int(value.trimmingCharacters(in: .whitespaces)) else { throw .notEditable }
            if let problem = BeadFieldRules.priorityProblem(p) { throw .refusedByTracker(problem) }
            return p
        }
        /// Whole minutes in `ChangeSetValidator.estimateRange`; empty is none.
        func estimate() throws(ReviewEditError) -> Int? {
            let text = value?.trimmingCharacters(in: .whitespaces) ?? ""
            if text.isEmpty { return nil }
            guard let minutes = Int(text) else { throw .estimateNotWholeMinutes }
            guard ChangeSetValidator.estimateRange.contains(minutes) else {
                throw .invalid(.estimateOutOfRange(op: index, minutes: minutes))
            }
            return minutes
        }
        switch op {
        case .createBead(var b):
            switch field {
            case .title: b.title = try Self.title(value)
            case .description: b.description = value ?? ""
            case .acceptance: b.acceptance = value
            case .priority: b.priority = try priority()
            case .labels: b.labels = try Self.labels(value)
            case .type: b.type = try Self.type(value)
            case .estimate: b.estimateMinutes = try estimate()
            }
            op = .createBead(b)
        case .followUp(let tempId, let of, var title, var description, let pre, var estimateMinutes):
            switch field {
            case .title: title = try Self.title(value)
            case .description: description = value ?? ""
            case .estimate: estimateMinutes = try estimate()
            default: throw .notEditable
            }
            op = .followUp(tempId: tempId, of: of, title: title, description: description, pre: pre, estimateMinutes: estimateMinutes)
        case .editBead(let id, var set, let pre, let delivery):
            switch field {
            case .title: set.title = value == nil ? nil : try Self.title(value)
            case .description: set.description = value
            case .acceptance: set.acceptance = value
            case .priority: set.priority = value == nil ? nil : try priority()
            case .estimate: set.estimateMinutes = try estimate()
            case .labels, .type: throw .notEditable
            }
            op = .editBead(id: id, set: set, pre: pre, delivery: delivery)
        case .addEdge, .reopen:
            throw .notEditable
        }
    }

    /// `dst` with `field` taken from `src`; `dst` unchanged where the op kind doesn't carry it.
    private static func carry(_ field: TaskSet.Field, from src: ChangeOp, to dst: ChangeOp) -> ChangeOp {
        switch (src, dst) {
        case (.createBead(let s), .createBead(var d)):
            switch field {
            case .title: d.title = s.title
            case .description: d.description = s.description
            case .acceptance: d.acceptance = s.acceptance
            case .priority: d.priority = s.priority
            case .labels: d.labels = s.labels
            case .type: d.type = s.type
            case .estimate: d.estimateMinutes = s.estimateMinutes
            }
            return .createBead(d)
        case (.followUp(_, _, let sTitle, let sDescription, _, let sEstimate), .followUp(let tempId, let of, var title, var description, let pre, var estimateMinutes)):
            switch field {
            case .title: title = sTitle
            case .description: description = sDescription
            case .estimate: estimateMinutes = sEstimate
            default: break
            }
            return .followUp(tempId: tempId, of: of, title: title, description: description, pre: pre, estimateMinutes: estimateMinutes)
        case (.editBead(_, let s, _, _), .editBead(let id, var d, let pre, let delivery)):
            switch field {
            case .title: d.title = s.title
            case .description: d.description = s.description
            case .acceptance: d.acceptance = s.acceptance
            case .priority: d.priority = s.priority
            case .estimate: d.estimateMinutes = s.estimateMinutes
            case .labels, .type: break
            }
            return .editBead(id: id, set: d, pre: pre, delivery: delivery)
        default:
            return dst
        }
    }
}

public enum ReviewEditError: Error, Equatable, Sendable {
    /// The edit would make the plan invalid; the message is `ValidationError.userMessage`.
    case invalid(ValidationError)
    /// An existing-only task, or a field the op kind doesn't carry.
    case notEditable
    case duplicateEdge
    case emptyTitle
    /// An estimate that is not a whole number.
    case estimateNotWholeMinutes
    /// A value the task tracker (`br`) would refuse at release, with its reason
    /// (`BeadFieldRules`): a label with a `/`, a priority of 5, a 600-character title.
    case refusedByTracker(String)
    /// The task was made by the partial release this review finishes (`Intake.priorRelease`).
    case alreadyCreated(title: String, id: String)

    public var message: String {
        switch self {
        case .invalid(let error): error.userMessage
        case .notEditable: "that can't be edited here"
        case .duplicateEdge: "that dependency is already in the plan"
        case .emptyTitle: "a task needs a title"
        case .estimateNotWholeMinutes: "Enter the estimate in whole minutes."
        case .refusedByTracker(let reason): reason.prefix(1).uppercased() + reason.dropFirst() + "."
        case .alreadyCreated(let title, let id):
            "\u{201C}\(title)\u{201D} was already created as \(id) by the release that stopped partway, so it can't be changed or dropped here. Change it with br."
        }
    }
}

/// What one drop newly removed, by value, so restoring it is exact: the base ops it removed,
/// the added ops it deleted from the patch, and the field edits it set aside.
public struct ReviewDrop: Codable, Equatable, Sendable {
    public var removedBase: [Int]
    public var removedAdded: [ChangeOp]
    public var stashedReplacements: [ChangeSetPatch.Replacement]
    public init(removedBase: [Int] = [], removedAdded: [ChangeOp] = [], stashedReplacements: [ChangeSetPatch.Replacement] = []) {
        self.removedBase = removedBase; self.removedAdded = removedAdded; self.stashedReplacements = stashedReplacements
    }
}
