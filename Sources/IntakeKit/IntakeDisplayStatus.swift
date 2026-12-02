import Foundation

/// What an intake's status shows once its tasks are live. `IntakeState.released` only says
/// planning finished and the task graph was written; the tasks go on running after it, so the
/// status of a released intake follows them: Executing while any is running or ready, Blocked when
/// one is stuck, Waiting when nothing runs and every open task waits on a prerequisite that is not
/// closed, Paused when its project's swarm is paused so nothing will run, Completed only once
/// every one is closed (see `derive` for the precedence).
///
/// Display-level and derived: nothing here is stored. `IntakeState` and its raw values
/// (`released`, `partiallyReleased`) are on disk and on the wire and do not change.
public struct IntakeDisplayStatus: Equatable, Sendable {
    public enum Execution: String, Sendable {
        case executing, blocked, waiting, paused, completed

        /// The one word every surface (Mac pill, rail, phone, CLI) uses for it.
        public var word: String {
            switch self {
            case .executing: "Executing"
            case .blocked: "Blocked"
            case .waiting: "Waiting"
            case .paused: "Paused"
            case .completed: "Completed"
            }
        }
    }

    /// The persisted state this was derived from.
    public let state: IntakeState
    /// nil for every state but a released one with tasks that landed: a review or shaping intake
    /// has no tasks to follow, and a release that wrote none has nothing running.
    public let execution: Execution?
    /// Released tasks that are closed, and how many landed; nil until their status has been read.
    public let done: Int?
    public let total: Int?
    /// Waiting only: the titles of the tasks outside the intake it waits on, when it does.
    public let waitingOn: [String]

    /// A partial release stays a warning whatever its tasks do.
    public var isPartial: Bool { state == .partiallyReleased }

    public init(state: IntakeState, execution: Execution? = nil, done: Int? = nil, total: Int? = nil,
                waitingOn: [String] = []) {
        self.state = state; self.execution = execution; self.done = done; self.total = total
        self.waitingOn = waitingOn
    }

    /// `taskStatuses` is br's status for the intake's released tasks (`release.idMap.values`), by
    /// task id; nil until a read has landed, which is "not known", never "closed". A task the read
    /// lacks is not closed either. `blockedTasks` are tasks a swarm agent declared itself blocked on.
    /// `waitingTasks` are the released tasks with a `blocks` dependency (the plan's, or one added in
    /// br later; inside the intake or outside it) that is not closed.
    /// `swarmPaused` is the project's swarm being paused. `waitingOn` names the outside tasks the
    /// waiting ones wait on; it is kept only when the intake reads Waiting.
    ///
    /// For a released intake with open tasks, the first match wins:
    /// 1. Blocked: an open task is br-`blocked`, or an agent declared itself blocked on it. A stuck
    ///    task wants its own answer whatever else runs and whether or not the swarm does.
    /// 2. Waiting: nothing is running and nothing could start. No open task is `in_progress` and
    ///    none is ready: each waits on a prerequisite that is not closed (an outside task included)
    ///    or is `deferred`. The swarm has no task to run, and neither Resume nor time changes that.
    /// 3. Paused: the swarm is paused, and something is running or ready that waits on a Resume.
    /// 4. Executing: otherwise.
    /// Completed (every task closed) comes before all of these.
    ///
    /// Before a read lands (`taskStatuses` nil) nothing is known to wait, so it is Blocked, Paused or
    /// Executing as before.
    public static func derive(_ intake: Intake, taskStatuses: [String: String]?,
                              blockedTasks: Set<String> = [], swarmPaused: Bool = false,
                              waitingTasks: Set<String> = [], waitingOn: [String] = []) -> IntakeDisplayStatus {
        guard intake.state == .released || intake.state == .partiallyReleased,
              let ids = intake.release.map({ Set($0.idMap.values) }), !ids.isEmpty else {
            return IntakeDisplayStatus(state: intake.state)
        }
        guard let taskStatuses else {
            return IntakeDisplayStatus(state: intake.state,
                                       execution: !ids.isDisjoint(with: blockedTasks) ? .blocked : swarmPaused ? .paused : .executing,
                                       total: ids.count)
        }
        let open = ids.filter { !isClosed(taskStatuses[$0]) }
        let blocked = open.contains { taskStatuses[$0] == "blocked" || blockedTasks.contains($0) }
        // Running or ready: in progress, or open with every prerequisite closed. A `deferred` task
        // is never claimed, so it is neither.
        let canRun = open.contains {
            taskStatuses[$0] == "in_progress" || (taskStatuses[$0] != "deferred" && !waitingTasks.contains($0))
        }
        let execution: Execution = open.isEmpty ? .completed : blocked ? .blocked : !canRun ? .waiting
            : swarmPaused ? .paused : .executing
        return IntakeDisplayStatus(state: intake.state, execution: execution, done: ids.count - open.count, total: ids.count,
                                   waitingOn: execution == .waiting ? waitingOn : [])
    }

    /// br's `tombstone` is a deleted task: it will never run, so it does not hold the intake open.
    /// Shared with the watcher's dependency check: a tombstoned prerequisite holds nothing either.
    public static func isClosed(_ status: String?) -> Bool { status == "closed" || status == "tombstone" }
}
