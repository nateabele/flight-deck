import XCTest
@testable import FlightDeckMobile

/// The plan reader's live cards share a few web views (wave 2 stream B): at most `limit` are
/// mounted, a card that scrolls away gives its slot back, and the card that waited longest gets it.
final class VisualLivePoolTests: XCTestCase {
    func testAtMostTheLimitAreLiveAndTheRestWaitInOrder() {
        var pool = VisualLivePolicy<String>(limit: 2)
        XCTAssertTrue(pool.request("a"))
        XCTAssertTrue(pool.request("b"))
        XCTAssertFalse(pool.request("c"), "the third waits")
        XCTAssertFalse(pool.request("d"))
        XCTAssertEqual(pool.live, ["a", "b"])
        XCTAssertEqual(pool.waiting, ["c", "d"])
        XCTAssertTrue(pool.isLive("a"))
        XCTAssertFalse(pool.isLive("c"))
    }

    func testReleasingALiveCardHandsItsSlotToTheFirstWaiter() {
        var pool = VisualLivePolicy<String>(limit: 2)
        for k in ["a", "b", "c", "d"] { _ = pool.request(k) }
        XCTAssertEqual(pool.release("a"), "c")
        XCTAssertEqual(pool.live, ["b", "c"])
        XCTAssertEqual(pool.waiting, ["d"])
        XCTAssertEqual(pool.release("b"), "d")
        XCTAssertNil(pool.release("c"), "nobody left waiting")
        XCTAssertEqual(pool.live, ["d"])
    }

    func testAWaiterThatLeavesOrAnUnknownKeyChangesNothingLive() {
        var pool = VisualLivePolicy<String>(limit: 1)
        _ = pool.request("a")
        _ = pool.request("b")
        XCTAssertNil(pool.release("b"), "a card that scrolled away before its turn just stops waiting")
        XCTAssertEqual(pool.waiting, [])
        XCTAssertNil(pool.release("zzz"))
        XCTAssertEqual(pool.live, ["a"])
    }

    func testAskingTwiceHoldsOneSlotAndWaitsOnce() {
        var pool = VisualLivePolicy<String>(limit: 1)
        XCTAssertTrue(pool.request("a"))
        XCTAssertTrue(pool.request("a"))
        XCTAssertFalse(pool.request("b"))
        XCTAssertFalse(pool.request("b"))
        XCTAssertEqual(pool.live, ["a"])
        XCTAssertEqual(pool.waiting, ["b"])
    }

    func testALimitBelowOneIsOne() {
        var pool = VisualLivePolicy<String>(limit: 0)
        XCTAssertTrue(pool.request("a"))
        XCTAssertFalse(pool.request("b"))
    }

    /// Measured on the simulator (report B, "Live cards"): four cover a phone screen of cards plus
    /// the one the lazy stack builds ahead.
    @MainActor func testTheAppsPoolHoldsFourAndIsObservable() {
        XCTAssertEqual(VisualLivePool.defaultLimit, 4)
        let pool = VisualLivePool(limit: 2)
        let a = UUID(), b = UUID(), c = UUID()
        pool.request(a); pool.request(b); pool.request(c)
        XCTAssertTrue(pool.isLive(a) && pool.isLive(b))
        XCTAssertFalse(pool.isLive(c))
        pool.release(a)
        XCTAssertTrue(pool.isLive(c))
        XCTAssertEqual(pool.liveCount, 2)
    }
}
