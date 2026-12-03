import FleetKit
import SwiftUI

/// A released task's state in the words every released screen shares (Now, Map, List, the task
/// card): one word, one glyph and one colour each, so a state reads without colour too.
///
/// The Mac's `TaskSet.Status` says `blocked` both for a task waiting on an unfinished
/// prerequisite (normal dependency order) and for one marked blocked in the graph. The phone
/// splits them: `blocked` with an unfinished dependency is Waiting; `blocked` with none is
/// Blocked; an agent that said BLOCKED: (`WireReviewTask.blocker`) is Blocked whatever the graph
/// says; `deferred` is a Gate (held outside the swarm).
enum ReleasedTaskState: String, CaseIterable, Equatable, Sendable {
    case blocked, gate, running, ready, waiting, done, notReleased

    /// Most urgent first: the order rows sort in within a wave, and the Now view's groups.
    var urgency: Int {
        switch self {
        case .blocked: 0
        case .gate: 1
        case .running: 2
        case .ready: 3
        case .waiting: 4
        case .done: 5
        case .notReleased: 6
        }
    }

    var word: String {
        switch self {
        case .blocked: "Blocked"
        case .gate: "Gate"
        case .running: "Running"
        case .ready: "Ready"
        case .waiting: "Waiting"
        case .done: "Done"
        case .notReleased: "Not released"
        }
    }

    /// An SF Symbol, distinct in shape per state.
    var symbol: String {
        switch self {
        case .blocked: "exclamationmark.circle.fill"
        case .gate: "hourglass.circle.fill"
        case .running: "play.circle.fill"
        case .ready: "circle.fill"
        case .waiting: "circle.dashed"
        case .done: "checkmark.circle.fill"
        case .notReleased: "minus.circle"
        }
    }

    var tint: Color {
        switch self {
        case .blocked: .red
        case .gate: .orange
        case .running, .ready: .blue
        case .waiting, .notReleased: .secondary
        case .done: .green
        }
    }
}

/// A released plan's tasks by state: each task's `ReleasedTaskState`, the counts, and how many
/// unfinished tasks wait (directly or through others) on each task, so a gate can say "holds 61".
/// Built from the plan's tasks and its `contextTasks` (an existing task only an edge names, such
/// as an external gate, is often one of those). Pure, so a test can run it.
struct ReleasedTaskIndex: Equatable {
    struct Entry: Equatable, Identifiable {
        let id: String
        let title: String
        let shownID: String?
        /// The Mac's 0-based wave; nil when the Mac sent none.
        let wave: Int?
        let state: ReleasedTaskState
        let dependsOn: [String]
        let neededBy: [String]
        /// The plan's row; nil for a context task.
        let task: WireReviewTask?
    }

    let entries: [Entry]
    private let byID: [String: Int]
    private let holdsCache: [String: Int]

    init(_ review: WireReleaseReview) {
        var raw: [(id: String, title: String, shownID: String?, wave: Int?, status: String?, blocker: Bool,
                   dependsOn: [String], neededBy: [String], task: WireReviewTask?)] = []
        for t in review.tasks where !t.isDropped {
            raw.append((t.id, t.title, t.shownID, t.wave, t.status, t.blocker != nil,
                        t.dependsOnIDs ?? [], t.neededByIDs ?? [], t))
        }
        let known = Set(raw.map(\.id))
        for c in review.contextTasks ?? [] where !known.contains(c.id) {
            raw.append((c.id, c.title, c.shownID, c.wave, c.status, false, c.dependsOnIDs, c.neededByIDs, nil))
        }
        let status = Dictionary(raw.map { ($0.id, $0.status) }, uniquingKeysWith: { a, _ in a })
        let entries = raw.map { r in
            Entry(id: r.id, title: r.title, shownID: r.shownID, wave: r.wave,
                  state: Self.state(status: r.status, blocker: r.blocker,
                                    dependenciesOpen: r.dependsOn.contains { (status[$0] ?? "done") != "done" }),
                  dependsOn: r.dependsOn, neededBy: r.neededBy, task: r.task)
        }
        self.entries = entries
        var byID: [String: Int] = [:]
        for (i, e) in entries.enumerated() where byID[e.id] == nil { byID[e.id] = i }
        self.byID = byID
        // Unfinished tasks reachable through `neededBy`, per task.
        var holds: [String: Int] = [:]
        for e in entries {
            var seen = Set<String>()
            var stack = e.neededBy
            while let next = stack.popLast() {
                guard seen.insert(next).inserted, let i = byID[next] else { continue }
                stack += entries[i].neededBy
            }
            holds[e.id] = seen.filter { id in byID[id].map { entries[$0].state != .done } ?? false }.count
        }
        holdsCache = holds
    }

    /// The pure rule, on the wire's strings. `dependenciesOpen`: some dependency is not done.
    static func state(status: String?, blocker: Bool, dependenciesOpen: Bool) -> ReleasedTaskState {
        if blocker { return .blocked }
        switch status {
        case "done": return .done
        case "inProgress": return .running
        case "ready": return .ready
        case "deferred": return .gate
        case "blocked": return dependenciesOpen ? .waiting : .blocked
        case "notReleased": return .notReleased
        default: return dependenciesOpen ? .waiting : .ready
        }
    }

    func entry(_ id: String) -> Entry? { byID[id].map { entries[$0] } }
    func state(_ id: String) -> ReleasedTaskState? { entry(id)?.state }

    /// Unfinished tasks that wait on `id`, directly or through others.
    func holds(_ id: String) -> Int { holdsCache[id] ?? 0 }

    /// The plan's own tasks in `state` (context tasks only when `includeContext`), most urgent
    /// state first is the caller's to choose; here in wave order, then the Mac's order.
    func tasks(in state: ReleasedTaskState, includeContext: Bool = true) -> [Entry] {
        entries.enumerated()
            .filter { $0.element.state == state && (includeContext || $0.element.task != nil) }
            .sorted { ($0.element.wave ?? 0, $0.offset) < ($1.element.wave ?? 0, $1.offset) }
            .map(\.element)
    }

    /// The plan's own tasks only: what "3 of 66 done" counts.
    var planCount: Int { entries.filter { $0.task != nil }.count }
    func count(_ state: ReleasedTaskState) -> Int { entries.filter { $0.task != nil && $0.state == state }.count }
}
