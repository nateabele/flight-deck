import XCTest
@testable import FleetKit

final class VoiceTurnTrackerTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    func testTypedWithinSixtySecondsBeginsTurn() {
        var t = VoiceTurnTracker()
        let token = UUID(), session = UUID()
        t.sent(token: token, session: session, at: t0)
        XCTAssertEqual(t.active, [])
        XCTAssertEqual(t.typed(token: token, at: t0.addingTimeInterval(60)), session)
        XCTAssertEqual(t.active, [session])
    }

    func testTypedAfterSixtySecondsDoesNotBeginTurn() {
        var t = VoiceTurnTracker()
        let token = UUID(), session = UUID()
        t.sent(token: token, session: session, at: t0)
        XCTAssertNil(t.typed(token: token, at: t0.addingTimeInterval(60.5)))
        XCTAssertEqual(t.active, [])
        XCTAssertNil(t.typed(token: UUID(), at: t0))
    }

    func testStaleSentPromptsArePruned() {
        var t = VoiceTurnTracker()
        let stale = UUID(), fresh = UUID(), session = UUID()
        t.sent(token: stale, session: session, at: t0)
        t.sent(token: fresh, session: session, at: t0.addingTimeInterval(61))
        XCTAssertEqual(t.pendingCount, 1)
        XCTAssertEqual(t.typed(token: fresh, at: t0.addingTimeInterval(62)), session)
        XCTAssertEqual(t.pendingCount, 0)
    }

    func testAnsweredBeginsTurn() {
        var t = VoiceTurnTracker()
        let s = UUID()
        t.answered(session: s)
        XCTAssertEqual(t.active, [s])
    }

    func testNonVoicePromptEndsTurn() {
        var t = VoiceTurnTracker()
        let s = UUID()
        t.answered(session: s)
        t.nonVoicePromptTyped(session: s)
        XCTAssertEqual(t.active, [])
    }

    func testIdleEndsTurnAndReportsIt() {
        var t = VoiceTurnTracker()
        let s = UUID()
        XCTAssertFalse(t.sessionWentIdle(s))
        t.answered(session: s)
        XCTAssertTrue(t.sessionWentIdle(s))
        XCTAssertFalse(t.sessionWentIdle(s))
        XCTAssertEqual(t.active, [])
    }
}
