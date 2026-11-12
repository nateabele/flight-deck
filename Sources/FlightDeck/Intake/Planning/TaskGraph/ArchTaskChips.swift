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
}
