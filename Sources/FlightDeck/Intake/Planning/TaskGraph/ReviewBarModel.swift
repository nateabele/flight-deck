import FleetKit
import IntakeKit

/// The review bar's words, apart from its layout (spec §7.1): what its counts line, dropped
/// caption, drift count and Release button say, and why Release is disabled when it is. Pure, so
/// the counts are pinned together by a test rather than by a render — the release sheet this
/// came from once had them disagree on screen ("Release 7 Tasks" over "Release 2 tasks"), and
/// rows named tasks by raw id (`fd-…-sfr → new:t1`).
struct ReviewBarModel {
    let ops: [ChangeOp]
    /// Keyed by stable index (`ReleaseReview.drift`); an op with no entry holds.
    let drift: [Int: OpDrift]
    let dropped: Set<Int>
    let confirmed: Set<Int>
    /// Left out of the release: dropped by hand, or impossible — `ReleaseSummary.skipped`, the
    /// same rule the summary line and `IntakeService.runRelease` apply.
    let skipped: Set<Int>
    /// Titles of the existing tasks the change set names, by id, from the live graph
    /// (`ReleaseReview.titles`).
    let titles: [String: String]
    /// The repo files release will write and the commit it will make; nil when the plan has no
    /// export to show (`ReleaseReview.export`).
    let export: PlanExportPreview?
    /// Why release would refuse to export the plan (`ReleaseReview.exportRefusal`).
    let exportRefusal: String?
    /// The review's tasks simulated at the auto cap a swarm would start them with (`IntakeService.reviewETA`);
    /// nil when none has an estimate.
    let eta: ETAResult?
    /// What this project's finished tasks say about its estimates (`IntakeService.cachedCalibration`).
    let calibration: EstimateCalibration?

    init(ops: [ChangeOp], drift: [Int: OpDrift], dropped: Set<Int>, confirmed: Set<Int> = [], titles: [String: String],
         export: PlanExportPreview? = nil, exportRefusal: String? = nil, eta: ETAResult? = nil,
         calibration: EstimateCalibration? = nil) {
        self.eta = eta
        self.calibration = calibration
        self.ops = ops
        self.drift = drift
        self.dropped = dropped
        self.confirmed = confirmed
        self.skipped = ReleaseSummary.skipped(drift: Self.parallel(drift, count: ops.count), dropped: dropped)
            .filter { $0 < ops.count }
        self.titles = titles
        self.export = export
        self.exportRefusal = exportRefusal
    }

    /// The read, when it is of the plan on screen: drift is computed over the amended set, so a
    /// read taken before the latest edit (a restore of a drifted task, a deleted edge) can call a
    /// drifted task free. Nil until the read of the current patch lands.
    static func current(_ review: ReleaseReview?, for intake: Intake) -> ReleaseReview? {
        review.flatMap { $0.intake.reviewPatch == intake.reviewPatch ? $0 : nil }
    }

    /// `drift` as the array `ReleaseSummary` reads, parallel to `count` ops.
    static func parallel(_ drift: [Int: OpDrift], count: Int) -> [OpDrift] { (0..<count).map { drift[$0] ?? .holds } }

    /// What release will write, counted the way the summary line counts it.
    var counts: ReleaseCounts { ReleaseCounts(kept) }

    /// The bar's counts line: "3 new tasks · 2 edits · 1 dependency", of what release writes.
    var countsLine: String { DetailLayout.reviewCounts(kept) }

    var releaseButton: String { UIText.releaseButton(counts) }

    /// `eta` with work left in it: a plan with nothing left to run has no ETA, not "~5m".
    private var workLeft: ETAResult? { eta.flatMap { $0.makespan > 0 ? $0 : nil } }

    /// "~2h 45m at 3 agents": how long the plan's tasks take, nothing started; nil with no estimate.
    var etaLine: String? { workLeft.map { ETAFormat.reviewLine(minutes: $0.makespan, cap: $0.cap) } }

