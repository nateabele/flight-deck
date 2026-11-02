import IntakeKit
import XCTest
@testable import FlightDeck

final class TaskViewStateTests: XCTestCase {
    private let at = Date(timeIntervalSince1970: 1_790_000_000)
    private let graph = GraphSnapshot(beads: [
        "fd-4": BeadSnapshot(id: "fd-4", title: "Prefs v1", status: "closed"),
        "fd-12": BeadSnapshot(id: "fd-12", title: "Settings window", status: "in_progress"),
        "fd-20": BeadSnapshot(id: "fd-20", title: "Dark mode", status: "deferred"),
    ])

    private func task(_ t: String, _ title: String, labels: [String] = []) -> ChangeOp {
        .createBead(NewBead(tempId: t, title: title, priority: 2, description: "d", acceptance: "a", labels: labels))
    }

    private func taskSet(_ ops: [ChangeOp], graph: GraphSnapshot? = nil) -> TaskSet {
        TaskSet(changeSet: ChangeSet(graphObservedAt: at, ops: ops), graph: graph ?? self.graph)
    }

    /// a <- b <- c (c depends on b depends on a), d alone; a, b, c, d are wave 0, 1, 2, 0.
    private var chain: TaskSet {
        taskSet([task("a", "Store font", labels: ["prefs"]), task("b", "Apply font"), task("c", "Show font"), task("d", "Unrelated"),
             .addEdge(from: .new("b"), to: .new("a"), kind: .blocks),
             .addEdge(from: .new("c"), to: .new("b"), kind: .blocks)])
    }

    func testSearchMatchesTitleIdLabel() {
        var state = TaskViewState(mode: .graph)
        state.search = "FONT"
        XCTAssertEqual(state.matches(chain), ["new:a", "new:b", "new:c"])
        state.search = "new:d"
        XCTAssertEqual(state.matches(chain), ["new:d"])
        state.search = "PREFS"
        XCTAssertEqual(state.matches(chain), ["new:a"])
        XCTAssertEqual(state.dimmed(chain), ["new:b", "new:c", "new:d"])
    }

    func testFocusDimsOutsideChain() {
        var state = TaskViewState(mode: .graph)
        XCTAssertEqual(state.dimmed(chain), [])
        state.focus = "new:b"
        XCTAssertEqual(state.dimmed(chain), ["new:d"])
        state.search = "unrelated"
        XCTAssertEqual(state.dimmed(chain), ["new:a", "new:b", "new:c", "new:d"],
                       "search non-matches and the focus's outsiders both dim")
    }

    func testColumnsOmitEmptyDeferred() {
        let plain = TaskViewState.columns(chain)
        XCTAssertEqual(plain.map(\.0), [.ready, .blocked, .inProgress, .done])
        XCTAssertEqual(plain[0].1.map(\.id), ["new:a", "new:d"])
        XCTAssertEqual(plain[1].1.map(\.id), ["new:b", "new:c"])
        let mixed = taskSet([task("a", "A"), .editBead(id: "fd-20", set: FieldSet(title: "Dark"), pre: Precondition(status: "deferred", assignee: nil), delivery: nil),
                         .reopen(id: "fd-4", reason: "r", pre: Precondition(status: "closed", assignee: nil))])
        let columns = TaskViewState.columns(mixed)
        XCTAssertEqual(columns.map(\.0), [.ready, .blocked, .inProgress, .done, .deferred])
        XCTAssertEqual(columns.last?.1.map(\.id), ["fd-20"])
    }

    func testOutlineTreeAndCollapse() {
        let tree = taskSet([task("p", "Parent"), task("k1", "Kid one"), task("k2", "Kid two"), task("g", "Grandkid"), task("r", "Root"),
                        .addEdge(from: .new("k1"), to: .new("p"), kind: .parentChild),
                        .addEdge(from: .new("k2"), to: .new("p"), kind: .parentChild),
                        .addEdge(from: .new("g"), to: .new("k1"), kind: .parentChild)])
        let rows = TaskViewState.outline(tree, collapsed: [])
        XCTAssertEqual(rows.map(\.node.id), ["new:p", "new:k1", "new:g", "new:k2", "new:r"])
        XCTAssertEqual(rows.map(\.depth), [0, 1, 2, 1, 0])
        XCTAssertEqual(rows.map(\.hasChildren), [true, true, false, false, false])
        XCTAssertEqual(TaskViewState.outline(tree, collapsed: ["new:k1"]).map(\.node.id), ["new:p", "new:k1", "new:k2", "new:r"])
        XCTAssertEqual(TaskViewState.outline(tree, collapsed: ["new:p"]).map(\.node.id), ["new:p", "new:r"])
    }

