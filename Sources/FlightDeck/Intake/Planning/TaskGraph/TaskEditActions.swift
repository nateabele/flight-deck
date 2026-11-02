import Foundation
import IntakeKit

/// The review's edits as the task views and the inspector make them (spec §7.2–§7.4, §7.6): the
/// `IntakeService` mutators, each registered with the window's undo manager as one step named
/// after it. A step holds the review's whole edit state from before the edit and from after it,
/// and puts one or the other back (`IntakeService.restoreReviewState`), so no edit is ever
/// inverted by hand. Only `.review` has one of these; every other state is read-only.
@MainActor
struct TaskEditActions {
    let service: IntakeService
    let intakeID: UUID
    let undo: UndoManager?
    /// The review's read of the live graph: who holds an in-progress task, and the drift's
    /// suggested rating. Nil until it has been read.
    var review: ReleaseReview? = nil

    func drop(_ op: Int) { record("Drop Task") { service.dropTask(intakeID, op: op) } }

    /// A task another drop took with it (a follow-up) restores that whole drop, so nothing it
    /// cascaded to is left behind.
    func restore(_ op: Int) {
        let drops = service.intake(intakeID)?.reviewDrops ?? [:]
        let key = drops[op] != nil ? op : drops.first { $0.value.removedBase.contains(op) }?.key ?? op
        record("Restore Task") { service.restore(intakeID, op: key) }
    }

    /// What dropping `op` would take with it, itself included, by stable index; changes nothing.
    func cascadePreview(_ op: Int) -> [Int] { service.cascade(intakeID, dropping: op) }

    func setField(_ op: Int, _ f: TaskSet.Field, _ v: String?) -> ReviewEditError? {
        record("Edit \(Self.name(f))") { service.setField(intakeID, op: op, f, v) }
    }

    func revert(_ op: Int, _ f: TaskSet.Field) {
        record("Revert \(Self.name(f))") { service.revertField(intakeID, op: op, f) }
    }

    /// Node ids: `from` depends on `to` for `.blocks`, is a child of it for `.parentChild`.
    func addEdge(from: String, to: String, kind: EdgeKind) -> ReviewEditError? {
        record("Add \(Self.noun(kind))") {
            service.addEdge(intakeID, from: BeadRef(parsing: from), to: BeadRef(parsing: to), kind: kind)
        }
    }

    func removeEdge(_ op: Int) {
        let kind: EdgeKind = if case .addEdge(_, _, let kind)? = service.reviewOps(intakeID)[safe: op] { kind } else { .blocks }
        record("Remove \(Self.noun(kind))") { service.removeEdge(intakeID, op: op) }
    }

    func confirmDrift(_ op: Int) { record("Confirm Change") { service.confirmDrift(intakeID, op: op) } }

    func setRating(_ op: Int, _ r: DeliveryRating) { record("Set Rating") { service.setRating(intakeID, op: op, r) } }

    // MARK: - Reading, for the inspector

    func isConfirmed(_ op: Int) -> Bool { service.intake(intakeID)?.confirmedDrift.contains(op) ?? false }

    /// What a drop of `op` also takes, in words, for the confirmation popover: the edges naming
    /// it, and its follow-ups. What is already dropped is not counted again.
    func dropPreview(_ op: Int) -> (dependencies: [String], followUps: [String]) {
        let ops = service.reviewOps(intakeID)
        let gone = service.intake(intakeID)?.droppedOps ?? []
        let words = ReviewBarModel(ops: ops, drift: [:], dropped: [], titles: titles)
        var out: (dependencies: [String], followUps: [String]) = ([], [])
        for i in cascadePreview(op) where i != op && !gone.contains(i) && ops.indices.contains(i) {
            switch ops[i] {
            case .addEdge: out.dependencies.append(words.line(ops[i]).text)
            default: out.followUps.append(words.line(ops[i]).text)
            }
        }
        return out
    }

    /// The op behind a link the inspector lists, when it is an edge the review can remove (a
    /// follow-up's implied `related` link is the follow-up itself, not an edge).
    func edgeOp(_ edge: TaskSet.Edge) -> Int? {
        guard let op = edge.opIndex, case .addEdge? = service.reviewOps(intakeID)[safe: op] else { return nil }
        return op
    }

    /// What a link picker offers: every task in the plan, then the existing tasks in the graph
    /// the plan was checked against that the plan doesn't name. By id, with its title.
    func linkCandidates(in set: TaskSet) -> [(id: String, title: String)] {
        let planned = set.nodes.filter { !$0.isDropped }.map { (id: $0.id, title: $0.title) }
        let named = Set(set.nodes.map(\.id))
        let existing = (service.triageGraph(intakeID)?.beads ?? [:]).values
            .filter { !named.contains($0.id) }
            .sorted { $0.id < $1.id }
            .map { (id: $0.id, title: $0.title) }
        return planned + existing
    }

