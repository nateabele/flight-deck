import FleetKit
import Foundation
import IntakeKit

/// One released intake a phone is looking at: the watcher reading its tasks' live status, the
/// ids it watches, the release it was started for, and when a phone last asked.
struct PhoneReleasedWatch {
    let watcher: ReleasedTaskWatcher
    let ids: Set<String>
    let idMap: [String: String]
    var lastAsked: Date
}

/// A distinct owner for the phone leases' sweep on `WatchClock` (see `phoneWatchSweeper`).
final class PhoneWatchSweeper {}

/// The phone's live released tasks: what the Mac's Tasks view shows once a plan is released —
/// each task's live status and holder, and the swarm agents blocked on a person — and the reply
/// to one of those agents (`intake.blockerReply`).
///
/// A `ReleasedTaskWatcher` runs only while a phone looks. The detail poll (every 1.5 s per phone,
/// built synchronously on the main actor) and the review read both take a lease; the first
/// starts the watcher, each renews it, and the clock's sweep stops it `phoneWatchIdle` after the
/// last. The detail path itself never reads the graph: the watcher reads on its own clock beat,
/// and the review tag moving is what brings the phone back for the result.
extension IntakeService {
    /// How long a lease outlives the last phone request. Ten detail polls: a phone that left the
    /// intake's screens, or lost its link, stops costing `br` reads soon after.
    static let phoneWatchIdle: TimeInterval = 15

    /// The live snapshots for a released intake a phone is asking about, renewing its lease
    /// (and starting it on the first ask). Until a new watcher's first read lands, the last read
    /// an earlier lease kept; nil only for an intake never read, and one that is not released.
    @discardableResult
    func phoneLiveTasks(_ i: Intake) -> [String: BeadSnapshot]? {
        phoneWatch(i).flatMap { liveSnapshots($0, i.id) }
    }

    private func liveSnapshots(_ watch: PhoneReleasedWatch, _ id: UUID) -> [String: BeadSnapshot]? {
        watch.watcher.snapshots ?? phoneLastLive[id]
    }

    /// Stops `id`'s watcher, keeping what it last read for the next lease to start from.
    private func endPhoneWatch(_ id: UUID) {
        guard let watch = phoneWatches.removeValue(forKey: id) else { return }
        if let live = watch.watcher.snapshots { phoneLastLive[id] = live }
        watch.watcher.stop()
    }

    /// The triage graph of a released intake, read once (`phoneTriageGraphs`).
    func phoneTriageGraph(_ id: UUID) -> GraphSnapshot? {
        if let cached = phoneTriageGraphs[id] { return cached }
        let graph = triageGraph(id)
        phoneTriageGraphs[id] = .some(graph)
        return graph
    }

    /// The lease for `i`, renewed, or started when there is none or the release it watched has
    /// changed since (a partial release that was finished).
    private func phoneWatch(_ i: Intake) -> PhoneReleasedWatch? {
        guard i.state == .released || i.state == .partiallyReleased, let release = i.release else { return nil }
        let at = now()
        if var watch = phoneWatches[i.id], watch.idMap == release.idMap {
            watch.lastAsked = at
            phoneWatches[i.id] = watch
            return watch
        }
        endPhoneWatch(i.id)
        guard amendments(i.id) != nil else { return nil }
        let ids = releasedWatchIDs(i.id, graph: phoneTriageGraph(i.id))
        let watch = PhoneReleasedWatch(watcher: releasedTaskWatcher(project: i.projectPath, ids: ids), ids: ids,
                                       idMap: release.idMap, lastAsked: at)
        phoneWatches[i.id] = watch
        phoneWatchClock?.add(phoneWatchSweeper) { [weak self] in self?.sweepPhoneWatches() }
        return watch
    }

    /// One clock beat: stops every watcher no phone has asked about for `phoneWatchIdle`, or
    /// whose intake is no longer released; leaves the clock once none is left.
    func sweepPhoneWatches() {
        let at = now()
        for (id, watch) in phoneWatches {
            let released = intake(id).map { $0.state == .released || $0.state == .partiallyReleased } ?? false
            guard !released || at.timeIntervalSince(watch.lastAsked) > Self.phoneWatchIdle else { continue }
            endPhoneWatch(id)
            if !released { phoneLastLive[id] = nil; phoneTriageGraphs[id] = nil }
        }
        if phoneWatches.isEmpty { phoneWatchClock?.remove(phoneWatchSweeper) }
    }

