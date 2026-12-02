import Foundation

/// A checkpoint's change set read as tasks: every task it creates, follows up, edits or
/// reopens, with all of its fields, its dependencies both ways, its wave and its status. The
/// one model every task view (graph, board, outline) draws.
///
/// Existing tasks the change set only names in an edge are here too (`.existing`), titled
/// from the checkpoint's `graph.json`, so a dependency on one reads as a task, not an id.
///
/// An edge `.addEdge(from: A, to: B, kind: .blocks)` means A depends on B: B is an earlier wave.
public struct TaskSet: Equatable, Sendable {
    public enum Origin: Equatable, Sendable {
        case new
        case followUp(of: String)
        case edit
        case reopen
        /// Named by an edge only; its fields are the live graph's, not the plan's.
        case existing
    }

    public enum Status: String, Sendable { case ready, blocked, inProgress, done, deferred, notReleased }
    public enum Tone: Equatable, Sendable { case none, added, removed, changed, revised }
    public enum Field: String, Sendable, CaseIterable { case title, description, acceptance, priority, labels, type, estimate }

    public struct Node: Equatable, Identifiable, Sendable {
        /// `new:<tempId>` for a task this plan creates, the graph's id for an existing one.
        public var id: String
        /// The op's stable index; nil for an existing task only an edge names.
        public var opIndex: Int?
        public var origin: Origin
        public var title: String
        public var type: String?
        public var priority: Int?
        /// Wall-clock minutes for one agent, claim to close: the plan's, or the live task's once released.
        public var estimateMinutes: Int? = nil
        public var labels: [String]
        public var taskKind: String?
        public var description: String?
        public var acceptance: String?
        /// What an edit sets.
        public var edits: FieldSet?
        public var delivery: Delivery?
        /// A reopen's reason.
        public var reason: String?
        /// The task's status string in the live graph (or the graph the plan was checked against).
        public var rawStatus: String?
        public var holder: String?
        /// The live task's `close_reason`, once it is closed.
        public var closeReason: String? = nil
        /// Planned (what the plan implies) or live (what the graph says).
        public var status: Status
        /// 0-based; the longest path over `blocks` edges to it.
        public var wave: Int
        public var drift: OpDrift?
        /// The review dropped the op that made this task; drawn as a ghost.
        public var isDropped: Bool
        /// Set by the Task Changes diff or a Revise round's diff, never by `TaskSet.init`.
        public var tone: Tone
        public var reviewEdited: Set<Field>
        /// The real task id a release gave a created task (`idMap`); nil before release.
        public var releasedID: String? = nil
        /// The stable index of a review-dropped edit or reopen on this task while kept ops or
        /// edges still draw it; the inspector offers Restore through it.
        public var droppedOp: Int? = nil
        /// The `fd-arch` entry keys the task cites (`NewBead.archRefs`); empty for a task that
        /// cites nothing, and for any task but a created one. What the inspector scopes by.
        public var archRefs: [String] = []
        /// The swarm agent working on it said BLOCKED: and waits on a person
        /// (`markingAgentBlocked`). Set from the swarm, never by `TaskSet.init`.
        public var isAgentBlocked = false
        /// Set when the task is a need (something only a person can provide): a created need's
        /// payload, or the `fd-need` block of an existing bead labeled `need`. A need is not work
        /// the swarm runs, so it is outside waves, ETA and the status counts.
        public var need: Need? = nil
        /// The id br knows the task by: the released id of a created task, else its own.
        public var taskID: String { releasedID ?? id }
    }

    public struct Edge: Hashable, Sendable {
        public var from: String
        public var to: String
        public var kind: EdgeKind
        public var opIndex: Int?
        public var isHeld: Bool
        public var isDropped: Bool
    }

    /// Ops the review dropped, by stable index; drawn as ghosts.
    public struct Dropped: Equatable, Sendable {
        public var ops: [Int: ChangeOp]
        public init(ops: [Int: ChangeOp] = [:]) { self.ops = ops }
    }

    public enum LoadFailure: Error, Equatable { case unreadable }

    /// In dependency order: a node after every node it depends on.
    public var nodes: [Node] { didSet { reindex() } }
    public var edges: [Edge] { didSet { reindex() } }

    private var position: [String: Int] = [:]
    private var needs: [String: [String]] = [:]
    private var neededByIDs: [String: [String]] = [:]
    private var parentIDs: [String: [String]] = [:]
    private var childIDs: [String: [String]] = [:]
    private var relatedIDs: [String: [String]] = [:]

