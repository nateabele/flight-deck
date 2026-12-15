import Foundation

/// How long a state lasts before it needs the human (seconds).
public enum HonestStateTiming {
    public static let unstaffedAfter: TimeInterval = 300
    public static let idleHolderAfter: TimeInterval = 600
    public static let systemPauseAlertAfter: TimeInterval = 1_800
    public static let waitingAttentionAfter: TimeInterval = 86_400
}

/// What the intake's swarm is doing right now, as the reconciler last saw it. nil before its first
/// pass, and `derive` then keeps the rules that need no swarm view.
public struct IntakeSwarmView: Equatable, Sendable {
    public enum Pause: Equatable, Sendable { case none, byHand, system(banner: String, since: Date) }
    public var pause: Pause
    /// Tasks an agent is working on now.
    public var active: Set<String>
    /// Tasks an agent holds but has not started on.
    public var starting: Set<String>
    /// Tasks whose holder is stalled.
    public var stalled: Set<String>
    /// Those of `stalled` the person need not be told about yet: they show, but ask for no attention.
    public var quiet: Set<String>
    /// Work is ready for the swarm to admit.
    public var runnable: Bool
    public var unstaffedSince: Date?
    public var waitingSince: Date?
    /// It works on a branch of its own and paused itself: what it did may not all be on main.
    public var hasLanePaused: Bool

    public init(pause: Pause = .none, active: Set<String> = [], starting: Set<String> = [], stalled: Set<String> = [],
                quiet: Set<String> = [], runnable: Bool = false, unstaffedSince: Date? = nil, waitingSince: Date? = nil,
                hasLanePaused: Bool = false) {
        self.hasLanePaused = hasLanePaused
        self.pause = pause; self.active = active; self.starting = starting; self.stalled = stalled; self.quiet = quiet
        self.runnable = runnable; self.unstaffedSince = unstaffedSince; self.waitingSince = waitingSince
    }
}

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
        case executing, starting, blocked, waitingOnYou, stalled, unstaffed, waiting, paused, completed

        /// The one word every surface (Mac pill, rail, phone, CLI) uses for it.
        public var word: String {
            switch self {
            case .executing: "Executing"
            case .starting: "Starting"
            case .blocked: "Blocked"
            case .waitingOnYou: "Waiting on you"
            case .stalled: "Stalled"
            case .unstaffed: "Unstaffed"
            case .waiting: "Waiting on gate"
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
    /// When this state starts needing the human: `.distantPast` is now, nil is never.
    public let attentionAt: Date?

    public func needsAttention(now: Date) -> Bool { attentionAt.map { $0 <= now } ?? false }

    /// A partial release stays a warning whatever its tasks do.
    public var isPartial: Bool { state == .partiallyReleased }

    public init(state: IntakeState, execution: Execution? = nil, done: Int? = nil, total: Int? = nil,
                waitingOn: [String] = [], attentionAt: Date? = nil) {
        self.state = state; self.execution = execution; self.done = done; self.total = total
        self.waitingOn = waitingOn; self.attentionAt = attentionAt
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
    /// Completed (every task closed) comes before all of these, unless the intake works on a branch of its
    /// own and its swarm paused itself: then it is Paused, because not all of its work is on main.
    ///
    /// With a `swarm` view (nil keeps the rules above), open tasks follow, first match wins:
    /// Blocked; Waiting on you (an open task in `needTasks`); Stalled (a holder is stalled; one that
    /// is only `quiet` comes after Paused, and asks for no attention);
    /// Unstaffed (ready work with no agent for 300 s); Paused (a pause, with work running or ready);
    /// Waiting on gate (nothing can start); Executing (an agent is busy); otherwise Starting.
    ///
    /// Before a read lands (`taskStatuses` nil) nothing is known to wait, so it is Blocked, Paused or
    /// Executing as before.
    public static func derive(_ intake: Intake, taskStatuses: [String: String]?,
                              blockedTasks: Set<String> = [], swarmPaused: Bool = false,
                              waitingTasks: Set<String> = [], waitingOn: [String] = [],
                              needTasks: Set<String> = [], swarm: IntakeSwarmView? = nil,
                              now: Date = Date()) -> IntakeDisplayStatus {
        guard intake.state == .released || intake.state == .partiallyReleased,
              let ids = intake.release.map({ Set($0.idMap.values) }), !ids.isEmpty else {
            return IntakeDisplayStatus(state: intake.state)
        }
        guard let taskStatuses else {
            let execution: Execution = !ids.isDisjoint(with: blockedTasks) ? .blocked : swarmPaused ? .paused : .executing
            return IntakeDisplayStatus(state: intake.state, execution: execution, total: ids.count,
                                       attentionAt: execution == .blocked ? .distantPast : nil)
        }
        let open = ids.filter { !isClosed(taskStatuses[$0]) }
        let blocked = open.contains { taskStatuses[$0] == "blocked" || blockedTasks.contains($0) }
        // Running or ready: in progress, or open with every prerequisite closed. A `deferred` task
        // is never claimed, so it is neither.
        let canRun = open.contains {
            taskStatuses[$0] == "in_progress" || (taskStatuses[$0] != "deferred" && !waitingTasks.contains($0))
        }
        var attentionAt: Date?
        // Any stalled member but the intake's own closed tasks: a prerequisite the intake owns beyond
        // its idMap stalls it too.
        let stalled = swarm?.stalled.subtracting(ids.subtracting(open)) ?? []
        let quiet = stalled.isSubset(of: swarm?.quiet ?? [])
        let execution: Execution
        if open.isEmpty, let swarm, swarm.hasLanePaused, case .system(_, let since) = swarm.pause {
            // The banner says which work is missing.
            execution = .paused
            attentionAt = since.addingTimeInterval(HonestStateTiming.systemPauseAlertAfter)
        } else if open.isEmpty {
            execution = .completed
        } else if blocked {
            execution = .blocked
        } else if let swarm {
            if !open.isDisjoint(with: needTasks) {
                execution = .waitingOnYou
            } else if !stalled.isEmpty, !quiet {
                execution = .stalled
            } else if let since = swarm.unstaffedSince, now.timeIntervalSince(since) >= HonestStateTiming.unstaffedAfter {
                execution = .unstaffed
            } else if swarm.pause != .none, canRun {
                execution = .paused
                if case .system(_, let since) = swarm.pause {
                    attentionAt = since.addingTimeInterval(HonestStateTiming.systemPauseAlertAfter)
                }
            } else if !stalled.isEmpty {
                execution = .stalled
            } else if !swarm.runnable, swarm.active.isEmpty, swarm.starting.isEmpty, !canRun {
                execution = .waiting
                attentionAt = swarm.waitingSince?.addingTimeInterval(HonestStateTiming.waitingAttentionAfter)
            } else {
                execution = swarm.active.isEmpty ? .starting : .executing
            }
        } else {
            execution = !canRun ? .waiting : swarmPaused ? .paused : .executing
        }
        if [.blocked, .waitingOnYou, .stalled, .unstaffed].contains(execution), execution != .stalled || !quiet { attentionAt = .distantPast }
        return IntakeDisplayStatus(state: intake.state, execution: execution, done: ids.count - open.count, total: ids.count,
                                   waitingOn: execution == .waiting ? waitingOn : [], attentionAt: attentionAt)
    }

    /// br's `tombstone` is a deleted task: it will never run, so it does not hold the intake open.
    /// Shared with the watcher's dependency check: a tombstoned prerequisite holds nothing either.
    public static func isClosed(_ status: String?) -> Bool { status == "closed" || status == "tombstone" }
}
