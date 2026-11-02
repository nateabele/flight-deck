import IntakeKit
import SwiftUI
import XCTest
@testable import FlightDeck

/// The Task inspector's words and link rules, without drawing it.
final class TaskInspectorTests: XCTestCase {
    private let pre = Precondition(status: "open", assignee: nil)
    private let graph = GraphSnapshot(beads: [
        "fd-9": BeadSnapshot(id: "fd-9", title: "Font at surface init", status: "open"),
    ])

    private func create(_ id: String, _ title: String) -> ChangeOp {
        .createBead(NewBead(tempId: id, title: title, priority: 2, description: "d", acceptance: "a"))
    }

    private func set(_ ops: [ChangeOp]) -> TaskSet {
        TaskSet(changeSet: ChangeSet(graphObservedAt: Date(timeIntervalSince1970: 0), ops: ops), graph: graph)
    }

    private func node(_ origin: TaskSet.Origin = .new) -> TaskSet.Node {
        var n = set([create("a", "A")]).nodes[0]
        n.origin = origin
        return n
    }

    private func words(_ badges: [(text: String, color: Color)]) -> [String] { badges.map(\.text) }

    func testOriginWords() {
        XCTAssertEqual(TaskInspector.origin(.new), "New")
        XCTAssertEqual(TaskInspector.origin(.followUp(of: "fd-3")), "Follow-up on fd-3")
        XCTAssertEqual(TaskInspector.origin(.edit), "Edit")
        XCTAssertEqual(TaskInspector.origin(.reopen), "Reopen")
        XCTAssertEqual(TaskInspector.origin(.existing), "Existing")
    }

    func testStatusWords() {
        let all: [TaskSet.Status] = [.ready, .blocked, .inProgress, .done, .deferred, .notReleased]
        XCTAssertEqual(all.map(TaskInspector.statusWord),
                       ["Ready", "Blocked", "In progress", "Done", "Deferred", "Not released"])
    }

    func testBadgesAreOriginThenMarksThenStatus() {
        var n = node()
        n.status = .ready
        XCTAssertEqual(words(TaskInspector.badges(n)), ["New", "Ready"])
        n.tone = .added
        XCTAssertEqual(words(TaskInspector.badges(n)), ["New", "Added", "Ready"])
        for (tone, word) in [(TaskSet.Tone.removed, "Removed"), (.changed, "Changed"), (.revised, "Revised")] {
            n.tone = tone
            XCTAssertEqual(words(TaskInspector.badges(n))[1], word)
        }
        n.tone = .none
        n.isDropped = true
        n.drift = .drifted(reason: "moved", suggested: nil)
        n.status = .blocked
        XCTAssertEqual(words(TaskInspector.badges(n)), ["New", "Dropped in review", "Drifted", "Blocked"])
        n.isDropped = false
        n.drift = .impossible(reason: "gone")
        XCTAssertEqual(words(TaskInspector.badges(n)), ["New", "Can't apply", "Blocked"])
        n.drift = .holds
        XCTAssertEqual(words(TaskInspector.badges(n)), ["New", "Blocked"], "a drift that holds is no badge")
    }

    func testDriftLine() {
        XCTAssertNil(TaskInspector.driftLine(nil))
        XCTAssertNil(TaskInspector.driftLine(.holds))
        XCTAssertEqual(TaskInspector.driftLine(.drifted(reason: "now held by ana", suggested: nil)),
                       "Drifted since the plan was made: now held by ana")
        XCTAssertEqual(TaskInspector.driftLine(.impossible(reason: "fd-9 no longer exists")),
                       "Can't be applied: fd-9 no longer exists")
    }

    func testFactsAreTheShortFieldsInOrder() {
        var n = node()
        n.priority = 1; n.type = "task"; n.taskKind = "storage"; n.labels = ["ui", "prefs"]; n.holder = "ana"
        XCTAssertEqual(TaskInspector.facts(n), ["P1", "task", "storage", "labels: ui, prefs", "held by ana"])
        n.priority = nil; n.type = nil; n.taskKind = nil; n.labels = []; n.holder = nil
        XCTAssertEqual(TaskInspector.facts(n), [])
    }

    func testDeliveryReadsRatingThenReason() {
        XCTAssertEqual(TaskInspector.delivery(Delivery(rating: .clarifying, reason: "wording")), "Clarifying: wording")
        XCTAssertEqual(TaskInspector.delivery(Delivery(rating: .scopeChange, reason: "wider")), "Scope change: wider")
        XCTAssertEqual(TaskInspector.delivery(Delivery(rating: .invalidating, reason: "moot")), "Invalidating: moot")
    }

    func testEditedInReviewUsesDisplayNamesInFieldOrder() {
        XCTAssertEqual(TaskInspector.reviewEditedLine([.type, .title, .acceptance, .labels]),
                       "Edited in review: Title, Acceptance, Labels, Type")
        XCTAssertEqual(TaskInspector.reviewEditedLine([.priority, .description]),
                       "Edited in review: Description, Priority")
    }

    func testLinkTitleFallsBackFromPlanToPreviousToId() {
        let old = set([create("a", "A"), create("b", "Was B"),
                       .addEdge(from: .new("a"), to: .new("b"), kind: .blocks)])
        let new = set([create("a", "A")])
        XCTAssertEqual(TaskInspector.title(of: "new:a", in: new, previous: old), "A", "the plan first")
        XCTAssertEqual(TaskInspector.title(of: "new:b", in: new, previous: old), "Was B", "then the earlier set")
        XCTAssertEqual(TaskInspector.title(of: "new:b", in: new, previous: nil), "new:b", "then the raw id")
        XCTAssertEqual(TaskInspector.title(of: "new:zzz", in: new, previous: old), "new:zzz")
    }

    func testOnlyLinksToTasksInThePlanAreEnabled() {
        let new = set([create("a", "A"), create("c", "C")])
        XCTAssertTrue(TaskInspector.isLinkEnabled("new:c", in: new), "an added link's task is in the plan")
        XCTAssertFalse(TaskInspector.isLinkEnabled("new:b", in: new), "a removed link's task is gone")
    }
}
