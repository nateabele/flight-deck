import Foundation
import IntakeKit

/// Where a released intake's tasks stand: br's status for each, by task id (nil until a read has
/// landed), the ones a swarm agent declared itself blocked on, and whether its project's swarm is
/// paused (nil when the project has no swarm, or none is paused). `waiting` are the tasks with a
/// `blocks` dependency that is not closed, and `waitingOn` the titles of those dependencies that
/// are outside the intake.
struct ExecutionRead: Equatable {
    var statuses: [String: String]?
    var blocked: Set<String>
    var swarmPause: SwarmPause? = nil
    var waiting: Set<String> = []
    var waitingOn: [String] = []
}

/// Why a project's swarm is paused. The swarm pauses itself, with a banner saying why, when the
/// app restarts (`SwarmStore.restartBanner`) or launches keep failing: nobody chose that, so it
/// wants the human. A pause the human made carries no banner; it is their own choice and only
/// reads as Paused.
enum SwarmPause: Equatable {
    /// Paused by the swarm itself; the banner says why.
    case unasked(String)
    case byHand
}

/// The watcher keeping one project's released tasks live, and the ids it was started for.
struct ExecutionWatch {
    let watcher: ReleasedTaskWatcher
    let ids: Set<String>
}

/// A distinct owner for the execution reads' beat on `WatchClock` (see `IntakeService.executionBeat`).
final class ExecutionBeat {}

/// A released intake's display status (`IntakeDisplayStatus`): Executing while any of its tasks is
/// running or ready, Blocked when one is stuck, Waiting when nothing runs and every open task waits
/// on a prerequisite that is not closed (one outside the intake included), Paused while its
/// project's swarm is paused, Completed only when every one is closed. Release only
/// means planning finished, so the status follows the tasks, and the list, rail and phone show
/// it whether or not anyone has the intake open. `IntakeState` itself is untouched.
///
/// One `ReleasedTaskWatcher` per project, over every released task of its listed intakes, on the
/// shared clock: a `stat` per store file a beat, and a `br` read only when the store moved, the
/// same cost the phone's and the ETA coordinator's watchers have. Archived intakes are not
/// watched; they are not listed, so nothing shows their status.
extension IntakeService {
    /// What a surface shows for `i`: its state, and for a released intake the progress of its tasks.
    /// Before a read lands the tasks are not known to be closed, so a released intake reads Executing.
    func displayStatus(_ i: Intake) -> IntakeDisplayStatus {
        let read = executionReads[i.id]
        return IntakeDisplayStatus.derive(i, taskStatuses: read?.statuses, blockedTasks: read?.blocked ?? [],
                                          swarmPaused: read?.swarmPause != nil, waitingTasks: read?.waiting ?? [],
                                          waitingOn: read?.waitingOn ?? [])
    }

    /// A released intake whose open tasks wait on a swarm that paused itself (a restart, failing
    /// launches): nothing will run until someone presses Resume, and nobody chose that, so it needs
    /// the human like any stopped plan.
    func swarmPausedUnasked(_ i: Intake) -> Bool {
        guard case .unasked = executionReads[i.id]?.swarmPause else { return false }
        return displayStatus(i).execution == .paused
    }

    /// One clock beat: starts, replaces and stops the project watchers to match the released
    /// intakes, then folds what they last read and the swarm's blocks into `executionReads`,
    /// published only when something moved.
    func syncExecution() {
        let released = intakes.filter {
            ($0.state == .released || $0.state == .partiallyReleased) && !archived.contains($0.id)
                && !($0.release?.idMap.isEmpty ?? true)
        }
        let byProject = Dictionary(grouping: released) { Self.projectKey($0.projectPath) }
        for (key, group) in byProject {
            let ids = Set(group.flatMap { $0.release?.idMap.values.map { $0 } ?? [] })
            guard executionWatches[key]?.ids != ids else { continue }
            executionWatches[key]?.watcher.stop()
            executionWatches[key] = ExecutionWatch(watcher: releasedTaskWatcher(project: group[0].projectPath, ids: ids), ids: ids)
        }
        for key in executionWatches.keys where byProject[key] == nil {
            executionWatches.removeValue(forKey: key)?.watcher.stop()
        }
        var reads: [UUID: ExecutionRead] = [:]
        for (key, group) in byProject {
            let snapshots = executionWatches[key]?.watcher.snapshots
            let blockers = phoneBlockers(group[0].projectPath)
            let pause = swarmPause(group[0].projectPath)
            for i in group {
                let ids = Set(i.release?.idMap.values.map { $0 } ?? [])
                let (waiting, waitingOn) = Self.waiting(ids, in: snapshots)
                reads[i.id] = ExecutionRead(statuses: snapshots?.mapValues(\.status).filter { ids.contains($0.key) },
                                            blocked: ids.filter { blockers[$0] != nil }, swarmPause: pause,
                                            waiting: waiting, waitingOn: waitingOn)
            }
        }
        if reads != executionReads {
            executionReads = reads
            onExecutionChanged?()
        }
    }

    /// The whole task graph of the project's last execution read (every task, not only released
    /// ones); nil until a read has landed, or when no released intake there is watched.
    func projectGraph(_ projectPath: String) -> GraphSnapshot? {
        executionWatches[Self.projectKey(projectPath)]?.watcher.graph
    }

    /// The intakes the swarm reconciler runs: released (wholly or in part) with tasks, not
    /// archived, in a project with Flight Control on. Projects are keyed by `projectKey`.
    func reconcileIntakes() -> [ReleasedIntakeRef] {
        intakes.compactMap { i in
            guard i.state == .released || i.state == .partiallyReleased, !archived.contains(i.id),
                  let release = i.release, !release.idMap.isEmpty, isFlightControlOn(i.projectPath) else { return nil }
            return ReleasedIntakeRef(id: i.id, project: Self.projectKey(i.projectPath), releasedAt: release.releasedAt,
                                     idMap: release.idMap)
        }
    }

    /// The tasks among `ids` with a `blocks` dependency (a plan edge, or one added in br after
    /// release; `BeadSnapshot.blockedBy`) that is not closed, and the titles of those dependencies
    /// that are outside `ids`. A dependency the read has no status for is not known to block.
    static func waiting(_ ids: Set<String>, in snapshots: [String: BeadSnapshot]?) -> (tasks: Set<String>, outside: [String]) {
        guard let snapshots else { return ([], []) }
        var tasks: Set<String> = [], outside: Set<String> = []
        for id in ids {
            let open = (snapshots[id]?.blockedBy ?? []).compactMap { dep in
                snapshots[dep].flatMap { IntakeDisplayStatus.isClosed($0.status) ? nil : $0 }
            }
            if !open.isEmpty { tasks.insert(id) }
            // A task already closed waits on nothing, so only open ones name what holds the intake.
            if !IntakeDisplayStatus.isClosed(snapshots[id]?.status) {
                outside.formUnion(open.filter { !ids.contains($0.id) }.map(\.title))
            }
        }
        return (tasks, outside.sorted())
    }
}
