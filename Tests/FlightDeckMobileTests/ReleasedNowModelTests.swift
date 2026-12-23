import FleetKit
import XCTest
@testable import FlightDeckMobile

private typealias F = ReleasedFixtures

final class ReleasedTaskIndexTests: XCTestCase {
    func testBlockedWithOpenDependencyIsWaitingAndWithNoneIsBlocked() {
        let index = ReleasedTaskIndex(F.review([
            F.task("a", "inProgress"), F.task("b", "blocked", after: ["a"]), F.task("c", "blocked"),
        ]))
        XCTAssertEqual(index.state("b"), .waiting)
        XCTAssertEqual(index.state("c"), .blocked, "marked blocked with nothing it waits on")
        XCTAssertEqual(index.count(.waiting), 1)
        XCTAssertEqual(index.count(.blocked), 1)
    }

    func testAFinishedDependencyDoesNotMakeATaskWait() {
        let index = ReleasedTaskIndex(F.review([F.task("a", "done"), F.task("b", "blocked", after: ["a"])]))
        XCTAssertEqual(index.state("b"), .blocked)
    }

    func testAnAgentBlockerIsBlockedWhateverTheGraphSays() {
        let index = ReleasedTaskIndex(F.review([F.task("a", "inProgress", blocker: F.blocker()),
                                                F.task("b", "ready", blocker: F.blocker(agent: "PinkPelican"))]))
        XCTAssertEqual(index.state("a"), .blocked)
        XCTAssertEqual(index.state("b"), .blocked)
    }

    func testADeferredContextTaskIsAGateAndHoldsWhatWaitsOnIt() {
        let review = F.review([F.task("a", "blocked", after: ["g"]), F.task("b", "blocked", after: ["a"]),
                               F.task("c", "blocked", after: ["g"])],
                              context: [F.context("g", "deferred")])
        let index = ReleasedTaskIndex(review)
        XCTAssertEqual(index.state("g"), .gate)
        XCTAssertEqual(index.holds("g"), 3, "a and c directly, b through a")
        XCTAssertEqual(index.holds("a"), 1)
        XCTAssertEqual(index.planCount, 3, "the context task is not part of the plan's count")
        XCTAssertEqual(index.count(.gate), 0)
        XCTAssertEqual(index.tasks(in: .gate).map(\.id), ["g"])
        XCTAssertEqual(index.tasks(in: .gate, includeContext: false), [])
    }

    func testHoldsCountsOnlyUnfinishedTasks() {
        let review = F.review([F.task("a", "inProgress"), F.task("b", "done", after: ["a"]),
                               F.task("c", "blocked", after: ["b"])])
        XCTAssertEqual(ReleasedTaskIndex(review).holds("a"), 1, "b is done and not counted; c is")
    }

    func testDroppedTasksAreLeftOut() {
        let index = ReleasedTaskIndex(F.review([F.task("a", "ready"), F.task("b", "ready", dropped: true)]))
        XCTAssertEqual(index.planCount, 1)
        XCTAssertNil(index.entry("b"))
    }

    func testTasksComeInWaveOrderThenTheMacsOrder() {
        let index = ReleasedTaskIndex(F.review([F.task("late", "ready", wave: 2), F.task("x", "ready", wave: 0),
                                                F.task("y", "ready", wave: 0)]))
        XCTAssertEqual(index.tasks(in: .ready).map(\.id), ["x", "y", "late"])
    }
}

