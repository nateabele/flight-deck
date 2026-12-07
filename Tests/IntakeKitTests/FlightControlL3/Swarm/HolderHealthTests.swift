import XCTest
import IntakeKit

final class HolderHealthTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    func testNoTabIsStalled() {
        XCTAssertEqual(HolderHealth.classify(tabExists: false, idle: false, working: false, lastActive: now, now: now),
                       .stalled("its tab is gone"))
    }

    func testIdleForTenMinutesIsStalled() {
        let why = "idle for 10 minutes holding a task"
        XCTAssertEqual(HolderHealth.classify(tabExists: true, idle: true, working: false, lastActive: now - 600, now: now), .stalled(why))
        XCTAssertEqual(HolderHealth.classify(tabExists: true, idle: true, working: false, lastActive: now - 599, now: now), .live)
    }

    func testSilentForThirtyMinutesIsStalled() {
        let why = "silent for 30 minutes"
        XCTAssertEqual(HolderHealth.classify(tabExists: true, idle: false, working: false, lastActive: now - 1_800, now: now), .stalled(why))
        XCTAssertEqual(HolderHealth.classify(tabExists: true, idle: false, working: false, lastActive: now - 1_799, now: now), .live)
        XCTAssertEqual(HolderHealth.classify(tabExists: true, idle: false, working: false, lastActive: now - 600, now: now), .live,
                       "at a dialog, and recent, is live")
    }

    func testNoActivityStampIsLive() {
        XCTAssertEqual(HolderHealth.classify(tabExists: true, idle: true, working: false, lastActive: nil, now: now), .live)
    }

    /// The activity stamp moves only when a turn starts or ends, so a long turn (or an idle tab
    /// whose background tests run) is working however old the stamp is.
    func testAWorkingAgentIsLiveHoweverOldItsStamp() {
        XCTAssertEqual(HolderHealth.classify(tabExists: true, idle: false, working: true, lastActive: now - 7_200, now: now), .live)
        XCTAssertEqual(HolderHealth.classify(tabExists: true, idle: true, working: true, lastActive: now - 7_200, now: now), .live)
        XCTAssertEqual(HolderHealth.classify(tabExists: false, idle: false, working: true, lastActive: now, now: now),
                       .stalled("its tab is gone"))
    }
}