    /// Drifted ops behind `node`: its own, and those of the edges it depends through (a drifted
    /// edge's task is the one that depends, as `ReviewBarModel.nextDriftedTask` picks it).
    func drifts(for node: TaskSet.Node, in set: TaskSet) -> [(op: Int, text: String, reason: String, suggested: DeliveryRating?)] {
        guard let review else { return [] }
        let ops = service.reviewOps(intakeID)
        let words = ReviewBarModel(ops: ops, drift: [:], dropped: [], titles: titles)
        let indices = ([node.opIndex].compactMap { $0 } + set.edges.filter { $0.from == node.id && !$0.isDropped }.compactMap(\.opIndex))
        return Array(Set(indices)).sorted().compactMap { i in
            guard case .drifted(let reason, let suggested)? = review.drift[i], ops.indices.contains(i) else { return nil }
            return (i, words.line(ops[i]).text, reason, suggested)
        }
    }

    private var titles: [String: String] {
        review?.titles ?? service.triageGraph(intakeID)?.beads.mapValues(\.title) ?? [:]
    }

    /// An in-progress existing task an edit changes (spec §7.6): its holder, the rating release
    /// will deliver with, and what release will do about the holder. Gated on the live state
    /// for a drifted op, not the triage-time `pre`: a confirmed drift releases against the task
    /// as it is now. Nil for any other op, or before the review has been read.
    func inProgress(_ op: Int) -> (holder: String, rating: DeliveryRating, planned: String)? {
        guard let review, let intake = service.intake(intakeID),
              case .editBead(_, _, _, let delivery)? = service.reviewOps(intakeID)[safe: op],
              !intake.droppedOps.contains(op),
              let pre = review.effectivePre(op), pre.status == "in_progress", let holder = pre.assignee else { return nil }
        let drifted: (reason: String, suggested: DeliveryRating?)? =
            if case .drifted(let reason, let suggested)? = review.drift[op] { (reason, suggested) } else { nil }
        let rating = intake.ratingOverrides[op] ?? delivery?.rating ?? drifted?.suggested ?? .scopeChange
        let planned = ReviewBarModel.plannedDelivery(
            assignee: holder, rating: rating, reason: delivery?.reason ?? drifted?.reason ?? "",
            hasSession: service.holderHasSession(project: intake.projectPath, agent: holder))
        return (holder, rating, planned)
    }

    // MARK: - Undo

    /// The part of the intake an edit can change.
    private struct Snapshot: Equatable {
        var patch: ChangeSetPatch?
        var drops: [Int: ReviewDrop]
        var confirmed: Set<Int>
        var ratings: [Int: DeliveryRating]
    }

    /// Review only: outside it the mutators change nothing, and nothing is registered.
    private var snapshot: Snapshot? {
        guard let i = service.intake(intakeID), i.state == .review else { return nil }
        return Snapshot(patch: i.reviewPatch, drops: i.reviewDrops, confirmed: i.confirmedDrift, ratings: i.ratingOverrides)
    }

    /// Runs `edit` and registers one undo step for it, if it changed anything.
    @discardableResult
    private func record<T>(_ name: String, _ edit: () -> T) -> T {
        let before = snapshot
        let out = edit()
        if let before, let after = snapshot, after != before { register(name, back: before, forward: after) }
        return out
    }

    /// Undo puts `back`, and registers the redo that puts `forward` (`registerUndo` during an
    /// undo lands on the redo stack, and during a redo on the undo stack). A group of its own, so
    /// two edits in one event are still two steps.
    private func register(_ name: String, back: Snapshot, forward: Snapshot) {
        guard let undo else { return }
        let id = intakeID
        undo.beginUndoGrouping()
        defer { undo.endUndoGrouping() }
        undo.registerUndo(withTarget: service) { service in
            MainActor.assumeIsolated {
                service.restoreReviewState(id, patch: back.patch, drops: back.drops, confirmed: back.confirmed, ratings: back.ratings)
                TaskEditActions(service: service, intakeID: id, undo: undo).register(name, back: forward, forward: back)
            }
        }
        undo.setActionName(name)
    }

    // MARK: - Words

    static func name(_ field: TaskSet.Field) -> String { field.rawValue.capitalized }

    static func noun(_ kind: EdgeKind) -> String {
        switch kind {
        case .blocks: "Dependency"
        case .parentChild: "Parent Link"
        case .related: "Related Link"
        }
    }
}
