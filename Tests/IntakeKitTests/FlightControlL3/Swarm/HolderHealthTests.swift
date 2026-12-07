import XCTest
import IntakeKit

final class HolderHealthTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    func testNoTabIsStalled() {
        XCTAssertEqual(HolderHealth.classify(tabExists: false, idle: false, lastActive: now, now: now),
                       .stalled("its tab is gone"))
    }

    func testIdleForTenMinutesIsStalled() {
        let why = "idle for 10 minutes holding a task"
        XCTAssertEqual(HolderHealth.classify(tabExists: true, idle: true, lastActive: now - 600, now: now), .stalled(why))
        XCTAssertEqual(HolderHealth.classify(tabExists: true, idle: true, lastActive: now - 599, now: now), .live)
    }

    func testSilentForThirtyMinutesIsStalled() {
        let why = "silent for 30 minutes"
        XCTAssertEqual(HolderHealth.classify(tabExists: true, idle: false, lastActive: now - 1_800, now: now), .stalled(why))
        XCTAssertEqual(HolderHealth.classify(tabExists: true, idle: false, lastActive: now - 1_799, now: now), .live)
        XCTAssertEqual(HolderHealth.classify(tabExists: true, idle: false, lastActive: now - 600, now: now), .live,
                       "busy and recent is live")
    }

    func testNoActivityStampIsLive() {
        XCTAssertEqual(HolderHealth.classify(tabExists: true, idle: true, lastActive: nil, now: now), .live)
    }
}
