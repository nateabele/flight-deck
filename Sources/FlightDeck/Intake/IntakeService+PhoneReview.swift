import Foundation
import FleetKit
import IntakeKit

/// The phone's Review and Release ops (`intake.review`, `intake.reviewOp`, `intake.release`,
/// `intake.sendBack`; `intake.blockerReply` is in `IntakeService+PhoneLiveTasks`), as `FleetService` dispatches them. Each is a thin call into the same
/// `IntakeService` methods the Mac's review bar presses, and the read is assembled from the
/// models the bar reads (`ReviewBarModel`, `TaskSet.review`, `ReleaseSummary`) — so the phone
/// and the Mac count, gate and word the same moment the same way, and the phone derives nothing.
///
/// `String?` like the sibling phone ops: nil is accepted, otherwise the `err` code, logged as
/// `check=<code> intake=<id>`. Token-idempotent through the same memory (`alreadyAccepted` /
/// `accept` / `refuse`). A sentence the Mac itself refuses with (`sendBack`) goes out as
/// `refused: <sentence>` (`RoundsRefusal`), which the phone shows as it came.
struct PhoneReviewRefusal: Error { let code: String }

extension IntakeService {
    // MARK: - read

    /// The review as the phone draws it. In `.review` the whole thing; while releasing only the
    /// counts; once released the counts, `result` and the tasks read-only with their live status,
    /// as the Mac's Tasks view draws them; otherwise `intake_moved_on` (or `unknown_intake`).
    /// `review_unavailable` when the task graph could not be read for drift: the phone must not
    /// show a Release button over a check that did not run.
    func phoneReview(_ id: UUID) async -> Result<WireReleaseReview, PhoneReviewRefusal> {
        guard let first = intake(id) else { return .failure(PhoneReviewRefusal(code: refuse("unknown_intake", id))) }
        switch first.state {
        case .releasing:
            return .success(releasedReview(first))
        case .released, .partiallyReleased:
            return .success(liveReview(first))
        case .review:
            break
        default:
            return .failure(PhoneReviewRefusal(code: refuse("intake_moved_on", id)))
        }
        guard let review = await reviewModel(id), let am = amendments(id) else {
            return .failure(PhoneReviewRefusal(code: refuse("review_unavailable", id)))
        }
        // Re-read: an edit, a release or a send-back may have landed while the graph was read.
        guard let i = intake(id), i.state == .review else {
            return .failure(PhoneReviewRefusal(code: refuse("intake_moved_on", id)))
        }
        let model = reviewBar(i, review)
        let set = TaskSet.review(amendments: am, graph: triageGraph(id), drift: review.drift)
        let tasks = reviseDiff(id).map { Self.markingRevised(set, by: $0) } ?? set
        let eta = Self.reviewETA(tasks, scaling: estimateScale(id))
        return .success(WireReleaseReview(
            state: i.state.rawValue, summary: model.countsLine, droppedLine: model.droppedLine,
            canRelease: model.canRelease, releaseHelp: model.releaseHelp, releaseButton: model.releaseButton,
            confirmation: "Writes " + releaseSentence(i, review, model: model) + ".",
            exportRefusal: review.exportRefusal, visualWarnings: review.visualWarnings,
            canSendBack: Self.canSendBack(i),
            tasks: tasks.nodes.compactMap { wireTask($0, in: tasks, intake: i, amendments: am, review: eta) },
            contextTasks: tasks.nodes.filter { $0.opIndex == nil && !$0.isDropped && $0.droppedOp == nil }.map { Self.contextTask($0, in: tasks) },
            projectETA: eta.map { Self.wireProjectETA($0, cap: $0.cap) }, waveSpans: eta.map(Self.wireWaveSpans)))
    }

