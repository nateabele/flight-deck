import Foundation
import IntakeKit

/// A swarm's branch lane: its worktree is made before anything is claimed, and it ends only once its work
/// is on main. None of this does anything for a swarm in the main checkout.
extension SwarmController {
    /// How often a swarm with nothing left to do asks whether its work has landed.
    static let landedPoll: TimeInterval = 20

    var checkout: URL { URL(fileURLWithPath: record.checkout, isDirectory: true) }

    /// Holds the swarm, or lets it go on. Not while its worktree is made: only that ends that hold.
    func setHold(_ hold: SwarmHold?) {
        guard record.state != .stopped, record.hold?.kind != .preparing, record.hold != hold else { return }
        if hold != .lastWave { unlandedAskedAt = nil }
        change { $0.hold = hold }
    }

    /// Whether the swarm may look for work now. Starts making a worktree that is not there.
    func laneIsReady() -> Bool {
        guard let lane = record.laneRef else {
            // Read from a newer build's file. Nothing is made for the main checkout, so nothing would end it.
            if record.hold?.kind == .preparing { change { $0.hold = nil } }
            return record.hold == nil
        }
        // A landing's own hold stands: it merges the branch, and needs no worktree for that.
        if record.hold == nil || record.hold == .lastWave, !deps.worktreeExists(lane.worktree) {
            // Somebody deleted it. Its commits are on its branch, and the setup must run again.
            log(.lane, detail: "\(lane.worktree) is gone, so it is made again from \(lane.branch)")
            change { $0.hold = .preparing; $0.setupRun = nil }
        }
        guard record.hold?.kind != .preparing else { prepare(); return false }
        guard record.hold == nil || record.hold == .lastWave else { return false }
        if looksFirst { look(); return false }
        return true
    }

    /// Starts `work` unless the lane has some under way.
    private func startLaneTask(_ work: @escaping @MainActor (SwarmController) async -> Void) {
        guard laneTask == nil else { return }
        laneTask = Task { [weak self] in
            guard let self else { return }
            await work(self)
        }
    }

    private func prepare() {
        startLaneTask { swarm in
            let result = await swarm.deps.prepareLane(swarm.record)
            swarm.laneTask = nil
            await swarm.prepared(result)
        }
    }

    private func prepared(_ result: Result<Void, LaneKeeper.Failure>) async {
        guard let lane = record.laneRef else { return }
        switch result {
        case .success:
            // Also of a swarm that was stopped meanwhile: the next one for its intake goes on there.
            change {
                $0.laneMade = true
                if $0.hold?.kind == .preparing { $0.hold = nil }
            }
            log(.lane, detail: "works on \(lane.branch) in \(lane.worktree)")
            await tick()
        case .failure(let failure):
            guard record.hold?.kind == .preparing else { return }
            pause(because: "Its worktree could not be made: \(failure.why)")
        }
    }

    /// Stops new work over something about the lane that a person has to put right. Resume looks again.
    func pause(because banner: String) {
        guard record.state != .stopped else { return }
        log(.error, detail: banner)
        // One that drains has agents from before, and ends with them.
        guard record.state != .draining else { return }
        unlandedAskedAt = nil
        change {
            $0.state = .paused
            $0.launchRetry = nil
            $0.banner = banner
        }
    }

    /// An agent of this swarm closed `task`. Returns before git has answered, as Observe's updates wait for it.
    func noteClose(_ task: String) async {
        // Before too: nothing is claimed while this is recorded. And after, for a look that began meanwhile.
        if record.laneRef != nil { looksFirst = true }
        await deps.closed(task, record)
        if record.laneRef != nil { looksFirst = true }
    }

    /// After a close and after a Resume, before anything is claimed: what an agent does on another branch
    /// never lands. Files that other agents have open are nothing to stop for.
    private func look() {
        startLaneTask { swarm in
            let asked = swarm.looksAsked
            let place = await swarm.deps.place(swarm.record)
            // Now, not at the next pass: the next wave's tasks are ready already, and their agents would be
            // what the landing of this wave waits for.
            await swarm.deps.beforeClaims(swarm.record.id)
            swarm.laneTask = nil
            if swarm.looksAsked == asked { swarm.looksFirst = false }
            if case .elsewhere(let head)? = place, swarm.record.state == .running || swarm.record.state == .idle { swarm.isOff(head) }
            await swarm.tick()
        }
    }

    private func isOff(_ head: String?) {
        guard let lane = record.laneRef else { return }
        pause(because: "Its worktree is on \(head.map(LockText.shown) ?? "no branch"), not on \(lane.branch)")
    }

    /// The setup command runs. Saved, so that an app that restarts waits for it and starts no second one.
    func setupStarted(_ run: UUID) { change { $0.setupRun = run } }

    /// Every task is closed. A lane ends once its worktree has nothing that is not on its branch, and main has
    /// the branch. Until then it waits, and says for what.
    func finishLane() {
        guard !deps.isAtWork(record) else { return }
        if record.hold == .lastWave, let asked = unlandedAskedAt, abs(now().timeIntervalSince(asked)) < Self.landedPoll { return }
        startLaneTask { swarm in
            swarm.unlandedAskedAt = swarm.now()
            let filter = swarm.record.filter, id = swarm.record.id
            let place = await swarm.deps.place(swarm.record)
            let isUnlanded = place == .clean ? await swarm.deps.hasUnlandedWork(id) : true
            swarm.laneTask = nil
            // Anything may have happened while git was asked.
            let record = swarm.record
            guard record.state == .running, record.hold == nil || record.hold == .lastWave, record.filter == filter, swarm.isQuiet,
                  !swarm.deps.isAtWork(record) else { return }
            switch place {
            case .elsewhere(let head): swarm.isOff(head)
            case .changed(let files): swarm.pause(because: "Its worktree has changes nobody committed: " + Self.names(files))
            case .clean, nil:
                guard isUnlanded else { return swarm.stop(reason: "every task is closed", cause: .finished) }
                guard record.hold == nil else { return }
                swarm.log(.lane, detail: SwarmHold.lastWave.reason)
                swarm.setHold(.lastWave)
            }
        }
    }

    /// At most three things: "a, b, c", or "a, b and 4 more".
    private static func names(_ files: [String]) -> String {
        let files = files.map(LockText.shown)
        return files.count <= 3 ? files.joined(separator: ", ") : files.prefix(2).joined(separator: ", ") + " and \(files.count - 2) more"
    }

    /// `last` is the record before it was stopped. One that finished is removed by the service; any other
    /// keeps its branch and its worktree.
    func laneStopped(_ last: SwarmRecord, cause: SwarmStopCause) {
        guard let lane = last.laneRef else { return }
        if last.hold?.kind == .preparing { deps.stopLane(last) }
        guard cause != .finished else { return }
        log(.lane, detail: last.isLaneMade ? Self.stays(lane) : "\(lane.worktree) was not ready yet, and is left as it is")
    }

    static func stays(_ lane: LaneRef) -> String { "its work stays on \(lane.branch) in \(lane.worktree)" }

    /// A conversation opened again later must go back to the lane it was in (`SwarmService.lane`).
    func noteConversation(_ session: UUID) {
        guard record.laneRef != nil, let conversation = deps.host.conversation(session),
              record.agent(session)?.conversations?.contains(conversation) != true else { return }
        change { $0.update(session) { $0.conversations = ($0.conversations ?? []) + [conversation] } }
    }

    static func reason(_ why: TaskWhy) -> String {
        if case .waiting(let reason) = why { return reason }
        return why.line
    }
}