    public static func == (a: TaskSet, b: TaskSet) -> Bool { a.nodes == b.nodes && a.edges == b.edges }

    /// `stableIndices` is parallel to `changeSet.ops` (default: op i is i); it, and the keys of
    /// `drift`, `heldOps`, `reviewEdited`, `applied` and `dropped.ops`, are what `opIndex` is.
    /// `live` (bead id to snapshot) and `idMap` (temp id to bead id) switch status to live.
    /// `applied` is what a partial release applied: a create outside it is `.notReleased`.
    public init(changeSet: ChangeSet, graph: GraphSnapshot?, drift: [Int: OpDrift] = [:],
                dropped: Dropped = .init(), heldOps: Set<Int> = [],
                reviewEdited: [Int: Set<Field>] = [:], live: [String: BeadSnapshot]? = nil,
                idMap: [String: String] = [:], applied: Set<Int>? = nil, stableIndices: [Int]? = nil) {
        let stable = stableIndices ?? Array(changeSet.ops.indices)
        precondition(stable.count == changeSet.ops.count, "stableIndices is parallel to changeSet.ops")
        var order: [String] = []
        var byID: [String: Node] = [:]
        func existingTitle(_ id: String) -> String { graph?.beads[id]?.title ?? id }
        func blank(_ id: String, _ origin: Origin, title: String) -> Node {
            Node(id: id, opIndex: nil, origin: origin, title: title, type: nil, priority: nil, labels: [], taskKind: nil,
                 description: nil, acceptance: nil, edits: nil, delivery: nil, reason: nil, rawStatus: nil, holder: nil,
                 status: .ready, wave: 0, drift: nil, isDropped: false, tone: .none, reviewEdited: [])
        }
        func upsert(_ id: String, _ make: () -> Node, _ change: (inout Node) -> Void = { _ in }) {
            if byID[id] == nil {
                order.append(id)
                byID[id] = make()
            }
            change(&byID[id]!)
        }
        func existing(_ id: String) -> Node {
            var node = blank(id, .existing, title: existingTitle(id))
            node.labels = graph?.beads[id]?.labels ?? []
            node.need = NeedQueue.need(labels: node.labels, description: graph?.beads[id]?.description)
            return node
        }

        var rawEdges: [(from: String, to: String, kind: EdgeKind, opIndex: Int?, dropped: Bool)] = []
        let ops = zip(stable, changeSet.ops).map { (index: $0, op: $1, dropped: false) }
            + dropped.ops.sorted { $0.key < $1.key }.map { (index: $0.key, op: $0.value, dropped: true) }
        // Ids a kept edge names: a dropped op never touches such a task, which stays as the kept
        // ops and edges draw it.
        let keptEdgeIDs = Set(ops.flatMap { entry -> [String] in
            if !entry.dropped, case .addEdge(let from, let to, _) = entry.op { [from.wireValue, to.wireValue] } else { [] }
        })
        var droppedOps: [String: Int] = [:]
        for (index, op, isDropped) in ops {
            func claim(_ node: inout Node) {
                node.opIndex = index
                node.isDropped = isDropped
            }
            let target: String? = switch op {
            case .createBead(let b): "new:\(b.tempId)"
            case .followUp(let tempId, _, _, _, _, _): "new:\(tempId)"
            case .editBead(let id, _, _, _), .reopen(let id, _, _): id
            case .addEdge: nil
            }
            if isDropped, let target, byID[target] != nil || keptEdgeIDs.contains(target) {
                // Kept as a record on the node, so the inspector can offer Restore.
                if droppedOps[target] == nil { droppedOps[target] = index }
                continue
            }
            switch op {
            case .createBead(let b):
                upsert("new:\(b.tempId)", {
                    var n = blank("new:\(b.tempId)", .new, title: b.title)
                    n.type = b.type; n.priority = b.priority; n.labels = b.labels
                    n.estimateMinutes = b.estimateMinutes
                    n.taskKind = b.kindProposal?.name ?? b.taskKind?.rawValue
                    n.description = b.description; n.acceptance = b.acceptance
                    n.archRefs = b.archRefs ?? []
                    n.need = b.need
                    return n
                }, claim)
            case .followUp(let tempId, let of, let title, let description, _, let estimateMinutes):
                upsert("new:\(tempId)", {
                    var n = blank("new:\(tempId)", .followUp(of: of), title: title)
                    n.description = description
                    n.estimateMinutes = estimateMinutes
                    return n
                }, claim)
            case .editBead(let id, let set, _, let delivery):
                upsert(id, { existing(id) }) {
                    if $0.origin == .existing { $0.origin = .edit }
                    $0.edits = set
                    if let minutes = set.estimateMinutes { $0.estimateMinutes = minutes }
                    $0.delivery = delivery
                    claim(&$0)
                }
            case .reopen(let id, let reason, _):
                upsert(id, { existing(id) }) {
                    if $0.origin == .existing { $0.origin = .reopen }
                    $0.reason = reason
                    claim(&$0)
                }
            case .addEdge(let from, let to, let kind):
                rawEdges.append((from.wireValue, to.wireValue, kind, index, isDropped))
            }
        }
        // A follow-up is related to the closed task it follows, which the release writes as
        // an edge of its own; drawn here, so the task it continues is one click from it.
        for id in order {
            if case .followUp(let of)? = byID[id]?.origin, let node = byID[id] {
                rawEdges.append((id, of, .related, node.opIndex, node.isDropped))
            }
        }
        // Kept edges first, so a task a kept edge names is never a ghost; one only dropped edges
        // name is a ghost too, not a lone live card.
        rawEdges = rawEdges.filter { !$0.dropped } + rawEdges.filter(\.dropped)
        for edge in rawEdges {
            for id in [edge.from, edge.to] where byID[id] == nil {
                // A `new:` id nothing creates fails validation; drawn anyway, by its id.
                upsert(id, {
                    var n = id.hasPrefix("new:") ? blank(id, .new, title: id) : existing(id)
                    n.isDropped = edge.dropped
                    return n
                })
            }
        }
        for (id, index) in droppedOps { byID[id]?.droppedOp = index }
        let builtEdges = rawEdges.map {
            Edge(from: $0.from, to: $0.to, kind: $0.kind, opIndex: $0.opIndex,
                 isHeld: $0.opIndex.map(heldOps.contains) ?? false, isDropped: $0.dropped)
        }

        // Dependencies, from the edges that count (a dropped one is only a ghost line).
        var dependsIDs: [String: [String]] = [:]
        for edge in builtEdges where edge.kind == .blocks && !edge.isDropped {
            dependsIDs[edge.from, default: []].append(edge.to)
        }
        let ordered = Self.dependencyOrder(order, dependsOn: dependsIDs)
        // A need is not a task: what waits on one is not pushed a wave later by it.
        let waves = Self.waves(ordered, dependsOn: dependsIDs.mapValues { $0.filter { byID[$0]?.need == nil } })

        var status: [String: Status] = [:]
        for id in ordered {
            var node = byID[id]!
            node.wave = waves[id] ?? 0
            node.drift = node.opIndex.flatMap { drift[$0] }
            node.reviewEdited = node.opIndex.flatMap { reviewEdited[$0] } ?? []
            
            let isCreate = node.origin == .new || { if case .followUp = node.origin { true } else { false } }()
            let beadID = isCreate ? idMap[String(id.dropFirst(4))] : id
            let snapshot = (live != nil ? beadID.flatMap { live?[$0] } : nil) ?? (isCreate ? nil : graph?.beads[id])
            node.rawStatus = snapshot?.status
            node.holder = snapshot?.assignee
            // Released, the live value is the truth; in review an edit's planned estimate is what
            // the plan says, over the one the triage graph read.
            if live != nil || node.edits?.estimateMinutes == nil {
                node.estimateMinutes = snapshot?.estimatedMinutes ?? node.estimateMinutes
            }
            node.closeReason = snapshot?.closeReason
            if isCreate { node.releasedID = beadID }

            if isCreate, let applied, !(node.opIndex.map(applied.contains) ?? false) {
                node.status = .notReleased
            } else {
                // An open task waits while anything it depends on is not done.
                // A plan dependency on an id outside the graph (and not in the plan) does not block.
                func outsideGraph(_ dep: String) -> Bool {
                    byID[dep]?.origin == .existing && graph?.beads[dep] == nil && live?[dep] == nil
                }
                var waiting = (dependsIDs[id] ?? []).contains { status[$0] != .done && !outsideGraph($0) }
                if !isCreate, !waiting {
                    // A blocker's status is the live one where the graph has it, else triage's.
                    waiting = (graph?.edges ?? []).contains {
                        $0.dependent == id && (live?[$0.dependency] ?? graph?.beads[$0.dependency]).map { $0.status != "closed" } ?? false
                            && !(dependsIDs[id] ?? []).contains($0.dependency)
                    }
                }
                if !waiting {
                    // The live graph's own `blocks` edges, for every task: one added in br after
                    // release (a created task's too) is in no plan, and what it waits on may be
                    // outside the intake. A dependency we have a live status for that is not closed holds it.
                    waiting = (snapshot?.blockedBy ?? []).contains { dep in
                        live?[dep].map { !IntakeDisplayStatus.isClosed($0.status) } ?? false
                    }
                }
                switch snapshot?.status {
                case "in_progress": node.status = .inProgress
                case "closed": node.status = .done
                case "deferred": node.status = .deferred
                case "blocked": node.status = .blocked
                default: node.status = waiting ? .blocked : .ready
                }
            }
            // A need the maintainer marked met before release is done; one still open holds its
            // dependents blocked (live, its own status says so).
            if snapshot == nil, node.need?.met != nil { node.status = .done }
            status[id] = node.status
            byID[id] = node
        }

        nodes = ordered.map { byID[$0]! }
        edges = builtEdges
        reindex()
    }