    /// A task only a kept edge names, as the phone's wave map draws it: faded, an end for its lines
    /// (one only dropped edges name has no line to end).
    private static func contextTask(_ node: TaskSet.Node, in set: TaskSet) -> WireContextTask {
        WireContextTask(id: node.id, title: node.title, shownID: TaskItemStyle.shownID(node), wave: shownWave(node, in: set),
                        status: node.status.rawValue, dependsOnIDs: set.dependsOn(node.id).map(\.id),
                        neededByIDs: set.neededBy(node.id).map(\.id))
    }

    /// The node's wave, except that a dropped task (whose edges were dropped with it, so the set
    /// puts it in the first wave) goes where its dropped `blocks` edges would have put it — the
    /// phone draws a struck row where the task was, not at the start of the plan.
    private static func shownWave(_ node: TaskSet.Node, in set: TaskSet) -> Int {
        var memo: [String: Int] = [:]
        func wave(_ id: String, _ seen: Set<String>) -> Int {
            if let known = memo[id] { return known }
            guard let n = set.node(id) else { return 0 }
            guard n.isDropped, !seen.contains(id) else { return n.wave }
            let w = set.edges.filter { $0.from == id && $0.kind == .blocks && $0.to != id }
                .map { wave($0.to, seen.union([id])) + 1 }.max() ?? 0
            memo[id] = w
            return w
        }
        return wave(node.id, [])
    }

    /// Release has started or finished: the counts, and what came of it. Nothing to decide.
    private func releasedReview(_ i: Intake) -> WireReleaseReview {
        let model = ReviewBarModel(ops: reviewOps(i.id), drift: [:], dropped: i.droppedOps, titles: [:])
        let result: WireReleaseResult? = switch i.state {
        case .releasing: WireReleaseResult()
        default: i.release.map { WireReleaseResult(taskCount: $0.idMap.count, error: $0.error, warnings: $0.warnings) }
        }
        return WireReleaseReview(
            state: i.state.rawValue, summary: model.countsLine, droppedLine: model.droppedLine, canRelease: false,
            releaseButton: model.releaseButton, confirmation: "", canSendBack: false, result: result)
    }

    /// A released plan's tasks from `releasedTaskSet`, the one builder the Mac's released Tasks view
    /// uses too (the live snapshots and the release's ids, the agent-blocked tasks marked), with
    /// the ETA fields of the swarm's snapshot or, with no swarm running, its logged actuals. Before
    /// the phone's watcher has read the graph the tasks go without live status rather than wait for
    /// it: the tag moves when the read lands, and the phone reads again.
    private func liveReview(_ i: Intake) -> WireReleaseReview {
        var review = releasedReview(i)
        let status = displayStatus(i)
        review.execution = status.execution?.rawValue
        review.landingNeedsYou = status.execution == .landing ? status.landingNeedsYou : nil
        guard let am = amendments(i.id), i.release != nil else { return review }
        let live = phoneLiveTasks(i)
        let blockers = phoneBlockers(i.projectPath)
        guard let tasks = releasedTaskSet(i.id, graph: phoneTriageGraph(i.id), live: live, blocked: Set(blockers.keys)) else { return review }
        let snapshot = etaSnapshot(i.id)
        // No swarm running it: the done tasks' actuals come from the logs of the swarms that ran them.
        let logged = snapshot == nil ? loggedActuals(i.id) : nil
        review.tasks = tasks.nodes.compactMap {
            wireTask($0, in: tasks, intake: i, amendments: am, blocker: $0.isAgentBlocked ? blockers[$0.taskID] : nil,
                     snapshot: snapshot, actuals: logged)
        }
        review.projectETA = snapshot.map { Self.wireProjectETA($0.result, cap: $0.cap, snapshot: $0) }
        review.waveSpans = snapshot.map { Self.wireWaveSpans($0.result) }
        // Never read: a created task's status would be TaskSet's planned guess (ready), so none is
        // sent; the phone draws no word rather than a wrong one.
        if live == nil {
            for k in review.tasks.indices where ["new", "followUp"].contains(review.tasks[k].origin) { review.tasks[k].status = nil }
        }
        review.contextTasks = tasks.nodes.filter { $0.opIndex == nil && !$0.isDropped && $0.droppedOp == nil }
            .map { Self.contextTask($0, in: tasks) }
        // The released bar's gauge words, shown only once there is a live read to count (as the bar).
        let counts = tasks.statusCounts
        if live != nil, counts.values.contains(where: { $0 > 0 }) { review.progress = TaskGauge.text(counts) }
        return review
    }

