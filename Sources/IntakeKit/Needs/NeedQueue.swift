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

    public init(id: String, opIndex: Int?, title: String, need: Need, isMet: Bool, closeReason: String?,
                blocks: [String], unclaimedBlocked: Int) {
        self.id = id; self.opIndex = opIndex; self.title = title; self.need = need; self.isMet = isMet
        self.closeReason = closeReason; self.blocks = blocks; self.unclaimedBlocked = unclaimedBlocked
    }
}

public enum NeedQueue {
    /// Every need, most blocked first, then by title. Before release (`live` nil) the needs are
    /// the change set's; once released they are the live graph's, so a need an agent filed
    /// mid-run is in it and one a person closed is met.
    public static func items(tasks: TaskSet, live: GraphSnapshot?) -> [NeedItem] {
        let items = live.map { fromGraph($0, tasks: tasks) } ?? fromChangeSet(tasks)
        // Unmet first, then the most blocked, so a met need never sorts above one still waiting.
        return items.sorted {
            ($0.isMet ? 1 : 0, -$0.unclaimedBlocked, $0.title, $0.id) < ($1.isMet ? 1 : 0, -$1.unclaimedBlocked, $1.title, $1.id)
        }
    }

    public static func unmetCount(_ items: [NeedItem]) -> Int { items.filter { !$0.isMet }.count }

    /// Before release: the unmet needs the plan still creates, as the Needs inspector counts them
    /// (`fromChangeSet`): a dropped need is out, and so is one that had dependents all of which
    /// the review dropped. Reads only the ops, so a list row can ask it without a `TaskSet` or a graph.
    public static func waitingCount(amendments: ReviewAmendments?) -> Int {
        guard let amendments else { return 0 }
        func dependents(_ ops: [ChangeOp], of temp: String) -> Int {
            ops.filter {
                if case .addEdge(_, let to, .blocks) = $0 { to == .new(temp) } else { false }
            }.count
        }
        let kept = amendments.amended.ops
        let all = amendments.base.ops + amendments.patch.add
        return kept.filter {
            guard case .createBead(let bead) = $0, let need = bead.need, need.met == nil else { return false }
            return dependents(kept, of: bead.tempId) > 0 || dependents(all, of: bead.tempId) == 0
        }.count
    }

    /// After release: the needs (`blockers`: need bead id to the ids of its open dependents) that
    /// block at least one of the intake's released tasks. A need an agent filed mid-run has no
    /// id-map entry but counts as soon as a released task depends on it.
    public static func waitingCount(blockers: [String: Set<String>], releasedIDs: Set<String>) -> Int {
        blockers.values.filter { !$0.isDisjoint(with: releasedIDs) }.count
    }

    /// A project's open needs no intake has to own (the header's Needs popover): each open need
    /// in `blockers` (need id to its open dependents, `SwarmService.needBlockers`), most blocked
    /// first. A need mapped to itself is the lane-unavailable fallback: listed, dependents unknown.
    public static func projectItems(open: [OpenNeed], blockers: [String: Set<String>]) -> [NeedItem] {
        open.compactMap { need -> NeedItem? in
            guard let dependents = blockers[need.id] else { return nil }
            let blocks = dependents.subtracting([need.id]).sorted()
            return NeedItem(id: need.id, opIndex: nil, title: need.title, need: need.need, isMet: false, closeReason: nil,
                            blocks: blocks, unclaimedBlocked: blocks.count)
        }
        .sorted { (-$0.unclaimedBlocked, $0.title, $0.id) < (-$1.unclaimedBlocked, $1.title, $1.id) }
    }

    private static func fromChangeSet(_ tasks: TaskSet) -> [NeedItem] {
        tasks.nodes.compactMap { node in
            guard let need = node.need, !node.isDropped else { return nil }
            let dependents = tasks.neededBy(node.id).filter { !$0.isDropped && $0.need == nil }.map(\.id)
            return NeedItem(id: node.id, opIndex: node.opIndex, title: node.title, need: need, isMet: need.met != nil,
                            closeReason: need.met?.reason, blocks: dependents,
                            unclaimedBlocked: need.met == nil ? dependents.count : 0)
        }
    }

    private static func fromGraph(_ graph: GraphSnapshot, tasks: TaskSet) -> [NeedItem] {
        let opIndex = Dictionary(tasks.nodes.compactMap { node in node.opIndex.map { (node.taskID, $0) } },
                                 uniquingKeysWith: { first, _ in first })
        return graph.beads.values.compactMap { bead in
            guard let need = need(labels: bead.labels, description: bead.description) else { return nil }
            let dependents = graph.edges.filter { $0.dependency == bead.id }.map(\.dependent).sorted()
            let unclaimed = dependents.filter {
                guard let task = graph.beads[$0] else { return false }
                return task.status != "in_progress" && task.status != "closed" && (task.assignee?.isEmpty ?? true)
            }
            return NeedItem(id: bead.id, opIndex: opIndex[bead.id], title: bead.title, need: need,
                            isMet: bead.status == "closed", closeReason: bead.closeReason,
                            blocks: dependents, unclaimedBlocked: bead.status == "closed" ? 0 : unclaimed.count)
        }
    }

    /// The need a bead is: nil unless it is labeled `need`. One labeled `need` whose description
    /// holds no usable block still is one (kind from its `need:<kind>` label, else approval), so a
    /// need is never silently hidden.
    static func need(labels: [String], description: String?) -> Need? {
        guard labels.contains("need") else { return nil }
        if let parsed = description.flatMap(NeedBlock.parse(in:)) { return parsed }
        let kind = labels.compactMap { $0.hasPrefix("need:") ? NeedKind(rawValue: String($0.dropFirst(5))) : nil }.first
        return Need(kind: kind ?? .approval, source: .declared)
    }
}
