import XCTest
import IntakeKit

final class ChangeSetValidatorTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 0)
    let graph = GraphSnapshot(
        beads: ["b1": BeadSnapshot(id: "b1", title: "one", status: "open"),
                "b2": BeadSnapshot(id: "b2", title: "two", status: "in_progress", assignee: "BlueFalcon")],
        edges: [DepEdge(dependent: "b2", dependency: "b1")])
    func new(_ t: String) -> ChangeOp { .createBead(NewBead(tempId: t, title: t, description: t)) }

    func testExistingToNewEdgeIsHeld() throws {
        let cs = ChangeSet(graphObservedAt: t0, ops: [new("n1"),
            .addEdge(from: .existing("b1"), to: .new("n1"), kind: .blocks),
            .addEdge(from: .new("n1"), to: .existing("b1"), kind: .related)])
        let v = try ChangeSetValidator.validate(cs, against: graph).get()
        XCTAssertEqual(v.heldOpIndices, [1])
    }
    func testAnEstimateOutsideOneToTwoFortyIsRefused() {
        let open = Precondition(status: "open", assignee: nil)
        func errors(_ minutes: Int) -> [ValidationError] {
            let cs = ChangeSet(graphObservedAt: t0, ops: [
                .createBead(NewBead(tempId: "n1", title: "t", description: "d", estimateMinutes: minutes)),
                .followUp(tempId: "n2", of: "b1", title: "f", description: "d", pre: open, estimateMinutes: minutes),
                .editBead(id: "b1", set: FieldSet(estimateMinutes: minutes), pre: open, delivery: nil)])
            return ChangeSetValidator.validate(cs, against: graph).failureErrors
        }
        XCTAssertEqual(errors(0), [0, 1, 2].map { .estimateOutOfRange(op: $0, minutes: 0) })
        XCTAssertEqual(errors(241), [0, 1, 2].map { .estimateOutOfRange(op: $0, minutes: 241) })
        XCTAssertEqual(errors(1), [])
        XCTAssertEqual(errors(240), [])
        XCTAssertEqual(ChangeSetValidator.estimateRange, 1...240)
    }
    /// A plan made before the range (estimates up to 900): its unchanged ops keep their estimates
    /// against the change set an earlier round accepted, and an op a round writes is still held to
    /// the range. Polish 5 of a 63-task plan was otherwise asked to rewrite 56 tasks it never touched.
    func testAnAcceptedOpKeepsItsEstimateAndAWrittenOneIsStillChecked() {
        func task(_ t: String, _ minutes: Int, _ title: String = "t") -> ChangeOp {
            .createBead(NewBead(tempId: t, title: title, description: "d", estimateMinutes: minutes))
        }
        let base = ChangeSet(graphObservedAt: t0, ops: [task("n1", 900), task("n2", 480)])
        XCTAssertEqual(ChangeSetValidator.validate(base, against: graph).failureErrors.count, 2, "without `accepted`, every op is checked")
        let patched = ChangeSet(graphObservedAt: t0, ops: [task("n1", 900), task("n2", 480, "renamed"), task("n3", 300)])
        XCTAssertEqual(ChangeSetValidator.validate(patched, against: graph, accepted: base).failureErrors,
                       [.estimateOutOfRange(op: 1, minutes: 480), .estimateOutOfRange(op: 2, minutes: 300)],
                       "the untouched op passes; the rewritten and the new one are checked")
        XCTAssertEqual(ChangeSetValidator.validate(base, against: graph, accepted: base).failureErrors, [])
    }
    func testDanglingTempIdRejected() {
        let cs = ChangeSet(graphObservedAt: t0, ops: [.addEdge(from: .new("ghost"), to: .existing("b1"), kind: .blocks)])
        XCTAssertEqual(ChangeSetValidator.validate(cs, against: graph).failureErrors, [.undefinedTempId("ghost")])
    }
    func testUnknownBeadRejected() {
        let cs = ChangeSet(graphObservedAt: t0, ops: [.reopen(id: "nope", reason: "r", pre: .init(status: "closed", assignee: nil))])
        XCTAssertEqual(ChangeSetValidator.validate(cs, against: graph).failureErrors, [.unknownBead("nope")])
    }
    func testCycleThroughExistingEdgeRejected() {
        // b2 → b1 already exists; adding b1 → n1 → b2 closes a loop.
        let cs = ChangeSet(graphObservedAt: t0, ops: [new("n1"),
            .addEdge(from: .existing("b1"), to: .new("n1"), kind: .blocks),
            .addEdge(from: .new("n1"), to: .existing("b2"), kind: .blocks)])
        XCTAssertEqual(ChangeSetValidator.validate(cs, against: graph).failureErrors, [.cycle])
    }
    func testRelatedEdgesDoNotCountAsCycles() throws {
        let cs = ChangeSet(graphObservedAt: t0, ops: [
            .addEdge(from: .existing("b1"), to: .existing("b2"), kind: .related)])
        XCTAssertNoThrow(try ChangeSetValidator.validate(cs, against: graph).get())
    }
    func testInProgressEditNeedsDelivery() {
        let cs = ChangeSet(graphObservedAt: t0, ops: [
            .editBead(id: "b2", set: FieldSet(title: "x"), pre: .init(status: "in_progress", assignee: "BlueFalcon"), delivery: nil)])
        XCTAssertEqual(ChangeSetValidator.validate(cs, against: graph).failureErrors, [.missingDelivery("b2")])
    }
    func testDuplicateTempIdRejected() {
        let cs = ChangeSet(graphObservedAt: t0, ops: [new("n1"), new("n1")])
        XCTAssertEqual(ChangeSetValidator.validate(cs, against: graph).failureErrors, [.duplicateTempId("n1")])
    }
    func testInProgressInGraphRequiresDeliveryEvenIfPreClaimsOpen() {
        // Agent wrote pre: open for b2, but graph shows in_progress; needs delivery + must reject the mismatch
        let cs = ChangeSet(graphObservedAt: t0, ops: [
            .editBead(id: "b2", set: FieldSet(title: "x"), pre: .init(status: "open", assignee: nil), delivery: nil)])
        let errors = ChangeSetValidator.validate(cs, against: graph).failureErrors
        XCTAssert(errors.contains(where: { if case .missingDelivery("b2") = $0 { true } else { false } }))
        XCTAssert(errors.contains(where: { if case .preconditionMismatch("b2") = $0 { true } else { false } }))
    }
    // MARK: - Needs (final review F5): the round's own retry corrects these.

    private func need(_ t: String, source: NeedSource = .declared, evidence: String? = nil) -> ChangeOp {
        .createBead(NewBead(tempId: t, title: t, description: t, need: Need(kind: .credential, source: source, evidence: evidence)))
    }
    private var needGraph: GraphSnapshot {
        var g = graph
        g.beads["bn"] = BeadSnapshot(id: "bn", title: "key", status: "deferred", labels: ["need", "need:credential"])
        return g
    }

    func testATaskDependingOnANeedIsValid() throws {
        let cs = ChangeSet(graphObservedAt: t0, ops: [need("n1"), new("t1"),
            .addEdge(from: .new("t1"), to: .new("n1"), kind: .blocks),
            .addEdge(from: .existing("b1"), to: .existing("bn"), kind: .blocks)])
        XCTAssertEqual(ChangeSetValidator.validate(cs, against: needGraph).failureErrors, [])
    }

    func testABackwardsNeedEdgeIsRefused() {
        let cs = ChangeSet(graphObservedAt: t0, ops: [need("n1"), new("t1"),
            .addEdge(from: .new("n1"), to: .new("t1"), kind: .blocks),
            .addEdge(from: .existing("bn"), to: .existing("b1"), kind: .blocks)])
        let errors = ChangeSetValidator.validate(cs, against: needGraph).failureErrors
        XCTAssertEqual(errors, [.needEdgeBackwards(need: "new:n1", task: "new:t1"), .needEdgeBackwards(need: "bn", task: "b1")])
        XCTAssertTrue(errors[0].message.contains("`from: \"new:t1\"`, `to: \"new:n1\"`"), errors[0].message)
    }

    func testANeedDependingOnANeedIsRefused() {
        let cs = ChangeSet(graphObservedAt: t0, ops: [need("n1"), need("n2"),
            .addEdge(from: .new("n1"), to: .new("n2"), kind: .blocks)])
        XCTAssertEqual(ChangeSetValidator.validate(cs, against: graph).failureErrors, [.needDependsOnNeed(need: "new:n1", on: "new:n2")])
    }

    func testARelatedEdgeFromANeedIsFine() {
        let cs = ChangeSet(graphObservedAt: t0, ops: [need("n1"), new("t1"),
            .addEdge(from: .new("n1"), to: .new("t1"), kind: .related)])
        XCTAssertEqual(ChangeSetValidator.validate(cs, against: graph).failureErrors, [])
    }

    func testAnInferredOrBlockedNeedNeedsEvidence() {
        let cs = ChangeSet(graphObservedAt: t0, ops: [
            need("n1", source: .inferred), need("n2", source: .blocked, evidence: "  "),
            need("n3", source: .inferred, evidence: "uses S3"), need("n4")])
        let errors = ChangeSetValidator.validate(cs, against: graph).failureErrors
        XCTAssertEqual(errors, [.needWithoutEvidence("n1"), .needWithoutEvidence("n2")])
        XCTAssertTrue(errors[0].message.contains("evidence"))
        XCTAssertFalse(errors[0].userMessage.contains("tempId"))
    }

    func testMatchingPreconditionIsValid() throws {
        // Agent wrote pre: in_progress for b2, which matches the graph, and provided a delivery rating
        let cs = ChangeSet(graphObservedAt: t0, ops: [
            .editBead(id: "b2", set: FieldSet(title: "x"), pre: .init(status: "in_progress", assignee: "BlueFalcon"), delivery: Delivery(rating: .scopeChange, reason: "r"))])
        XCTAssertNoThrow(try ChangeSetValidator.validate(cs, against: graph).get())
    }
}

extension Result where Failure == ValidationErrors {
    var failureErrors: [ValidationError] { if case .failure(let e) = self { e.errors } else { [] } }
}
