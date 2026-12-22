import Foundation
import FleetKit
import IntakeKit

/// The review's edits over the control socket (`intake.reviewEdit`): the same amendments the task
/// views make (`setField`, `addEdge`, `removeEdge` — `TaskEditActions` is their other caller), so
/// the Mac's views update live and release applies them. Token-idempotent through the phone ops'
/// memory (`alreadyAccepted` / `accept` / `refuse`), refused as `String?` codes like them.
///
/// One undo history per intake serves both doors. Every edit, the window's (`TaskEditActions`) or
/// the socket's, leaves a step in `reviewHistory`; the window's ⌘Z and `intake undo` both undo a
/// step by id through `undoReviewStep`. A step holds only what its edit changed (`ReviewDelta`),
/// so undoing it puts back exactly that and keeps every edit made since, whichever door made it.
/// An undo that a later edit has overtaken (it changed the same thing) is refused as stale.

/// The part of the intake an edit can change, and the round it was taken in.
struct ReviewSnapshot: Equatable {
    /// The change set under the review; a new round replaces it, and the step goes stale.
    var round: ChangeSet
    var patch: ChangeSetPatch?
    var drops: [Int: ReviewDrop]
    var confirmed: Set<Int>
    var ratings: [Int: DeliveryRating]
}

/// What one dictionary entry became: absent is nil.
struct KeyedChange<K: Hashable, V: Equatable> {
    var key: K
    var from: V?
    var to: V?

    static func diff(_ before: [K: V], _ after: [K: V]) -> [KeyedChange] {
        Set(before.keys).union(after.keys).compactMap { key in
            before[key] == after[key] ? nil : KeyedChange(key: key, from: before[key], to: after[key])
        }
    }

    /// Whether every key was as the step left it (or as it found it, redoing); changes nothing if not.
    static func apply(_ changes: [KeyedChange], to dictionary: inout [K: V], undo: Bool) -> Bool {
        var next = dictionary
        for change in changes {
            guard next[change.key] == (undo ? change.to : change.from) else { return false }
            next[change.key] = undo ? change.from : change.to
        }
        dictionary = next
        return true
    }
}

/// What an array lost, and where, and what it gained at the end.
struct ArrayChange<T: Equatable> {
    var removed: [(at: Int, value: T)] = []
    var appended: [T] = []

    static func diff(_ before: [T], _ after: [T]) -> ArrayChange {
        var rest = after
        var change = ArrayChange()
        for (i, value) in before.enumerated() {
            if let k = rest.firstIndex(of: value) { rest.remove(at: k) } else { change.removed.append((i, value)) }
        }
        change.appended = rest
        return change
    }

    func apply(to array: inout [T], undo: Bool) -> Bool {
        var next = array
        func take(_ values: [T]) -> Bool {
            for value in values {
                guard let k = next.firstIndex(of: value) else { return false }
                next.remove(at: k)
            }
            return true
        }
        if undo {
            guard take(appended) else { return false }
            for (at, value) in removed.sorted(by: { $0.at < $1.at }) { next.insert(value, at: min(at, next.count)) }
        } else {
            guard take(removed.map(\.value)) else { return false }
            next.append(contentsOf: appended)
        }
        array = next
        return true
    }
}

/// The difference between the review's edit state before an edit and after it.
struct ReviewDelta {
    var drops: [KeyedChange<Int, ReviewDrop>]
    var confirmed: [KeyedChange<Int, Bool>]
    var ratings: [KeyedChange<Int, DeliveryRating>]
    var remove: ArrayChange<Int>
    var replace: [KeyedChange<Int, ChangeOp>]
    var add: ArrayChange<ChangeOp>
    var redirect: ArrayChange<ChangeSetPatch.Redirect>

    init(from before: ReviewSnapshot, to after: ReviewSnapshot) {
        let (b, a) = (before.patch ?? ChangeSetPatch(), after.patch ?? ChangeSetPatch())
        drops = KeyedChange.diff(before.drops, after.drops)
        confirmed = KeyedChange.diff(Self.flags(before.confirmed), Self.flags(after.confirmed))
        ratings = KeyedChange.diff(before.ratings, after.ratings)
        remove = .diff(b.remove, a.remove)
        replace = KeyedChange.diff(Self.byIndex(b.replace), Self.byIndex(a.replace))
        add = .diff(b.add, a.add)
        redirect = .diff(b.redirect, a.redirect)
    }

    private static func flags(_ set: Set<Int>) -> [Int: Bool] { Dictionary(uniqueKeysWithValues: set.map { ($0, true) }) }
    private static func byIndex(_ r: [ChangeSetPatch.Replacement]) -> [Int: ChangeOp] {
        Dictionary(r.map { ($0.index, $0.op) }, uniquingKeysWith: { $1 })
    }

    /// Puts the change on `intake`, or its inverse; false, with `intake` untouched, when what it
    /// changed is not as the step left it.
    func apply(to intake: inout Intake, undo: Bool) -> Bool {
        var patch = intake.reviewPatch ?? ChangeSetPatch()
        var dropped = intake.reviewDrops
        var confirmedFlags = Self.flags(intake.confirmedDrift)
        var rated = intake.ratingOverrides
        var replaced = Self.byIndex(patch.replace)
        guard KeyedChange.apply(drops, to: &dropped, undo: undo),
              KeyedChange.apply(confirmed, to: &confirmedFlags, undo: undo),
              KeyedChange.apply(ratings, to: &rated, undo: undo),
              KeyedChange.apply(replace, to: &replaced, undo: undo),
              remove.apply(to: &patch.remove, undo: undo),
              add.apply(to: &patch.add, undo: undo),
              redirect.apply(to: &patch.redirect, undo: undo) else { return false }
        patch.replace = replaced.sorted { $0.key < $1.key }.map { .init(index: $0.key, op: $0.value) }
        intake.reviewPatch = patch == ChangeSetPatch() ? nil : patch
        intake.reviewDrops = dropped
        intake.confirmedDrift = Set(confirmedFlags.keys)
        intake.ratingOverrides = rated
        return true
    }
}