    // MARK: - Reading

    /// How many tasks are in each status, for the released convergence gauge. Counts the tasks the
    /// plan writes or touches; one only an edge names (`.existing`) and a dropped ghost are not
    /// part of what the release converges on.
    public var statusCounts: [Status: Int] {
        nodes.filter { $0.origin != .existing && !$0.isDropped && $0.need == nil }.reduce(into: [:]) { $0[$1.status, default: 0] += 1 }
    }

    public func node(_ id: String) -> Node? { position[id].map { nodes[$0] } }

    /// Marks the tasks (by `Node.taskID`) whose swarm agent waits on a person. A task that is
    /// done stays unmarked: its block is over, whatever the agent said last.
    public func markingAgentBlocked(_ taskIDs: Set<String>) -> TaskSet {
        var out = self
        out.nodes = nodes.map { node in
            var node = node
            node.isAgentBlocked = node.status != .done && taskIDs.contains(node.taskID)
            return node
        }
        return out
    }

    private func resolve(_ ids: [String]?) -> [Node] {
        Set((ids ?? []).compactMap { position[$0] }).sorted().map { nodes[$0] }
    }

    /// What `id` waits on.
    public func dependsOn(_ id: String) -> [Node] { resolve(needs[id]) }
    /// What waits on `id`.
    public func neededBy(_ id: String) -> [Node] { resolve(neededByIDs[id]) }
    /// The tasks `id` is a child of.
    public func parents(_ id: String) -> [Node] { resolve(parentIDs[id]) }
    public func children(_ id: String) -> [Node] { resolve(childIDs[id]) }
    /// `related` edges in both directions.
    public func related(_ id: String) -> [Node] { resolve(relatedIDs[id]) }

