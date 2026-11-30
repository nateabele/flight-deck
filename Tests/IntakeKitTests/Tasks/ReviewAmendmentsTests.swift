import Foundation
import XCTest
@testable import IntakeKit

final class ReviewAmendmentsTests: XCTestCase {
    private let at = Date(timeIntervalSince1970: 1_790_000_000)
    private let open = Precondition(status: "open", assignee: nil)
    private let graph = GraphSnapshot(
        beads: [
            "fd-1": BeadSnapshot(id: "fd-1", title: "One", status: "open"),
            "fd-2": BeadSnapshot(id: "fd-2", title: "Two", status: "open"),
        ],
        edges: [DepEdge(dependent: "fd-1", dependency: "fd-2")])

    private func task(_ t: String, title: String = "T", priority: Int = 2) -> ChangeOp {
        .createBead(NewBead(tempId: t, title: title, priority: priority, description: "d", acceptance: "a", labels: ["x"]))
    }

    /// 0 store, 1 apply, 2 menu, 3 apply->store, 4 menu->apply, 5 store->fd-2, 6 followUp of fd-1,
    /// 7 edit fd-1, 8 reopen fd-2.
    private var base: ChangeSet {
        ChangeSet(graphObservedAt: at, ops: [
            task("store"), task("apply"), task("menu"),
            .addEdge(from: .new("apply"), to: .new("store"), kind: .blocks),
            .addEdge(from: .new("menu"), to: .new("apply"), kind: .blocks),
            .addEdge(from: .new("store"), to: .existing("fd-2"), kind: .blocks),
            .followUp(tempId: "fu", of: "fd-1", title: "Later", description: "d", pre: open, estimateMinutes: nil),
            .editBead(id: "fd-1", set: FieldSet(title: "Uno"), pre: open, delivery: nil),
            .reopen(id: "fd-2", reason: "r", pre: open),
        ])
    }

    func testDropTaskCascadesEdgesAndFollowUps() {
        var r = ReviewAmendments(base: base, patch: nil)
        XCTAssertEqual(r.cascade(dropping: 0), [0, 3, 5])
        XCTAssertEqual(r.drop(0), ReviewDrop(removedBase: [0, 3, 5]))
        XCTAssertEqual(r.patch.remove, [0, 3, 5])
        XCTAssertEqual(r.amended.ops.count, 6)
        XCTAssertEqual(r.dropped.ops.keys.sorted(), [0, 3, 5])
        XCTAssertEqual(r.cascade(dropping: 7), [7])
        XCTAssertEqual(r.cascade(dropping: 4), [4])
    }

    func testAReviewerCanEditAnEstimate() throws {
        var r = ReviewAmendments(base: base, patch: nil)
        try r.set(.estimate, to: "45", at: 0)
        guard case .createBead(let b) = r.amended.ops[0] else { return XCTFail("not a create") }
        XCTAssertEqual(b.estimateMinutes, 45)
        XCTAssertEqual(r.editedFields[0], [.estimate])
        try r.set(.estimate, to: "20", at: 6)
        guard case .followUp(_, _, _, _, _, let followUp) = r.amended.ops[6] else { return XCTFail("not a follow-up") }
        XCTAssertEqual(followUp, 20)
        try r.set(.estimate, to: "15", at: 7)
        guard case .editBead(_, let set, _, _) = r.amended.ops[7] else { return XCTFail("not an edit") }
        XCTAssertEqual(set.estimateMinutes, 15)
        try r.set(.estimate, to: "", at: 0)
        guard case .createBead(let cleared) = r.amended.ops[0] else { return XCTFail("not a create") }
        XCTAssertNil(cleared.estimateMinutes)
        r.revert(.estimate, at: 6)
        XCTAssertNil(r.editedFields[6])
    }

    func testAnEstimateEditOutsideTheRangeIsRefused() {
        var r = ReviewAmendments(base: base, patch: nil)
        for bad in ["0", "241", "abc"] {
            XCTAssertThrowsError(try r.set(.estimate, to: bad, at: 0), bad)
        }
        XCTAssertThrowsError(try r.set(.estimate, to: "0", at: 0)) {
            XCTAssertEqual($0 as? ReviewEditError, .invalid(.estimateOutOfRange(op: 0, minutes: 0)))
        }
        XCTAssertEqual(r.patch, ChangeSetPatch(), "a refused edit leaves the patch alone")
    }

