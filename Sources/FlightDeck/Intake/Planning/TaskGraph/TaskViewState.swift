import CoreGraphics
import Foundation
import IntakeKit

enum TaskViewMode: String, Codable, CaseIterable {
    case graph, board, outline

    var title: String {
        switch self {
        case .graph: "Graph"
        case .board: "Board"
        case .outline: "Outline"
        }
    }
}

enum TaskBoardColumn: CaseIterable {
    case ready, blocked, inProgress, done, deferred
}

enum MoveDirection { case up, down, left, right }

/// What the Graph, Board and Outline share: one selection, one focus, one search, and the
/// arrow-key movement through whichever view is showing.
struct TaskViewState: Equatable {
    var mode: TaskViewMode
    /// Several only for send-back; the primary is `focus`.
    var selection: Set<String> = []
    var focus: String?
    var search: String = ""
    var showRelated = false, showDropped = false, showCriticalPath = true
    /// Outline rows whose subtree is hidden.
    var collapsed: Set<String> = []
    /// Review only: the graph edge a click picked, which Delete removes. A task selection clears it.
    var selectedEdge: TaskSet.Edge?
    /// Review only: the task whose drop is waiting on its confirmation popover (Delete, a context menu).
    var pendingDrop: String?

    init(mode: TaskViewMode, selection: Set<String> = [], focus: String? = nil, search: String = "") {
        self.mode = mode
        self.selection = selection
        self.focus = focus
        self.search = search
    }

