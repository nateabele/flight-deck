import Foundation

extension TaskSet {
    /// The tasks the review shows (spec §7.1): the intake's change set over the triage graph, with
    /// the ops the review dropped drawn as ghosts under their own index. There is no review patch
    /// yet, so an op's stable index is its index in `changeSet.ops`; `drift` is keyed by it.
    public static func review(changeSet: ChangeSet, graph: GraphSnapshot?, drift: [Int: OpDrift] = [:],
                              dropped: Set<Int> = []) -> TaskSet {
        let ops = changeSet.ops
        let kept = ops.indices.filter { !dropped.contains($0) }
        let ghosts = Dictionary(uniqueKeysWithValues: dropped.filter(ops.indices.contains).map { ($0, ops[$0]) })
        return TaskSet(changeSet: ChangeSet(graphObservedAt: changeSet.graphObservedAt, ops: kept.map { ops[$0] }),
                       graph: graph, drift: drift, dropped: Dropped(ops: ghosts),
                       heldOps: Set(kept.filter { waitsForRelease(ops[$0]) }), stableIndices: kept)
    }

    /// The same rule `ChangeSetValidator` uses for `ValidatedChangeSet.heldOpIndices`: an
    /// `addEdge` from an existing task to a new one blocks a live task the moment it's written,
    /// so it waits for release. Computed off the op, for callers with no graph to validate.
    public static func waitsForRelease(_ op: ChangeOp) -> Bool {
        if case .addEdge(let from, let to, _) = op, case .existing = from, case .new = to { return true }
        return false
    }
}

extension TaskSet {
    /// The review's tasks with the human's edits applied: the amended change set under its stable
    /// indices, dropped ops as ghosts, and the fields edited in review marked.
    public static func review(amendments: ReviewAmendments, graph: GraphSnapshot?, drift: [Int: OpDrift] = [:]) -> TaskSet {
        let amended = amendments.amended, stable = amendments.stableIndices
        return TaskSet(changeSet: amended, graph: graph, drift: drift, dropped: amendments.dropped,
                       heldOps: Set(zip(stable, amended.ops).filter { waitsForRelease($1) }.map(\.0)),
                       reviewEdited: amendments.editedFields, stableIndices: stable)
    }
}