    /// Words, not "can't be edited here": the field is editable, the text is not minutes.
    func testANonNumericEstimateAsksForWholeMinutes() {
        var r = ReviewAmendments(base: base, patch: nil)
        for bad in ["abc", "2.5", "20m"] {
            XCTAssertThrowsError(try r.set(.estimate, to: bad, at: 0), bad) {
                XCTAssertEqual($0 as? ReviewEditError, .estimateNotWholeMinutes)
                XCTAssertEqual(($0 as? ReviewEditError)?.message, "Enter the estimate in whole minutes.")
            }
        }
        XCTAssertThrowsError(try r.set(.priority, to: "high", at: 0)) {
            XCTAssertEqual($0 as? ReviewEditError, .notEditable, "priority keeps its own refusal")
        }
    }

    func testDropTaskCascadesToItsFollowUps() {
        let cs = ChangeSet(graphObservedAt: at, ops: [
            task("a"), .followUp(tempId: "fu", of: "new:a", title: "L", description: "d", pre: open, estimateMinutes: nil),
            .addEdge(from: .new("fu"), to: .new("a"), kind: .related),
        ])
        XCTAssertEqual(ReviewAmendments(base: cs, patch: nil).cascade(dropping: 0), [0, 1, 2])
    }

    func testRestoreUndoesCascade() {
        var r = ReviewAmendments(base: base, patch: nil)
        r.drop(0)
        r.restore(0)
        XCTAssertEqual(r.patch.remove, [])
        XCTAssertEqual(r.amended, base)
    }

    func testRestoreKeepsEdgeOfAnotherDroppedTaskDropped() {
        var r = ReviewAmendments(base: base, patch: nil)
        r.drop(1)
        r.drop(0)
        r.restore(0)
        XCTAssertEqual(r.patch.remove, [1, 3, 4])
        _ = r.amended
    }

    func testRestoreLeavesAnEdgeRemovedSeparatelyRemoved() {
        var r = ReviewAmendments(base: base, patch: nil)
        r.removeEdge(at: 3)
        let d = r.drop(0)
        XCTAssertEqual(d.removedBase, [0, 5])
        r.restore(0)
        XCTAssertEqual(r.patch.remove, [3])
        XCTAssertEqual(r.drops, [:])
    }

    func testEdgeOfTwoDroppedTasksComesBackInEitherRestoreOrder() throws {
        // apply (1) and store (0) are joined by edge 3; the added edge joins store and menu.
        for order in [[1, 0], [0, 1]] {
            var r = ReviewAmendments(base: base, patch: nil)
            try r.addEdge(from: .new("menu"), to: .new("store"), kind: .related, graph: graph)
            let before = r.amended
            r.drop(1)
            r.drop(0)
            for i in order { r.restore(i) }
            XCTAssertTrue(r.amended.ops.contains(base.ops[3]), "order \(order)")
            XCTAssertEqual(Set(r.amended.ops.map { "\($0)" }), Set(before.ops.map { "\($0)" }), "order \(order)")
            XCTAssertEqual(r.patch.remove, [], "order \(order)")
            XCTAssertEqual(r.drops, [:], "order \(order)")
        }
    }

    func testAddedEdgeOfTwoDroppedTasksComesBackInEitherRestoreOrder() throws {
        for order in [[2, 0], [0, 2]] {
            var r = ReviewAmendments(base: base, patch: nil)
            try r.addEdge(from: .new("menu"), to: .new("store"), kind: .related, graph: graph)
            r.drop(2)
            r.drop(0)
            for i in order { r.restore(i) }
            XCTAssertEqual(r.patch.add.count, 1, "order \(order)")
            XCTAssertEqual(r.patch.remove, [], "order \(order)")
        }
    }