    func testMoveGraphAcrossWaves() {
        let set = chain
        var layout = TaskGraphLayout.make(set)
        // d above a in wave 0, so the layout's y values say d is the top.
        layout.positions["new:a"] = CGRect(x: 0, y: 100, width: 180, height: 56)
        layout.positions["new:d"] = CGRect(x: 0, y: 0, width: 180, height: 56)
        layout.positions["new:b"] = CGRect(x: 300, y: 90, width: 180, height: 56)
        var state = TaskViewState(mode: .graph)
        state.move(.down, in: set, layout: layout)
        XCTAssertEqual(state.focus, "new:d", "no focus: the first node of wave 0 by y")
        XCTAssertEqual(state.selection, ["new:d"])
        state.move(.up, in: set, layout: layout)
        XCTAssertEqual(state.focus, "new:d", "up at the top of a wave stays")
        state.move(.down, in: set, layout: layout)
        XCTAssertEqual(state.focus, "new:a")
        state.move(.down, in: set, layout: layout)
        XCTAssertEqual(state.focus, "new:a", "down at the bottom stays")
        state.move(.right, in: set, layout: layout)
        XCTAssertEqual(state.focus, "new:b")
        state.move(.right, in: set, layout: layout)
        XCTAssertEqual(state.focus, "new:c")
        state.move(.right, in: set, layout: layout)
        XCTAssertEqual(state.focus, "new:c", "no wave beyond")
        state.move(.left, in: set, layout: layout)
        state.move(.left, in: set, layout: layout)
        XCTAssertEqual(state.focus, "new:a", "wave 0's node nearest in y to the wave 1 node it left from (b is at y 90, a at 100, d at 0)")
        XCTAssertEqual(state.selection, ["new:a"])
    }

    func testMoveBoardWithinAndAcrossColumns() {
        let set = chain   // Ready: a, d. Blocked: b, c.
        var state = TaskViewState(mode: .board)
        state.move(.right, in: set, layout: nil)
        XCTAssertEqual(state.focus, "new:a", "first card of the first column")
        state.move(.down, in: set, layout: nil)
        XCTAssertEqual(state.focus, "new:d")
        state.move(.down, in: set, layout: nil)
        XCTAssertEqual(state.focus, "new:d", "bottom of the column")
        state.move(.right, in: set, layout: nil)
        XCTAssertEqual(state.focus, "new:c", "same row in the next column")
        state.move(.left, in: set, layout: nil)
        XCTAssertEqual(state.focus, "new:d")
        XCTAssertEqual(state.selection, ["new:d"])
    }

    func testEscapeOrder() {
        var state = TaskViewState(mode: .board, selection: ["new:a"], focus: "new:a", search: "font")
        state.escape()
        XCTAssertEqual(state.search, "")
        XCTAssertEqual(state.focus, "new:a")
        state.escape()
        XCTAssertNil(state.focus)
        XCTAssertEqual(state.selection, [])
    }

    func testDefaultMode() {
        XCTAssertEqual(TaskViewState.defaultMode(for: .released), .board)
        XCTAssertEqual(TaskViewState.defaultMode(for: .partiallyReleased), .board)
        XCTAssertEqual(TaskViewState.defaultMode(for: .review), .graph)
        XCTAssertEqual(TaskViewState.defaultMode(for: .triaging), .graph)
        XCTAssertEqual(TaskViewMode.allCases.map(\.title), ["Graph", "Board", "Outline"])
    }

    private var tree: TaskSet {
        taskSet([task("p", "Parent"), task("k1", "Kid one"), task("k2", "Kid two"), task("g", "Grandkid"), task("r", "Root"),
                 .addEdge(from: .new("k1"), to: .new("p"), kind: .parentChild),
                 .addEdge(from: .new("k2"), to: .new("p"), kind: .parentChild),
                 .addEdge(from: .new("g"), to: .new("k1"), kind: .parentChild)])
    }

    func testMoveOutline() {
        let set = tree   // rows: p, k1, g, k2, r
        var state = TaskViewState(mode: .outline)
        state.move(.up, in: set, layout: nil)
        XCTAssertEqual(state.focus, "new:p", "no focus: the first row")
        state.move(.up, in: set, layout: nil)
        XCTAssertEqual(state.focus, "new:p", "up at the first row stays")
        state.move(.down, in: set, layout: nil)
        XCTAssertEqual(state.focus, "new:k1")
        state.move(.right, in: set, layout: nil)
        XCTAssertEqual(state.focus, "new:g", "right goes into the first child")
        state.move(.right, in: set, layout: nil)
        XCTAssertEqual(state.focus, "new:g", "right on a leaf stays")
        state.move(.left, in: set, layout: nil)
        XCTAssertEqual(state.focus, "new:k1", "left goes to the parent")
        state.move(.left, in: set, layout: nil)
        XCTAssertEqual(state.focus, "new:p")
        state.move(.left, in: set, layout: nil)
        XCTAssertEqual(state.focus, "new:p", "a root has no parent")
        state.focus = "new:k1"
        state.collapsed = ["new:k1"]
        state.move(.right, in: set, layout: nil)
        XCTAssertEqual(state.focus, "new:k1", "right on a collapsed row stays")
        state.move(.down, in: set, layout: nil)
        XCTAssertEqual(state.focus, "new:k2", "down skips the collapsed subtree")
        XCTAssertEqual(state.selection, ["new:k2"])
    }

