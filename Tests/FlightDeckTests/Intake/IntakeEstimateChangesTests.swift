import XCTest
import IntakeKit
@testable import FlightDeck

/// What a release records in the estimate history.
@MainActor
final class IntakeEstimateChangesTests: XCTestCase {
    private let when = Date(timeIntervalSince1970: 1_800_000_000)
    private let intake = UUID()

    private func changes(steps: [ApplyStep], applied: Int? = nil, idMap: [String: String] = [:], ops: [ChangeOp] = [],
                          edited: [Int: Set<TaskSet.Field>] = [:], live: GraphSnapshot = GraphSnapshot()) -> [EstimateChange] {
        IntakeService.estimateChanges(steps: steps, applied: applied ?? steps.count, idMap: idMap, ops: ops,
                                      stable: Array(ops.indices), reviewEdited: edited, live: live, intake: intake, at: when)
    }

    func testACreatedTaskRecordsThePlansEstimate() {
        let bead = NewBead(tempId: "n1", title: "T", description: "d", estimateMinutes: 25)
        let out = changes(steps: [.create(bead)], idMap: ["n1": "b9"], ops: [.createBead(bead)])
        XCTAssertEqual(out, [EstimateChange(task: "b9", from: nil, to: 25, source: "plan", at: when)])
    }

    func testAReviewEditedEstimateIsSourcedFromReview() {
        let bead = NewBead(tempId: "n1", title: "T", description: "d", estimateMinutes: 25)
        let out = changes(steps: [.create(bead)], idMap: ["n1": "b9"], ops: [.createBead(bead)], edited: [0: [.estimate]])
        XCTAssertEqual(out.map(\.source), ["review"])
    }

    func testAFollowUpRecordsItsEstimate() {
        let followUp = ChangeOp.followUp(tempId: "f1", of: "b1", title: "T", description: "d",
                                         pre: Precondition(status: "open", assignee: nil), estimateMinutes: 15)
        let bead = NewBead(tempId: "f1", title: "T", description: "d", estimateMinutes: 15)
        XCTAssertEqual(changes(steps: [.create(bead)], idMap: ["f1": "b8"], ops: [followUp]),
                       [EstimateChange(task: "b8", from: nil, to: 15, source: "plan", at: when)])
        XCTAssertEqual(changes(steps: [.create(bead)], idMap: ["f1": "b8"], ops: [followUp], edited: [0: [.estimate]]).map(\.source),
                       ["review"])
    }

    func testATaskWithoutAnEstimateRecordsNothing() {
        let bead = NewBead(tempId: "n1", title: "T", description: "d")
        XCTAssertEqual(changes(steps: [.create(bead)], idMap: ["n1": "b9"], ops: [.createBead(bead)]), [])
    }

    func testALandedUpdateRecordsTheOldEstimateAndTheIntake() {
        let live = GraphSnapshot(beads: ["b1": BeadSnapshot(id: "b1", title: "t", status: "open", estimatedMinutes: 30)])
        let out = changes(steps: [.update(id: "b1", set: FieldSet(estimateMinutes: 45))], live: live)
        XCTAssertEqual(out, [EstimateChange(task: "b1", from: 30, to: 45, source: "intake:\(intake.uuidString)", at: when)])
    }

    func testAnUpdateThatDidNotLandRecordsNothing() {
        let out = changes(steps: [.update(id: "b1", set: FieldSet(estimateMinutes: 45))], applied: 0)
        XCTAssertEqual(out, [])
    }
}