    /// The bar's model over the intake's live drops and confirms and the read's drift, titles and
    /// export — assembled exactly as `ReviewBar.model` does.
    private func reviewBar(_ i: Intake, _ review: ReleaseReview) -> ReviewBarModel {
        ReviewBarModel(ops: reviewOps(i.id), drift: review.drift, dropped: i.droppedOps, confirmed: i.confirmedDrift,
                       titles: review.titles, export: review.export, exportRefusal: review.exportRefusal)
    }

    /// What release writes and whom it tells, as the bar's details say it (drifted ops counted as
    /// release will write them — against the live state).
    private func releaseSentence(_ i: Intake, _ review: ReleaseReview, model: ReviewBarModel) -> String {
        var ops = model.ops
        for (n, live) in review.livePre where n < ops.count {
            var rating = i.ratingOverrides[n]
            var reason = ""
            if case .drifted(let why, let suggested)? = review.drift[n] { rating = rating ?? suggested; reason = why }
            ops[n] = Self.refreshing(ops[n], to: live, rating: rating, reason: reason)
        }
        return ReleaseSummary.text(
            ops, drift: ReviewBarModel.parallel(review.drift, count: ops.count), dropped: i.droppedOps,
            ratings: i.ratingOverrides,
            hasSession: { [project = i.projectPath] in self.holderHasSession(project: project, agent: $0) })
    }

    private static func canSendBack(_ i: Intake) -> Bool { i.chosenPreset != .bead && i.roundConfig != nil }

    /// One row, or nil for a task only an edge names (it is no op of the review's).
    /// `review` is the review's simulation, `snapshot` the released swarm's, `actuals` a stopped
    /// swarm's logged times: each gives the row its ETA fields.
    private func wireTask(_ node: TaskSet.Node, in set: TaskSet, intake i: Intake, amendments am: ReviewAmendments,
                          blocker: TaskBlocker? = nil, review: ETAResult? = nil, snapshot: ETASnapshot? = nil,
                          actuals: TaskActuals? = nil) -> WireReviewTask? {
        guard let op = node.opIndex else { return nil }
        let drift: WireTaskDrift? = switch node.drift {
        case .drifted(let reason, _)?: WireTaskDrift(kind: "drifted", reason: reason, confirmed: i.confirmedDrift.contains(op))
        case .impossible(let reason)?: WireTaskDrift(kind: "impossible", reason: reason)
        default: nil
        }
        let origin = switch node.origin {
        case .new: "new"
        case .followUp: "followUp"
        case .edit: "edit"
        case .reopen: "reopen"
        case .existing: "existing"
        }
        // The drop that took a row, which for a follow-up or edge is the task it hung off. A
        // dropped edit or reopen whose task kept ops still draw (`droppedOp`) is a dropped row
        // on the phone too: the edit is out, and its Undo restores that op, as the inspector's
        // Restore does.
        let isDropped = node.isDropped || node.droppedOp != nil
        let undoOp = node.droppedOp
            ?? (node.isDropped ? am.drops.filter { $0.value.removedBase.contains(op) }.keys.min() ?? op : nil)
        var task = WireReviewTask(
            op: op, id: node.id, title: node.title, origin: origin, type: node.type, priority: node.priority,
            labels: node.labels, description: node.description, acceptance: node.acceptance,
            isDropped: isDropped, undoOp: undoOp,
            alsoDrops: isDropped ? 0 : max(0, am.cascade(dropping: op).count - 1), drift: drift,
            revised: node.tone == .revised, reviewEdited: !node.reviewEdited.isEmpty,
            waitsForRelease: set.edges.contains { $0.from == node.id && $0.isHeld && !$0.isDropped },
            dependsOn: set.dependsOn(node.id).map(\.title), neededBy: set.neededBy(node.id).map(\.title),
            shownID: TaskItemStyle.shownID(node), wave: Self.shownWave(node, in: set),
            dependsOnIDs: set.dependsOn(node.id).map(\.id), neededByIDs: set.neededBy(node.id).map(\.id),
            status: node.status.rawValue, holder: node.holder, blocker: blocker.map(Self.wireBlocker))
        setETA(&task, node, review: review, snapshot: snapshot, actuals: actuals)
        return task
    }