struct ReviewStep {
    let id = UUID()
    var name: String
    /// The change set the edit was made over; a new round replaces it, and the step goes stale.
    var round: ChangeSet
    var delta: ReviewDelta
    /// Set while the step is undone, in the order they were undone: redo takes the latest.
    var undoneOrder: Int?
}

enum ReviewStepOutcome: Equatable {
    case done(name: String)
    /// Nothing to undo (or redo), or that step is not in the right state for it.
    case nothing
    /// The review has moved on from the step: a new round, or a later edit changed what it did.
    case stale
}

extension IntakeService {
    private static let maxReviewSteps = 50

    // MARK: - history

    /// Review only: outside it the mutators change nothing, and nothing is recorded.
    func reviewSnapshot(_ id: UUID) -> ReviewSnapshot? {
        guard let i = intake(id), i.state == .review, let round = i.changeSet else { return nil }
        return ReviewSnapshot(round: round, patch: i.reviewPatch, drops: i.reviewDrops, confirmed: i.confirmedDrift, ratings: i.ratingOverrides)
    }

    /// Runs `edit` and remembers it as one step, if it changed anything: the step's id, for a
    /// door that wants to undo it later. A new edit ends what was undone, as a window's does.
    @discardableResult
    func recordReviewEdit<T>(_ id: UUID, _ name: String, _ edit: () -> T) -> (result: T, step: UUID?) {
        let before = reviewSnapshot(id)
        let out = edit()
        guard let before, let after = reviewSnapshot(id), after != before else { return (out, nil) }
        let step = ReviewStep(name: name, round: after.round, delta: ReviewDelta(from: before, to: after))
        var steps = (reviewHistory[id] ?? []).filter { $0.undoneOrder == nil }
        steps.append(step)
        if steps.count > Self.maxReviewSteps { steps.removeFirst(steps.count - Self.maxReviewSteps) }
        reviewHistory[id] = steps
        return (out, step.id)
    }

    /// Undoes step `step`, or the latest one not undone. Only that step's own change goes back.
    func undoReviewStep(_ id: UUID, step: UUID? = nil) -> ReviewStepOutcome {
        move(id, step, undo: true)
    }

    /// Redoes step `step`, or the one undone last.
    func redoReviewStep(_ id: UUID, step: UUID? = nil) -> ReviewStepOutcome {
        move(id, step, undo: false)
    }

    private func move(_ id: UUID, _ wanted: UUID?, undo: Bool) -> ReviewStepOutcome {
        var steps = reviewHistory[id] ?? []
        let k: Int? = if let wanted { steps.firstIndex { $0.id == wanted } }
            else if undo { steps.lastIndex { $0.undoneOrder == nil } }
            else { steps.indices.filter { steps[$0].undoneOrder != nil }.max { steps[$0].undoneOrder! < steps[$1].undoneOrder! } }
        guard let k, (steps[k].undoneOrder == nil) == undo else { return .nothing }
        guard applyReviewDelta(id, round: steps[k].round, steps[k].delta, undo: undo) else {
            // A step from another round can never apply again, so only those go; the current round's stay.
            let current = intake(id)?.changeSet
            reviewHistory[id] = steps.filter { $0.round == current }
            return .stale
        }
        steps[k].undoneOrder = undo ? (steps.compactMap(\.undoneOrder).max() ?? 0) + 1 : nil
        reviewHistory[id] = steps
        return .done(name: steps[k].name)
    }

    // MARK: - the command

    /// `action` is `set`, `link`, `unlink`, `undo` or `redo`; `task` and `other` are node ids
    /// (`WireReviewTask.id`). Nil once it landed (or its token already had), else the refusal code.
    func phoneReviewEdit(_ id: UUID, token: UUID, action: String, task: String?, fields: [String: String]?, other: String?) -> String? {
        if alreadyAccepted(token, for: id) { return nil }
        guard let i = intake(id) else { return refuse("unknown_intake", id) }
        guard i.state == .review else { return refuse("not_in_review", id) }
        let refusal: String? = switch action {
        case "set": setFields(id, task: task, fields: fields ?? [:])
        case "link": link(id, task: task, other: other)
        case "unlink": unlink(id, task: task, other: other)
        case "undo": Self.refusal(undoReviewStep(id), nothing: "nothing_to_undo")
        case "redo": Self.refusal(redoReviewStep(id), nothing: "nothing_to_redo")
        default: "unknown_action"
        }
        if let refusal { return refuse(refusal, id) }
        accept(token, for: id)
        return nil
    }

    private static func refusal(_ outcome: ReviewStepOutcome, nothing: String) -> String? {
        switch outcome {
        case .done: nil
        case .nothing: nothing
        case .stale: "stale"
        }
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

    /// The code for a refused edit. What the plan's own checks said goes out as its sentence.
    static func refusal(_ error: ReviewEditError) -> String {
        switch error {
        case .notEditable: "not_editable"
        case .duplicateEdge: "duplicate_link"
        case .emptyTitle: "empty_title"
        case .estimateNotWholeMinutes: "bad_estimate"
        // Worded, not a code: the reason names the label and the characters allowed, which a fixed
        // sentence per code could not ("Label “mlt/editor” contains “/”; …").
        case .refusedByTracker, .alreadyCreated: RoundsRefusal.prefix + error.message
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
