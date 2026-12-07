import XCTest
@testable import IntakeKit

final class LockWaitsTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_790_000_000)
    let a = LockHolder(session: UUID(), agentName: "CopperDuck", task: "t1", lane: "main")
    let b = LockHolder(session: UUID(), agentName: "BlueLake", task: "t2", lane: "main")
    let c = LockHolder(session: UUID(), agentName: "RedFox", task: "t3", lane: "main")

    func testTwoAgentsWaitingOnEachOtherIsRefused() {
        var t = LockTable()
        _ = t.take(["a"], mode: .exclusive, by: a, byHand: false, at: t0)
        _ = t.take(["b"], mode: .exclusive, by: b, byHand: false, at: t0)
        var w = LockWaits()
        w.wait(b.session, on: ["a"], until: t0.addingTimeInterval(90))
        let hit = w.deadlock(caller: a.session, on: ["b"], table: t, now: t0.addingTimeInterval(1))
        XCTAssertEqual(hit?.map(\.resource), ["a"])
        XCTAssertNil(w.deadlock(caller: a.session, on: ["b"], table: t, now: t0.addingTimeInterval(91)))
    }

    func testAThreeWayCircleIsRefused() {
        var t = LockTable()
        _ = t.take(["a"], mode: .exclusive, by: a, byHand: false, at: t0)
        _ = t.take(["b"], mode: .exclusive, by: b, byHand: false, at: t0)
        _ = t.take(["c"], mode: .exclusive, by: c, byHand: false, at: t0)
        var w = LockWaits()
        w.wait(b.session, on: ["c"], until: t0.addingTimeInterval(90))
        w.wait(c.session, on: ["a"], until: t0.addingTimeInterval(90))
        XCTAssertEqual(w.deadlock(caller: a.session, on: ["b"], table: t, now: t0)?.map(\.resource), ["a"])
    }

    func testAChainThatEndsIsSafeAndClearForgets() {
        var t = LockTable()
        _ = t.take(["a"], mode: .exclusive, by: a, byHand: false, at: t0)
        _ = t.take(["b"], mode: .exclusive, by: b, byHand: false, at: t0)
        var w = LockWaits()
        w.wait(b.session, on: ["x"], until: t0.addingTimeInterval(90))
        XCTAssertNil(w.deadlock(caller: a.session, on: ["b"], table: t, now: t0))
        w.wait(b.session, on: ["a"], until: t0.addingTimeInterval(90))
        XCTAssertNotNil(w.deadlock(caller: a.session, on: ["b"], table: t, now: t0))
        w.clear(b.session)
        XCTAssertNil(w.deadlock(caller: a.session, on: ["b"], table: t, now: t0))
    }

    func testWaitingOnANonWaitingThirdAgentIsSafe() {
        var t = LockTable()
        _ = t.take(["a"], mode: .exclusive, by: a, byHand: false, at: t0)
        _ = t.take(["b"], mode: .exclusive, by: b, byHand: false, at: t0)
        _ = t.take(["c"], mode: .exclusive, by: c, byHand: false, at: t0)
        var w = LockWaits()
        w.wait(b.session, on: ["c"], until: t0.addingTimeInterval(90))
        XCTAssertNil(w.deadlock(caller: a.session, on: ["b"], table: t, now: t0))
    }

    func testAMultiPathWaitWhereOnePathIsTheCallersIsRefused() {
        var t = LockTable()
        _ = t.take(["a"], mode: .exclusive, by: a, byHand: false, at: t0)
        _ = t.take(["b"], mode: .exclusive, by: b, byHand: false, at: t0)
        _ = t.take(["c"], mode: .exclusive, by: c, byHand: false, at: t0)
        var w = LockWaits()
        w.wait(b.session, on: ["c", "a"], until: t0.addingTimeInterval(90))
        XCTAssertEqual(w.deadlock(caller: a.session, on: ["b"], table: t, now: t0)?.map(\.resource), ["a"])
    }
}
