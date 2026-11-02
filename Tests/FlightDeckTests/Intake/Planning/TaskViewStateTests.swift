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
        let layout = TaskGraphLayout.make(set)
        var state = TaskViewState(mode: .graph)
        state.move(.down, in: set, layout: layout)
        let first = state.focus
        XCTAssertTrue(first == "new:a" || first == "new:d")
        XCTAssertEqual(state.selection, [first!])
        state.focus = "new:a"
        state.move(.right, in: set, layout: layout)
        XCTAssertEqual(state.focus, "new:b")
        state.move(.right, in: set, layout: layout)
        XCTAssertEqual(state.focus, "new:c")
        state.move(.right, in: set, layout: layout)
        XCTAssertEqual(state.focus, "new:c", "no wave beyond")
        state.move(.left, in: set, layout: layout)
        state.move(.left, in: set, layout: layout)
        XCTAssertTrue(["new:a", "new:d"].contains(state.focus!))
        let top = state.focus == layoutTop(set, layout) ? state.focus! : layoutTop(set, layout)
        state.focus = top
        state.move(.down, in: set, layout: layout)
        XCTAssertNotEqual(state.focus, top)
        state.move(.up, in: set, layout: layout)
        XCTAssertEqual(state.focus, top)
        XCTAssertEqual(state.selection, [top])
    }

    private func layoutTop(_ set: TaskSet, _ layout: TaskGraphLayout) -> String {
        ["new:a", "new:d"].min { layout.positions[$0]!.midY < layout.positions[$1]!.midY }!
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
}
