import XCTest
@testable import IntakeKit

final class ReestimateRetryTests: XCTestCase {
    func testAFailedWaveIsRetriedWithGrowingDelaysThenGivenUp() {
        var retry = ReestimateRetry()
        XCTAssertEqual(retry.failed(wave: 2, message: "boom 1"), 60)
        XCTAssertEqual(retry.failed(wave: 2, message: "boom 2"), 300)
        XCTAssertEqual(retry.failed(wave: 2, message: "boom 3"), 900)
        XCTAssertNil(retry.failed(wave: 2, message: "boom 4"), "four runs, then the wave is given up: no unbounded spend")
        XCTAssertEqual(retry.attempts, 4)
        XCTAssertEqual(retry.lastError, "boom 4")
    }

    func testTheBoundIsTheDelaysPlusTheFirstRun() {
        XCTAssertEqual(ReestimateRetry.maxAttempts, ReestimateRetry.delays.count + 1)
        XCTAssertEqual(ReestimateRetry.delays, ReestimateRetry.delays.sorted(), "backoff never shortens")
    }

    func testAnotherWaveStartsItsOwnBudget() {
        var retry = ReestimateRetry()
        _ = retry.failed(wave: 1, message: "a")
        _ = retry.failed(wave: 1, message: "b")
        XCTAssertEqual(retry.failed(wave: 3, message: "c"), 60)
        XCTAssertEqual(retry.attempts, 1)
        XCTAssertEqual(retry.wave, 3)
    }

    func testASuccessClearsTheErrorAndTheCount() {
        var retry = ReestimateRetry()
        _ = retry.failed(wave: 1, message: "a")
        retry.succeeded()
        XCTAssertNil(retry.lastError)
        XCTAssertEqual(retry.attempts, 0)
        XCTAssertEqual(retry.failed(wave: 1, message: "again"), 60)
    }
}