    func testDropThenRestoreKeepsEditsAndAddedEdges() throws {
        var r = ReviewAmendments(base: base, patch: nil)
        try r.set(.title, to: "Better", at: 2)
        try r.addEdge(from: .new("menu"), to: .existing("fd-1"), kind: .blocks, graph: graph)
        let before = r.amended
        let d = r.drop(2)
        XCTAssertEqual(d.removedAdded.count, 1)
        XCTAssertEqual(d.stashedReplacements.count, 1)
        XCTAssertEqual(r.patch.add, [])
        r.restore(2)
        XCTAssertEqual(r.amended, before)
        XCTAssertEqual(r.editedFields[2], [.title])
    }

    func testAddEdgeUnremovesARemovedBaseEdge() throws {
        var r = ReviewAmendments(base: base, patch: nil)
        r.removeEdge(at: 3)
        try r.addEdge(from: .new("apply"), to: .new("store"), kind: .blocks, graph: graph)
        XCTAssertEqual(r.patch, ChangeSetPatch())
    }

    func testAddEdgeIgnoresErrorsThePlanAlreadyHad() throws {
        var bad = base
        bad.ops.append(.editBead(id: "gone", set: FieldSet(title: "x"), pre: open, delivery: nil))
        var r = ReviewAmendments(base: bad, patch: nil)
        try r.addEdge(from: .new("menu"), to: .existing("fd-1"), kind: .blocks, graph: graph)
        XCTAssertEqual(r.patch.add.count, 1)
    }

    func testStableIndexSurvivesEarlierDrop() throws {
        var r = ReviewAmendments(base: base, patch: nil)
        r.drop(2)
        try r.addEdge(from: .new("apply"), to: .existing("fd-1"), kind: .blocks, graph: graph)
        XCTAssertEqual(r.stableIndices, [0, 1, 3, 5, 6, 7, 8, 9])
        XCTAssertEqual(r.stableIndices.count, r.amended.ops.count)
        XCTAssertEqual(r.dropped.ops.keys.sorted(), [2, 4])
    }

    func testAddEdgeRefusesCycleThroughExistingGraph() {
        var r = ReviewAmendments(base: ChangeSet(graphObservedAt: at, ops: [task("a")]), patch: nil)
        XCTAssertThrowsError(try r.addEdge(from: .existing("fd-2"), to: .existing("fd-1"), kind: .blocks, graph: graph)) {
            XCTAssertEqual($0 as? ReviewEditError, .invalid(.cycle))
        }
        XCTAssertEqual(r.patch, ChangeSetPatch())
    }

    func testAddEdgeRefusesDuplicate() {
        var r = ReviewAmendments(base: base, patch: nil)
        XCTAssertThrowsError(try r.addEdge(from: .new("apply"), to: .new("store"), kind: .blocks, graph: graph)) {
            XCTAssertEqual($0 as? ReviewEditError, .duplicateEdge)
        }
    }

    func testRemoveEdgeBaseAndAdded() throws {
        var r = ReviewAmendments(base: base, patch: nil)
        try r.addEdge(from: .new("menu"), to: .new("store"), kind: .related, graph: graph)
        r.removeEdge(at: 9)
        XCTAssertEqual(r.patch.add, [])
        r.removeEdge(at: 3)
        XCTAssertEqual(r.patch.remove, [3])
    }

    func testSetFieldOnCreateTask() throws {
        var r = ReviewAmendments(base: base, patch: nil)
        try r.set(.title, to: "Better", at: 0)
        try r.set(.priority, to: "1", at: 0)
        try r.set(.labels, to: "a, b ,", at: 0)
        guard case .createBead(let b) = r.amended.ops[0] else { return XCTFail() }
        XCTAssertEqual([b.title, "\(b.priority)"], ["Better", "1"])
        XCTAssertEqual(b.labels, ["a", "b"])
        XCTAssertEqual(r.editedFields[0], [.title, .priority, .labels])
        XCTAssertThrowsError(try r.set(.priority, to: "high", at: 0)) { XCTAssertEqual($0 as? ReviewEditError, .notEditable) }
        try r.set(.title, to: "T", at: 0)
        XCTAssertEqual(r.editedFields[0], [.priority, .labels])
    }

