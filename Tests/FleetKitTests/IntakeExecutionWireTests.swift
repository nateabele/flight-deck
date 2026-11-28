import XCTest
@testable import FleetKit

/// The derived execution status rides next to the raw `state`, never instead of it, and an older
/// phone or Mac must read what the other sent.
final class IntakeExecutionWireTests: XCTestCase {
    private func summary(execution: String? = nil, done: Int? = nil) -> WireIntakeSummary {
        WireIntakeSummary(id: UUID(), title: "t", state: "released", needsAttention: false, releasedTaskCount: 3,
                          createdAt: Date(timeIntervalSinceReferenceDate: 1), execution: execution, releasedTasksDone: done)
    }

    func testSummaryRoundTripsTheExecutionAndKeepsTheRawState() throws {
        let sent = summary(execution: "blocked", done: 1)
        let data = try JSONEncoder().encode(sent)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["state"] as? String, "released")
        XCTAssertEqual(json["execution"] as? String, "blocked")
        XCTAssertEqual(try JSONDecoder().decode(WireIntakeSummary.self, from: data), sent)
    }

    func testSummaryFromAnOlderMacDecodesWithNoExecution() throws {
        let old = #"{"id":"\#(UUID().uuidString)","title":"t","state":"released","needsAttention":false,"releasedTaskCount":3,"createdAt":1}"#
        let decoded = try JSONDecoder().decode(WireIntakeSummary.self, from: Data(old.utf8))
        XCTAssertNil(decoded.execution)
        XCTAssertNil(decoded.releasedTasksDone)
        XCTAssertEqual(decoded.state, "released")
    }

    func testAnUnknownExecutionStringStillDecodes() throws {
        let data = try JSONEncoder().encode(summary(execution: "someFutureStatus"))
        XCTAssertEqual(try JSONDecoder().decode(WireIntakeSummary.self, from: data).execution, "someFutureStatus")
    }

    func testNilExecutionIsOmittedNotNull() throws {
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(summary())) as? [String: Any])
        XCTAssertNil(json["execution"])
        XCTAssertNil(json["releasedTasksDone"])
    }

    func testReviewRoundTripsTheExecutionAndDecodesWithoutIt() throws {
        var review = WireReleaseReview(state: "released", summary: "", canRelease: false, releaseButton: "", confirmation: "",
                                       execution: "completed")
        let data = try JSONEncoder().encode(review)
        XCTAssertEqual(try JSONDecoder().decode(WireReleaseReview.self, from: data).execution, "completed")
        review.execution = nil
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(review)) as? [String: Any])
        XCTAssertNil(json["execution"])
        json["execution"] = nil
        let old = try JSONSerialization.data(withJSONObject: json)
        XCTAssertNil(try JSONDecoder().decode(WireReleaseReview.self, from: old).execution)
    }

    func testTheWordsAreTheMacs() {
        XCTAssertEqual(WireIntakeSummary.executionWord("executing"), "Executing")
        XCTAssertEqual(WireIntakeSummary.executionWord("blocked"), "Blocked")
        XCTAssertEqual(WireIntakeSummary.executionWord("completed"), "Completed")
        XCTAssertNil(WireIntakeSummary.executionWord("someFutureStatus"))
        XCTAssertNil(WireIntakeSummary.executionWord(nil))
    }

    func testStatusWordFollowsTheTasksAndKeepsPartialSaying() {
        var s = summary(execution: "executing")
        XCTAssertEqual(s.statusWord, "Executing")
        s.execution = "completed"
        XCTAssertEqual(s.statusWord, "Completed")
        s.state = "partiallyReleased"
        XCTAssertEqual(s.statusWord, "Partially released · Completed")
        s.execution = nil
        XCTAssertNil(s.statusWord)
    }
}