    /// The released review's tag: what the phone shows that can move without the detail moving —
    /// each watched task's status and holder, and the blocks on them (who, what was said, what is
    /// asked: `blockerKey`). "-" only for an intake never read, so the first read landing moves the
    /// tag; a new lease shows the last read until its own lands, so a phone back after a while is
    /// not sent for a view with every task Ready. The ETA snapshot's tag is folded in.
    func releasedPhoneTag(_ i: Intake) -> String? {
        guard let watch = phoneWatch(i) else { return nil }
        let rows = liveSnapshots(watch, i.id).map { live in
            live.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.status)/\($0.value.assignee ?? "")" }
        } ?? ["-"]
        let blocks = phoneBlockers(i.projectPath).filter { watch.ids.contains($0.key) }.sorted { $0.key < $1.key }.map {
            "\($0.key)|\(Self.blockerKey($0.value))"
        }
        // The ETA snapshot's own tag: a status, an estimate, a re-estimate or a pause moving brings the
        // phone back for the released review, which carries the ETA.
        let eta = etaSnapshot(i.id)?.tag ?? "-"
        return IntakeDetailProjection.hash(Data("\(rows)|\(blocks)|\(eta)".utf8))
    }

    // MARK: - Tasks for a script

    /// How long a `fresh` tasks request waits for the watcher's first read before it answers with
    /// what it has: a `br` read takes well under a second, so this is a stuck store, not a slow one.
    static let freshReadWait: Duration = .seconds(5)

    /// `intake.tasks`: the phone's review read (`phoneReview`: every task, its live status, drift,
    /// ETA) and the estimate history. With `fresh`, a released intake's watcher is started if
    /// nothing runs it and the answer waits, up to `wait`, for its first read, so an occasional
    /// reader (a script) gets current status rather than the first request after a lapse getting
    /// none. The wait is off the main actor (a suspended `Task`), and the read itself is the
    /// watcher's own: nothing here spawns `br` on the main actor, and the phone's path is untouched.
    func phoneTasks(_ id: UUID, fresh: Bool, wait: Duration = IntakeService.freshReadWait) async
        -> Result<WireIntakeTasks, PhoneReviewRefusal> {
        var liveStatus: String?
        if fresh, let i = intake(id), let watcher = phoneWatch(i)?.watcher {
            if watcher.snapshots == nil {
                // Don't wait for the clock's next beat to prime it.
                Task { await watcher.drain() }
                liveStatus = await watcher.firstRead(within: wait) ? "fresh" : "stale"
            } else {
                liveStatus = "fresh"
            }
        }
        switch await phoneReview(id) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let review):
            let history = estimateHistory(id).map {
                WireEstimateChange(task: $0.task, from: $0.from, to: $0.to, source: $0.source, reason: $0.reason, at: $0.at)
            }
            return .success(WireIntakeTasks(review: review, estimateHistory: history, liveStatus: liveStatus))
        }
    }

    // MARK: - Blocker wire

    /// Which block this is: the agent's session, what it said and what it asks (each field's id,
    /// label, kind and options). A new `BLOCKED:` line, a form re-asked under the same summary, or
    /// the task handed to another agent, is another block.
    static func blockerKey(_ b: TaskBlocker) -> String {
        let form = (b.form?.fields ?? []).map { "\($0.id)/\($0.label)/\($0.kind.rawValue)/\($0.options)" }
        return IntakeDetailProjection.hash(Data("\(b.session.uuidString)|\(b.summary)|\(form)".utf8))
    }

    static func wireBlocker(_ b: TaskBlocker) -> WireTaskBlocker {
        WireTaskBlocker(key: blockerKey(b), agentName: b.agentName, summary: b.summary, since: b.since,
                        fields: b.form.map { $0.fields.map { WireBlockerField(id: $0.id, label: $0.label, kind: $0.kind.rawValue, options: $0.options) } })
    }

    /// The phone's answers as the card's own (`BlockedSection`): by field kind, ignoring ids the
    /// form does not have and options it does not offer. A choice is its option, a multi its
    /// options, a check `"true"`, a text its value.
    static func blockerAnswers(_ wire: [String: [String]], form: BlockerForm?) -> [String: BlockerAnswer] {
        var out: [String: BlockerAnswer] = [:]
        for field in form?.fields ?? [] {
            guard let values = wire[field.id] else { continue }
            switch field.kind {
            case .choice: if let v = values.first, field.options.contains(v) { out[field.id] = .choice(v) }
            case .multi: out[field.id] = .multi(Set(values.filter(field.options.contains)))
            case .check: out[field.id] = .check(values.first == "true")
            case .text, .longText: out[field.id] = .text(values.first ?? "")
            }
        }
        return out
    }

    // MARK: - command

    /// Answers a released task's blocked agent as the card's Send does: the reply worded by
    /// `BlockerReply` and typed into the agent's tab. The block is looked up live; `not_blocked`
    /// when the intake is not released, the task is not blocked, or the block is not the one the
    /// phone answered (`blockerKey`). A send that fails answers in the Mac's words.
    func phoneBlockerReply(_ id: UUID, token: UUID, task: String, blockerKey: String,
                           answers: [String: [String]], note: String) -> String? {
        if alreadyAccepted(token, for: id) { return nil }
        guard let i = intake(id) else { return refuse("unknown_intake", id) }
        guard i.state == .released || i.state == .partiallyReleased, let release = i.release else {
            return refuse("not_blocked", id)
        }
        // The row's node id: a created task is `new:<tempId>` until its release names it.
        let taskID = task.hasPrefix("new:") ? release.idMap[String(task.dropFirst(4))] ?? task : task
        guard let blocker = phoneBlockers(i.projectPath)[taskID], Self.blockerKey(blocker) == blockerKey else {
            return refuse("not_blocked", id)
        }
        let mapped = Self.blockerAnswers(answers, form: blocker.form)
        guard BlockerReply.hasContent(form: blocker.form, answers: mapped, note: note) else {
            return refuse(RoundsRefusal.prefix + "There is nothing to send.", id)
        }
        let text = BlockerReply.text(summary: blocker.summary, form: blocker.form, answers: mapped, note: note)
        if let sentence = phoneSendBlockerReply(text, blocker.session) { return refuse(RoundsRefusal.prefix + sentence, id) }
        accept(token, for: id)
        return nil
    }
}