    func testSetFieldOnExistingOnlyIsNotEditable() {
        var r = ReviewAmendments(base: base, patch: nil)
        XCTAssertThrowsError(try r.set(.title, to: "x", at: 8)) { XCTAssertEqual($0 as? ReviewEditError, .notEditable) }
        XCTAssertThrowsError(try r.set(.acceptance, to: "x", at: 6)) { XCTAssertEqual($0 as? ReviewEditError, .notEditable) }
        XCTAssertThrowsError(try r.set(.labels, to: "x", at: 7)) { XCTAssertEqual($0 as? ReviewEditError, .notEditable) }
        XCTAssertThrowsError(try r.set(.title, to: "x", at: 3)) { XCTAssertEqual($0 as? ReviewEditError, .notEditable) }
        XCTAssertThrowsError(try r.set(.title, to: "x", at: 99)) { XCTAssertEqual($0 as? ReviewEditError, .notEditable) }
    }

    func testSetFieldOnEditAndFollowUp() throws {
        var r = ReviewAmendments(base: base, patch: nil)
        try r.set(.priority, to: "0", at: 7)
        try r.set(.description, to: "new", at: 6)
        XCTAssertEqual(r.editedFields, [7: [.priority], 6: [.description]])
    }

    func testRevertRemovesReplacement() throws {
        var r = ReviewAmendments(base: base, patch: nil)
        try r.set(.title, to: "Better", at: 0)
        try r.set(.description, to: "Other", at: 0)
        r.revert(.title, at: 0)
        XCTAssertEqual(r.editedFields[0], [.description])
        r.revert(.description, at: 0)
        XCTAssertEqual(r.patch.replace, [])
        XCTAssertEqual(r.amended, base)
    }

    func testLockedIndices() throws {
        var r = ReviewAmendments(base: base, patch: nil)
        try r.set(.title, to: "Better", at: 1)
        r.drop(2)
        XCTAssertEqual(r.lockedIndices, [1, 2, 4])
    }

    func testDropClearsAReplacementOnTheDroppedOp() throws {
        var r = ReviewAmendments(base: base, patch: nil)
        try r.set(.title, to: "Better", at: 2)
        r.drop(2)
        XCTAssertEqual(r.patch.replace, [])
        _ = r.amended
    }

    func testStaleSavedPatchIsTrimmedNotTrapped() {
        let r = ReviewAmendments(base: base, patch: ChangeSetPatch(remove: [99, 1, 1]))
        XCTAssertEqual(r.patch.remove, [1])
    }

