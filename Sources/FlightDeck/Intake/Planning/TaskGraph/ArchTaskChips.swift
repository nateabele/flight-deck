import IntakeKit

/// The task chips on the plan's architecture block: each entry key to the tasks that cite it
/// (`TaskSet.Node.archRefs`), labelled as the task views label a task (`TaskItemStyle.shownID`).
/// A task without a shown id (a new one, before release) shows its title, shortened.
enum ArchTaskChips {
    static func chips(_ set: TaskSet?) -> [String: [ArchTaskChip]] {
        guard let set else { return [:] }
        var out: [String: [ArchTaskChip]] = [:]
        for node in set.nodes where !node.isDropped {
            let label = TaskItemStyle.shownID(node) ?? (node.title.count > 14 ? node.title.prefix(13) + "\u{2026}" : node.title)
            for key in node.archRefs { out[key, default: []].append(ArchTaskChip(taskID: node.id, label: label)) }
        }
        return out
    }

    /// A chip on the plan's block selects its task, the way a click in the task views does and in
    /// whatever mode they are in: when the focus already shows a set holding the task (the task
    /// views, or the review's editable set with its diff), only `focus.focus` moves. With none on
    /// screen the plan's own tasks are shown, read-only, and returned so the caller can take them
    /// away again (`TaskFocusModel.clear(ifShowing:)`) when the plan goes. Nil when nothing was installed.
    @MainActor
    @discardableResult
    static func select(_ id: String, tasks: TaskSet?, focus: TaskFocusModel) -> TaskSet? {
        if focus.tasks?.node(id) != nil {
            focus.focus = id
            return nil
        }
        guard let tasks, tasks.node(id) != nil else { return nil }
        focus.show(tasks)
        focus.focus = id
        return tasks
    }
}
