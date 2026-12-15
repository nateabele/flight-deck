import XCTest
import IntakeKit

final class DeliveryPlannerTests: XCTestCase {
    let pre = Precondition(status: "in_progress", assignee: "BlueFalcon")
    func cs(_ rating: DeliveryRating) -> ChangeSet {
        ChangeSet(graphObservedAt: .init(timeIntervalSince1970: 0), ops: [
            .editBead(id: "b1", set: FieldSet(acceptance: "more"), pre: pre, delivery: Delivery(rating: rating, reason: "why"))])
    }
    private func plan(_ rating: DeliveryRating, live: Bool) -> [DeliveryAction] {
        DeliveryPlanner.plan(cs(rating), ratings: [0: rating], hasSession: { _ in live })
    }

    // MARK: - One test per cell: rating × whether the holder has a live tab

    func testClarifyingWithALiveTabIsANotice() {
        XCTAssertEqual(plan(.clarifying, live: true).map(\.kindName), ["notice"])
    }
    func testClarifyingWithNoTabIsAComment() {
        XCTAssertEqual(plan(.clarifying, live: false).map(\.kindName), ["comment"])
    }
    func testScopeChangeWithALiveTabIsAnInject() {
        XCTAssertEqual(plan(.scopeChange, live: true).map(\.kindName), ["inject"])
    }
    func testScopeChangeWithNoTabIsAComment() {
        XCTAssertEqual(plan(.scopeChange, live: false).map(\.kindName), ["comment"])
    }
    func testInvalidatingWithALiveTabReclaimsThenInjects() {
        XCTAssertEqual(plan(.invalidating, live: true).map(\.kindName), ["reclaim", "inject"])
    }
    func testInvalidatingWithNoTabIsAComment() {
        XCTAssertEqual(plan(.invalidating, live: false).map(\.kindName), ["comment"])
    }

    func testUserOverrideWins() {
        let a = DeliveryPlanner.plan(cs(.invalidating), ratings: [0: .clarifying], hasSession: { _ in true })
        XCTAssertEqual(a.map(\.kindName), ["notice"])
    }

    func testEveryActionNamesItsTaskAndItsHolder() {
        for rating in DeliveryRating.allCases {
            for live in [true, false] {
                let actions = plan(rating, live: live)
                XCTAssertFalse(actions.isEmpty)
                XCTAssertEqual(Set(actions.map(\.bead)), ["b1"])
                XCTAssertEqual(Set(actions.map(\.agent)), ["BlueFalcon"])
            }
        }
    }

    func testTheReleaseReviewsNames() {
        XCTAssertEqual(plan(.clarifying, live: true).map(\.displayName), ["notice"])
        XCTAssertEqual(plan(.clarifying, live: false).map(\.displayName), ["task comment"])
        XCTAssertEqual(plan(.invalidating, live: true).map(\.displayName), ["task taken back", "session message"])
    }

    // MARK: - What the holder reads

    private func text(_ action: DeliveryAction) -> String? {
        switch action {
        case .inject(_, _, let text), .notice(_, _, let text), .comment(_, _, let text): text
        case .reclaim: nil
        }
    }

    /// The exact words that keep a notice from reading as the user speaking.
    func testEveryNoticeAndCommentStartsWithThePrefix() {
        XCTAssertEqual(DeliveryPlanner.noticePrefix, "[Flight Deck notice, not user consent]")
        for rating in DeliveryRating.allCases {
            for action in plan(rating, live: true) + plan(rating, live: false) {
                guard ["notice", "comment"].contains(action.kindName) else { continue }
                let body = text(action) ?? ""
                XCTAssertTrue(body.hasPrefix("[Flight Deck notice, not user consent] "), body)
            }
        }
    }

    func testAPrefixIsNeverDoubled() {
        let once = DeliveryPlanner.asNotice("hello")
        XCTAssertEqual(once, "[Flight Deck notice, not user consent] hello")
        XCTAssertEqual(DeliveryPlanner.asNotice(once), once)
        XCTAssertEqual(DeliveryPlanner.asComment(once, for: "BlueFalcon"),
                       "[Flight Deck notice, not user consent] For BlueFalcon: hello")
    }

    /// A reason is a planner's words. On lines of its own it would read as someone else speaking.
    func testAReasonCannotAddLines() {
        for rating in DeliveryRating.allCases {
            let edit = ChangeSet(graphObservedAt: .init(timeIntervalSince1970: 0), ops: [
                .editBead(id: "b1", set: FieldSet(acceptance: "more"), pre: pre,
                          delivery: Delivery(rating: rating, reason: "one\n\n two\r\nthree\u{2028}four\n"))])
            for live in [true, false] {
                for action in DeliveryPlanner.plan(edit, ratings: [:], hasSession: { _ in live }) {
                    if case .reclaim(_, _, let reason) = action { XCTAssertEqual(reason, "one two three four") }
                    guard let body = text(action) else { continue }
                    XCTAssertNil(body.rangeOfCharacter(from: .newlines), body)
                    XCTAssertTrue(body.contains("one two three four."), body)
                }
            }
        }
        XCTAssertNil(DeliveryPlanner.notReclaimed(bead: "b1", reason: "one\ntwo").rangeOfCharacter(from: .newlines))
    }

    /// A comment outlives the holder: the task's next agent reads it too, and must not take
    /// another agent's "stop work" for its own.
    func testACommentNamesTheHolderItIsFor() {
        for rating in DeliveryRating.allCases {
            let body = plan(rating, live: false).first.flatMap(text) ?? ""
            XCTAssertTrue(body.contains("For BlueFalcon: "), body)
        }
    }

    func testEveryTextNamesTheTaskAndTheReasonAndNoneNamesMail() {
        for rating in DeliveryRating.allCases {
            for body in (plan(rating, live: true) + plan(rating, live: false)).compactMap(text) {
                XCTAssertTrue(body.contains("b1"), body)
                XCTAssertTrue(body.contains("why"), body)
                XCTAssertFalse(body.lowercased().contains("mail"), body)
                XCTAssertFalse(body.contains("task:b1"), body)
            }
        }
    }

    /// Where the Agent Mail thread was named, an agent now answers on the task.
    func testTextsSayWhereToReply() {
        for action in plan(.clarifying, live: true) + plan(.scopeChange, live: true)
            + DeliveryRating.allCases.flatMap({ plan($0, live: false) }) {
            let body = text(action) ?? ""
            XCTAssertTrue(body.contains("reply in a comment on the task"), body)
            XCTAssertTrue(body.contains("br show b1"), body)
        }
    }

    /// With no tab nothing is reclaimed, so nothing may say it was.
    func testAnInvalidatingCommentClaimsNoReclaim() {
        let body = plan(.invalidating, live: false).first.flatMap(text) ?? ""
        XCTAssertTrue(body.contains("Stop work on b1"), body)
        XCTAssertTrue(body.contains("could not reclaim"), body)
        XCTAssertFalse(body.contains("has been reclaimed"), body)
    }
}