    /// Everything `id` waits on, directly or not.
    public func upstream(of id: String) -> Set<String> { reach(from: id, through: needs) }
    /// Everything that waits on `id`, directly or not.
    public func downstream(of id: String) -> Set<String> { reach(from: id, through: neededByIDs) }

    private func reach(from id: String, through next: [String: [String]]) -> Set<String> {
        var seen = Set<String>()
        var stack = next[id] ?? []
        while let current = stack.popLast() {
            guard current != id, seen.insert(current).inserted else { continue }
            stack += next[current] ?? []
        }
        return seen
    }

    public var waveCount: Int { (nodes.filter { $0.need == nil }.map(\.wave).max() ?? -1) + 1 }

    /// The longest `blocks` chain among the tasks this plan makes or changes (an existing task
    /// only an edge names is outside it), first wave first. Ties go to the smaller id.
    public var criticalPath: [String] {
        let planned = Set(nodes.filter { $0.origin != .existing && !$0.isDropped && $0.need == nil }.map(\.id))
        var depth: [String: Int] = [:], via: [String: String] = [:]
        for node in nodes where planned.contains(node.id) {
            var best = 0
            var pick: String?
            for dep in (needs[node.id] ?? []).sorted() where planned.contains(dep) {
                let d = (depth[dep] ?? 0) + 1
                if d > best { best = d; pick = dep }
            }
            depth[node.id] = best
            via[node.id] = pick
        }
        guard let end = depth.sorted(by: { ($0.value, $1.key) > ($1.value, $0.key) }).first?.key else { return [] }
        var path = [end]
        var seen: Set<String> = [end]
        while let previous = via[path.last!], seen.insert(previous).inserted { path.append(previous) }
        return path.reversed()
    }

    // MARK: - Index

