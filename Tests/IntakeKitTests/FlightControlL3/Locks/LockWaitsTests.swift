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
        w.wait(b, on: ["a"], until: t0.addingTimeInterval(90))
        let hit = w.deadlock(caller: a, on: ["b"], table: t, now: t0.addingTimeInterval(1))
        XCTAssertEqual(hit?.map(\.resource), ["a"])
        XCTAssertNil(w.deadlock(caller: a, on: ["b"], table: t, now: t0.addingTimeInterval(91)))
    }

    func testAThreeWayCircleIsRefused() {
        var t = LockTable()
        _ = t.take(["a"], mode: .exclusive, by: a, byHand: false, at: t0)
        _ = t.take(["b"], mode: .exclusive, by: b, byHand: false, at: t0)
        _ = t.take(["c"], mode: .exclusive, by: c, byHand: false, at: t0)
        var w = LockWaits()
        w.wait(b, on: ["c"], until: t0.addingTimeInterval(90))
        w.wait(c, on: ["a"], until: t0.addingTimeInterval(90))
        XCTAssertEqual(w.deadlock(caller: a, on: ["b"], table: t, now: t0)?.map(\.resource), ["a"])
    }

    func testAChainThatEndsIsSafeAndClearForgets() {
        var t = LockTable()
        _ = t.take(["a"], mode: .exclusive, by: a, byHand: false, at: t0)
        _ = t.take(["b"], mode: .exclusive, by: b, byHand: false, at: t0)
        var w = LockWaits()
        w.wait(b, on: ["x"], until: t0.addingTimeInterval(90))
        XCTAssertNil(w.deadlock(caller: a, on: ["b"], table: t, now: t0))
        w.wait(b, on: ["a"], until: t0.addingTimeInterval(90))
        XCTAssertNotNil(w.deadlock(caller: a, on: ["b"], table: t, now: t0))
        w.clear(b.session)
        XCTAssertNil(w.deadlock(caller: a, on: ["b"], table: t, now: t0))
    }

    func testWaitingOnANonWaitingThirdAgentIsSafe() {
        var t = LockTable()
        _ = t.take(["a"], mode: .exclusive, by: a, byHand: false, at: t0)
        _ = t.take(["b"], mode: .exclusive, by: b, byHand: false, at: t0)
        _ = t.take(["c"], mode: .exclusive, by: c, byHand: false, at: t0)
        var w = LockWaits()
        w.wait(b, on: ["c"], until: t0.addingTimeInterval(90))
        XCTAssertNil(w.deadlock(caller: a, on: ["b"], table: t, now: t0))
    }

    func testAMultiPathWaitWhereOnePathIsTheCallersIsRefused() {
        var t = LockTable()
        _ = t.take(["a"], mode: .exclusive, by: a, byHand: false, at: t0)
        _ = t.take(["b"], mode: .exclusive, by: b, byHand: false, at: t0)
        _ = t.take(["c"], mode: .exclusive, by: c, byHand: false, at: t0)
        var w = LockWaits()
        w.wait(b, on: ["c", "a"], until: t0.addingTimeInterval(90))
        XCTAssertEqual(w.deadlock(caller: a, on: ["b"], table: t, now: t0)?.map(\.resource), ["a"])
    }

    /// A caller that holds nothing yet is judged in its own lane.
    func testTheCallerIsJudgedInItsOwnLane() {
        var t = LockTable()
        let inLane = LockHolder(session: UUID(), agentName: "GreenElk", task: "t4", lane: "fc/x")
        _ = t.take(["stack:db"], mode: .exclusive, by: inLane, byHand: false, at: t0)
        _ = t.take(["b"], mode: .exclusive, by: b, byHand: false, at: t0)
        var w = LockWaits()
        w.wait(b, on: ["stack:db"], until: t0.addingTimeInterval(90))
        XCTAssertNil(w.deadlock(caller: inLane, on: ["b"], table: t, now: t0), "main's b is not the lane's b")
        var onMain = inLane
        onMain.lane = "main"
        XCTAssertEqual(w.deadlock(caller: onMain, on: ["b"], table: t, now: t0)?.map(\.resource), ["stack:db"])
    }

    private func entry(_ resource: String, _ holder: LockHolder) -> LockEntry {
        LockEntry(resource: resource, mode: .exclusive, holder: holder, since: t0, touchedAt: t0, sawDirty: false, byHand: false)
    }

    private func inLane(_ holder: LockHolder) -> LockHolder {
        var other = holder
        other.lane = "fc/x"
        return other
    }

    /// BlueLake, a lane agent, also holds a file on main. It waits in its lane, not where that file is.
    func testAWaitInAnotherLaneMakesNoCircle() {
        let t = LockTable([entry("m", b), entry("a", a), entry("a", inLane(c))])
        var w = LockWaits()
        w.wait(inLane(b), on: ["a"], until: t0 + 90)
        XCTAssertNil(w.deadlock(caller: a, on: ["m"], table: t, now: t0), "nobody waits for the caller's a, which is main's")
        XCTAssertEqual(w.deadlock(caller: inLane(c), on: ["m"], table: LockTable([entry("m", inLane(b)), entry("a", inLane(c))]), now: t0)?.map(\.resource), ["a"])
    }

    func testACircleAcrossTwoLanesIsRefused() {
        let t = LockTable([entry("m", b), entry("y", inLane(c)), entry("a", a)])
        var w = LockWaits()
        w.wait(inLane(b), on: ["y"], until: t0 + 90)
        w.wait(c, on: ["a"], until: t0 + 90)
        XCTAssertEqual(w.deadlock(caller: a, on: ["m"], table: t, now: t0), [entry("a", a)])
    }

    /// The caller's lock in the other lane is as much its own.
    func testTheCallersLockInItsOtherLaneIsItsOwn() {
        let t = LockTable([entry("m", a), entry("y", inLane(b))])
        var w = LockWaits()
        w.wait(b, on: ["m"], until: t0 + 90)
        XCTAssertEqual(w.deadlock(caller: inLane(a), on: ["y"], table: t, now: t0), [entry("m", a)])
    }

    /// One `lock wait` may name files in two checkouts.
    func testOneSessionWaitsInTwoLanesAtOnce() {
        let t = LockTable([entry("b", b), entry("a", a), entry("c", inLane(c))])
        var w = LockWaits()
        w.wait(b, on: ["a"], until: t0 + 90)
        w.wait(inLane(b), on: ["c"], until: t0 + 50)
        XCTAssertEqual(w.deadlock(caller: a, on: ["b"], table: t, now: t0)?.map(\.resource), ["a"], "the second wait does not replace the first")
        w.wait(b, on: ["free"], until: t0 + 50)
        XCTAssertNil(w.deadlock(caller: a, on: ["b"], table: t, now: t0), "a new wait in the same lane does")
        XCTAssertTrue(w.isWaiting(b.session, now: t0 + 49))
        XCTAssertFalse(w.isWaiting(b.session, now: t0 + 50))
        w.clear(b.session)
        XCTAssertFalse(w.isWaiting(b.session, now: t0))
    }

    /// An agent that took a task over owns what the task's last agent left, in either checkout: that one
    /// may have been in a lane and have edited main.
    func testALockOfTheCallersTaskIsItsOwn() {
        let next = LockHolder(session: UUID(), agentName: "NewAgent", task: "t1", lane: "main")
        let t = LockTable([entry("a", a), entry("b", b)])
        var w = LockWaits()
        w.wait(b, on: ["a"], until: t0 + 90)
        XCTAssertEqual(w.deadlock(caller: next, on: ["b"], table: t, now: t0), [entry("a", a)])
        w.wait(inLane(b), on: ["a"], until: t0 + 90)
        XCTAssertEqual(w.deadlock(caller: next, on: ["b"], table: LockTable([entry("a", inLane(a)), entry("b", b)]), now: t0), [entry("a", inLane(a))])
    }
}