final class ReleasedTaskMetaTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func line(_ review: WireReleaseReview, _ id: String) -> String {
        let index = ReleasedTaskIndex(review)
        return ReleasedTaskMeta.line(index.entry(id)!, index: index, now: now)
    }

    func testBlockedNamesTheAgentAndHowLongAgo() {
        let blocker = F.blocker(since: now.addingTimeInterval(-14 * 60))
        XCTAssertEqual(line(F.review([F.task("a", "inProgress", blocker: blocker)]), "a"),
                       "Blocked · QuietChapel asked you 14 m ago")
        XCTAssertEqual(line(F.review([F.task("a", "inProgress", blocker: F.blocker())]), "a"),
                       "Blocked · QuietChapel asked you")
        XCTAssertEqual(line(F.review([F.task("a", "blocked")]), "a"), "Blocked")
    }

    func testGateSaysOutsideTheSwarmAndHowManyItHolds() {
        let review = F.review([F.task("a", "blocked", after: ["g"])], context: [F.context("g", "deferred")])
        XCTAssertEqual(line(review, "g"), "Gate · outside the swarm · holds 1")
        XCTAssertEqual(line(F.review([], context: [F.context("g", "deferred")]), "g"), "Gate · outside the swarm")
    }

    func testRunningReadyWaitingAndDone() {
        let review = F.review([
            F.task("r", "inProgress", holder: "PinkPelican", estimate: 25, elapsed: 18),
            F.task("y", "ready"),
            F.task("w", "blocked", wave: 3, after: ["r", "y"]),
            F.task("d", "done", actual: 32),
        ])
        XCTAssertEqual(line(review, "r"), "Running · PinkPelican · 18m of ~25m")
        XCTAssertEqual(line(review, "y"), "Ready")
        XCTAssertEqual(line(review, "w"), "Waiting on 2 · Wave 4")
        XCTAssertEqual(line(review, "d"), "Done · 32m")
    }

    func testAgoWords() {
        XCTAssertEqual(ReleasedTaskMeta.ago(now, now: now), "just now")
        XCTAssertEqual(ReleasedTaskMeta.ago(now.addingTimeInterval(-3 * 3600), now: now), "3 h ago")
        XCTAssertEqual(ReleasedTaskMeta.ago(now.addingTimeInterval(-2 * 86_400), now: now), "2 d ago")
        XCTAssertEqual(ReleasedTaskMeta.ago(now.addingTimeInterval(60), now: now), "just now", "a clock ahead of ours is not the future")
    }
}

