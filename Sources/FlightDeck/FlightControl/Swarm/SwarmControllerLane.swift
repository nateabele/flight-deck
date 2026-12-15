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
        // A landing's own hold stands: it merges the branch, and needs no worktree for that.
        if let lane = record.laneRef, record.hold == nil || record.hold == .lastWave, !deps.worktreeExists(lane.worktree) {
            // Somebody deleted it. Its commits are on its branch, and the setup must run again.
            log(.lane, detail: "\(lane.worktree) is gone, so it is made again from \(lane.branch)")
            change { $0.hold = .preparing; $0.setupRun = nil }
        }
        guard record.hold?.kind != .preparing else { prepare(); return false }
        return record.hold == nil || record.hold == .lastWave
    }

    private func prepare() {
        guard preparing == nil else { return }
        preparing = Task { [weak self] in
            guard let self else { return }
            let result = await deps.prepareLane(record)
            preparing = nil
            await prepared(result)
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
            guard record.state != .stopped, record.hold?.kind == .preparing else { return }
            log(.error, detail: "its worktree could not be made: \(failure.why)")
            // One that drains has agents from before, and ends with them. Any other pauses, and `resume` tries
            // again.
            guard record.state != .draining else { return }
            change {
                $0.state = .paused
                $0.launchRetry = nil
                $0.banner = "Its worktree could not be made: \(failure.why)"
            }
        }
    }

    /// The setup command runs. Saved, so that an app that restarts waits for it and starts no second one.
    func setupStarted(_ run: UUID) { change { $0.setupRun = run } }

    /// Every task is closed. A lane then waits until main has its work, and says so.
    func hasWaveToLand() async -> Bool {
        guard record.laneRef != nil else { return false }
        if record.hold == .lastWave, let asked = unlandedAskedAt, abs(now().timeIntervalSince(asked)) < Self.landedPoll { return true }
        unlandedAskedAt = now()
        guard await deps.hasUnlandedWork(record.id) else { return false }
        // It may have been stopped, paused or held while git was asked.
        if record.state == .running, record.hold == nil {
            log(.lane, detail: SwarmHold.lastWave.reason)
            setHold(.lastWave)
        }
        return true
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