    /// The ETA popover's lines: the critical path, the tasks the number guesses at, and what it is calibrated on.
    var etaDetails: [String] {
        guard let eta = workLeft else { return [] }
        var lines = ["fastest possible: \(ETAFormat.duration(eta.floor))"]
        if eta.unestimated > 0 {
            lines.append("\(eta.unestimated) task\(eta.unestimated == 1 ? "" : "s") without an estimate")
        }
        lines.append(calibration.map { "calibrated on \($0.sampleCount) tasks (\(String(format: "%.2f", $0.ratio))×)" }
                     ?? "no history yet")
        return lines
    }

    private var kept: [ChangeOp] { ops.indices.filter { !skipped.contains($0) }.map { ops[$0] } }

    /// Every field of what release writes that the task tracker would refuse (`BeadFieldRules`):
    /// a plan reaching release with one stops at that task, half written. Labels are left out:
    /// validation rewrites those (`ChangeSetValidator`), and says so among the review's warnings.
    var trackerProblems: [BeadFieldRules.Problem] {
        BeadFieldRules.problems(in: kept).filter { $0.field != "labels" }
    }

    /// Nil while nothing is left out: there is no selection to report, only drops.
    var droppedLine: String? { skipped.isEmpty ? nil : UIText.droppedCount(skipped.count) }

    /// Drifted ops neither confirmed nor dropped, in op order: what blocks Release (spec §5.5).
    var unresolvedDrift: [Int] {
        drift.keys.sorted().filter { i in
            guard case .drifted? = drift[i] else { return false }
            return !confirmed.contains(i) && !dropped.contains(i)
        }
    }

    /// The bar's clickable drift count, "1 drifted"; nil once there is nothing left to resolve.
    var driftCount: String? { unresolvedDrift.isEmpty ? nil : "\(unresolvedDrift.count) drifted" }

    /// An export release would refuse blocks the button: pressing it could only fail.
    var exportBlocksRelease: Bool { exportRefusal != nil }

    /// The button's help while it is blocked, naming why; nil when Release is free.
    var releaseHelp: String? {
        let open = unresolvedDrift.count
        if open > 0 {
            return open == 1 ? "Release is blocked: 1 task changed since triage. Confirm or drop it first."
                             : "Release is blocked: \(open) tasks changed since triage. Confirm or drop them first."
        }
        if counts.isEmpty { return "Release is blocked: there is nothing left to write." }
        let refused = trackerProblems
        if let first = refused.first {
            let more = refused.count == 1 ? "" : " (and \(refused.count - 1) more)"
            return "Release is blocked: the task tracker would refuse \(first.message)\(more). Edit it first."
        }
        return exportRefusal.map { "Release is blocked: \($0)" }
    }

    var canRelease: Bool { releaseHelp == nil }

    /// Send Back…'s help: what it does with the selection, or that it needs one.
    static func sendBackHelp(selected: Int) -> String {
        switch selected {
        case 0: "Select the tasks to send back"
        case 1: "Send the selected task back to planning with a note"
        default: "Send the \(selected) selected tasks back to planning with a note"
        }
    }

    /// Words for the export list: what lands in the repo, then the commit. Empty when there is no
    /// export, so the disclosure shows nothing rather than an empty heading.
    var exportLines: [String] {
        guard let export, !export.paths.isEmpty else { return [] }
        return ["Writes \(export.paths.count) \(export.paths.count == 1 ? "file" : "files") to the repo"]
            + export.paths
            // A re-release replaces the folder whole; what it drops is deleted in the same commit.
            + export.removed.map { "Removes \($0)" }
            + ["Commits only those paths: \(export.commitMessage)"]
    }

