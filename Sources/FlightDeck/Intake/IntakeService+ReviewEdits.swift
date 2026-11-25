import Foundation
import FleetKit
import IntakeKit

/// The review's edits over the control socket (`intake.reviewEdit`): the same amendments the task
/// views make (`setField`, `addEdge`, `removeEdge` — `TaskEditActions` is their other caller), so
/// the Mac's views update live and release applies them. Token-idempotent through the phone ops'
/// memory (`alreadyAccepted` / `accept` / `refuse`), refused as `String?` codes like them.
///
/// Undo needs a history a socket can reach, which the window's undo manager is not: every edit,
/// the Mac's own included (`TaskEditActions.record`), leaves a step here holding the review's edit
/// state from before and after it, and undo puts the "before" back through the one routine the
/// window's undo uses (`restoreReviewState`).

/// The part of the intake an edit can change, and the round it was taken in.
struct ReviewSnapshot: Equatable {
    /// The change set under the review; a new round replaces it, and the step goes stale.
    var round: ChangeSet
    var patch: ChangeSetPatch?
    var drops: [Int: ReviewDrop]
    var confirmed: Set<Int>
    var ratings: [Int: DeliveryRating]
}

struct ReviewStep {
    var name: String
    var before: ReviewSnapshot
    var after: ReviewSnapshot
}

extension IntakeService {
    private static let maxReviewSteps = 50

    // MARK: - history

    /// Review only: outside it the mutators change nothing, and nothing is recorded.
    func reviewSnapshot(_ id: UUID) -> ReviewSnapshot? {
        guard let i = intake(id), i.state == .review, let round = i.changeSet else { return nil }
        return ReviewSnapshot(round: round, patch: i.reviewPatch, drops: i.reviewDrops, confirmed: i.confirmedDrift, ratings: i.ratingOverrides)
    }

    /// Runs `edit` and remembers it as one step, if it changed anything.
    @discardableResult
    func recordReviewEdit<T>(_ id: UUID, _ name: String, _ edit: () -> T) -> T {
        let before = reviewSnapshot(id)
        let out = edit()
        if let before, let after = reviewSnapshot(id), after != before {
            var steps = reviewHistory[id, default: []]
            steps.append(ReviewStep(name: name, before: before, after: after))
            if steps.count > Self.maxReviewSteps { steps.removeFirst(steps.count - Self.maxReviewSteps) }
            reviewHistory[id] = steps
        }
        return out
    }

    // MARK: - the command

    /// `action` is `set`, `link`, `unlink` or `undo`; `task` and `other` are node ids
    /// (`WireReviewTask.id`). Nil once it landed (or its token already had), else the refusal code.
    func phoneReviewEdit(_ id: UUID, token: UUID, action: String, task: String?, fields: [String: String]?, other: String?) -> String? {
        if alreadyAccepted(token, for: id) { return nil }
        guard let i = intake(id) else { return refuse("unknown_intake", id) }
        guard i.state == .review else { return refuse("not_in_review", id) }
        let refusal: String? = switch action {
        case "set": setFields(id, task: task, fields: fields ?? [:])
        case "link": link(id, task: task, other: other)
        case "unlink": unlink(id, task: task, other: other)
        case "undo": undoReviewEdit(id)
        default: "unknown_action"
        }
        if let refusal { return refuse(refusal, id) }
        accept(token, for: id)
        return nil
    }

    private func reviewTasks(_ id: UUID) -> TaskSet? {
        amendments(id).map { TaskSet.review(amendments: $0, graph: triageGraph(id)) }
    }

    /// All the fields or none: one that is refused puts back what the earlier ones changed.
    private func setFields(_ id: UUID, task: String?, fields: [String: String]) -> String? {
        guard let set = reviewTasks(id), let node = task.flatMap(set.node) else { return "unknown_task" }
        guard let op = node.opIndex, !node.isDropped else { return "not_editable" }
        guard !fields.isEmpty else { return "no_fields" }
        var edits: [(TaskSet.Field, String?)] = []
        for (name, value) in fields.sorted(by: { $0.key < $1.key }) {
            guard let field = TaskSet.Field(rawValue: name) else { return "unknown_field" }
            edits.append((field, TaskInspector.committed(value, field, origin: node.origin)))
        }
        guard let before = reviewSnapshot(id) else { return "not_in_review" }
        let name = edits.count == 1 ? "Edit \(TaskEditActions.name(edits[0].0))" : "Edit Task"
        var refusal: String?
        recordReviewEdit(id, name) {
            for (field, value) in edits {
                if let error = setField(id, op: op, field, value) {
                    refusal = Self.refusal(error)
                    restoreReviewState(id, round: before.round, patch: before.patch, drops: before.drops,
                                       confirmed: before.confirmed, ratings: before.ratings)
                    return
                }
            }
        }
        return refusal
    }

    private func link(_ id: UUID, task: String?, other: String?) -> String? {
        if task != nil, task == other { return "same_task" }
        guard let set = reviewTasks(id), let from = task.flatMap(set.node), let other else { return "unknown_task" }
        let to = set.node(other)
        guard to != nil || triageGraph(id)?.beads[other] != nil else { return "unknown_task" }
        guard !from.isDropped, to?.isDropped != true else { return "not_editable" }
        var refusal: String?
        recordReviewEdit(id, "Add Dependency") {
            if let error = addEdge(id, from: BeadRef(parsing: from.id), to: BeadRef(parsing: other), kind: .blocks) {
                refusal = Self.refusal(error)
            }
        }
        return refusal
    }

    private func unlink(_ id: UUID, task: String?, other: String?) -> String? {
        guard let set = reviewTasks(id), let from = task.flatMap(set.node), let other, set.node(other) != nil else { return "unknown_task" }
        let actions = TaskEditActions(service: self, intakeID: id, undo: nil)
        guard let edge = set.edges.first(where: { $0.from == from.id && $0.to == other && $0.kind == .blocks && !$0.isDropped }),
              let op = actions.edgeOp(edge) else { return "no_such_link" }
        recordReviewEdit(id, "Remove Dependency") { removeEdge(id, op: op) }
        return nil
    }

    /// Puts back the review as it was before the last edit. A step the window's own undo already
    /// took back is skipped; one the review has moved on from (a new round, an edit that bypassed
    /// the history) is stale, and so is everything under it.
    private func undoReviewEdit(_ id: UUID) -> String? {
        guard let current = reviewSnapshot(id) else { return "not_in_review" }
        var steps = reviewHistory[id, default: []]
        while let last = steps.last, last.before == current { steps.removeLast() }
        guard let step = steps.last else {
            reviewHistory[id] = []
            return "nothing_to_undo"
        }
        guard step.after == current else {
            reviewHistory[id] = []
            return "stale"
        }
        steps.removeLast()
        reviewHistory[id] = steps
        let before = step.before
        guard restoreReviewState(id, round: before.round, patch: before.patch, drops: before.drops,
                                 confirmed: before.confirmed, ratings: before.ratings) else { return "stale" }
        return nil
    }

    /// The code for a refused edit. What the plan's own checks said goes out as its sentence.
    static func refusal(_ error: ReviewEditError) -> String {
        switch error {
        case .notEditable: "not_editable"
        case .duplicateEdge: "duplicate_link"
        case .emptyTitle: "empty_title"
        case .estimateNotWholeMinutes: "bad_estimate"
        case .invalid(let invalid):
            switch invalid {
            case .cycle: "cycle"
            case .selfEdge: "same_task"
            case .unknownBead, .undefinedTempId: "unknown_task"
            default: RoundsRefusal.prefix + invalid.userMessage
            }
        }
    }
}
