import XCTest
@testable import IntakeKit

final class TaskActualsTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ minutes: Double) -> Date { t0.addingTimeInterval(minutes * 60) }
    private func entry(_ minutes: Double, _ kind: SwarmLogEntry.Kind, _ task: String? = "b1", session: UUID? = nil) -> SwarmLogEntry {
        SwarmLogEntry(at: at(minutes), kind: kind, task: task, session: session)
    }

    func testClaimToCloseIsTheActual() {
        let actuals = TaskActuals.build([[entry(0, .claim), entry(32, .close)]])
        XCTAssertEqual(actuals.actual("b1"), 32)
        XCTAssertEqual(actuals.byTask["b1"]?.firstClaim, t0)
        XCTAssertEqual(actuals.byTask["b1"]?.isClosed, true)
    }

    func testAReopenStartsANewAttemptAndActualsSum() {
        let actuals = TaskActuals.build([[
            entry(0, .claim), entry(10, .reopen), entry(20, .claim), entry(35, .close),
        ]])
        XCTAssertEqual(actuals.actual("b1"), 25)
        XCTAssertEqual(actuals.byTask["b1"]?.firstClaim, t0)
    }

    func testAHandoffDoesNotSplitTheAttempt() {
        let actuals = TaskActuals.build([[
            entry(0, .claim, session: UUID()), entry(10, .handoff, session: UUID()), entry(30, .close),
        ]])
        XCTAssertEqual(actuals.actual("b1"), 30)
    }

    func testAnAttemptSpansAnAppRestart() {
        let actuals = TaskActuals.build([[entry(0, .claim)], [entry(180, .close)]])
        XCTAssertEqual(actuals.actual("b1"), 180)
    }

    func testLogsMergeByTimeAndTiesKeepInputOrder() {
        let actuals = TaskActuals.build([[entry(10, .close)], [entry(0, .claim), entry(10, .claim, "b2")]])
        XCTAssertEqual(actuals.actual("b1"), 10)
        XCTAssertNil(actuals.actual("b2"))
    }

    func testElapsedOfARunningTask() {
        let actuals = TaskActuals.build([[entry(0, .claim)]])
        XCTAssertEqual(actuals.elapsed("b1", now: at(18)), 18)
        XCTAssertNil(actuals.actual("b1"))
        XCTAssertEqual(actuals.byTask["b1"]?.runningSince, t0)
    }

    func testAStuckAttemptCountsButIsNotClosed() {
        let actuals = TaskActuals.build([[entry(0, .claim), entry(12, .stuck)]])
        XCTAssertEqual(actuals.byTask["b1"]?.closedMinutes, 12)
        XCTAssertEqual(actuals.byTask["b1"]?.isClosed, false)
        XCTAssertNil(actuals.actual("b1"))
        XCTAssertEqual(actuals.elapsed("b1", now: at(60)), 12)
    }

    func testAClaimWhileOpenClosesThePreviousAttempt() {
        let actuals = TaskActuals.build([[entry(0, .claim), entry(10, .claim), entry(25, .close)]])
        XCTAssertEqual(actuals.actual("b1"), 25)
        XCTAssertEqual(actuals.byTask["b1"]?.firstClaim, t0)
    }

    func testOverheadIsTheMedianClaimToPrompt() {
        let a = UUID(), b = UUID(), c = UUID(), d = UUID()
        let actuals = TaskActuals.build([[
            entry(0, .claim, "t1", session: a), entry(1, .prompt, "t1", session: a),
            entry(0, .claim, "t2", session: b), entry(3, .prompt, "t2", session: b),
            entry(0, .claim, "t3", session: c), entry(10, .prompt, "t3", session: c),
            entry(0, .claim, "t4", session: d), entry(20, .prompt, "t4", session: d),
        ]])
        XCTAssertEqual(actuals.overheadMinutes, 3)   // lower median of 1, 3, 10, 20
        XCTAssertNil(TaskActuals.build([[entry(0, .claim)]]).overheadMinutes)
    }

    func testAReclaimAfterACloseIsRunningNotClosed() {
        let actuals = TaskActuals.build([[entry(0, .claim), entry(10, .close), entry(20, .claim)]])
        XCTAssertNil(actuals.actual("b1"))
        XCTAssertEqual(actuals.elapsed("b1", now: at(25)), 15)
    }

    func testAReopenWithoutAReclaimIsNotClosed() {
        let actuals = TaskActuals.build([[entry(0, .claim), entry(10, .close), entry(20, .reopen)]])
        XCTAssertNil(actuals.actual("b1"))
        XCTAssertEqual(actuals.byTask["b1"]?.closedMinutes, 10)
    }

    func testAnErrorEndsTheAttemptWithoutClosing() {
        let actuals = TaskActuals.build([[entry(0, .claim), entry(7, .error)]])
        XCTAssertEqual(actuals.byTask["b1"]?.closedMinutes, 7)
        XCTAssertNil(actuals.byTask["b1"]?.runningSince)
        XCTAssertNil(actuals.actual("b1"))
    }

    func testAPromptFromAnotherSessionLeavesTheClaimUnpaired() {
        let actuals = TaskActuals.build([[entry(0, .claim, session: UUID()), entry(2, .prompt, session: UUID())]])
        XCTAssertNil(actuals.overheadMinutes)
    }

    func testACloseWithoutAClaimHasNoEntry() {
        let actuals = TaskActuals.build([[entry(5, .close), entry(6, .prompt, nil)]])
        XCTAssertNil(actuals.byTask["b1"])
        XCTAssertNil(actuals.actual("b1"))
        XCTAssertNil(actuals.elapsed("b1", now: at(10)))
    }
}