    func testIntakeRoundTripsReviewPatch() throws {
        var i = Intake(projectPath: "/p", intent: "x")
        i.changeSet = base
        var r = ReviewAmendments(base: base, patch: nil)
        r.drop(0)
        try r.set(.title, to: "Better", at: 1)
        i.reviewPatch = r.patch
        i.reviewDrops = r.drops
        let data = try IntakeJSON.encoder.encode(i)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("droppedOps"))
        let back = try IntakeJSON.decoder.decode(Intake.self, from: data)
        XCTAssertEqual(back, i)
        XCTAssertEqual(back.droppedOps, [0, 3, 5])
        XCTAssertEqual(back.reviewDrops[0]?.removedBase, [0, 3, 5])
    }

    func testDroppedOpsViewRewritesAndClearsPatch() {
        var i = Intake(projectPath: "/p", intent: "x")
        i.droppedOps = [2, 1]
        XCTAssertEqual(i.reviewPatch, ChangeSetPatch(remove: [1, 2]))
        i.reviewPatch?.add = [task("z")]
        i.droppedOps = []
        XCTAssertEqual(i.reviewPatch?.add.count, 1)
        i.reviewPatch?.add = []
        i.droppedOps = []
        XCTAssertNil(i.reviewPatch)
    }

    func testLegacyDroppedOpsDecodeToPatch() throws {
        var i = Intake(projectPath: "/p", intent: "x")
        i.droppedOps = [4, 2]
        var json = try JSONSerialization.jsonObject(with: IntakeJSON.encoder.encode(i)) as! [String: Any]
        json["reviewPatch"] = nil
        json["droppedOps"] = [4, 2]
        let back = try IntakeJSON.decoder.decode(Intake.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(back.reviewPatch, ChangeSetPatch(remove: [2, 4]))
        XCTAssertEqual(back.droppedOps, [2, 4])
    }

    func testLegacyDroppedOpsMigrateWithTheirCascade() throws {
        var i = Intake(projectPath: "/p", intent: "x")
        i.changeSet = base
        var json = try JSONSerialization.jsonObject(with: IntakeJSON.encoder.encode(i)) as! [String: Any]
        json["droppedOps"] = [2]
        let back = try IntakeJSON.decoder.decode(Intake.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(back.reviewPatch?.remove, [2, 4])
        XCTAssertEqual(back.reviewDrops[2], ReviewDrop(removedBase: [2, 4]))
        var r = ReviewAmendments(base: base, patch: back.reviewPatch, drops: back.reviewDrops)
        r.restore(2)
        XCTAssertEqual(r.amended, base)
    }

    func testRestoreHandsBackATaskWithoutARecordWithTheTaskItself() {
        // Task apply (1) dropped without a record, as a legacy drop left it; edge 3 names it.
        var r = ReviewAmendments(base: base, patch: ChangeSetPatch(remove: [1]))
        r.drop(0)
        r.restore(0)
        XCTAssertEqual(r.drops[1]?.removedBase.contains(1), true)
        r.restore(1)
        XCTAssertFalse(r.patch.remove.contains(1))
        XCTAssertEqual(r.amended, base)
    }

    func testBlankTitleIsRefusedForANewTaskAndAFollowUp() {
        var r = ReviewAmendments(base: base, patch: nil)
        XCTAssertThrowsError(try r.set(.title, to: "  \n", at: 0)) { XCTAssertEqual($0 as? ReviewEditError, .emptyTitle) }
        XCTAssertThrowsError(try r.set(.title, to: nil, at: 6)) { XCTAssertEqual($0 as? ReviewEditError, .emptyTitle) }
        XCTAssertEqual(r.patch, ChangeSetPatch())
        XCTAssertNoThrow(try r.set(.title, to: "Real", at: 0))
    }

    func testAPersistedRedirectIsIgnored() {
        let patch = ChangeSetPatch(redirect: [.init(from: "new:store", to: "new:apply")])
        let r = ReviewAmendments(base: base, patch: patch)
        XCTAssertEqual(r.amended.ops.count, r.stableIndices.count)
        XCTAssertEqual(r.amended, base)
    }

    // MARK: - Needs

    /// 0 need n1, 1 need n2, 2 task t1, 3 task t2, 4 t1 needs n1, 5 t2 needs n1.
    private var needBase: ChangeSet {
        func need(_ t: String) -> ChangeOp {
            .createBead(NewBead(tempId: t, title: t, description: "d", need: Need(kind: .approval, source: .declared)))
        }
        return ChangeSet(graphObservedAt: at, ops: [
            need("n1"), need("n2"), task("t1"), task("t2"),
            .addEdge(from: .new("t1"), to: .new("n1"), kind: .blocks),
            .addEdge(from: .new("t2"), to: .new("n1"), kind: .blocks),
        ])
    }

    func testSetNeedMetRecordsTheResolutionOnTheNeed() throws {
        var r = ReviewAmendments(base: needBase, patch: nil)
        let resolution = NeedResolution(reason: "met", at: at)
        try r.setNeedMet(at: 0, resolution: resolution)
        guard case .createBead(let b) = r.amended.ops[0] else { return XCTFail("not a create") }
        XCTAssertEqual(b.need?.met, resolution)
        XCTAssertThrowsError(try r.setNeedMet(at: 2, resolution: resolution)) { XCTAssertEqual($0 as? ReviewEditError, .notEditable) }
    }

    func testMergeRepointsDependentsAndNeverWritesARedirect() {
        var r = ReviewAmendments(base: needBase, patch: nil)
        r.merge(need: 0, into: .new("n2"), dependents: [.new("t1"), .new("t2")])
        XCTAssertEqual(r.patch.redirect, [])
        XCTAssertEqual(r.patch.remove, [0, 4, 5])
        XCTAssertEqual(r.patch.add, [.addEdge(from: .new("t1"), to: .new("n2"), kind: .blocks),
                                     .addEdge(from: .new("t2"), to: .new("n2"), kind: .blocks)])
        XCTAssertEqual(r.amended.ops.count, 5)
        XCTAssertEqual(r.stableIndices, [1, 2, 3, 6, 7])
    }
}