    func testOutlineMultiParentAppearsOnce() {
        let multi = taskSet([task("p1", "Parent one"), task("p2", "Parent two"), task("k", "Kid"),
                             .addEdge(from: .new("k"), to: .new("p2"), kind: .parentChild),
                             .addEdge(from: .new("k"), to: .new("p1"), kind: .parentChild)])
        let rows = TaskViewState.outline(multi, collapsed: [])
        XCTAssertEqual(rows.map(\.node.id), ["new:p1", "new:k", "new:p2"], "under the first parent by wave then id only")
        XCTAssertEqual(rows.map(\.depth), [0, 1, 0])
    }

    func testOutlineKeepsNodesInAParentCycle() {
        let cyclic = taskSet([task("a", "A"), task("b", "B"), task("s", "Self"), task("r", "Root"),
                              .addEdge(from: .new("a"), to: .new("b"), kind: .parentChild),
                              .addEdge(from: .new("b"), to: .new("a"), kind: .parentChild),
                              .addEdge(from: .new("s"), to: .new("s"), kind: .parentChild)])
        let rows = TaskViewState.outline(cyclic, collapsed: [])
        XCTAssertEqual(Set(rows.map(\.node.id)), ["new:a", "new:b", "new:s", "new:r"], "no node is lost")
        XCTAssertEqual(rows.count, 4)
        XCTAssertEqual(rows.first { $0.node.id == "new:s" }?.hasChildren, false)
    }

    func testBoardExcludesDroppedAndRemovedUnlessShown() {
        var set = chain
        let d = set.nodes.firstIndex { $0.id == "new:d" }!, c = set.nodes.firstIndex { $0.id == "new:c" }!
        set.nodes[d].isDropped = true
        set.nodes[c].tone = .removed
        func ids(_ showDropped: Bool) -> [String] {
            TaskViewState.columns(set, showDropped: showDropped).flatMap { $0.1.map(\.id) }
        }
        XCTAssertEqual(ids(false), ["new:a", "new:b"])
        XCTAssertEqual(ids(true), ["new:a", "new:d", "new:b"], "dropped come back; removed never do")
        var state = TaskViewState(mode: .board)
        state.showDropped = true
        state.move(.down, in: set, layout: nil)
        state.move(.down, in: set, layout: nil)
        XCTAssertEqual(state.focus, "new:d", "movement follows what the board shows")
    }

    /// D5: Task Changes' Outline lists a removed task as its ghost, as the Graph draws it, and
    /// arrow keys reach it in both; a dropped one still waits on Show dropped.
    func testOutlineAndGraphMovementKeepRemovedTasks() {
        var set = chain
        let c = set.nodes.firstIndex { $0.id == "new:c" }!, d = set.nodes.firstIndex { $0.id == "new:d" }!
        set.nodes[c].tone = .removed
        set.nodes[d].isDropped = true
        XCTAssertEqual(Set(TaskViewState.outline(set, collapsed: []).map(\.node.id)), ["new:a", "new:b", "new:c"])
        var outline = TaskViewState(mode: .outline, focus: "new:b")
        outline.move(.down, in: set, layout: nil)
        XCTAssertEqual(outline.focus, "new:c")
        var graph = TaskViewState(mode: .graph, focus: "new:b")
        graph.move(.right, in: set, layout: nil)
        XCTAssertEqual(graph.focus, "new:c", "the removed ghost is a wave the graph draws")
    }

    /// D4: search finds a task by the id a person sees, its released one, as well as the raw id.
    func testSearchMatchesTheShownID() {
        var set = chain
        set.nodes[set.nodes.firstIndex { $0.id == "new:d" }!].releasedID = "fd-123"
        var state = TaskViewState(mode: .board)
        state.search = "FD-123"
        XCTAssertEqual(state.matches(set), ["new:d"])
        state.search = "new:a"
        XCTAssertEqual(state.matches(set), ["new:a"], "the raw id still matches")
    }

    func testNotReleasedLandsInBlocked() {
        let partial = TaskSet(changeSet: ChangeSet(graphObservedAt: at, ops: [task("a", "A"), task("b", "B")]), graph: graph,
                              applied: [0])
        XCTAssertEqual(partial.node("new:b")?.status, .notReleased)
        let columns = TaskViewState.columns(partial)
        XCTAssertEqual(columns.first { $0.0 == .blocked }?.1.map(\.id), ["new:b"])
        XCTAssertEqual(columns.first { $0.0 == .ready }?.1.map(\.id), ["new:a"])
    }
}
