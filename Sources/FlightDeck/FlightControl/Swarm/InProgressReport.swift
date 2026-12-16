import Foundation

/// A project's in-progress tasks as the Observe watcher last reported them, for all of its swarms.
///
/// The watcher reports only when something wrote to br, and that may be while a task's agent still counts
/// as starting, or while br does not answer. So each tick of a swarm looks at the last report again;
/// otherwise an agent would keep a closed task, and its slot, until the next write.
@MainActor
final class InProgressReport {
    /// Nil until the first report.
    private var tasks: Set<String>?
    /// Which report this is: two may list the same tasks.
    private(set) var number = 0

    nonisolated init() {}

    func take(_ tasks: Set<String>) {
        self.tasks = tasks
        number += 1
    }

    /// Whether the report lacks the task: it was closed or reopened, or the report is older than its claim.
    func lacks(_ task: String) -> Bool { tasks.map { !$0.contains(task) } ?? false }

    /// br was asked about a task that report `number` lacks, and has it in progress, so it need not be asked
    /// again. A report that came since is newer than that answer.
    func confirm(_ task: String, in number: Int) {
        if number == self.number { tasks?.insert(task) }
    }
}
