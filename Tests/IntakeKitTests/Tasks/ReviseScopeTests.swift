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
        XCTAssertEqual(scope().messages(patch), [])
        XCTAssertEqual(scope(chosen: ["fd-1"]).messages(ChangeSetPatch(remove: [2, 4, 6])), [], "an existing task and its edges")
        XCTAssertEqual(scope().messages(ChangeSetPatch()), [])
    }

    func testRefusesUnchosen() {
        let problems = scope().messages(ChangeSetPatch(remove: [0], replace: [.init(index: 6, op: bead("x"))],
                                                       redirect: [.init(from: "new:a", to: "new:b")]))
        XCTAssertEqual(problems.count, 3, "\(problems)")
        XCTAssertTrue(problems[0].contains("index 0") && problems[0].contains("new:a"), problems[0])
        XCTAssertTrue(problems[1].contains("index 6"), problems[1])
        XCTAssertTrue(problems[2].contains("new:a"), problems[2])
        // A chosen op may not be rewritten into another task's op.
        let swapped = scope().messages(ChangeSetPatch(replace: [.init(index: 1, op: bead("a"))]))
        XCTAssertEqual(swapped.count, 1, "\(swapped)")
        XCTAssertTrue(swapped[0].contains("new:a"), swapped[0])
    }

    func testRefusesLocked() {
        let problems = scope(locked: [1, 4]).messages(ChangeSetPatch(remove: [4], replace: [.init(index: 1, op: bead("b", "x"))]))
        XCTAssertEqual(problems.count, 2, "\(problems)")
        XCTAssertTrue(problems.allSatisfy { $0.contains("reviewer") }, "\(problems)")
        XCTAssertTrue(problems[0].contains("index 4"), problems[0])
        XCTAssertTrue(problems[1].contains("index 1"), problems[1])
    }

    func testRefusesReaddingDropped() {
        let problems = scope().messages(ChangeSetPatch(add: [bead("b2"), dropped]))
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertTrue(problems[0].contains("dropped"), problems[0])
    }

    /// A redirect rewrites every link naming `from`: merging away a task with a locked link
    /// would change the reviewer's edit, so it is refused, and the check after apply agrees.
    func testRefusesRedirectOverALockedLink() throws {
        let patch = ChangeSetPatch(add: [bead("b2")], redirect: [.init(from: "new:b", to: "new:b2")])
        let locked = scope(locked: [4])
        let problems = locked.messages(patch)
        XCTAssertEqual(problems.count, 1, "\(problems)")
        XCTAssertTrue(problems[0].contains("new:b") && problems[0].contains("locked"), problems[0])
        let result = try patch.apply(to: base).get()
        XCTAssertEqual(locked.lockedChanges(in: result).count, 1, "the locked b→fd-1 link became b2→fd-1")
        XCTAssertTrue(locked.lockedChanges(in: result)[0].message.contains("index 4"))
        XCTAssertTrue(locked.lockedChanges(in: base).isEmpty, "an untouched locked op survives")
        XCTAssertEqual(scope().messages(patch), [], "without the lock, merging b away is allowed")
    }

    /// An added edit, reopen or follow-up changes an existing task: only a chosen one.
    func testRefusesAddedChangeToAnUnchosenTask() {
        let ops: [ChangeOp] = [.editBead(id: "fd-2", set: FieldSet(title: "x"), pre: pre, delivery: nil),
                               .reopen(id: "fd-2", reason: "r", pre: pre),
                               .followUp(tempId: "f", of: "fd-2", title: "t", description: "d", pre: pre, estimateMinutes: nil)]
        let problems = scope().messages(ChangeSetPatch(add: ops))
        XCTAssertEqual(problems.count, 3, "\(problems)")
        XCTAssertTrue(problems.allSatisfy { $0.contains("fd-2") && $0.contains("did not send back") }, "\(problems)")
        XCTAssertEqual(scope(chosen: ["fd-2"]).messages(ChangeSetPatch(add: ops)), [])
    }

    /// Nor a chosen one whose own op the reviewer edited (it is locked).
    func testRefusesAddedChangeToALockedTask() {
        let problems = scope(chosen: ["fd-1"], locked: [2]).messages(ChangeSetPatch(add: [
            .editBead(id: "fd-1", set: FieldSet(title: "again"), pre: pre, delivery: nil),
            .followUp(tempId: "f", of: "fd-1", title: "t", description: "d", pre: pre, estimateMinutes: nil),
        ]))
        XCTAssertEqual(problems.count, 2, "\(problems)")
        XCTAssertTrue(problems.allSatisfy { $0.contains("fd-1") && $0.contains("locked") }, "\(problems)")
        XCTAssertEqual(scope(chosen: ["fd-1"]).messages(ChangeSetPatch(add: [
            .reopen(id: "fd-1", reason: "r", pre: pre)])), [], "chosen and unlocked")
    }

    /// An index outside the change set is `ChangeSetPatch.apply`'s to report, once.
    func testLeavesOutOfRangeToThePatch() {
        XCTAssertEqual(scope().messages(ChangeSetPatch(remove: [99])), [])
    }

    /// The words go to the agent's correction turn and the human's failure line alike.
    func testProblemsNeverSayBead() {
        let problems = scope(locked: [1]).messages(ChangeSetPatch(remove: [0, 1], add: [dropped],
                                                                  redirect: [.init(from: "new:a", to: "new:b")]))
        XCTAssertFalse(problems.isEmpty)
        XCTAssertFalse(problems.contains { $0.lowercased().contains("bead") }, "\(problems)")
    }

    /// What the review bar shows: task titles and "you", never an index, a `new:` id or "the reviewer".
    func testUserMessagesNameTasksByTitleAndSpeakToTheUser() {
        let titled = ChangeSet(graphObservedAt: Date(timeIntervalSince1970: 0), ops: [
            bead("a", "First"), bead("b", "Second"),
            .addEdge(from: .new("a"), to: .new("b"), kind: .blocks),
        ])
        let s = ReviseScope(revision: Revision(number: 1, note: "n", chosen: ["new:b"], locked: [1], droppedSignatures: [dropped]),
                            base: titled)
        let all = s.problems(ChangeSetPatch(remove: [0, 1], add: [dropped], redirect: [.init(from: "new:a", to: "new:b")]))
        XCTAssertEqual(all.map(\.userMessage), [
            "the planner tried to change \u{201C}First\u{201D}, which you did not send back",
            "the planner tried to change \u{201C}Second\u{201D}, which you edited",
            "the planner tried to add back the link between \u{201C}c\u{201D} and \u{201C}First\u{201D}, which you dropped",
            "the planner tried to merge away \u{201C}First\u{201D}, which you did not send back",
        ])
        let changed = s.lockedChanges(in: ChangeSet(graphObservedAt: titled.graphObservedAt, ops: [titled.ops[0]]))
        XCTAssertEqual(changed.map(\.userMessage), ["the planner changed \u{201C}Second\u{201D}, which you edited"])
        for text in (all + changed).map(\.userMessage) {
            XCTAssertFalse(text.contains("new:") || text.contains("index") || text.contains("reviewer"), text)
        }
    }
}

private extension ReviseScope {
    /// The agent-facing text of each problem.
    func messages(_ patch: ChangeSetPatch) -> [String] { problems(patch).map(\.message) }
}