    private mutating func reindex() {
        position = Dictionary(nodes.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        needs = [:]; neededByIDs = [:]; parentIDs = [:]; childIDs = [:]; relatedIDs = [:]
        for edge in edges where !edge.isDropped {
            switch edge.kind {
            case .blocks:
                needs[edge.from, default: []].append(edge.to)
                neededByIDs[edge.to, default: []].append(edge.from)
            case .parentChild:
                parentIDs[edge.from, default: []].append(edge.to)
                childIDs[edge.to, default: []].append(edge.from)
            case .related:
                relatedIDs[edge.from, default: []].append(edge.to)
                relatedIDs[edge.to, default: []].append(edge.from)
            }
        }
    }

    // MARK: - Order and waves

    /// Each task after everything it depends on, otherwise in the change set's order — so a
    /// view reads in the order the work can be done. A cycle (which validation refuses) keeps
    /// its tasks in change-set order rather than dropping them.
    static func dependencyOrder(_ ids: [String], dependsOn: [String: [String]]) -> [String] {
        let index = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        var waitingOn = [Int](repeating: 0, count: ids.count)
        var dependents = [[Int]](repeating: [], count: ids.count)
        for (i, id) in ids.enumerated() {
            for dep in Set(dependsOn[id] ?? []) {
                guard let d = index[dep] else { continue }
                waitingOn[i] += 1
                dependents[d].append(i)
            }
        }
        var ready = ids.indices.filter { waitingOn[$0] == 0 }   // ascending; always take the first
        var placed = [Bool](repeating: false, count: ids.count)
        var out: [String] = []
        var cursor = 0   // lowest index not yet placed, for the cycle fallback
        while out.count < ids.count {
            let next: Int
            if !ready.isEmpty {
                next = ready.removeFirst()
            } else {
                while placed[cursor] { cursor += 1 }
                next = cursor
            }
            guard !placed[next] else { continue }
            placed[next] = true
            out.append(ids[next])
            for dependent in dependents[next] where !placed[dependent] {
                waitingOn[dependent] -= 1
                if waitingOn[dependent] == 0 {
                    let at = ready.firstIndex { $0 > dependent } ?? ready.count
                    ready.insert(dependent, at: at)
                }
            }
        }
        return out
    }

    /// Longest path over `blocks`, by passes in dependency order; capped at one pass per task
    /// (as `DependencyGraphLayout.layout` caps its own) so a cycle cannot loop forever.
    static func waves(_ ordered: [String], dependsOn: [String: [String]]) -> [String: Int] {
        var wave: [String: Int] = [:]
        for _ in 0..<max(ordered.count, 1) {
            var changed = false
            for id in ordered {
                let w = (dependsOn[id] ?? []).filter { $0 != id }.map { (wave[$0] ?? 0) + 1 }.max() ?? 0
                if w != (wave[id] ?? 0) {
                    // A cycle keeps growing; the pass cap stops it.
                    wave[id] = w
                    changed = true
                }
            }
            if !changed { break }
        }
        return wave
    }

    // MARK: - Loading

    /// The checkpoint's tasks: its change set, titled from the graph it was checked against.
    /// Nil when the checkpoint has no change set (a round before Encode).
    public static func load(checkpoint: Int, loadFile: (Int, String) -> Data?) -> Result<TaskSet, LoadFailure>? {
        guard let data = loadFile(checkpoint, "changeset.json") else { return nil }
        guard let set = try? ChangeSet.decode(data) else { return .failure(.unreadable) }
        let graph = loadFile(checkpoint, "graph.json").flatMap { try? IntakeJSON.decoder.decode(GraphSnapshot.self, from: $0) }
        return .success(TaskSet(changeSet: set, graph: graph))
    }

    /// The newest checkpoint up to `checkpoint` (in tape order) that has a change set — what a
    /// view following the head shows, the way the plan follows the newest plan.
    public static func latestWithChangeSet(upTo checkpoint: Int, tape: Tape, loadFile: (Int, String) -> Data?) -> Int? {
        guard let end = tape.checkpoints.firstIndex(where: { $0.id == checkpoint }) else { return nil }
        return tape.checkpoints[...end].reversed().first { loadFile($0.id, "changeset.json") != nil }?.id
    }

    /// The checkpoint before `checkpoint` that has a change set — what Task Changes compares to.
    public static func previousWithChangeSet(before checkpoint: Int, tape: Tape, loadFile: (Int, String) -> Data?) -> Int? {
        guard let end = tape.checkpoints.firstIndex(where: { $0.id == checkpoint }), end > 0 else { return nil }
        return tape.checkpoints[..<end].reversed().first { loadFile($0.id, "changeset.json") != nil }?.id
    }
}
