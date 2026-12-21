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

    /// One path in two checkouts is two files. A token is one thing, whatever the lane.
    func testOneSessionsLocksInTwoLanesAreTwo() {
        var t = LockTable()
        var inLane = a
        inLane.lane = "fc/x"
        _ = t.take(["a.swift", "stack:db"], mode: .exclusive, by: a, byHand: false, at: t0)
        _ = t.take(["a.swift", "stack:db"], mode: .exclusive, by: inLane, byHand: false, at: t0 + 5)
        XCTAssertEqual(t.entries.filter { $0.resource == "a.swift" }.map(\.holder), [a, inLane])
        XCTAssertEqual(t.entries.filter { $0.resource == "a.swift" }.map(\.touchedAt), [t0, t0 + 5])
        XCTAssertEqual(t.entries.filter { $0.resource == "stack:db" }.count, 1)

        let c = LockHolder(session: UUID(), agentName: "NewAgent", task: "t1", lane: "fc/x")
        _ = t.take(["a.swift"], mode: .exclusive, by: c, byHand: false, at: t0 + 6)
        XCTAssertEqual(t.carry(from: a.session, to: c), 2)
        XCTAssertEqual(Set(t.entries.filter { $0.resource == "a.swift" }.map(\.holder.lane)), ["main", "fc/x"], "a carried lock stays in its checkout")
        XCTAssertEqual(t.entries.count, 3)
        XCTAssertTrue(t.entries.allSatisfy { $0.holder.session == c.session })
    }

    func testTheSameTaskTakesItsOwnLockOver() {
        var t = LockTable()
        let c = LockHolder(session: UUID(), agentName: "NewAgent", task: "t1", lane: "main")
        _ = t.take(["a.swift"], mode: .exclusive, by: a, byHand: false, at: t0)
        guard case .granted = t.take(["a.swift"], mode: .exclusive, by: c, byHand: false, at: t0.addingTimeInterval(3)) else { return XCTFail("expected granted") }
        XCTAssertEqual(t.entries.count, 1)
        XCTAssertEqual(t.entries[0].holder.session, c.session)
    }

    /// Reads `path` as dirty or clean at each time, and says when, if ever, the lock was freed.
    private func freedAt(_ readings: [(TimeInterval, Bool)], retakeAt: TimeInterval? = nil) -> TimeInterval? {
        var t = LockTable()
        _ = t.take(["a.swift"], mode: .exclusive, by: a, byHand: false, at: t0)
        var retake = retakeAt
        for (at, dirty) in readings {
            if let r = retake, r <= at { _ = t.take(["a.swift"], mode: .exclusive, by: a, byHand: false, at: t0 + r); retake = nil }
            if !t.settle(dirty: dirty ? ["a.swift"] : [], at: t0 + at).isEmpty { return at }
        }
        return nil
    }

    func testACommitTakesTwoCleanReadingsFiveSecondsApart() {
        XCTAssertNil(freedAt([(5, true), (6, false)]), "one clean reading may be a stash")
        XCTAssertNil(freedAt([(5, true), (6, false), (8, false), (10.9, false)]))
        XCTAssertEqual(freedAt([(5, true), (6, false), (8, false), (11, false)]), 11)
    }

    /// A slow reading counts from its answer: one asked before that is not a second reading.
    func testReadingsThatOverlapAreNotTwo() {
        var t = LockTable()
        _ = t.take(["a.swift"], mode: .exclusive, by: a, byHand: false, at: t0)
        _ = t.settle(dirty: ["a.swift"], at: t0 + 1)
        XCTAssertTrue(t.settle(dirty: [], at: t0 + 2, until: t0 + 11).isEmpty)
        XCTAssertTrue(t.settle(dirty: [], at: t0 + 8, until: t0 + 12).isEmpty)
        XCTAssertEqual(t.settle(dirty: [], at: t0 + 16, until: t0 + 17).count, 1)
    }

    func testAStashPoppedInsideFiveSecondsFreesNothing() {
        XCTAssertNil(freedAt([(5, true), (6, false), (9, true), (12, false), (16, false)]), "the dirty reading starts the count again")
        XCTAssertEqual(freedAt([(5, true), (6, false), (9, true), (12, false), (17, false)]), 17)
    }

    func testARetakeStartsTheCountAgain() {
        XCTAssertNil(freedAt([(5, true), (6, false), (12, false), (18, false)], retakeAt: 7), "and the 120 s count with it")
        XCTAssertNil(freedAt([(5, true), (6, false), (12, true), (13, false), (17, false)], retakeAt: 7))
        XCTAssertEqual(freedAt([(5, true), (6, false), (12, true), (13, false), (18, false)], retakeAt: 7), 18)
    }

    func testANeverDirtyFileTakesTwoReadingsAndTwoMinutes() {
        XCTAssertNil(freedAt([(20, false), (119, false)]))
        XCTAssertEqual(freedAt([(20, false), (119, false), (120, false)]), 120)
        XCTAssertNil(freedAt([(119, false), (120, false), (123, false)]))
        XCTAssertEqual(freedAt([(119, false), (124, false)]), 124)
        XCTAssertNil(freedAt([(500, false)]), "two minutes and one reading")
    }

    func testACarriedLockStartsTheCountAgain() {
        let c = LockHolder(session: UUID(), agentName: "NewAgent", task: "t1", lane: "main")
        var t = LockTable()
        _ = t.take(["a.swift"], mode: .exclusive, by: a, byHand: false, at: t0)
        _ = t.settle(dirty: ["a.swift"], at: t0 + 5)
        _ = t.settle(dirty: [], at: t0 + 6)
        _ = t.carry(from: a.session, to: c)
        XCTAssertTrue(t.settle(dirty: [], at: t0 + 20).isEmpty)
        XCTAssertEqual(t.settle(dirty: [], at: t0 + 25).count, 1)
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

    /// A `*`, `?`, `:` or `/` with a mark joined to it (a keycap emoji, an accent) is another character:
    /// it makes no glob and no token, as it does not to `Glob` or the lock service.
    func testNonASCIINamesAreGlobsAndTokensOnlyByRealWildcardsAndColons() {
        let plain = ["日本語/ファイル.swift", "Straße/naïve.swift", "e\u{301}te\u{301}.swift", "🧑‍🚀/🇫🇷.md", "*\u{FE0F}\u{20E3}.swift", "a?\u{301}.swift",
                     "full＊width？.swift", "full：width.swift", "a:\u{301}b.swift", ""]
        for path in plain {
            XCTAssertFalse(LockTable.isGlob(path), path)
            XCTAssertFalse(LockTable.isToken(path), path)
        }
        for glob in ["日本語/*.swift", "Straße/?.swift", "🧑‍🚀*", "é**/*\u{FE0F}\u{20E3}"] { XCTAssertTrue(LockTable.isGlob(glob), glob) }
        for token in ["stack:db", "段:データ", "🧑‍🚀:a/b", "/\u{301}x:y"] { XCTAssertTrue(LockTable.isToken(token), token) }
        for path in ["日本語/a:b.swift", "/x:y", "é/ü:ö"] { XCTAssertFalse(LockTable.isToken(path), path) }
    }

    /// A file with such a name is freed when it is committed, as any file is.
    func testACommittedFileWithANonASCIINameIsFreed() {
        for path in ["日本語/ファイル.swift", "*\u{FE0F}\u{20E3}.swift", "a:\u{301}b.swift"] {
            var t = LockTable()
            _ = t.take([path], mode: .exclusive, by: a, byHand: false, at: t0)
            XCTAssertEqual(t.blocking([path], mode: .exclusive, by: b).count, 1, path)
            XCTAssertEqual(t.blocking(["other/" + path], mode: .exclusive, by: b).count, 0, path)
            _ = t.settle(dirty: [path], at: t0)
            _ = t.settle(dirty: [], at: t0 + 10)
            XCTAssertEqual(t.settle(dirty: [], at: t0 + 20).map(\.resource), [path])
        }
    }
}
