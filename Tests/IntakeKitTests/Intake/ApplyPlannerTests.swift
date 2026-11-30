import XCTest
import IntakeKit

final class ApplyPlannerTests: XCTestCase {
    func testOrderIsCreatesEdgesEditsReopensThenHeldEdges() throws {
        let g = GraphSnapshot(beads: ["b1": BeadSnapshot(id: "b1", title: "t", status: "open"),
                                      "c1": BeadSnapshot(id: "c1", title: "c", status: "closed")])
        let pre = Precondition(status: "open", assignee: nil)
        let cs = ChangeSet(graphObservedAt: .init(timeIntervalSince1970: 0), ops: [
            .addEdge(from: .existing("b1"), to: .new("n1"), kind: .blocks),          // held
            .reopen(id: "c1", reason: "r", pre: .init(status: "closed", assignee: nil)),
            .editBead(id: "b1", set: FieldSet(title: "x"), pre: pre, delivery: nil),
            .addEdge(from: .new("n1"), to: .existing("b1"), kind: .related),
            .createBead(NewBead(tempId: "n1", title: "n", description: "d")),
            .followUp(tempId: "n2", of: "c1", title: "f", description: "fd", pre: .init(status: "closed", assignee: nil), estimateMinutes: nil),
        ])
        let v = try ChangeSetValidator.validate(cs, against: g).get()
        XCTAssertEqual(ApplyPlanner.plan(v, skipping: []), [
            .create(NewBead(tempId: "n1", title: "n", description: "d")),
            .create(NewBead(tempId: "n2", title: "f", description: "fd")),
            .depend(dependent: .new("n1"), dependency: .existing("b1"), kind: .related),
            .depend(dependent: .new("n2"), dependency: .existing("c1"), kind: .related),
            .recheck(id: "b1", pre: pre), .update(id: "b1", set: FieldSet(title: "x")),
            .recheck(id: "c1", pre: .init(status: "closed", assignee: nil)), .reopen(id: "c1", reason: "r"),
            .recheck(id: "b1", pre: pre), .depend(dependent: .existing("b1"), dependency: .new("n1"), kind: .blocks),
        ])
    }
    func testAFollowUpCarriesItsEstimateIntoTheCreateStep() throws {
        let g = GraphSnapshot(beads: ["c1": BeadSnapshot(id: "c1", title: "c", status: "closed")])
        let cs = ChangeSet(graphObservedAt: .init(timeIntervalSince1970: 0), ops: [
            .followUp(tempId: "n1", of: "c1", title: "f", description: "fd",
                      pre: .init(status: "closed", assignee: nil), estimateMinutes: 15)])
        let v = try ChangeSetValidator.validate(cs, against: g).get()
        XCTAssertEqual(ApplyPlanner.plan(v, skipping: []).first,
                       .create(NewBead(tempId: "n1", title: "f", description: "fd", estimateMinutes: 15)))
    }
    func testMetNeedClosesAfterEdges() throws {
        let g = GraphSnapshot(beads: ["b1": BeadSnapshot(id: "b1", title: "t", status: "open")])
        let met = NeedResolution(reason: "probe passed: FOO set", at: .init(timeIntervalSince1970: 0))
        let need = Need(kind: .credential, source: .declared, met: met)
        let cs = ChangeSet(graphObservedAt: .init(timeIntervalSince1970: 0), ops: [
            .createBead(NewBead(tempId: "t", title: "need", description: "d", need: need)),
            .addEdge(from: .existing("b1"), to: .new("t"), kind: .blocks),
        ])
        let v = try ChangeSetValidator.validate(cs, against: g).get()
        let steps = ApplyPlanner.plan(v, skipping: [])
        XCTAssertEqual(steps.last, .close(id: .new("t"), reason: "probe passed: FOO set"))
        let close = try XCTUnwrap(steps.firstIndex { if case .close = $0 { true } else { false } })
        let depend = try XCTUnwrap(steps.firstIndex { if case .depend = $0 { true } else { false } })
        XCTAssertLessThan(depend, close)
    }
    func testSkippedOpsAreOmitted() throws {
        let g = GraphSnapshot(beads: ["b1": BeadSnapshot(id: "b1", title: "t", status: "open")])
        let cs = ChangeSet(graphObservedAt: .init(timeIntervalSince1970: 0), ops: [
            .editBead(id: "b1", set: FieldSet(title: "x"), pre: .init(status: "open", assignee: nil), delivery: nil)])
        let v = try ChangeSetValidator.validate(cs, against: g).get()
        XCTAssertEqual(ApplyPlanner.plan(v, skipping: [0]), [])
    }
    func testSkippedCreateBeadAlsoSkipsItsDependentEdges() throws {
        let g = GraphSnapshot(beads: ["b1": BeadSnapshot(id: "b1", title: "t", status: "open")])
        let cs = ChangeSet(graphObservedAt: .init(timeIntervalSince1970: 0), ops: [
            .createBead(NewBead(tempId: "n1", title: "n", description: "d")),              // idx 0 (skipped)
            .addEdge(from: .existing("b1"), to: .new("n1"), kind: .blocks),               // idx 1 (should also skip)
            .addEdge(from: .new("n1"), to: .existing("b1"), kind: .related)])             // idx 2 (should also skip)
        let v = try ChangeSetValidator.validate(cs, against: g).get()
        XCTAssertEqual(ApplyPlanner.plan(v, skipping: [0]), [])
    }
    /// The reopen runs before the held edge and sets `c1` open, so a held-edge recheck
    /// carrying the reopen's `pre` (closed) would refuse FD's own write — every "reopen X, X
    /// blocked by new:n1" change set ended `.partiallyReleased`. Existence-only instead.
    func testHeldEdgeOnAReopenedBeadRechecksExistenceOnly() throws {
        let g = GraphSnapshot(beads: ["c1": BeadSnapshot(id: "c1", title: "c", status: "closed")])
        let closed = Precondition(status: "closed", assignee: nil)
        let cs = ChangeSet(graphObservedAt: .init(timeIntervalSince1970: 0), ops: [
            .createBead(NewBead(tempId: "n1", title: "n", description: "d")),
            .reopen(id: "c1", reason: "r", pre: closed),
            .addEdge(from: .existing("c1"), to: .new("n1"), kind: .blocks),     // held
        ])
        let v = try ChangeSetValidator.validate(cs, against: g).get()
        XCTAssertEqual(ApplyPlanner.plan(v, skipping: []), [
            .create(NewBead(tempId: "n1", title: "n", description: "d")),
            .recheck(id: "c1", pre: closed), .reopen(id: "c1", reason: "r"),
            .recheck(id: "c1", pre: nil), .depend(dependent: .existing("c1"), dependency: .new("n1"), kind: .blocks),
        ])
    }
    /// Edit + reopen on one bead: the edit's `pre` (closed) must not leak into the held
    /// edge's recheck just because it came first or last — the reopen's status change is what
    /// the bead looks like by then, whatever order the ops were listed in.
    func testHeldEdgeOnAnEditedAndReopenedBeadRechecksExistenceOnly() throws {
        let g = GraphSnapshot(beads: ["c1": BeadSnapshot(id: "c1", title: "c", status: "closed")])
        let closed = Precondition(status: "closed", assignee: nil)
        for reopenFirst in [true, false] {
            let edit = ChangeOp.editBead(id: "c1", set: FieldSet(title: "x"), pre: closed, delivery: nil)
            let reopen = ChangeOp.reopen(id: "c1", reason: "r", pre: closed)
            let cs = ChangeSet(graphObservedAt: .init(timeIntervalSince1970: 0), ops:
                (reopenFirst ? [reopen, edit] : [edit, reopen]) + [
                .createBead(NewBead(tempId: "n1", title: "n", description: "d")),
                .addEdge(from: .existing("c1"), to: .new("n1"), kind: .blocks)])
            let v = try ChangeSetValidator.validate(cs, against: g).get()
            XCTAssertEqual(ApplyPlanner.plan(v, skipping: []).suffix(2), [
                .recheck(id: "c1", pre: nil), .depend(dependent: .existing("c1"), dependency: .new("n1"), kind: .blocks),
            ], "reopenFirst=\(reopenFirst)")
        }
    }
}
