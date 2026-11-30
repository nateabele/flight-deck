import Foundation

/// One need as the Needs inspector and the header counts read it.
public struct NeedItem: Equatable, Identifiable, Sendable {
    /// `new:<tempId>` before release, the need bead's id after.
    public var id: String
    /// The creating op's stable index; nil for a need only the live graph knows (one filed mid-run).
    public var opIndex: Int?
    public var title: String
    public var need: Need
    public var isMet: Bool
    public var closeReason: String?
    /// The ids of the tasks that depend on this need.
    public var blocks: [String]
    /// How many of those no one has picked up: blocked, not in progress, not closed, no assignee.
    public var unclaimedBlocked: Int
}

public enum NeedQueue {
    /// Every need, most blocked first, then by title. Before release (`live` nil) the needs are
    /// the change set's; once released they are the live graph's, so a need an agent filed
    /// mid-run is in it and one a person closed is met.
    public static func items(tasks: TaskSet, live: GraphSnapshot?) -> [NeedItem] {
        let items = live.map { fromGraph($0, tasks: tasks) } ?? fromChangeSet(tasks)
        return items.sorted { ($1.unclaimedBlocked, $0.title) < ($0.unclaimedBlocked, $1.title) }
    }

    public static func unmetCount(_ items: [NeedItem]) -> Int { items.filter { !$0.isMet }.count }

    private static func fromChangeSet(_ tasks: TaskSet) -> [NeedItem] {
        tasks.nodes.compactMap { node in
            guard let need = node.need, !node.isDropped else { return nil }
            let dependents = tasks.neededBy(node.id).filter { !$0.isDropped && $0.need == nil }.map(\.id)
            return NeedItem(id: node.id, opIndex: node.opIndex, title: node.title, need: need, isMet: need.met != nil,
                            closeReason: need.met?.reason, blocks: dependents, unclaimedBlocked: dependents.count)
        }
    }

    private static func fromGraph(_ graph: GraphSnapshot, tasks: TaskSet) -> [NeedItem] {
        let opIndex = Dictionary(tasks.nodes.compactMap { node in node.opIndex.map { (node.taskID, $0) } },
                                 uniquingKeysWith: { first, _ in first })
        return graph.beads.values.compactMap { bead in
            guard bead.labels.contains("need") else { return nil }
            let need = bead.description.flatMap(NeedBlock.parse(in:)) ?? fallback(bead)
            let dependents = graph.edges.filter { $0.dependency == bead.id }.map(\.dependent).sorted()
            let unclaimed = dependents.filter {
                guard let task = graph.beads[$0] else { return false }
                return task.status != "in_progress" && task.status != "closed" && (task.assignee?.isEmpty ?? true)
            }
            return NeedItem(id: bead.id, opIndex: opIndex[bead.id], title: bead.title, need: need,
                            isMet: bead.status == "closed", closeReason: bead.closeReason,
                            blocks: dependents, unclaimedBlocked: unclaimed.count)
        }
    }

    /// A bead labeled `need` whose description holds no usable block: listed anyway, never hidden.
    private static func fallback(_ bead: BeadSnapshot) -> Need {
        let kind = bead.labels.compactMap { $0.hasPrefix("need:") ? NeedKind(rawValue: String($0.dropFirst(5))) : nil }.first
        return Need(kind: kind ?? .approval, source: .declared)
    }
}
