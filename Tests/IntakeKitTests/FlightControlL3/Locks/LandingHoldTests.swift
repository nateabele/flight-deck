import XCTest
@testable import IntakeKit

/// A landing changes files on main. It stops new edits to them, and waits for the agents already in one.
final class LandingHoldTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_790_000_000)
    let a = LockHolder(session: UUID(), agentName: "CopperDuck", task: "t1", lane: "main")
    let b = LockHolder(session: UUID(), agentName: "BlueLake", task: "t2", lane: "main")
    let run = UUID()

    private func landing(_ paths: Set<String>, run: UUID? = nil) -> LandingHold {
        LandingHold(run: run ?? self.run, branch: "fc/search-1a2b3c4d", paths: paths, since: t0)
    }

    private func take(_ t: inout LockTable, _ paths: [String], _ holder: LockHolder, byHand: Bool = false) -> LockOutcome {
        t.take(paths, mode: .exclusive, by: holder, byHand: byHand, at: t0)
    }

    private func assertGranted(_ outcome: LockOutcome, _ message: String = "", line: UInt = #line) {
        guard case .granted = outcome else { return XCTFail("expected granted, got \(outcome) \(message)", line: line) }
    }

    func testALandingStopsANewEditOnMainOnly() {
        let hold = landing(["a.swift", "b.swift"])
        var t = LockTable(holds: [hold])
        let before = t
        XCTAssertEqual(take(&t, ["a.swift"], a), .landing(hold))
        XCTAssertEqual(take(&t, ["free.swift", "b.swift"], a), .landing(hold))
        XCTAssertEqual(take(&t, ["a.swift"], a, byHand: true), .landing(hold), "a lock added by hand would hold the landing up too")
        XCTAssertEqual(t, before, "a refusal takes nothing")

        assertGranted(take(&t, ["free.swift"], a))
        let other = LockHolder(session: UUID(), agentName: "RedFox", task: "t3", lane: "fc/x")
        XCTAssertNil(t.landing(blocking: ["a.swift"], by: other))
        assertGranted(take(&t, ["a.swift"], other))
    }

    func testATokenIsNeverStopped() {
        var t = LockTable(holds: [landing(["a.swift", "stack:db"])])
        XCTAssertNil(t.landing(blocking: ["stack:db"], by: a))
        assertGranted(take(&t, ["stack:db"], a))
    }

    func testAPatternIsStoppedByAFileInsideIt() {
        let hold = landing(["Sources/a.swift"])
        let t = LockTable(holds: [hold])
        XCTAssertEqual(t.landing(blocking: ["Sources/**"], by: a), hold)
        XCTAssertNil(t.landing(blocking: ["Tests/**"], by: a))
    }

    /// Else the landing would wait for the agent, and the agent for the landing, for ever.
    func testAnAgentInAHeldFileCanStillEditAndCommit() {
        var t = LockTable()
        assertGranted(take(&t, ["a.swift"], a))
        let hold = landing(["a.swift", "b.swift"])
        t.hold(hold)
        assertGranted(take(&t, ["a.swift"], a))
        XCTAssertTrue(t.blocking(["a.swift"], mode: .exclusive, by: a).isEmpty)
        XCTAssertTrue(t.blocking(["b.swift"], mode: .exclusive, by: a).isEmpty, "the commit guard asks this: a hold never refuses a commit")
        XCTAssertEqual(take(&t, ["b.swift"], a), .landing(hold), "a file it is not in is a new edit")

        guard case .held(let held) = take(&t, ["a.swift"], b) else { return XCTFail("expected held: an agent is named before a landing") }
        XCTAssertEqual(held.map(\.holder), [a])
    }

    func testAnAgentWhoseHandLockCoversAHeldFileCanStillEditIt() {
        var t = LockTable()
        assertGranted(take(&t, ["Sources/**"], a, byHand: true))
        t.hold(landing(["Sources/a.swift"]))
        assertGranted(take(&t, ["Sources/a.swift"], a))
        assertGranted(take(&t, ["Sources/**"], a, byHand: true))
    }

    /// The landing waits for the task's files, so the agent that takes the task over must get into them.
    func testAnAgentThatTakesATaskOverCanFinishItsHeldFile() {
        var t = LockTable()
        assertGranted(take(&t, ["a.swift"], a))
        t.hold(landing(["a.swift"]))
        let next = LockHolder(session: UUID(), agentName: "NewAgent", task: "t1", lane: "main")
        assertGranted(take(&t, ["a.swift"], next))
        XCTAssertEqual(t.entries.map(\.holder), [next])
    }

    func testALockInAnotherLaneDoesNotOpenTheFileOnMain() {
        var t = LockTable()
        var inLane = a
        inLane.lane = "fc/x"
        assertGranted(take(&t, ["a.swift"], inLane))
        let hold = landing(["a.swift"])
        t.hold(hold)
        XCTAssertEqual(take(&t, ["a.swift"], a), .landing(hold))
    }

    func testInTheWayIsEveryMainLaneLockOnTheHeldFiles() {
        var t = LockTable()
        let other = LockHolder(session: UUID(), agentName: "RedFox", task: "t3", lane: "fc/x")
        assertGranted(take(&t, ["a.swift", "free.swift", "stack:db"], a))
        assertGranted(take(&t, ["Sources/**"], b, byHand: true))
        assertGranted(take(&t, ["a.swift"], other))
        XCTAssertTrue(t.inTheWay(of: run).isEmpty, "nothing is landing")
        t.hold(landing(["a.swift", "Sources/x.swift"]))
        XCTAssertEqual(t.inTheWay(of: run).map(\.resource), ["a.swift", "Sources/**"])
        XCTAssertEqual(t.inTheWay(of: run).map(\.holder), [a, b])
        XCTAssertTrue(t.inTheWay(of: UUID()).isEmpty)
    }

    func testARunHasOneHoldAndEndsOnlyItsOwn() {
        let second = landing(["c.swift"], run: UUID())
        var t = LockTable(holds: [landing(["a.swift"]), second])
        let renewed = landing(["b.swift"])
        t.hold(renewed)
        XCTAssertEqual(t.holds, [renewed, second])
        XCTAssertNil(t.landing(blocking: ["a.swift"], by: a))
        XCTAssertEqual(t.endHold(run: run), renewed)
        XCTAssertNil(t.endHold(run: run))
        XCTAssertEqual(t.holds, [second])
        assertGranted(take(&t, ["b.swift"], a))
    }

    func testAHoldIsNeverSettledOrReleasedWithATab() {
        var t = LockTable()
        assertGranted(take(&t, ["a.swift"], a))
        let hold = landing(["a.swift", "b.swift"])
        t.hold(hold)
        _ = t.settle(dirty: ["a.swift"], at: t0 + 1)
        _ = t.settle(dirty: [], at: t0 + 10)
        XCTAssertEqual(t.settle(dirty: [], at: t0 + 10_000).map(\.resource), ["a.swift"])
        XCTAssertEqual(t.holds, [hold])

        _ = t.release(nil, session: a.session)
        _ = t.release(["a.swift", "b.swift"], session: a.session)
        _ = t.release(task: "t1")
        _ = t.carry(from: a.session, to: b)
        XCTAssertEqual(t.holds, [hold])
        XCTAssertEqual(take(&t, ["a.swift"], a), .landing(hold), "its work is committed, so this is a new edit")
    }

    // MARK: Waiting

    func testWaitingForALandingThatWaitsForYouIsRefused() {
        var t = LockTable()
        assertGranted(take(&t, ["a"], a))
        t.hold(landing(["a", "b"]))
        let w = LockWaits()
        XCTAssertEqual(w.deadlock(caller: a, on: ["b"], table: t, now: t0)?.map(\.resource), ["a"])
        XCTAssertNil(w.deadlock(caller: b, on: ["b"], table: t, now: t0), "the landing waits for another agent, which is free to commit")
        XCTAssertNil(w.deadlock(caller: a, on: ["c"], table: t, now: t0))

        var inLane = a
        inLane.lane = "fc/x"
        XCTAssertNil(w.deadlock(caller: inLane, on: ["b"], table: t, now: t0), "a landing stops nobody in another lane")
    }

    func testACircleThroughALandingIsRefused() {
        var t = LockTable()
        assertGranted(take(&t, ["a", "c"], a))
        assertGranted(take(&t, ["b"], b))
        t.hold(landing(["b", "x"]))
        var w = LockWaits()
        w.wait(b, on: ["c"], until: t0 + 90)
        XCTAssertEqual(w.deadlock(caller: a, on: ["x"], table: t, now: t0)?.map(\.resource), ["c"],
                       "the landing waits for BlueLake, which waits for the caller")
        XCTAssertNil(w.deadlock(caller: a, on: ["x"], table: t, now: t0 + 91))

        t.hold(landing(["a", "x"]))
        w.wait(b, on: ["x"], until: t0 + 90)
        XCTAssertEqual(w.deadlock(caller: a, on: ["b"], table: t, now: t0)?.map(\.resource), ["a"],
                       "BlueLake waits for the landing, which waits for the caller")
    }

    /// RedFox, a lane agent, also edits main. Its wait in its own lane closes the circle.
    func testACircleThroughALandingAndAnotherLaneIsRefused() {
        let w1 = LockHolder(session: UUID(), agentName: "RedFox", task: "t3", lane: "main")
        var w1InLane = w1
        w1InLane.lane = "fc/x"
        let vInLane = LockHolder(session: UUID(), agentName: "GreenElk", task: "t4", lane: "fc/x")
        var v = vInLane
        v.lane = "main"
        var t = LockTable()
        assertGranted(take(&t, ["m"], w1))
        assertGranted(take(&t, ["y"], vInLane))
        assertGranted(take(&t, ["c"], a))
        t.hold(landing(["m", "f"]))
        var w = LockWaits()
        w.wait(w1InLane, on: ["y"], until: t0 + 90)
        w.wait(v, on: ["c"], until: t0 + 90)
        XCTAssertEqual(w.deadlock(caller: a, on: ["f"], table: t, now: t0)?.map(\.resource), ["c"])
    }

    func testALandingThatWaitsForTheCallersTaskIsACircle() {
        var t = LockTable()
        assertGranted(take(&t, ["a"], a))
        t.hold(landing(["a", "b"]))
        let next = LockHolder(session: UUID(), agentName: "NewAgent", task: "t1", lane: "main")
        XCTAssertEqual(LockWaits().deadlock(caller: next, on: ["b"], table: t, now: t0)?.map(\.resource), ["a"])
    }

    /// The advice differs, so the answer says whether a landing is in the circle, and which.
    func testACircleNamesTheLandingItGoesThrough() {
        var t = LockTable()
        assertGranted(take(&t, ["a", "c"], a))
        assertGranted(take(&t, ["b", "d"], b))
        let other = landing(["z"], run: UUID()), hold = landing(["a", "x"])
        t.hold(other)
        t.hold(hold)
        var w = LockWaits()
        XCTAssertEqual(w.circle(caller: a, on: ["x"], table: t, now: t0)?.landing, hold)
        XCTAssertNil(w.circle(caller: a, on: ["b"], table: t, now: t0))
        w.wait(b, on: ["c"], until: t0 + 90)
        let agents = w.circle(caller: a, on: ["b"], table: t, now: t0)
        XCTAssertEqual(agents?.mine.map(\.resource), ["c"])
        XCTAssertNil(agents?.landing, "BlueLake alone closes it")
        w.wait(b, on: ["x"], until: t0 + 90)
        let through = w.circle(caller: a, on: ["b"], table: t, now: t0)
        XCTAssertEqual(through?.mine.map(\.resource), ["a"])
        XCTAssertEqual(through?.landing, hold, "BlueLake waits for the landing, and the landing for the caller")
    }
}
