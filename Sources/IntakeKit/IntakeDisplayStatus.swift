import Foundation

/// What an intake's status shows once its tasks are live. `IntakeState.released` only says
/// planning finished and the task graph was written; the tasks go on running after it, so the
/// status of a released intake follows them: Executing while any is not closed, Blocked when one
/// is stuck, Paused when its project's swarm is paused so nothing will run, Completed only once
/// every one is closed.
///
/// Display-level and derived: nothing here is stored. `IntakeState` and its raw values
/// (`released`, `partiallyReleased`) are on disk and on the wire and do not change.
public struct IntakeDisplayStatus: Equatable, Sendable {
    public enum Execution: String, Sendable {
        case executing, blocked, paused, completed

        /// The one word every surface (Mac pill, rail, phone, CLI) uses for it.
        public var word: String {
            switch self {
            case .executing: "Executing"
            case .blocked: "Blocked"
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

    /// A partial release stays a warning whatever its tasks do.
    public var isPartial: Bool { state == .partiallyReleased }

    public init(state: IntakeState, execution: Execution? = nil, done: Int? = nil, total: Int? = nil) {
        self.state = state; self.execution = execution; self.done = done; self.total = total
    }

    /// `taskStatuses` is br's status for the intake's released tasks (`release.idMap.values`), by
    /// task id; nil until a read has landed, which is "not known", never "closed". A task the read
    /// lacks is not closed either. `blockedTasks` are tasks a swarm agent declared itself blocked on.
    /// `swarmPaused` is the project's swarm being paused: open tasks then wait on a Resume, not on
    /// work, so the intake reads Paused rather than Executing. Blocked still wins: a stuck task wants
    /// its own answer whether or not the swarm runs.
    ///
    /// Blocked is only what the system already says is stuck: br's own `blocked` status, or an
    /// agent's declared block on a task that is not closed. A task waiting on an open prerequisite is
    /// plain `open` in br and is normal execution, so it never counts.
    public static func derive(_ intake: Intake, taskStatuses: [String: String]?,
                              blockedTasks: Set<String> = [], swarmPaused: Bool = false) -> IntakeDisplayStatus {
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
        let execution: Execution = open.isEmpty ? .completed : blocked ? .blocked : swarmPaused ? .paused : .executing
        return IntakeDisplayStatus(state: intake.state, execution: execution, done: ids.count - open.count, total: ids.count)
    }

    /// br's `tombstone` is a deleted task: it will never run, so it does not hold the intake open.
    private static func isClosed(_ status: String?) -> Bool { status == "closed" || status == "tombstone" }
}
