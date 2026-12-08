import XCTest
import IntakeKit

final class AgentLeasePolicyTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func quiet(working: Bool = false, dialog: Bool = false, exempt: Bool = false,
                       tab: Bool = true, dead: Bool = false, at: Date? = nil) -> LeaseReading {
        LeaseReading(tabExists: tab, processDead: dead, working: working, atDialog: dialog,
                     exempt: exempt, transcriptAt: at)
    }

    /// A state whose transcript baseline is already set, so quiet readings are not growth.
    private func baselined() -> LeaseState {
        var s = LeaseState(task: "t-1")
        _ = AgentLeasePolicy.step(&s, quiet(at: t0), elapsed: 0)
        return s
    }

    /// One reading of 20 s, delivering the nudge when it is due.
    private func stepNudging(_ s: inout LeaseState, _ r: LeaseReading) -> (verdict: LeaseVerdict, nudged: Bool) {
        let verdict = AgentLeasePolicy.step(&s, r, elapsed: 20)
        let due = AgentLeasePolicy.nudgeDue(s, r)
        if due { AgentLeasePolicy.nudgeDelivered(&s) }
        return (verdict, due)
    }

    func testTheSilentLadder() {
        var s = baselined()
        var nudgedAt: [Int] = []
        var seconds = 0
        while seconds < 3_600 {
            seconds += 20
            let (v, nudged) = stepNudging(&s, quiet(at: t0))
            if nudged { nudgedAt.append(seconds) }
            switch seconds {
            case ..<1_800: XCTAssertEqual(v, .live, "at \(seconds)")
            case 1_800..<3_600: XCTAssertEqual(v, .stalled("silent for 30 minutes", alert: true), "at \(seconds)")
            default: XCTAssertEqual(v, .reclaim("silent for 60 minutes"))
            }
        }
        XCTAssertEqual(nudgedAt, [900])
    }

    func testAWorkingAgentIsNeverReclaimed() {
        var s = baselined()
        var firstStalled: Int?
        for i in 1...1_800 { // 10 hours at 20 s
            let v = AgentLeasePolicy.step(&s, quiet(working: true, at: t0), elapsed: 20)
            switch v {
            case .live: break
            case .stalled(let why, _):
                if firstStalled == nil { firstStalled = i * 20 }
                XCTAssertEqual(why, "no output for 60 minutes, still running")
            default: XCTFail("working agent got \(v) at \(i * 20)")
            }
        }
        XCTAssertEqual(firstStalled, 3_600)
    }

    func testAnyOutputResetsEveryClock() {
        var s = baselined()
        for _ in 0..<179 { _ = AgentLeasePolicy.step(&s, quiet(at: t0), elapsed: 20) } // 3,580
        XCTAssertEqual(s.silent, 3_580)
        let v = AgentLeasePolicy.step(&s, quiet(at: t0.addingTimeInterval(5)), elapsed: 20)
        XCTAssertEqual(v, .live)
        XCTAssertEqual(s.silent, 0)
        XCTAssertEqual(s.noOutput, 0)
        XCTAssertEqual(s.gone, 0)
        XCTAssertFalse(s.nudged)
        // A dead process whose output keeps growing never reclaims.
        var d = baselined()
        for i in 1...600 {
            let v = AgentLeasePolicy.step(&d, quiet(dead: true, at: t0.addingTimeInterval(Double(i))), elapsed: 20)
            if case .reclaim = v { XCTFail("reclaimed a dead process that was still writing") }
        }
    }

    func testAnExemptAgentIsNeverReclaimed() {
        var s = baselined()
        for i in 1...1_800 {
            let v = AgentLeasePolicy.step(&s, quiet(exempt: true, at: t0), elapsed: 20)
            XCTAssertEqual(v, .live, "at \(i * 20)")
        }
        XCTAssertEqual(s.silent, 0)
        XCTAssertEqual(s.gone, 0)
    }

    func testAnAgentAtADialogIsNeverReclaimed() {
        var s = baselined()
        for i in 1...1_800 {
            let v = AgentLeasePolicy.step(&s, quiet(dialog: true, at: t0), elapsed: 20)
            if i * 20 < 1_800 { XCTAssertEqual(v, .live, "at \(i * 20)") }
            else { XCTAssertEqual(v, .stalled("waiting at a dialog for 30 minutes", alert: true), "at \(i * 20)") }
        }
    }

    func testGoneForTwoMinutes() {
        var s = baselined()
        for _ in 0..<5 { _ = AgentLeasePolicy.step(&s, quiet(tab: false, at: t0), elapsed: 20) } // 100
        XCTAssertEqual(AgentLeasePolicy.step(&s, quiet(tab: false, at: t0), elapsed: 0), .grace)
        XCTAssertEqual(AgentLeasePolicy.step(&s, quiet(tab: false, at: t0), elapsed: 20), .reclaim("its tab closed"))

        var p = baselined()
        for _ in 0..<5 { _ = AgentLeasePolicy.step(&p, quiet(dead: true, at: t0), elapsed: 20) }
        XCTAssertEqual(AgentLeasePolicy.step(&p, quiet(dead: true, at: t0), elapsed: 0), .grace)
        XCTAssertEqual(AgentLeasePolicy.step(&p, quiet(dead: true, at: t0), elapsed: 20), .reclaim("its process ended"))

        var r = baselined()
        for _ in 0..<5 { _ = AgentLeasePolicy.step(&r, quiet(tab: false, at: t0), elapsed: 20) }
        _ = AgentLeasePolicy.step(&r, quiet(at: t0), elapsed: 20)
        XCTAssertEqual(r.gone, 0)
        XCTAssertEqual(AgentLeasePolicy.step(&r, quiet(tab: false, at: t0), elapsed: 20), .grace)
    }

    func testOneLongGapCountsAsOneStep() {
        var s = baselined()
        _ = AgentLeasePolicy.step(&s, quiet(at: t0), elapsed: 28_800)
        XCTAssertEqual(s.silent, 60)
        _ = AgentLeasePolicy.step(&s, quiet(at: t0), elapsed: -50)
        XCTAssertEqual(s.silent, 60)
    }

    func testAtMostThreeNudgesPerClaim() {
        var s = baselined()
        var nudges = 0
        for spell in 1...4 {
            for _ in 0..<50 { // 1,000 s of silence
                if stepNudging(&s, quiet(at: s.transcriptAt)).nudged { nudges += 1 }
            }
            _ = AgentLeasePolicy.step(&s, quiet(at: t0.addingTimeInterval(Double(spell))), elapsed: 20)
        }
        XCTAssertEqual(nudges, 3)
        XCTAssertEqual(s.nudges, 3)
    }

    func testTheFirstReadingWithADateIsGrowthAndARestoredDateIsNot() {
        var fresh = LeaseState(task: "t-2")
        fresh.silent = 500
        XCTAssertEqual(AgentLeasePolicy.step(&fresh, quiet(at: t0), elapsed: 20), .live)
        XCTAssertEqual(fresh.silent, 0)
        XCTAssertEqual(fresh.transcriptAt, t0)

        var restored = LeaseState(task: "t-2")
        restored.transcriptAt = t0
        restored.silent = 500
        _ = AgentLeasePolicy.step(&restored, quiet(at: t0), elapsed: 20)
        XCTAssertEqual(restored.silent, 520)

        // A nil reading after a known date is not growth.
        _ = AgentLeasePolicy.step(&restored, quiet(at: nil), elapsed: 20)
        XCTAssertEqual(restored.silent, 540)
        XCTAssertEqual(restored.transcriptAt, t0)
    }

    // MARK: fix round 1

    /// Steps `count` readings of 20 s and returns every verdict.
    private func run(_ s: inout LeaseState, _ r: LeaseReading, count: Int) -> [LeaseVerdict] {
        (0..<count).map { _ in AgentLeasePolicy.step(&s, r, elapsed: 20) }
    }

    func testTimeAtADialogNeverCountsTowardReclaim() {
        var s = baselined()
        _ = run(&s, quiet(dialog: true, at: t0), count: 360) // 2 h at a dialog
        var nudgedAt: Int?
        var reclaimedAt: Int?
        for i in 1...200 { // then idle
            let (v, nudged) = stepNudging(&s, quiet(at: t0))
            if nudged, nudgedAt == nil { nudgedAt = i * 20 }
            if case .reclaim = v, reclaimedAt == nil { reclaimedAt = i * 20 }
        }
        XCTAssertEqual(nudgedAt, 900)
        XCTAssertEqual(reclaimedAt, 3_600)
    }

    func testADialogAfterIdleTimeIsLiveAtOnce() {
        var s = baselined()
        _ = run(&s, quiet(at: t0), count: 120) // 40 min idle
        XCTAssertEqual(AgentLeasePolicy.step(&s, quiet(dialog: true, at: t0), elapsed: 20), .live)
    }

    func testExemptTimeNeverCountsTowardTheNoOutputStall() {
        var s = baselined()
        _ = run(&s, quiet(exempt: true, at: t0), count: 900) // 5 h
        XCTAssertEqual(AgentLeasePolicy.step(&s, quiet(working: true, at: t0), elapsed: 20), .live)
    }

    func testDialogTimeNeverCountsTowardTheNoOutputStall() {
        var s = baselined()
        _ = run(&s, quiet(dialog: true, at: t0), count: 360) // 2 h
        XCTAssertEqual(AgentLeasePolicy.step(&s, quiet(working: true, at: t0), elapsed: 20), .live)
    }

    func testAnAgentFlappingBetweenWorkingAndIdleIsNeverJudged() {
        var s = baselined()
        for i in 0..<1_800 { // 10 h, one reading every 20 s
            let v = AgentLeasePolicy.step(&s, quiet(working: i % 2 == 0, at: t0), elapsed: 20)
            XCTAssertEqual(v, .live, "at reading \(i)")
        }
        XCTAssertEqual(s.nudges, 0)
    }

    func testAnExemptAgentWithNoTabOrADeadProcessStaysLive() {
        var a = baselined()
        XCTAssertTrue(run(&a, quiet(exempt: true, tab: false, at: t0), count: 600).allSatisfy { $0 == .live })
        var b = baselined()
        XCTAssertTrue(run(&b, quiet(exempt: true, dead: true, at: t0), count: 600).allSatisfy { $0 == .live })
    }

    func testWorkingForHoursThenIdleTakesAFullHourToReclaim() {
        var s = baselined()
        _ = run(&s, quiet(working: true, at: t0), count: 900) // 5 h
        var reclaimedAt: Int?
        for i in 1...200 {
            if case .reclaim = stepNudging(&s, quiet(at: t0)).verdict, reclaimedAt == nil {
                reclaimedAt = i * 20
            }
        }
        XCTAssertEqual(reclaimedAt, 3_600)
    }

    func testLeaseStateKeepsDialogAcrossEncodingAndReadsOldClaims() throws {
        var s = LeaseState(task: "t-9")
        s.dialog = 400; s.silent = 20; s.nudges = 2; s.transcriptAt = t0
        let back = try JSONDecoder().decode(LeaseState.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back, s)
        let old = #"{"task":"t-9","silent":5,"noOutput":6,"gone":0,"nudges":1,"nudged":true}"#
        let decoded = try JSONDecoder().decode(LeaseState.self, from: Data(old.utf8))
        XCTAssertEqual(decoded.dialog, 0)
        XCTAssertEqual(decoded.noOutput, 6)
        XCTAssertTrue(decoded.nudged)
    }

    // MARK: A task is taken for silence only after a delivered nudge (R1)

    private func reclaimed(_ verdicts: [LeaseVerdict]) -> Bool {
        verdicts.contains { if case .reclaim = $0 { true } else { false } }
    }

    private func reading(working: Bool = false, dead: Bool = false, reachable: Bool = true, limited: String? = nil,
                         failing: Bool = false, at: Date? = nil) -> LeaseReading {
        LeaseReading(tabExists: true, processDead: dead, working: working, atDialog: false, exempt: false, transcriptAt: at ?? t0,
                     reachable: reachable, limited: limited, failing: failing)
    }

    func testSilenceWithNoDeliveredNudgeNeverTakesATask() {
        var s = baselined()
        let verdicts = run(&s, quiet(at: t0), count: 1_800) // 10 h
        XCTAssertFalse(reclaimed(verdicts))
        XCTAssertEqual(verdicts.last, .stalled("silent for 30 minutes", alert: true))
        XCTAssertEqual(s.nudges, 0)
        XCTAssertTrue(AgentLeasePolicy.nudgeDue(s, quiet(at: t0)), "still owed, however long it has been silent")
    }

    func testALateNudgeGivesTheAgentItsFull45Minutes() {
        var s = baselined()
        _ = run(&s, quiet(at: t0), count: 360) // 2 h
        AgentLeasePolicy.nudgeDelivered(&s)
        XCTAssertFalse(reclaimed(run(&s, quiet(at: t0), count: 134))) // 2,680
        XCTAssertEqual(run(&s, quiet(at: t0), count: 1), [.reclaim("silent for 60 minutes")])
    }

    /// The third nudge gets its 45 minutes too; a fourth spell, with none left, gets the hour.
    func testTheLastNudgeIsNotAShortcut() {
        var s = baselined()
        s.nudges = 2
        _ = run(&s, quiet(at: t0), count: 360)
        AgentLeasePolicy.nudgeDelivered(&s)
        XCTAssertEqual(s.nudges, 3)
        XCTAssertFalse(reclaimed(run(&s, quiet(at: t0), count: 134)))

        _ = run(&s, quiet(at: t0 + 1), count: 1) // it spoke
        XCTAssertFalse(s.nudged)
        XCTAssertFalse(reclaimed(run(&s, quiet(at: t0 + 1), count: 179)))
        XCTAssertEqual(run(&s, quiet(at: t0 + 1), count: 1), [.reclaim("silent for 60 minutes")])
    }

    /// An earlier spell's nudge says nothing about this one.
    func testANewSpellForgetsTheNudgesClock() {
        var s = baselined()
        _ = run(&s, quiet(at: t0), count: 45)
        AgentLeasePolicy.nudgeDelivered(&s)
        _ = run(&s, quiet(at: t0), count: 100)
        _ = run(&s, quiet(working: true, at: t0), count: 1)
        XCTAssertFalse(s.nudged)
        XCTAssertEqual(s.sinceNudge, 0)
        XCTAssertFalse(reclaimed(run(&s, quiet(at: t0), count: 360)))
    }

    // MARK: An agent that cannot be reached, or is not known to be idle (I1, I3, I4)

    func testAnUnreachableAgentShowsStalledButIsNeitherNudgedNorReclaimed() {
        var s = baselined()
        s.nudges = 3 // even with every nudge spent
        let away = reading(reachable: false)
        let verdicts = run(&s, away, count: 1_800)
        XCTAssertFalse(reclaimed(verdicts))
        XCTAssertEqual(verdicts.last, .stalled("silent for 30 minutes", alert: true))
        s.nudges = 0
        XCTAssertFalse(AgentLeasePolicy.nudgeDue(s, away))
        XCTAssertTrue(AgentLeasePolicy.nudgeDue(s, reading()))
    }

    /// Time when it could not be reached is not time it had to answer the nudge.
    func testUnreachableTimeDoesNotCountTowardTheNudgesClock() {
        var s = baselined()
        _ = run(&s, reading(), count: 45)
        AgentLeasePolicy.nudgeDelivered(&s)
        _ = run(&s, reading(reachable: false), count: 360)
        XCTAssertFalse(reclaimed(run(&s, reading(), count: 134)))
        XCTAssertTrue(reclaimed(run(&s, reading(), count: 1)))
    }

    // MARK: Out of usage, or its requests failing (I5)

    func testAnAgentOutOfUsageIsStalledAtOnceWithNoAlertAndKeepsItsTask() {
        var s = baselined()
        s.nudges = 3
        let out = reading(limited: "out of usage until 3:40 PM")
        let verdicts = run(&s, out, count: 1_800)
        XCTAssertTrue(verdicts.allSatisfy { $0 == .stalled("out of usage until 3:40 PM", alert: false) })
        XCTAssertFalse(AgentLeasePolicy.nudgeDue(s, out))
        XCTAssertEqual(AgentLeasePolicy.step(&s, reading(), elapsed: 20), .live, "its clocks start when the limit ends")
    }

    /// An account near its limit still serves the turn it is in.
    func testAnAgentWorkingNearItsLimitIsLive() {
        var s = baselined()
        XCTAssertTrue(run(&s, reading(working: true, limited: "out of usage"), count: 1_800).allSatisfy { $0 == .live })
    }

    func testFailingRequestsShowAt10MinutesAlertAt30AndKeepTheTask() {
        var s = baselined()
        s.nudges = 3
        for i in 1...1_800 {
            let v = AgentLeasePolicy.step(&s, reading(failing: true), elapsed: 20)
            switch i * 20 {
            case ..<600: XCTAssertEqual(v, .live, "at \(i * 20)")
            case 600..<1_800: XCTAssertEqual(v, .stalled("its requests keep failing", alert: false), "at \(i * 20)")
            default: XCTAssertEqual(v, .stalled("its requests keep failing", alert: true), "at \(i * 20)")
            }
            XCTAssertFalse(AgentLeasePolicy.nudgeDue(s, reading(failing: true)))
        }
    }

    /// A retry clears the error, writes to the transcript, works for a while and fails again.
    func testARetryThatFailsAgainIsNotOutput() {
        var s = baselined()
        var last: LeaseVerdict = .live
        for round in 1...10 { // 5 minutes a round
            let at = t0 + Double(round)
            _ = run(&s, reading(at: at), count: 1)                            // the retry is typed
            _ = run(&s, reading(working: true, at: at), count: 9)             // claude's own retries
            last = run(&s, reading(failing: true, at: at + 0.5), count: 5).last ?? .live
            if round == 1 { XCTAssertEqual(last, .live) }
            if round == 3 { XCTAssertEqual(last, .stalled("its requests keep failing", alert: false)) }
        }
        XCTAssertEqual(last, .stalled("its requests keep failing", alert: true))
    }

    func testAnAgentWhoseRequestsWorkAgainIsLive() {
        // Its turn ended with no error.
        var ended = baselined()
        _ = run(&ended, reading(failing: true), count: 60)
        XCTAssertEqual(run(&ended, reading(at: t0 + 1), count: 2).last, .live)
        XCTAssertEqual(ended.failing, 0)
        // It has worked longer than any retry lasts. Codex's error stands until a turn ends well.
        var working = baselined()
        _ = run(&working, reading(failing: true), count: 60)
        XCTAssertEqual(run(&working, reading(working: true, failing: true, at: t0 + 1), count: 15).last, .live)
        XCTAssertEqual(working.failing, 0)
    }

    /// A reading taken as the task goes back (no time passed) already shows the error.
    func testAnErrorThatJustStoodStopsAReclaim() {
        var s = baselined()
        s.nudges = 3
        XCTAssertTrue(reclaimed(run(&s, reading(), count: 180)))
        if case .reclaim = AgentLeasePolicy.step(&s, reading(failing: true), elapsed: 0) { XCTFail("reclaimed a failing agent") }
    }

    // MARK: A clock set back (M1)

    func testTheGraceIsTheReadingsNotTheClocks() {
        var s = baselined()
        XCTAssertEqual(AgentLeasePolicy.step(&s, quiet(dead: true, at: t0), elapsed: -3_600), .grace)
    }

    func testTheNewClocksSurviveEncoding() throws {
        var s = LeaseState(task: "t-9")
        s.sinceNudge = 40; s.failing = 700; s.errorFree = 20
        XCTAssertEqual(try JSONDecoder().decode(LeaseState.self, from: JSONEncoder().encode(s)), s)
    }

    // MARK: What outranks what (N2)

    private func troubled(tab: Bool = true, dead: Bool = false, dialog: Bool = false, working: Bool = false,
                          limited: Bool, failing: Bool) -> LeaseReading {
        LeaseReading(tabExists: tab, processDead: dead, working: working, atDialog: dialog, exempt: false, transcriptAt: t0,
                     reachable: true, limited: limited ? "out of usage" : nil, failing: failing)
    }

    /// Whatever its account says, a closed tab or an ended process has two minutes.
    func testAGoneAgentFollowsTheTwoMinuteRuleWhateverItsAccountSays() {
        for (limited, failing) in [(true, false), (false, true), (true, true)] {
            for (tab, why) in [(false, "its tab closed"), (true, "its process ended")] {
                var s = baselined()
                // In trouble for an hour first, as a failing spell in progress would be.
                _ = run(&s, troubled(limited: limited, failing: failing), count: 180)
                let gone = troubled(tab: tab, dead: tab, limited: limited, failing: failing)
                XCTAssertEqual(run(&s, gone, count: 6), Array(repeating: .grace, count: 5) + [.reclaim(why)],
                               "limited \(limited), failing \(failing), \(why)")
            }
        }
    }

    /// A question waits for the person, whatever its account says.
    func testAnAgentAtADialogIsStalledAndAlertsWhateverItsAccountSays() {
        for (limited, failing) in [(true, false), (false, true), (true, true)] {
            var s = baselined()
            let verdicts = run(&s, troubled(dialog: true, limited: limited, failing: failing), count: 90)
            XCTAssertEqual(verdicts.prefix(89).filter { $0 != .live }, [], "limited \(limited), failing \(failing)")
            XCTAssertEqual(verdicts.last, .stalled("waiting at a dialog for 30 minutes", alert: true))
        }
    }

    /// Its subagents still run, and the question still waits for the person.
    func testADialogOutranksWorking() {
        var s = baselined()
        XCTAssertEqual(run(&s, troubled(dialog: true, working: true, limited: false, failing: false), count: 90).last,
                       .stalled("waiting at a dialog for 30 minutes", alert: true))
    }

    func testAGoneAgentAtADialogIsGone() {
        var s = baselined()
        XCTAssertEqual(run(&s, troubled(tab: false, dialog: true, limited: false, failing: false), count: 6).last, .reclaim("its tab closed"))
    }

    func testAnAgentOutOfUsageOrFailingIsNeverTakenForSilence() {
        for (limited, failing) in [(true, false), (false, true), (true, true)] {
            var s = baselined()
            s.nudges = 3
            XCTAssertFalse(reclaimed(run(&s, troubled(limited: limited, failing: failing), count: 1_800)))
        }
    }

    // MARK: A nudge counted late (N1)

    /// Its send was slow: the turn it started is over, and the agent is quiet again.
    func testANudgeCountedAfterItsTurnDoesNotStandForTheNextSpell() {
        var s = baselined()
        _ = run(&s, reading(), count: 45)
        _ = run(&s, reading(working: true), count: 1)
        AgentLeasePolicy.nudgeDelivered(&s)
        XCTAssertEqual(s.nudges, 1, "it counts toward the three")
        XCTAssertFalse(s.nudged)
        XCTAssertFalse(reclaimed(run(&s, reading(), count: 360)), "no nudge of this spell was delivered")
        XCTAssertTrue(AgentLeasePolicy.nudgeDue(s, reading()))
    }

    /// It may have said that it is blocked. It is nudged and alerted about, and keeps its task.
    func testAnAgentWhoseWordsCannotBeReadKeepsItsTask() {
        var s = baselined()
        var reading = quiet(at: t0)
        reading.readable = false
        var nudges = 0, alertedAt: Int?
        for i in 1...2_160 { // 12 hours
            let (v, nudged) = stepNudging(&s, reading)
            if nudged { nudges += 1 }
            switch v {
            case .live: break
            case .stalled("silent for 30 minutes", alert: true): alertedAt = alertedAt ?? i * 20
            default: return XCTFail("\(v) at \(i * 20)")
            }
        }
        XCTAssertEqual(alertedAt, 1_800)
        XCTAssertEqual(nudges, 1)
        // Its process or its tab is another matter.
        for (tab, dead) in [(true, true), (false, false)] {
            var gone = quiet(tab: tab, dead: dead, at: t0)
            gone.readable = false
            for _ in 0..<5 { _ = AgentLeasePolicy.step(&s, gone, elapsed: 20) }
            guard case .reclaim = AgentLeasePolicy.step(&s, gone, elapsed: 20) else { return XCTFail("tab \(tab)") }
            s = baselined()
        }
    }
}