    /// Moves with every review edit, so a phone showing the review hears about one made on the Mac
    /// (`WireIntakeDetail.reviewTag`). Hand-built from the pieces because an `Int`-keyed dictionary
    /// encodes in no fixed order. Once released it follows the live tasks instead
    /// (`releasedPhoneTag`), which is also what keeps the phone's watcher leased.
    func phoneReviewTag(_ i: Intake) -> String? {
        if i.state == .released || i.state == .partiallyReleased { return releasedPhoneTag(i) }
        guard i.state == .review else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let patch = (i.reviewPatch.flatMap { try? encoder.encode($0) }).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let drops = i.reviewDrops.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.removedBase)" }
        return IntakeDetailProjection.hash(Data("\(patch)|\(drops)|\(i.confirmedDrift.sorted())".utf8))
    }

    // MARK: - commands

    /// `action` is `drop`, `restore` or `confirm`; `op` the op's stable index.
    func phoneReviewOp(_ id: UUID, token: UUID, op: Int, action: String) -> String? {
        if alreadyAccepted(token, for: id) { return nil }
        guard let i = intake(id) else { return refuse("unknown_intake", id) }
        guard i.state == .review else { return refuse("intake_moved_on", id) }
        guard reviewOps(id).indices.contains(op) else { return refuse("unknown_op", id) }
        switch action {
        case "drop": if dropTask(id, op: op) == nil { return refuse("unknown_op", id) }
        case "restore": restore(id, op: op)
        case "confirm": confirmDrift(id, op: op)
        default: return refuse("unknown_action", id)
        }
        accept(token, for: id)
        return nil
    }

    /// Starts the release the Mac's Release button starts (`release`), once the whole gate holds
    /// against a fresh read of the graph — the phone's copy of it may be seconds old. Acked when
    /// the release has STARTED (`.releasing` is set before `release`'s first suspension), not
    /// when it ends: the phone follows the state through the detail.
    func phoneRelease(_ id: UUID, token: UUID) async -> String? {
        if alreadyAccepted(token, for: id) { return nil }
        guard let i = intake(id) else { return refuse("unknown_intake", id) }
        guard i.state == .review else { return refuse("intake_moved_on", id) }
        guard let review = await reviewModel(id), let latest = intake(id), latest.state == .review else {
            return refuse(intake(id)?.state == .review ? "release_blocked" : "intake_moved_on", id)
        }
        guard reviewBar(latest, review).canRelease else { return refuse("release_blocked", id) }
        accept(token, for: id)
        Task { await self.release(id) }
        // The task above runs to its first suspension before this continues (one main actor, FIFO).
        await Task.yield()
        return nil
    }

    /// `sendBack`'s own refusals are sentences, so they go out as `refused: <sentence>`.
    func phoneSendBack(_ id: UUID, token: UUID, note: String, chosen: [String]) -> String? {
        if alreadyAccepted(token, for: id) { return nil }
        guard let i = intake(id) else { return refuse("unknown_intake", id) }
        guard i.state == .review else { return refuse("intake_moved_on", id) }
        if let sentence = sendBack(id, note: note, chosen: chosen) { return refuse(RoundsRefusal.prefix + sentence, id) }
        accept(token, for: id)
        return nil
    }
}
