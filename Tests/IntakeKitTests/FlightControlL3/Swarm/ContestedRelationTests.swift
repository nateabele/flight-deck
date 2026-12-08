import XCTest
import IntakeKit

/// Spec §7.5: contested is a relation, not a status — an agent is contested when it was refused a
/// file another agent still holds, or when it said BLOCKED: on one.
final class ContestedRelationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private let held = [HeldReservation(pattern: "Sources/*.swift", holder: "GreenFox",
                                        since: Date(timeIntervalSince1970: 1_790_000_000 - 360), waiters: ["BlueLake"])]
    private let notWaited = [HeldReservation(pattern: "Sources/*.swift", holder: "GreenFox",
                                             since: Date(timeIntervalSince1970: 1_790_000_000 - 360), waiters: [])]
    private let block = GuardBlock(file: "Sources/Foo.swift", pattern: "Sources/*.swift", holder: "GreenFox",
                                   message: "Flight Deck: Sources/*.swift is being edited by GreenFox (task t-1), who has not committed it yet.")

    func testARecentGuardBlockIsAContestNamingTheHolderAndSince() {
        let c = ContestedRelation.contest(agent: "BlueLake",
                                          signals: SessionSignals(guardBlock: block, guardBlockAt: now - 30),
                                          reservations: held, now: now)
        XCTAssertEqual(c, Contest(file: "Sources/Foo.swift", holder: "GreenFox", heldSince: held[0].since,
                                  message: block.message, at: now - 30))
    }

    private func contest(_ signals: SessionSignals, _ held: [HeldReservation], agent: String = "BlueLake") -> Contest? {
        ContestedRelation.contest(agent: agent, signals: signals, reservations: held, now: now)
    }
    private var refused: SessionSignals { SessionSignals(guardBlock: block, guardBlockAt: now - 30) }

    func testAFreedFileIsNoLongerContested() {
        XCTAssertNotNil(contest(refused, held))
        XCTAssertNil(contest(refused, []), "freed")
        XCTAssertNil(contest(refused, [HeldReservation(pattern: "Tests/*.swift", holder: "GreenFox", since: now - 360, waiters: [])]),
                     "its holder has other files")
        let said = SessionSignals(blocked: "Sources/Foo.swift is taken", blockedAt: now - 30)
        XCTAssertNotNil(contest(said, notWaited))
        XCTAssertNil(contest(said, []))
    }

    /// The lock service knows who waits, and for how long: no clock and no path decides here.
    func testARefusedAgentIsContestedWhileItWaitsAndNoLonger() {
        XCTAssertNil(contest(refused, notWaited), "it moved on")
        XCTAssertNil(contest(refused, held, agent: "RedStone"), "another agent waits")
        let old = HeldReservation(pattern: "Sources/*.swift", holder: "GreenFox", since: now - 9_000, waiters: ["BlueLake"])
        XCTAssertNotNil(contest(SessionSignals(guardBlock: block, guardBlockAt: now - 3_000), [old]), "it waits still")
    }

    /// Freed, and taken again since: that lock has refused nobody yet.
    func testALockTakenAfterTheRefusalDidNotCauseIt() {
        for holder in ["GreenFox", "RedStone"] {
            XCTAssertNil(contest(refused, [HeldReservation(pattern: "Sources/*.swift", holder: holder, since: now - 10, waiters: ["BlueLake"])]))
        }
    }

    /// A hand-off moves the lock and keeps its age.
    func testAHandedOverLockStillContestsUnderItsNewHolder() {
        func to(_ holder: String) -> Contest? {
            contest(refused, [HeldReservation(pattern: "Sources/*.swift", holder: holder, since: now - 360, waiters: ["BlueLake"])])
        }
        XCTAssertEqual(to("RedStone")?.holder, "RedStone")
        XCTAssertNil(to("BlueLake"), "to the refused agent itself")
    }

    /// `lock wait 'Sources/**'`: the lock it was first told of is freed, and another in there is not.
    func testAnAgentThatWaitsForAWholeFolderIsContestedByWhatIsLeftInIt() {
        let block = GuardBlock(file: "Sources/**", pattern: "Sources/a.swift", holder: "GreenFox", message: "m")
        let left = HeldReservation(pattern: "Sources/b.swift", holder: "RedStone", since: now - 360, waiters: ["BlueLake"])
        let c = contest(SessionSignals(guardBlock: block, guardBlockAt: now - 30), [left])
        XCTAssertEqual(c?.file, "Sources/b.swift")
        XCTAssertEqual(c?.holder, "RedStone")
    }

    func testOfTwoLocksItWaitsForTheRefusalNamesTheOneThatRefusedIt() {
        let other = HeldReservation(pattern: "Sources/Foo.swift", holder: "RedStone", since: now - 360, waiters: ["BlueLake"])
        XCTAssertEqual(contest(refused, [other] + held)?.holder, "GreenFox")
    }

    func testAPlainPathCoversOnlyItself() {
        let plain = HeldReservation(pattern: "a.swift", holder: "X", since: nil)
        XCTAssertTrue(plain.covers(file: "a.swift"))
        for other in ["a.swift\n", "b/a.swift", "a_swift", "A.swift"] { XCTAssertFalse(plain.covers(file: other), other.debugDescription) }
    }

    func testBlockedOnAFileAnotherAgentHolds() {
        let c = ContestedRelation.contest(agent: "BlueLake",
                                          signals: SessionSignals(blocked: "need Sources/Foo.swift, it is reserved", blockedAt: now),
                                          reservations: held, now: now)
        XCTAssertEqual(c?.file, "Sources/Foo.swift")
        XCTAssertEqual(c?.holder, "GreenFox")
        XCTAssertEqual(c?.message, "BLOCKED: need Sources/Foo.swift, it is reserved")
    }

    func testBlockedOnSomethingElseIsNotContested() {
        XCTAssertNil(ContestedRelation.contest(agent: "BlueLake",
                                               signals: SessionSignals(blocked: "the API key is missing", blockedAt: now),
                                               reservations: held, now: now))
    }

    func testAnAgentIsNeverContestedByItself() {
        XCTAssertNil(ContestedRelation.contest(agent: "GreenFox",
                                               signals: SessionSignals(blocked: "Sources/Foo.swift", blockedAt: now),
                                               reservations: held, now: now))
    }

    func testGlob() {
        XCTAssertTrue(Glob.matches("Sources/*.swift", "Sources/Foo.swift"))
        XCTAssertFalse(Glob.matches("Sources/*.swift", "Sources/Sub/Foo.swift"))
        XCTAssertTrue(Glob.matches("Sources/**", "Sources/Sub/Foo.swift"))
        XCTAssertTrue(Glob.matches("a?.c", "ab.c"))
        XCTAssertTrue(Glob.matches("x.swift", "x.swift"))
        XCTAssertFalse(Glob.matches("x.swift", "xxswift"), "a dot is literal")
    }

    func testHeldReservationCoversByExactPathOrGlob() {
        let r = HeldReservation(pattern: "Sources/*.swift", holder: "GreenFox", since: nil)
        XCTAssertTrue(r.covers(file: "Sources/Foo.swift"))
        XCTAssertFalse(r.covers(file: "Tests/Foo.swift"))
        XCTAssertTrue(HeldReservation(pattern: "a.swift", holder: "X", since: nil).covers(file: "a.swift"))
    }
}
