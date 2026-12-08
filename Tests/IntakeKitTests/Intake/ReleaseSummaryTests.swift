import XCTest
import IntakeKit

final class ReleaseSummaryTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 0)
    let openPre = Precondition(status: "open", assignee: nil)

    func testCreateEdgeAndScopeChangeWithSession() {
        let ops: [ChangeOp] = [
            .createBead(NewBead(tempId: "n1", title: "n", description: "d")),
            .addEdge(from: .existing("b1"), to: .new("n1"), kind: .blocks),
            .editBead(id: "b2", set: FieldSet(title: "x"),
                      pre: Precondition(status: "in_progress", assignee: "BlueFalcon"),
                      delivery: Delivery(rating: .scopeChange, reason: "why")),
        ]
        let drift: [OpDrift] = [.holds, .holds, .holds]
        let text = ReleaseSummary.text(ops, drift: drift, dropped: [],
                                       ratings: [:], hasSession: { _ in true })
        XCTAssertEqual(text, "1 new task · 1 edit · 1 dependency · 1 notice (1 session message)")
    }

    func testEntirelyDroppedIsNothingToRelease() {
        let ops: [ChangeOp] = [.createBead(NewBead(tempId: "n1", title: "n", description: "d"))]
        let text = ReleaseSummary.text(ops, drift: [.holds], dropped: [0],
                                       ratings: [:], hasSession: { _ in true })
        XCTAssertEqual(text, "Nothing to release")
    }

    func testPluralWordingAcrossAllSegments() {
        let ops: [ChangeOp] = [
            .createBead(NewBead(tempId: "n1", title: "n1", description: "d")),
            .createBead(NewBead(tempId: "n2", title: "n2", description: "d")),
            .addEdge(from: .existing("b1"), to: .new("n1"), kind: .blocks),
            .addEdge(from: .existing("b2"), to: .new("n2"), kind: .blocks),
            .editBead(id: "b3", set: FieldSet(title: "x"),
                      pre: Precondition(status: "in_progress", assignee: "BlueFalcon"),
                      delivery: Delivery(rating: .invalidating, reason: "why")),
        ]
        let drift: [OpDrift] = [.holds, .holds, .holds, .holds, .holds]
        let text = ReleaseSummary.text(ops, drift: drift, dropped: [],
                                       ratings: [:], hasSession: { _ in true })
        // Invalidating with a session plans reclaim+inject (`DeliveryPlanner.plan`), but a
        // reclaim is a graph write, not a notice sent to the holder, so this is 1 notice, not 2.
        XCTAssertEqual(text, "2 new tasks · 1 edit · 2 dependencies · 1 notice (1 session message)")
    }

    func testImpossibleOpIsExcludedLikeADrop() {
        let ops: [ChangeOp] = [
            .createBead(NewBead(tempId: "n1", title: "n", description: "d")),
            .editBead(id: "gone", set: FieldSet(title: "x"),
                      pre: Precondition(status: "in_progress", assignee: "BlueFalcon"),
                      delivery: Delivery(rating: .scopeChange, reason: "why")),
        ]
        let drift: [OpDrift] = [.holds, .impossible(reason: "gone no longer exists")]
        let text = ReleaseSummary.text(ops, drift: drift, dropped: [],
                                       ratings: [:], hasSession: { _ in true })
        XCTAssertEqual(text, "1 new task")
    }

    func testZeroCountSegmentsAreOmittedIndividually() {
        let ops: [ChangeOp] = [
            .editBead(id: "b1", set: FieldSet(title: "x"),
                      pre: Precondition(status: "in_progress", assignee: "BlueFalcon"),
                      delivery: Delivery(rating: .clarifying, reason: "why")),
        ]
        let text = ReleaseSummary.text(ops, drift: [.holds], dropped: [],
                                       ratings: [:], hasSession: { _ in true })
        XCTAssertEqual(text, "1 edit · 1 notice")
    }

    func testRatingOverrideChangesTheNoticeBreakdown() {
        let ops: [ChangeOp] = [
            .editBead(id: "b1", set: FieldSet(title: "x"),
                      pre: Precondition(status: "in_progress", assignee: "BlueFalcon"),
                      delivery: Delivery(rating: .invalidating, reason: "why")),
        ]
        let text = ReleaseSummary.text(ops, drift: [.holds], dropped: [],
                                       ratings: [0: .clarifying], hasSession: { _ in true })
        XCTAssertEqual(text, "1 edit · 1 notice")
    }

    /// A follow-up is a new task, the same as the sheet's New tasks section lists it — the
    /// footer once counted only `createBead`, so a follow-up listed under New tasks was missing
    /// from the count right below it.
    func testFollowUpCountsAsANewTask() {
        let ops: [ChangeOp] = [
            .createBead(NewBead(tempId: "n1", title: "n", description: "d")),
            .followUp(tempId: "n2", of: "b1", title: "f", description: "d", pre: openPre, estimateMinutes: nil),
            .reopen(id: "b2", reason: "r", pre: openPre),
        ]
        let text = ReleaseSummary.text(ops, drift: [.holds, .holds, .holds], dropped: [],
                                       ratings: [:], hasSession: { _ in true })
        XCTAssertEqual(text, "2 new tasks · 1 edit")
    }

    /// Two notices of one kind read as a plural.
    func testNoticeBreakdownPlurals() {
        let edit = { (id: String, holder: String) in
            ChangeOp.editBead(id: id, set: FieldSet(title: "x"), pre: Precondition(status: "in_progress", assignee: holder),
                              delivery: Delivery(rating: .scopeChange, reason: "why"))
        }
        let ops = [edit("b1", "BlueFalcon"), edit("b2", "BlueFalcon"), edit("b3", "RedFox"), edit("b4", "RedFox")]
        let text = ReleaseSummary.text(ops, drift: [.holds, .holds, .holds, .holds], dropped: [],
                                       ratings: [:], hasSession: { $0 == "BlueFalcon" })
        XCTAssertEqual(text, "4 edits · 4 notices (2 session messages, 2 task comments)")

        let all = ReleaseSummary.text(ops, drift: [.holds, .holds, .holds, .holds], dropped: [],
                                      ratings: [0: .clarifying, 1: .clarifying, 2: .clarifying, 3: .clarifying], hasSession: { _ in true })
        XCTAssertEqual(all, "4 edits · 4 notices", "the count once")
        let mixed = ReleaseSummary.text(ops, drift: [.holds, .holds, .holds, .holds], dropped: [],
                                        ratings: [0: .clarifying], hasSession: { $0 == "BlueFalcon" })
        XCTAssertEqual(mixed, "4 edits · 4 notices (1 notice, 1 session message, 2 task comments)")
    }
}
