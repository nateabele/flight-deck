import XCTest
import IntakeKit

/// What a Revise round's patch may touch (spec §7.5): the chosen tasks and the edges naming
/// them, never an op the reviewer locked, never a dropped op added back.
final class ReviseScopeTests: XCTestCase {
    let pre = Precondition(status: "open", assignee: nil)
    func bead(_ t: String, _ title: String = "Task") -> ChangeOp { .createBead(NewBead(tempId: t, title: title, description: "d")) }

    /// 0 a, 1 b, 2 edit fd-1, 3 a→b, 4 b→fd-1, 5 c, 6 c→fd-1
    var base: ChangeSet {
        ChangeSet(graphObservedAt: Date(timeIntervalSince1970: 0), ops: [
            bead("a"), bead("b"), .editBead(id: "fd-1", set: FieldSet(title: "Renamed"), pre: pre, delivery: nil),
            .addEdge(from: .new("a"), to: .new("b"), kind: .blocks),
            .addEdge(from: .new("b"), to: .existing("fd-1"), kind: .blocks),
            bead("c"),
            .addEdge(from: .new("c"), to: .existing("fd-1"), kind: .related),
        ])
    }
    let dropped = ChangeOp.addEdge(from: .new("c"), to: .new("a"), kind: .blocks)

    func scope(chosen: [String] = ["new:b"], locked: Set<Int> = []) -> ReviseScope {
        ReviseScope(revision: Revision(number: 1, note: "split b", chosen: chosen, locked: locked,
                                       droppedSignatures: [dropped]), base: base)
    }

    func testAllowsChosen() {
        // b itself, both edges naming b, new tasks and edges, and merging b away.
        let patch = ChangeSetPatch(remove: [3], replace: [.init(index: 1, op: bead("b", "Parse")), .init(index: 4, op:
            .addEdge(from: .new("b"), to: .existing("fd-1"), kind: .related))],
                                   add: [bead("b2", "Emit"), .addEdge(from: .new("b2"), to: .new("b"), kind: .blocks)],
                                   redirect: [.init(from: "new:b", to: "new:b2")])
        XCTAssertEqual(scope().problems(patch), [])
        XCTAssertEqual(scope(chosen: ["fd-1"]).problems(ChangeSetPatch(remove: [2, 4, 6])), [], "an existing task and its edges")
        XCTAssertEqual(scope().problems(ChangeSetPatch()), [])
    }

    func testRefusesUnchosen() {
        let problems = scope().problems(ChangeSetPatch(remove: [0], replace: [.init(index: 6, op: bead("x"))],
                                                       redirect: [.init(from: "new:a", to: "new:b")]))
        XCTAssertEqual(problems.count, 3, "\(problems)")
        XCTAssertTrue(problems[0].contains("index 0") && problems[0].contains("new:a"), problems[0])
        XCTAssertTrue(problems[1].contains("index 6"), problems[1])
        XCTAssertTrue(problems[2].contains("new:a"), problems[2])
        // A chosen op may not be rewritten into another task's op.
        let swapped = scope().problems(ChangeSetPatch(replace: [.init(index: 1, op: bead("a"))]))
        XCTAssertEqual(swapped.count, 1, "\(swapped)")
        XCTAssertTrue(swapped[0].contains("new:a"), swapped[0])
    }

    func testRefusesLocked() {
        let problems = scope(locked: [1, 4]).problems(ChangeSetPatch(remove: [4], replace: [.init(index: 1, op: bead("b", "x"))]))
        XCTAssertEqual(problems.count, 2, "\(problems)")
        XCTAssertTrue(problems.allSatisfy { $0.contains("reviewer") }, "\(problems)")
        XCTAssertTrue(problems[0].contains("index 4"), problems[0])
        XCTAssertTrue(problems[1].contains("index 1"), problems[1])
    }

    func testRefusesReaddingDropped() {
        let problems = scope().problems(ChangeSetPatch(add: [bead("b2"), dropped]))
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertTrue(problems[0].contains("dropped"), problems[0])
    }

    /// An index outside the change set is `ChangeSetPatch.apply`'s to report, once.
    func testLeavesOutOfRangeToThePatch() {
        XCTAssertEqual(scope().problems(ChangeSetPatch(remove: [99])), [])
    }

    /// The words go to the agent's correction turn and the human's failure line alike.
    func testProblemsNeverSayBead() {
        let problems = scope(locked: [1]).problems(ChangeSetPatch(remove: [0, 1], add: [dropped],
                                                                  redirect: [.init(from: "new:a", to: "new:b")]))
        XCTAssertFalse(problems.isEmpty)
        XCTAssertFalse(problems.contains { $0.lowercased().contains("bead") }, "\(problems)")
    }
}