    // MARK: - Search and dimming

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Tasks whose title, id (raw or as shown: a released task's real one) or a label contains the
    /// search, ignoring case; every task when there is no search.
    func matches(_ set: TaskSet) -> Set<String> {
        let query = query
        guard !query.isEmpty else { return Set(set.nodes.map(\.id)) }
        return Set(set.nodes.filter {
            $0.title.localizedCaseInsensitiveContains(query) || $0.id.localizedCaseInsensitiveContains(query)
                || TaskItemStyle.shownID($0)?.localizedCaseInsensitiveContains(query) == true
                || $0.labels.contains { $0.localizedCaseInsensitiveContains(query) }
        }.map(\.id))
    }

    /// Search non-matches, and (with a focus) everything outside the focus and its upstream and downstream.
    func dimmed(_ set: TaskSet) -> Set<String> {
        var out = Set<String>()
        if !query.isEmpty { out.formUnion(Set(set.nodes.map(\.id)).subtracting(matches(set))) }
        if let focus, set.node(focus) != nil {
            let chain = set.upstream(of: focus).union(set.downstream(of: focus)).union([focus])
            out.formUnion(set.nodes.map(\.id).filter { !chain.contains($0) })
        }
        return out
    }

    // MARK: - Board and outline

    /// What the Outline lists and the Graph's arrow keys reach: a removed task too, as the ghost
    /// Task Changes always shows (spec §5); a dropped one only with Show dropped.
    private static func shown(_ set: TaskSet, showDropped: Bool) -> [TaskSet.Node] {
        set.nodes.filter { showDropped || !$0.isDropped }
    }

    /// The Board, which Task Changes never offers, leaves removed tasks out.
    private static func onBoard(_ set: TaskSet, showDropped: Bool) -> [TaskSet.Node] {
        shown(set, showDropped: showDropped).filter { $0.tone != .removed }
    }

    private static func column(_ status: TaskSet.Status) -> TaskBoardColumn {
        switch status {
        case .ready: .ready
        case .blocked, .notReleased: .blocked
        case .inProgress: .inProgress
        case .done: .done
        case .deferred: .deferred
        }
    }

    /// The board's columns in order, each in dependency order; Deferred only when something is in it.
    static func columns(_ set: TaskSet, showDropped: Bool = false) -> [(TaskBoardColumn, [TaskSet.Node])] {
        let nodes = onBoard(set, showDropped: showDropped)
        return TaskBoardColumn.allCases.compactMap { column in
            let inColumn = nodes.filter { Self.column($0.status) == column }
            return column == .deferred && inColumn.isEmpty ? nil : (column, inColumn)
        }
    }

    /// Parent-child as a tree: roots first, children by wave then id, collapsed subtrees hidden.
    /// A task with several parents is under the first of them only.
    static func outline(_ set: TaskSet, collapsed: Set<String>, showDropped: Bool = false)
        -> [(node: TaskSet.Node, depth: Int, hasChildren: Bool)] {
        let nodes = shown(set, showDropped: showDropped)
        let ids = Set(nodes.map(\.id))
        func before(_ a: TaskSet.Node, _ b: TaskSet.Node) -> Bool { (a.wave, a.id) < (b.wave, b.id) }
        var children: [String: [TaskSet.Node]] = [:]
        var roots: [TaskSet.Node] = []
        for node in nodes {
            if let parent = set.parents(node.id).filter({ $0.id != node.id && ids.contains($0.id) }).min(by: before) {
                children[parent.id, default: []].append(node)
            } else {
                roots.append(node)
            }
        }
        var out: [(node: TaskSet.Node, depth: Int, hasChildren: Bool)] = []
        var seen = Set<String>()
        func walk(_ node: TaskSet.Node, _ depth: Int, hidden: Bool = false) {
            guard seen.insert(node.id).inserted else { return }
            let kids = (children[node.id] ?? []).sorted(by: before)
            if !hidden { out.append((node, depth, !kids.isEmpty)) }
            // A collapsed subtree is walked unlisted, so the sweep below does not take it for a cycle.
            kids.forEach { walk($0, depth + 1, hidden: hidden || collapsed.contains(node.id)) }
        }
        roots.sorted(by: before).forEach { walk($0, 0) }
        // A parent-child cycle has no root: whatever the walk never reached starts a tree of its own.
        nodes.sorted(by: before).forEach { walk($0, 0) }
        return out
    }

    // MARK: - Keyboard

    mutating func move(_ direction: MoveDirection, in set: TaskSet, layout: TaskGraphLayout?) {
        let next: String? = switch mode {
        case .graph: graphTarget(direction, set, layout)
        case .board: boardTarget(direction, set)
        case .outline: outlineTarget(direction, set)
        }
        guard let next else { return }
        focus = next
        selection = [next]
    }

    private func graphTarget(_ direction: MoveDirection, _ set: TaskSet, _ layout: TaskGraphLayout?) -> String? {
        let nodes = Self.shown(set, showDropped: showDropped)
        let order = Dictionary(nodes.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        func y(_ node: TaskSet.Node) -> CGFloat { layout?.positions[node.id]?.midY ?? CGFloat(order[node.id] ?? 0) }
        func byY(_ nodes: [TaskSet.Node]) -> [TaskSet.Node] { nodes.sorted { (y($0), $0.id) < (y($1), $1.id) } }
        guard let current = focus.flatMap({ id in nodes.first { $0.id == id } }) else {
            let first = nodes.map(\.wave).min()
            return byY(nodes.filter { $0.wave == first }).first?.id
        }
        let sameWave = byY(nodes.filter { $0.wave == current.wave })
        let at = sameWave.firstIndex { $0.id == current.id }!
        switch direction {
        case .up: return at > 0 ? sameWave[at - 1].id : nil
        case .down: return at + 1 < sameWave.count ? sameWave[at + 1].id : nil
        case .left, .right:
            let waves = Set(nodes.map(\.wave))
            let target = direction == .left ? waves.filter { $0 < current.wave }.max() : waves.filter { $0 > current.wave }.min()
            return target.flatMap { wave in
                nodes.filter { $0.wave == wave }
                    .min { (abs(y($0) - y(current)), y($0)) < (abs(y($1) - y(current)), y($1)) }?.id
            }
        }
    }

    private func boardTarget(_ direction: MoveDirection, _ set: TaskSet) -> String? {
        let columns = Self.columns(set, showDropped: showDropped).map(\.1).filter { !$0.isEmpty }
        guard let focus, let c = columns.firstIndex(where: { $0.contains { $0.id == focus } }) else {
            return columns.first?.first?.id
        }
        let row = columns[c].firstIndex { $0.id == focus }!
        switch direction {
        case .up: return row > 0 ? columns[c][row - 1].id : nil
        case .down: return row + 1 < columns[c].count ? columns[c][row + 1].id : nil
        case .left, .right:
            let to = direction == .left ? c - 1 : c + 1
            guard columns.indices.contains(to) else { return nil }
            return columns[to][min(row, columns[to].count - 1)].id
        }
    }

    private func outlineTarget(_ direction: MoveDirection, _ set: TaskSet) -> String? {
        let rows = Self.outline(set, collapsed: collapsed, showDropped: showDropped)
        guard let focus, let at = rows.firstIndex(where: { $0.node.id == focus }) else { return rows.first?.node.id }
        switch direction {
        case .up: return at > 0 ? rows[at - 1].node.id : nil
        case .down: return at + 1 < rows.count ? rows[at + 1].node.id : nil
        case .left: return rows[..<at].last { $0.depth < rows[at].depth }?.node.id
        case .right: return rows[at].hasChildren && !collapsed.contains(focus) ? rows[at + 1].node.id : nil
        }
    }

    /// Clears the search first; with none, the focus and selection.
    mutating func escape() {
        if !search.isEmpty {
            search = ""
        } else {
            focus = nil
            selection = []
            selectedEdge = nil
        }
    }

    static func defaultMode(for state: IntakeState) -> TaskViewMode {
        switch state {
        case .released, .partiallyReleased: .board
        default: .graph
        }
    }
}