final class ReleasedNowModelTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func model(_ review: WireReleaseReview, execution: String? = nil, waitingOn: String? = nil) -> ReleasedNowModel {
        ReleasedNowModel(review: review, execution: execution, waitingOn: waitingOn, now: now)
    }

    // MARK: the realistic plan

    func testASecurityGatePlanGroupsCountsAndExplainsWhyNothingRuns() {
        let m = model(F.security(now: now), execution: "waiting", waitingOn: "Security S1")
        XCTAssertEqual(m.total, 66)
        XCTAssertEqual(m.doneCount, 3)
        XCTAssertEqual(m.progress, "3 of 66 done")
        XCTAssertEqual(m.pill, .waiting)
        XCTAssertEqual(m.needsYou.map(\.id), [F.blockedID])
        XCTAssertEqual(m.gates.map(\.id), [F.gateID])
        XCTAssertEqual(m.running, [], "the blocked task runs, but shows once, under Needs you")
        XCTAssertEqual(m.waiting.count, 62, "waiting is not blocked")
        XCTAssertEqual(m.index.holds(F.gateID), 61)
        XCTAssertEqual(m.nothingRunning, "Nothing running: the rest waits on the gate above and your reply.")
        XCTAssertEqual(m.eta, "ETA ≥ ~1h 30m", "waiting on an outside task: at least")
        XCTAssertEqual(m.segments.map(\.state), [.done, .blocked, .waiting])
        XCTAssertEqual(m.segments.map(\.count), [3, 1, 62])
    }

    func testWaitingGroupsNameWhatHoldsThem() {
        let m = model(F.security(now: now))
        XCTAssertEqual(m.waitingGroups.map(\.title), ["Waiting on External: Security S1 landed on master · 61",
                                                      "Waiting on Pick the audit log retention period · 1"])
        XCTAssertEqual(m.waitingGroups[0].tasks.count, 61)
        XCTAssertEqual(m.waitingGroups.flatMap(\.tasks).count, m.waiting.count, "every waiting task is in one group")
    }

    // MARK: de-dup, sections

    func testATaskThatRunsAndAsksIsUnderNeedsYouOnly() {
        let m = model(F.review([F.task("a", "inProgress", blocker: F.blocker()), F.task("b", "inProgress")]))
        XCTAssertEqual(m.needsYou.map(\.id), ["a"])
        XCTAssertEqual(m.running.map(\.id), ["b"])
        XCTAssertNil(m.nothingRunning)
    }

    func testSectionsHoldTheirStatesInWaveOrder() {
        let m = model(F.review([
            F.task("w2", "ready", wave: 2), F.task("w0", "ready"), F.task("d", "done"),
            F.task("q", "blocked", after: ["w0"]),
        ]))
        XCTAssertEqual(m.ready.map(\.id), ["w0", "w2"])
        XCTAssertEqual(m.waiting.map(\.id), ["q"])
        XCTAssertEqual(m.done.map(\.id), ["d"])
    }

    // MARK: nothing running

    func testNothingRunningSaysWhy() {
        let gate = F.review([F.task("a", "blocked", after: ["g"])], context: [F.context("g", "deferred")])
        XCTAssertEqual(model(gate).nothingRunning, "Nothing running: the rest waits on the gate above.")
        XCTAssertEqual(model(F.review([F.task("a", "inProgress", blocker: F.blocker())])).nothingRunning,
                       "Nothing running: the rest waits on your reply.")
        XCTAssertEqual(model(F.review([F.task("a", "blocked")])).nothingRunning,
                       "Nothing running: the rest waits on the blocked task above.", "a graph block has no agent to reply to")
        XCTAssertEqual(model(F.review([F.task("a", "ready")])).nothingRunning, "Nothing running yet: ready tasks start next.")
        XCTAssertEqual(model(F.review([F.task("a", "ready")]), execution: "paused").nothingRunning,
                       "Nothing running: the swarm is paused.")
        XCTAssertNil(model(F.review([F.task("a", "done")]), execution: "completed").nothingRunning)
        XCTAssertNil(model(F.review([F.task("a", "inProgress")])).nothingRunning)
    }

    // MARK: pill and eta

    func testThePillFollowsTheIntakesExecutionElseTheTasks() {
        let review = F.review([F.task("a", "inProgress")])
        for (execution, pill) in [("executing", ReleasedNowModel.Pill.running), ("waiting", .waiting), ("blocked", .blocked),
                                  ("paused", .paused), ("completed", .done)] {
            XCTAssertEqual(model(review, execution: execution).pill, pill, execution)
        }
        XCTAssertEqual(model(review).pill, .running, "no word from the Mac: the tasks say")
        XCTAssertEqual(model(F.review([F.task("a", "inProgress", blocker: F.blocker())])).pill, .blocked)
        XCTAssertEqual(model(F.review([F.task("a", "done")])).pill, .done)
        XCTAssertEqual(model(F.review([F.task("a", "blocked", after: ["z"]), F.task("z", "notReleased")])).pill, .waiting)
        XCTAssertEqual(model(F.review([F.task("a", "ready")]), execution: "from a newer Mac").pill, .waiting)
    }

    func testEtaCountsDownOrIsADashOrIsGoneWhenDone() {
        var review = F.review([F.task("a", "inProgress")])
        XCTAssertEqual(model(review).eta, "ETA —", "no live ETA yet")
        review.projectETA = WireProjectETA(minutes: 95, floorMinutes: 60, cap: 3, unestimated: 0, waitingOutside: 0,
                                           etaAt: now.addingTimeInterval(40 * 60))
        XCTAssertEqual(model(review).eta, "ETA ~40m")
        XCTAssertEqual(ReleasedNowModel.eta(review: review, pill: .running, now: now.addingTimeInterval(20 * 60)), "ETA ~20m")
        review.projectETA?.paused = true
        XCTAssertEqual(model(review).eta, "ETA paused")
        XCTAssertNil(model(review, execution: "completed").eta)
    }

    // MARK: tabs and the LCD

    func testNowIsWhereAReleasedIntakeOpens() {
        XCTAssertEqual(ReleasedNowModel.defaultTab(state: "released"), .now)
        XCTAssertEqual(ReleasedNowModel.defaultTab(state: "partiallyReleased"), .now)
        XCTAssertEqual(ReleasedNowModel.defaultTab(state: "review"), .map)
    }

    /// The release screen's one way back to the plan: Plan joins the switch wherever the Mac
    /// names a plan head, in review and after release, and drops out where it does not.
    func testPlanIsOfferedBesideTheTasksWhenTheMacNamesAPlanHead() {
        XCTAssertEqual(ReviewTaskView.offered(hasPlan: true, hasMap: true), [.plan, .map, .list])
        XCTAssertEqual(ReviewTaskView.offered(hasPlan: true, hasMap: false), [.plan, .list])
        XCTAssertEqual(ReviewTaskView.offered(hasPlan: false, hasMap: true), [.map, .list])
        XCTAssertEqual(ReviewTaskView.offered(hasPlan: false, hasMap: false), [.list])
        XCTAssertEqual(ReviewTaskView.shown(.plan, hasPlan: true, hasMap: false), .plan)
        XCTAssertEqual(ReviewTaskView.shown(.plan, hasPlan: false, hasMap: true), .list, "no plan head: the list, not a blank")
        XCTAssertEqual(ReviewTaskView.shown(.map, hasPlan: true, hasMap: false), .list)

        XCTAssertEqual(ReleasedTab.offered(hasPlan: true, hasMap: true), [.now, .plan, .map, .list])
        XCTAssertEqual(ReleasedTab.offered(hasPlan: false, hasMap: false), [.now, .list])
        XCTAssertEqual(ReleasedTab.shown(.plan, hasPlan: true, hasMap: false), .plan)
        XCTAssertEqual(ReleasedTab.shown(.plan, hasPlan: false, hasMap: true), .list)
        XCTAssertEqual(ReleasedTab.shown(.map, hasPlan: true, hasMap: false), .list)
    }

    func testTheNewExecutionStatesPickTheirPill() {
        let index = ReleasedTaskIndex(F.review([F.task("a", "open")]))
        for (execution, pill) in [("starting", ReleasedNowModel.Pill.running), ("unstaffed", .blocked),
                                  ("stalled", .blocked), ("waitingOnYou", .blocked)] {
            XCTAssertEqual(ReleasedNowModel.pill(execution: execution, index: index), pill, execution)
        }
    }

    func testALandingIsItsOwnPillNeutralUntilItNeedsYou() {
        // Its last wave: every task is closed, and the intake is still not done.
        let review = F.review([F.task("a", "done")])
        func landing(_ needsYou: Bool?) -> ReleasedNowModel {
            ReleasedNowModel(review: review, execution: "landing", landingNeedsYou: needsYou, now: now)
        }
        XCTAssertEqual(landing(false).pill, .landing(needsYou: false))
        XCTAssertEqual(landing(nil).pill, .landing(needsYou: false))
        XCTAssertEqual(landing(true).pill, .landing(needsYou: true))
        XCTAssertEqual(landing(true).pill.word, "Landing")
        XCTAssertEqual(landing(false).pill.tint, .secondary)
        XCTAssertEqual(landing(true).pill.tint, .orange)
        XCTAssertNil(landing(false).eta, "no task is left to estimate")
        XCTAssertNil(landing(false).nothingRunning)
        XCTAssertEqual(ReleasedNowModel(review: F.review([F.task("a", "inProgress")]), execution: "landing", now: now).eta, "ETA —")
    }

    /// The review's own value stands in when the summary has none, and its flag comes with it.
    func testTheReviewsLandingStandsInForTheSummarys() {
        var review = F.review([F.task("a", "inProgress")], execution: "landing")
        review.landingNeedsYou = true
        XCTAssertEqual(model(review).pill, .landing(needsYou: true))
        XCTAssertEqual(ReleasedNowModel(review: review, execution: "landing", landingNeedsYou: nil, now: now).pill,
                       .landing(needsYou: false), "the summary is the newer read")
    }

    func testAnExecutionThisBuildDoesNotKnowIsNeverDone() {
        XCTAssertEqual(model(F.review([F.task("a", "done")]), execution: "from a newer Mac").pill, .running)
        XCTAssertEqual(model(F.review([F.task("a", "done")])).pill, .done, "no word from the Mac: the tasks say")
    }

    func testTheLCDNamesALandingAndWhoseMoveItIs() {
        func word(_ needsYou: Bool?, state: String = "released") -> String? {
            ReleasedNowModel.lcdWord(state: state, execution: "landing", waitingOn: nil, landingNeedsYou: needsYou)
        }
        XCTAssertEqual(word(nil), "LANDING")
        XCTAssertEqual(word(false), "LANDING")
        XCTAssertEqual(word(true), "LANDING · YOUR TURN")
        XCTAssertEqual(word(true, state: "partiallyReleased"), "LANDING · YOUR TURN")
    }

    func testTheLCDReadsNaturallyForTheNewExecutionStates() {
        for (execution, word) in [("starting", "STARTING"), ("unstaffed", "UNSTAFFED"), ("stalled", "STALLED"),
                                  ("waitingOnYou", "WAITING ON YOU")] {
            XCTAssertEqual(ReleasedNowModel.lcdWord(state: "released", execution: execution, waitingOn: nil), word)
        }
    }

    func testTheLCDSaysWhatReleasedTasksDoAndNotTheTapesLastWord() {
        XCTAssertEqual(ReleasedNowModel.lcdWord(state: "released", execution: "executing", waitingOn: nil), "EXECUTING")
        XCTAssertEqual(ReleasedNowModel.lcdWord(state: "released", execution: "blocked", waitingOn: nil), "BLOCKED · YOUR TURN")
        XCTAssertEqual(ReleasedNowModel.lcdWord(state: "released", execution: "waiting", waitingOn: "Security S1"), "WAITING ON SECURITY S1")
        XCTAssertEqual(ReleasedNowModel.lcdWord(state: "released", execution: "waiting", waitingOn: nil), "WAITING ON GATE")
        XCTAssertEqual(ReleasedNowModel.lcdWord(state: "released", execution: "paused", waitingOn: nil), "PAUSED")
        XCTAssertEqual(ReleasedNowModel.lcdWord(state: "released", execution: "completed", waitingOn: nil), "COMPLETED")
        XCTAssertEqual(ReleasedNowModel.lcdWord(state: "released", execution: nil, waitingOn: nil), "RELEASED", "an older Mac")
        XCTAssertEqual(ReleasedNowModel.lcdWord(state: "partiallyReleased", execution: nil, waitingOn: nil), "PARTLY RELEASED")
        XCTAssertNil(ReleasedNowModel.lcdWord(state: "review", execution: "executing", waitingOn: nil), "review keeps its own word")
    }

    func testTheStripReadsExecutionOnceReleasedAndReviewWhileInReview() {
        func nowText(state: String, execution: String?, landingNeedsYou: Bool? = nil) -> String {
            let summary = WireIntakeSummary(id: UUID(), title: "T", state: state, needsAttention: false, now: "Review",
                                            createdAt: Date(timeIntervalSince1970: 0), execution: execution,
                                            landingNeedsYou: landingNeedsYou)
            let detail = WireIntakeDetail(etag: "e", project: UUID(), summary: summary, intent: "i", servedAt: Date(timeIntervalSince1970: 0))
            return BoardStripModel(detail: detail).nowText
        }
        XCTAssertEqual(nowText(state: "released", execution: "waiting"), "WAITING ON GATE")
        XCTAssertEqual(nowText(state: "released", execution: "executing"), "EXECUTING")
        XCTAssertEqual(nowText(state: "review", execution: nil), "REVIEW · READY FOR YOU")
        XCTAssertEqual(nowText(state: "released", execution: "landing"), "LANDING")
        XCTAssertEqual(nowText(state: "released", execution: "landing", landingNeedsYou: true), "LANDING · YOUR TURN")
    }

    func testTheBlockedLineNamesTheAgentAndTheTask() {
        let one = F.review([F.task("a", "inProgress", title: "Wire the cache", blocker: F.blocker())])
        XCTAssertEqual(ReviewLayout.blockedLine(one), "QuietChapel is waiting on you: “Wire the cache”")
        let two = F.review([F.task("a", "inProgress", title: "Wire the cache", blocker: F.blocker()),
                            F.task("b", "ready", title: "Other", blocker: F.blocker(agent: "PinkPelican"))])
        XCTAssertEqual(ReviewLayout.blockedLine(two), "2 tasks blocked, waiting on you: QuietChapel on “Wire the cache” and 1 more")
        XCTAssertNil(ReviewLayout.blockedLine(F.review([F.task("a", "ready")])))
    }
}
