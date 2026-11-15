import XCTest
@testable import FleetKit

/// "Prep" (2026-11-15): a subagent ran five WebFetches in parallel. claude draws their dialogs
/// oldest first, so the newest open call is queued, not on screen. When the Mac names the call
/// on screen, `find` returns that call, and nothing when it is answered.
final class OpenPromptNamedCallTests: XCTestCase {
    private func call(_ n: Int) -> TimelineItem {
        TimelineItem(id: "\(n)#0", kind: .toolCall, status: .complete,
                     body: TimelineItem.Body(text: "{}", callID: "toolu_\(n)"))
    }

    private func result(_ n: Int) -> TimelineItem {
        TimelineItem(id: "\(n + 100)#0", kind: .toolResult, status: .complete,
                     body: TimelineItem.Body(text: "ok", callID: "toolu_\(n)"))
    }

    /// Calls 1–5, then call 1's result: call 2's dialog is on screen.
    private var batch: [TimelineItem] { (1...5).map(call) + [result(1)] }

    func testWithoutANameTheNewestOpenCallIsTaken() {
        XCTAssertEqual(OpenPrompt.find(in: batch, agent: "claude", activity: "waiting")?.callID, "toolu_5")
    }

    func testANamedOpenCallIsTakenOverANewerOne() {
        XCTAssertEqual(
            OpenPrompt.find(in: batch, agent: "claude", activity: "waiting", named: "toolu_2")?.callID,
            "toolu_2")
    }

    func testANamedCallThatIsAnsweredIsNotOpen() {
        XCTAssertNil(OpenPrompt.find(in: batch, agent: "claude", activity: "waiting", named: "toolu_1"),
                     "a newer open call must not stand in for the answered one the Mac named")
    }

    func testANamedCallStillNeedsAWaitingSession() {
        XCTAssertNil(OpenPrompt.find(in: batch, agent: "claude", activity: "busy", named: "toolu_2"))
    }
}