    /// The task the drift count's click selects: the next unresolved drifted one after `current`
    /// in op order, wrapping; the first when `current` is none of them. An op's task is the one
    /// it makes or changes, a drifted edge's the task that depends.
    func nextDriftedTask(after current: String?, in set: TaskSet) -> String? {
        var ids: [String] = []
        for i in unresolvedDrift {
            let id = set.nodes.first { $0.opIndex == i }?.id ?? set.edges.first { $0.opIndex == i }?.from
            if let id, !ids.contains(id) { ids.append(id) }
        }
        guard !ids.isEmpty else { return nil }
        guard let current, let at = ids.firstIndex(of: current) else { return ids[0] }
        return ids[(at + 1) % ids.count]
    }

    /// A row's words, and the ids behind them for its help tag.
    struct Line: Equatable {
        let text: String
        let help: String
    }

    func line(_ op: ChangeOp) -> Line {
        switch op {
        case .createBead(let task):
            return Line(text: task.title, help: "New task")
        case .followUp(_, let of, let title, _, _, _):
            return Line(text: "\(title) · follow-up to \(name(.existing(of)))", help: "\(title) · \(of)")
        case .editBead(let id, _, _, _):
            return Line(text: name(.existing(id)), help: id)
        case .reopen(let id, let reason, _):
            return Line(text: "Reopen \(name(.existing(id))): \(reason)", help: id)
        case .addEdge(let from, let to, let kind):
            // `from` depends on `to` (`ApplyPlanner`'s `.depend(dependent: from, dependency: to)`).
            let verb = switch kind {
            case .blocks: "waits on"
            case .related: "relates to"
            case .parentChild: "is part of"
            }
            return Line(text: "\(name(from)) \(verb) \(name(to))", help: "\(helpID(from)) → \(helpID(to))")
        }
    }

    /// The id behind a name for a help tag: an existing task's id; a task this plan creates has
    /// none yet, so its title (never the `new:` temp id).
    func helpID(_ ref: BeadRef) -> String {
        if case .existing(let id) = ref { return id }
        return name(ref)
    }

    /// A task's title: the change set's own for one it creates, the live graph's for one that
    /// exists. The id only when the graph no longer knows it — better than an empty row.
    func name(_ ref: BeadRef) -> String {
        switch ref {
        case .existing(let id):
            return titles[id] ?? id
        case .new(let tempId):
            for op in ops {
                switch op {
                case .createBead(let task) where task.tempId == tempId: return task.title
                case .followUp(let t, _, let title, _, _, _) where t == tempId: return title
                default: continue
                }
            }
            return "new task"
        }
    }

    /// `TaskSet.waitsForRelease`, the validator's held-edge rule.
    static func waitsForRelease(_ op: ChangeOp) -> Bool { TaskSet.waitsForRelease(op) }

    /// An edit's fields, one line each.
    static func fieldDiff(_ set: FieldSet) -> [String] {
        var lines: [String] = []
        if let title = set.title { lines.append("title: \(title)") }
        if let description = set.description { lines.append("description: \(description)") }
        if let acceptance = set.acceptance { lines.append("acceptance: \(acceptance)") }
        if let priority = set.priority { lines.append("priority: \(priority)") }
        return lines
    }

    /// What release will do about an in-progress task's holder, in words. No Flight Deck session
    /// means no way to message or take the task back — a comment on it is the only channel, whatever
    /// the rating; the same gate `DeliveryPlanner.plan` applies.
    static func plannedDelivery(assignee: String, rating: DeliveryRating, reason: String, hasSession: Bool) -> String {
        guard hasSession else { return "\(assignee) has no Flight Deck session — task comment only" }
        let op = ChangeOp.editBead(id: "", set: FieldSet(), pre: Precondition(status: "in_progress", assignee: assignee),
                                   delivery: Delivery(rating: rating, reason: reason))
        let actions = DeliveryPlanner.plan(ChangeSet(graphObservedAt: .distantPast, ops: [op]),
                                           ratings: [:], hasSession: { _ in true })
        return "\(assignee): " + actions.map(\.displayName).joined(separator: " + ")
    }
}
