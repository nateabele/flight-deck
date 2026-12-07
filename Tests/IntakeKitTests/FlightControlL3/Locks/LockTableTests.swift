import XCTest
@testable import IntakeKit

final class LockTableTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_790_000_000)
    let a = LockHolder(session: UUID(), agentName: "CopperDuck", task: "t1", lane: "main")
    let b = LockHolder(session: UUID(), agentName: "BlueLake", task: "t2", lane: "main")

    func testAFreeFileIsGrantedAndAHeldOneIsNot() {
        var t = LockTable()
        guard case .granted(let got) = t.take(["a.swift"], mode: .exclusive, by: a, byHand: false, at: t0) else { return XCTFail("expected granted") }
        XCTAssertEqual(got.map(\.resource), ["a.swift"])
        guard case .held(let held) = t.take(["a.swift"], mode: .exclusive, by: b, byHand: false, at: t0) else { return XCTFail("expected held") }
        XCTAssertEqual(held.map(\.holder.agentName), ["CopperDuck"])
        XCTAssertEqual(t.entries.count, 1)
    }

    func testARefusalTakesNothing() {
        var t = LockTable()
        _ = t.take(["a.swift"], mode: .exclusive, by: a, byHand: false, at: t0)
        let out = t.take(["b.swift", "a.swift"], mode: .exclusive, by: b, byHand: false, at: t0)
        guard case .held = out else { return XCTFail("expected held") }
        XCTAssertTrue(t.entries.allSatisfy { $0.holder.session == a.session })
        XCTAssertEqual(t.entries.count, 1)
    }

    func testSharedThenExclusiveIsOneEntry() {
        var t = LockTable()
        _ = t.take(["a.swift"], mode: .shared, by: a, byHand: false, at: t0)
        _ = t.take(["a.swift"], mode: .exclusive, by: a, byHand: false, at: t0.addingTimeInterval(1))
        XCTAssertEqual(t.entries.count, 1)
        XCTAssertEqual(t.entries[0].mode, .exclusive)

        var u = LockTable()
        _ = u.take(["a.swift"], mode: .shared, by: a, byHand: false, at: t0)
        guard case .granted = u.take(["a.swift"], mode: .shared, by: b, byHand: false, at: t0) else { return XCTFail("shared should share") }
        guard case .held(let held) = u.take(["a.swift"], mode: .exclusive, by: a, byHand: false, at: t0) else { return XCTFail("upgrade should be held") }
        XCTAssertEqual(held.map(\.holder.agentName), ["BlueLake"])
        XCTAssertEqual(u.entries.first { $0.holder.session == a.session }?.mode, .shared)
    }

    func testAGlobBlocksAPathInside() {
        var t = LockTable()
        _ = t.take(["Sources/**"], mode: .exclusive, by: a, byHand: false, at: t0)
        XCTAssertEqual(t.blocking(["Sources/x.swift"], mode: .exclusive, by: b).count, 1)
        XCTAssertTrue(t.blocking(["Tests/x.swift"], mode: .exclusive, by: b).isEmpty)
    }

    func testTwoGlobsBlockWhenTheyMightOverlap() {
        var t = LockTable()
        _ = t.take(["Sources/**"], mode: .exclusive, by: a, byHand: false, at: t0)
        XCTAssertEqual(t.blocking(["Sources/Kit/*.swift"], mode: .exclusive, by: b).count, 1)
        XCTAssertEqual(t.blocking(["**/*.swift"], mode: .exclusive, by: b).count, 1)
        XCTAssertTrue(t.blocking(["Tests/**"], mode: .exclusive, by: b).isEmpty)
    }

    func testLanesSeparatePathsButNotTokens() {
        var t = LockTable()
        let other = LockHolder(session: b.session, agentName: "BlueLake", task: "t2", lane: "lane2")
        _ = t.take(["a.swift", "stack:db"], mode: .exclusive, by: a, byHand: false, at: t0)
        XCTAssertTrue(t.blocking(["a.swift"], mode: .exclusive, by: other).isEmpty)
        XCTAssertEqual(t.blocking(["stack:db"], mode: .exclusive, by: other).count, 1)
        XCTAssertEqual(t.blocking(["a.swift"], mode: .exclusive, by: b).count, 1)
    }

    func testTheSameTaskTakesItsOwnLockOver() {
        var t = LockTable()
        let c = LockHolder(session: UUID(), agentName: "NewAgent", task: "t1", lane: "main")
        _ = t.take(["a.swift"], mode: .exclusive, by: a, byHand: false, at: t0)
        guard case .granted = t.take(["a.swift"], mode: .exclusive, by: c, byHand: false, at: t0.addingTimeInterval(3)) else { return XCTFail("expected granted") }
        XCTAssertEqual(t.entries.count, 1)
        XCTAssertEqual(t.entries[0].holder.session, c.session)
    }

    func testSettle() {
        var t = LockTable()
        _ = t.take(["a.swift"], mode: .exclusive, by: a, byHand: false, at: t0)
        XCTAssertTrue(t.settle(dirty: [], at: t0.addingTimeInterval(119)).isEmpty)
        XCTAssertEqual(t.settle(dirty: [], at: t0.addingTimeInterval(120)).map(\.resource), ["a.swift"])
        XCTAssertTrue(t.entries.isEmpty)

        var u = LockTable()
        _ = u.take(["a.swift"], mode: .exclusive, by: a, byHand: false, at: t0)
        XCTAssertTrue(u.settle(dirty: ["a.swift"], at: t0.addingTimeInterval(5)).isEmpty)
        XCTAssertEqual(u.settle(dirty: [], at: t0.addingTimeInterval(6)).count, 1)

        var v = LockTable()
        _ = v.take(["a.swift"], mode: .exclusive, by: a, byHand: false, at: t0)
        _ = v.settle(dirty: ["a.swift"], at: t0.addingTimeInterval(5))
        _ = v.take(["a.swift"], mode: .exclusive, by: a, byHand: false, at: t0.addingTimeInterval(6))
        XCTAssertTrue(v.settle(dirty: [], at: t0.addingTimeInterval(7)).isEmpty)
        XCTAssertEqual(v.entries.count, 1)
    }

    func testHandLocksAndTokensIgnoreSettle() {
        var t = LockTable()
        _ = t.take(["hand.swift"], mode: .exclusive, by: a, byHand: true, at: t0)
        _ = t.take(["stack:db", "Sources/**"], mode: .exclusive, by: a, byHand: false, at: t0)
        XCTAssertTrue(t.settle(dirty: [], at: t0.addingTimeInterval(10_000)).isEmpty)
        XCTAssertEqual(t.entries.count, 3)
    }

    func testReleaseByPathAndByTask() {
        var t = LockTable()
        _ = t.take(["a.swift", "b.swift"], mode: .exclusive, by: a, byHand: false, at: t0)
        _ = t.take(["c.swift"], mode: .exclusive, by: b, byHand: false, at: t0)
        XCTAssertEqual(t.release(["a.swift", "c.swift"], session: a.session).map(\.resource), ["a.swift"])
        XCTAssertEqual(t.release(task: "t2").map(\.resource), ["c.swift"])
        XCTAssertEqual(t.release(nil, session: a.session).map(\.resource), ["b.swift"])
        XCTAssertTrue(t.entries.isEmpty)
    }

    func testCarryMovesEveryLock() {
        var t = LockTable()
        _ = t.take(["a.swift", "b.swift"], mode: .exclusive, by: a, byHand: false, at: t0)
        let c = LockHolder(session: UUID(), agentName: "NewAgent", task: "t1", lane: "main")
        XCTAssertEqual(t.carry(from: a.session, to: c), 2)
        XCTAssertFalse(t.entries.contains { $0.holder.session == a.session })
        XCTAssertEqual(t.entries.filter { $0.holder.session == c.session }.count, 2)
    }

    func testARetakeKeepsAHandLockAHandLockAndItsMode() {
        var t = LockTable()
        _ = t.take(["a.swift"], mode: .exclusive, by: a, byHand: true, at: t0)
        _ = t.take(["a.swift"], mode: .shared, by: a, byHand: false, at: t0.addingTimeInterval(1))
        XCTAssertTrue(t.entries[0].byHand)
        XCTAssertEqual(t.entries[0].mode, .exclusive)
        XCTAssertTrue(t.settle(dirty: [], at: t0.addingTimeInterval(10_000)).isEmpty)
    }

    func testASameTaskTakeoverKeepsAHandLock() {
        var t = LockTable()
        let c = LockHolder(session: UUID(), agentName: "NewAgent", task: "t1", lane: "main")
        _ = t.take(["a.swift"], mode: .exclusive, by: a, byHand: true, at: t0)
        _ = t.take(["a.swift"], mode: .shared, by: c, byHand: false, at: t0.addingTimeInterval(1))
        XCTAssertEqual(t.entries.count, 1)
        XCTAssertEqual(t.entries[0].holder.session, c.session)
        XCTAssertTrue(t.entries[0].byHand)
        XCTAssertEqual(t.entries[0].mode, .exclusive)
    }

    func testCarryMergesWhenTheNewHolderAlreadyHoldsIt() {
        let c = LockHolder(session: UUID(), agentName: "NewAgent", task: "t1", lane: "main")
        var u = LockTable([
            LockEntry(resource: "a.swift", mode: .shared, holder: a, since: t0.addingTimeInterval(10), touchedAt: t0.addingTimeInterval(30), sawDirty: true, byHand: true),
            LockEntry(resource: "a.swift", mode: .exclusive, holder: c, since: t0.addingTimeInterval(20), touchedAt: t0.addingTimeInterval(25), sawDirty: false, byHand: false),
            LockEntry(resource: "b.swift", mode: .exclusive, holder: a, since: t0, touchedAt: t0, sawDirty: false, byHand: false)])
        XCTAssertEqual(u.carry(from: a.session, to: c), 2)
        XCTAssertEqual(u.entries.count, 2)
        let m = u.entries.first { $0.resource == "a.swift" }!
        XCTAssertEqual(m.holder.session, c.session)
        XCTAssertEqual(m.mode, .exclusive)
        XCTAssertTrue(m.byHand)
        XCTAssertTrue(m.sawDirty)
        XCTAssertEqual(m.since, t0.addingTimeInterval(10))
        XCTAssertEqual(m.touchedAt, t0.addingTimeInterval(30))
        XCTAssertEqual(u.carry(from: c.session, to: c), 0)
    }

    func testAMixedTakeWithAThirdPartyBlockerChangesNothing() {
        let third = LockHolder(session: UUID(), agentName: "RedFox", task: "t3", lane: "main")
        var t = LockTable()
        let c = LockHolder(session: UUID(), agentName: "NewAgent", task: "t1", lane: "main")
        _ = t.take(["moved.swift"], mode: .exclusive, by: a, byHand: false, at: t0)
        _ = t.take(["theirs.swift"], mode: .exclusive, by: third, byHand: false, at: t0)
        let before = t
        guard case .held(let held) = t.take(["moved.swift", "free.swift", "theirs.swift"], mode: .exclusive, by: c, byHand: false, at: t0.addingTimeInterval(5)) else { return XCTFail("expected held") }
        XCTAssertEqual(held.map(\.resource), ["theirs.swift"])
        XCTAssertEqual(t, before)
    }
}
