import XCTest
import IntakeKit

final class IntakeDisplayStatusTests: XCTestCase {
    private func released(_ state: IntakeState = .released, tasks: [String: String] = ["a": "bd-1", "b": "bd-2", "c": "bd-3"]) -> Intake {
        var i = Intake(projectPath: "/p", intent: "x")
        i.state = state
        i.release = ReleaseRecord(releasedAt: Date(timeIntervalSince1970: 1), appliedSteps: tasks.count, idMap: tasks)
        return i
    }

    private func statuses(_ a: String, _ b: String, _ c: String) -> [String: String] {
        ["bd-1": a, "bd-2": b, "bd-3": c]
    }

    private func status(_ i: Intake, _ live: [String: String]?, blocked: Set<String> = []) -> IntakeDisplayStatus {
        IntakeDisplayStatus.derive(i, taskStatuses: live, blockedTasks: blocked)
    }

    func testAllOpenIsExecuting() {
        let s = status(released(), statuses("open", "open", "open"))
        XCTAssertEqual(s.execution, .executing)
        XCTAssertEqual(s.done, 0)
        XCTAssertEqual(s.total, 3)
        XCTAssertFalse(s.isPartial)
    }

    func testSomeClosedIsStillExecuting() {
        let s = status(released(), statuses("closed", "closed", "in_progress"))
        XCTAssertEqual(s.execution, .executing)
        XCTAssertEqual(s.done, 2)
    }

    func testABlockedTaskBlocksTheIntake() {
        XCTAssertEqual(status(released(), statuses("closed", "blocked", "open")).execution, .blocked)
    }

    func testAnAgentsDeclaredBlockOnAnOpenTaskBlocksTheIntake() {
        XCTAssertEqual(status(released(), statuses("open", "in_progress", "open"), blocked: ["bd-2"]).execution, .blocked)
    }

    func testBlockClearedGoesBackToExecuting() {
        let live = statuses("open", "in_progress", "open")
        XCTAssertEqual(status(released(), live, blocked: ["bd-2"]).execution, .blocked)
        XCTAssertEqual(status(released(), live, blocked: []).execution, .executing)
    }

    func testABlockOnAClosedTaskOrAnotherIntakesTaskIsIgnored() {
        XCTAssertEqual(status(released(), statuses("closed", "open", "open"), blocked: ["bd-1", "bd-other"]).execution, .executing)
    }

    func testWaitingOnAPrerequisiteIsNotBlocked() {
        // With nothing told to wait, an open task is ready: ordinary execution (see the Waiting tests).
        XCTAssertEqual(status(released(), statuses("in_progress", "open", "open")).execution, .executing)
        XCTAssertEqual(status(released(), statuses("open", "deferred", "open")).execution, .executing)
    }

    /// A paused swarm runs nothing: open tasks wait on a Resume, so the intake reads Paused. A stuck
    /// task still reads Blocked, and a finished intake Completed, whatever the swarm does.
    func testAPausedSwarmPausesAnIntakeWithOpenTasks() {
        let i = released()
        func paused(_ live: [String: String]?, blocked: Set<String> = []) -> IntakeDisplayStatus.Execution? {
            IntakeDisplayStatus.derive(i, taskStatuses: live, blockedTasks: blocked, swarmPaused: true).execution
        }
        XCTAssertEqual(paused(statuses("closed", "open", "open")), .paused)
        XCTAssertEqual(paused(nil), .paused, "before a read lands")
        XCTAssertEqual(paused(statuses("closed", "blocked", "open")), .blocked)
        XCTAssertEqual(paused(statuses("open", "open", "open"), blocked: ["bd-1"]), .blocked)
        XCTAssertEqual(paused(statuses("closed", "closed", "closed")), .completed)
        XCTAssertEqual(IntakeDisplayStatus.Execution.paused.word, "Paused")
    }

    // MARK: - Waiting: nothing running, and every open task waits on a prerequisite that is not closed

    private func derive(_ live: [String: String]?, waiting: Set<String> = [], blocked: Set<String> = [],
                        paused: Bool = false) -> IntakeDisplayStatus.Execution? {
        IntakeDisplayStatus.derive(released(), taskStatuses: live, blockedTasks: blocked, swarmPaused: paused,
                                   waitingTasks: waiting).execution
    }

    func testOpenTasksAllWaitingOnAnOutsidePrerequisiteIsWaiting() {
        XCTAssertEqual(derive(statuses("closed", "open", "open"), waiting: ["bd-2", "bd-3"]), .waiting)
        XCTAssertEqual(IntakeDisplayStatus.Execution.waiting.word, "Waiting on gate")
    }

    func testADeferredTaskInTheIntakeIsNotRunnable() {
        XCTAssertEqual(derive(statuses("closed", "deferred", "deferred")), .waiting)
        XCTAssertEqual(derive(statuses("closed", "deferred", "open"), waiting: ["bd-3"]), .waiting)
    }

    func testAnInProgressTaskKeepsItExecutingWhateverElseWaits() {
        XCTAssertEqual(derive(statuses("in_progress", "open", "open"), waiting: ["bd-2", "bd-3"]), .executing)
    }

    func testAReadyTaskKeepsItExecuting() {
        XCTAssertEqual(derive(statuses("closed", "open", "open"), waiting: ["bd-3"]), .executing)
    }

    func testNothingRunningWithAStuckTaskIsBlockedNotWaiting() {
        XCTAssertEqual(derive(statuses("closed", "blocked", "open"), waiting: ["bd-3"]), .blocked)
        XCTAssertEqual(derive(statuses("closed", "open", "open"), waiting: ["bd-2", "bd-3"], blocked: ["bd-2"]), .blocked)
    }

    /// A paused swarm only reads Paused when resuming would run something: with every open task
    /// waiting on a prerequisite, Resume changes nothing, so the intake reads Waiting.
    func testPausedOnlyWhenResumingWouldRunSomething() {
        XCTAssertEqual(derive(statuses("closed", "open", "open"), waiting: ["bd-3"], paused: true), .paused)
        XCTAssertEqual(derive(statuses("in_progress", "open", "open"), waiting: ["bd-2", "bd-3"], paused: true), .paused)
        XCTAssertEqual(derive(statuses("closed", "open", "open"), waiting: ["bd-2", "bd-3"], paused: true), .waiting)
    }

    func testWaitingClearsToExecutingWhenThePrerequisiteCloses() {
        let live = statuses("closed", "open", "open")
        XCTAssertEqual(derive(live, waiting: ["bd-2", "bd-3"]), .waiting)
        XCTAssertEqual(derive(live, waiting: []), .executing)
    }

    func testCompletedIsFinalAndUnreadIsExecuting() {
        XCTAssertEqual(derive(statuses("closed", "closed", "closed"), waiting: ["bd-2"]), .completed)
        XCTAssertEqual(derive(nil, waiting: ["bd-1", "bd-2", "bd-3"]), .executing)
    }

    func testEveryTaskClosedIsCompleted() {
        let s = status(released(), statuses("closed", "closed", "closed"))
        XCTAssertEqual(s.execution, .completed)
        XCTAssertEqual(s.done, 3)
    }

    func testADeletedTaskCountsAsClosed() {
        XCTAssertEqual(status(released(), statuses("closed", "tombstone", "closed")).execution, .completed)
    }

    func testBlockedBeatsCompletedOnlyForUnclosedTasks() {
        XCTAssertEqual(status(released(), statuses("closed", "closed", "closed"), blocked: ["bd-3"]).execution, .completed)
    }

    func testUnreadTasksAreNeverCompleted() {
        XCTAssertEqual(status(released(), nil).execution, .executing)
        XCTAssertNil(status(released(), nil).done)
    }

    func testATaskTheReadDoesNotHaveIsNotClosed() {
        XCTAssertEqual(status(released(), ["bd-1": "closed", "bd-2": "closed"]).execution, .executing)
    }

    func testPartialReleaseFollowsTheSameProgression() {
        let i = released(.partiallyReleased)
        XCTAssertEqual(status(i, statuses("open", "open", "open")).execution, .executing)
        XCTAssertEqual(status(i, statuses("open", "blocked", "open")).execution, .blocked)
        let done = status(i, statuses("closed", "closed", "closed"))
        XCTAssertEqual(done.execution, .completed)
        XCTAssertTrue(done.isPartial)
        XCTAssertEqual(done.state, .partiallyReleased)
    }

    func testNoTasksLandedHasNoProgression() {
        let none = released(.partiallyReleased, tasks: [:])
        XCTAssertNil(status(none, [:]).execution)
        XCTAssertTrue(status(none, [:]).isPartial)
        var noRecord = released()
        noRecord.release = nil
        XCTAssertNil(status(noRecord, nil).execution)
        XCTAssertNil(status(released(tasks: [:]), [:]).execution)
    }

    func testStatesBeforeReleaseAreUnchanged() {
        let states: [IntakeState] = [.triaging, .needsAnswers, .awaitingChoice, .parked, .review, .releasing,
                                     .failed, .interrupted, .discarded, .shaping]
        for state in states {
            var i = released(state)
            i.state = state
            let s = status(i, statuses("closed", "closed", "closed"), blocked: ["bd-1"])
            XCTAssertNil(s.execution, "\(state)")
            XCTAssertEqual(s.state, state)
            XCTAssertFalse(s.isPartial)
        }
    }

    func testTheRawStateIsNeverChanged() {
        XCTAssertEqual(IntakeState.released.rawValue, "released")
        XCTAssertEqual(IntakeState.partiallyReleased.rawValue, "partiallyReleased")
        XCTAssertEqual(status(released(), statuses("closed", "closed", "closed")).state, .released)
    }

    func testTheWordsAreOneVocabulary() {
        let words = ["Executing", "Starting", "Blocked", "Waiting on you", "Stalled", "Unstaffed", "Landing",
                     "Waiting on gate", "Paused", "Completed"]
        let all: [IntakeDisplayStatus.Execution] = [.executing, .starting, .blocked, .waitingOnYou, .stalled,
                                                    .unstaffed, .landing, .waiting, .paused, .completed]
        XCTAssertEqual(all.map(\.word), words)
        XCTAssertEqual(IntakeDisplayStatus.Execution.landing.rawValue, "landing", "the wire compares it")
        XCTAssertEqual(IntakeDisplayStatus.Execution.waitingOnYou.rawValue, "waitingOnYou")
        XCTAssertEqual(IntakeDisplayStatus.Execution.waiting.rawValue, "waiting")
    }

    // MARK: - Honest states (swarm view)

    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func honest(_ live: [String: String]? = nil, swarm: IntakeSwarmView?, waiting: Set<String> = [],
                        needs: Set<String> = []) -> IntakeDisplayStatus {
        IntakeDisplayStatus.derive(released(), taskStatuses: live ?? statuses("open", "open", "open"),
                                   waitingTasks: waiting, needTasks: needs, swarm: swarm, now: now)
    }

    func testAReadyTaskWithNoAgentIsStartingNotExecuting() {
        let s = honest(swarm: IntakeSwarmView(runnable: true, unstaffedSince: now - 60))
        XCTAssertEqual(s.execution, .starting)
        XCTAssertFalse(s.needsAttention(now: now))
    }

    func testUnstaffedAfterFiveMinutes() {
        let s = honest(swarm: IntakeSwarmView(runnable: true, unstaffedSince: now - 300))
        XCTAssertEqual(s.execution, .unstaffed)
        XCTAssertTrue(s.needsAttention(now: now))
        XCTAssertEqual(honest(swarm: IntakeSwarmView(runnable: true, unstaffedSince: now - 299)).execution, .starting)
    }

    func testExecutingNeedsALiveBusyAgent() {
        XCTAssertEqual(honest(swarm: IntakeSwarmView(active: ["bd-1"], runnable: true)).execution, .executing)
    }

    func testAStalledHolderBeatsUnstaffedAndExecuting() {
        let s = honest(swarm: IntakeSwarmView(active: ["bd-2"], stalled: ["bd-1"], runnable: true, unstaffedSince: now - 900))
        XCTAssertEqual(s.execution, .stalled)
        XCTAssertTrue(s.needsAttention(now: now))
    }

    /// Out of usage, say: it shows, but it resolves itself.
    func testAQuietStallShowsStalledWithoutAskingForAttention() {
        let s = honest(swarm: IntakeSwarmView(active: ["bd-2"], stalled: ["bd-1"], quiet: ["bd-1"], runnable: true))
        XCTAssertEqual(s.execution, .stalled)
        XCTAssertFalse(s.needsAttention(now: now))
        XCTAssertTrue(honest(swarm: IntakeSwarmView(stalled: ["bd-1", "bd-2"], quiet: ["bd-1"])).needsAttention(now: now), "one is not quiet")
    }

    func testAQuietStallDoesNotHideWhatNeedsThePerson() {
        let unstaffed = honest(swarm: IntakeSwarmView(stalled: ["bd-1"], quiet: ["bd-1"], runnable: true, unstaffedSince: now - 300))
        XCTAssertEqual(unstaffed.execution, .unstaffed)
        XCTAssertTrue(unstaffed.needsAttention(now: now))
        let paused = honest(swarm: IntakeSwarmView(pause: .system(banner: "x", since: now - 1_800), stalled: ["bd-1"], quiet: ["bd-1"], runnable: true))
        XCTAssertTrue(paused.needsAttention(now: now))
    }

    /// A stalled id the view still carries for a task that has since closed stalls nothing.
    func testAStalledIdForAClosedTaskIsNotStalled() {
        let s = honest(statuses("closed", "open", "open"), swarm: IntakeSwarmView(active: ["bd-2"], stalled: ["bd-1"], runnable: true))
        XCTAssertEqual(s.execution, .executing)
        XCTAssertFalse(s.needsAttention(now: now))
    }

    /// A member the intake owns beyond its own tasks (an open prerequisite) whose holder stalled
    /// stalls the intake, even while its own tasks only wait on it.
    func testAStalledPrerequisiteOutsideTheIdMapStallsTheIntake() {
        let all: Set<String> = ["bd-1", "bd-2", "bd-3"]
        let s = honest(swarm: IntakeSwarmView(stalled: ["p9"]), waiting: all)
        XCTAssertEqual(s.execution, .stalled)
        XCTAssertTrue(s.needsAttention(now: now))
    }

    func testAnOpenNeedIsWaitingOnYou() {
        let s = honest(swarm: IntakeSwarmView(active: ["bd-2"], runnable: true), needs: ["bd-1"])
        XCTAssertEqual(s.execution, .waitingOnYou)
        XCTAssertEqual(s.execution?.word, "Waiting on you")
        XCTAssertTrue(s.needsAttention(now: now))
    }

    func testABlockedTaskBeatsAnOpenNeed() {
        let s = IntakeDisplayStatus.derive(released(), taskStatuses: statuses("blocked", "open", "open"),
                                           needTasks: ["bd-2"], swarm: IntakeSwarmView(), now: now)
        XCTAssertEqual(s.execution, .blocked)
        XCTAssertTrue(s.needsAttention(now: now))
    }

    func testWaitingOnGateNeedsYouOnlyAfter24Hours() {
        let all: Set<String> = ["bd-1", "bd-2", "bd-3"]
        let early = honest(swarm: IntakeSwarmView(waitingSince: now - 86_399), waiting: all)
        XCTAssertEqual(early.execution, .waiting)
        XCTAssertEqual(early.execution?.word, "Waiting on gate")
        XCTAssertFalse(early.needsAttention(now: now))
        XCTAssertTrue(honest(swarm: IntakeSwarmView(waitingSince: now - 86_400), waiting: all).needsAttention(now: now))
        XCTAssertFalse(honest(swarm: IntakeSwarmView(), waiting: all).needsAttention(now: now), "no waitingSince, never")
    }

    func testASystemPauseAlertsAfter30Minutes() {
        func paused(_ p: IntakeSwarmView.Pause) -> IntakeDisplayStatus {
            honest(swarm: IntakeSwarmView(pause: p, runnable: true))
        }
        let early = paused(.system(banner: "x", since: now - 1_799))
        XCTAssertEqual(early.execution, .paused)
        XCTAssertFalse(early.needsAttention(now: now))
        XCTAssertTrue(paused(.system(banner: "x", since: now - 1_800)).needsAttention(now: now))
        let hand = paused(.byHand)
        XCTAssertEqual(hand.execution, .paused)
        XCTAssertFalse(hand.needsAttention(now: now + 1_000_000))
    }

    func testWorkOnAnAdmittedPrerequisiteIsExecutingNotWaiting() {
        let s = honest(swarm: IntakeSwarmView(active: ["p1"]), waiting: ["bd-1", "bd-2", "bd-3"])
        XCTAssertEqual(s.execution, .executing)
    }

    func testWithoutASwarmViewTheOldRulesHold() {
        let s = honest(swarm: nil)
        XCTAssertEqual(s.execution, .executing)
        XCTAssertFalse(s.needsAttention(now: now))
    }

    /// Every task is closed, and some of the work is not on main. Completed would hide that.
    func testALaneThatPausedItselfIsNotCompleted() {
        let since = Date(timeIntervalSince1970: 1_800_000_000), closed = statuses("closed", "closed", "closed")
        func derive(_ pause: IntakeSwarmView.Pause, lane: Bool) -> IntakeDisplayStatus {
            IntakeDisplayStatus.derive(released(), taskStatuses: closed, swarm: IntakeSwarmView(pause: pause, hasLanePaused: lane), now: since)
        }
        let stuck = derive(.system(banner: "Its worktree has changes nobody committed: a.swift", since: since), lane: true)
        XCTAssertEqual(stuck.execution, .paused)
        XCTAssertEqual(stuck.done, 3)
        XCTAssertEqual(stuck.attentionAt, since.addingTimeInterval(HonestStateTiming.systemPauseAlertAfter))
        XCTAssertEqual(derive(.system(banner: "x", since: since), lane: false).execution, .completed, "as before")
        XCTAssertEqual(derive(.byHand, lane: false).execution, .completed)
    }

    // MARK: - Landings

    private func landing(_ landing: IntakeLanding?, _ live: [String: String]? = nil, swarm: IntakeSwarmView? = IntakeSwarmView(runnable: true),
                         blocked: Set<String> = [], needs: Set<String> = [], waiting: Set<String> = [],
                         on: [String] = []) -> IntakeDisplayStatus {
        IntakeDisplayStatus.derive(released(), taskStatuses: live ?? statuses("closed", "open", "open"), blockedTasks: blocked,
                                   waitingTasks: waiting, waitingOn: on, needTasks: needs, swarm: swarm, landing: landing, now: now)
    }

    private let allClosed = ["bd-1": "closed", "bd-2": "closed", "bd-3": "closed"]

    func testAnOpenLandingReadsLandingAndAsksForNobody() {
        for swarm in [IntakeSwarmView(runnable: true), IntakeSwarmView(active: ["bd-2"]), IntakeSwarmView(starting: ["bd-2"]), nil] {
            let s = landing(.open(needsYou: false), swarm: swarm)
            XCTAssertEqual(s.execution, .landing)
            XCTAssertFalse(s.landingNeedsYou)
            XCTAssertNil(s.attentionAt)
            XCTAssertEqual([s.done, s.total], [1, 3])
        }
    }

    func testAStoppedLandingNeedsYouAtOnce() {
        for live in [statuses("closed", "open", "open"), allClosed] {
            let s = landing(.open(needsYou: true), live)
            XCTAssertEqual(s.execution, .landing)
            XCTAssertTrue(s.landingNeedsYou)
            XCTAssertTrue(s.needsAttention(now: now))
        }
    }

    /// What needs the person about a task comes first. The landing does not hide it, and it has no flag of its own then.
    func testWhatATaskNeedsComesBeforeTheLanding() {
        for landing in [IntakeLanding.open(needsYou: false), .open(needsYou: true)] {
            for (s, execution) in [
                (self.landing(landing, blocked: ["bd-2"]), IntakeDisplayStatus.Execution.blocked),
                (self.landing(landing, needs: ["bd-2"]), .waitingOnYou),
                (self.landing(landing, swarm: IntakeSwarmView(stalled: ["bd-2"])), .stalled),
                (self.landing(landing, swarm: IntakeSwarmView(runnable: true, unstaffedSince: now - 300)), .unstaffed),
            ] {
                XCTAssertEqual(s.execution, execution)
                XCTAssertFalse(s.landingNeedsYou, "\(execution)")
                XCTAssertTrue(s.needsAttention(now: now))
            }
        }
    }

    func testALandingComesBeforeAWaitAndAQuietStall() {
        XCTAssertEqual(landing(.open(needsYou: false), swarm: IntakeSwarmView(), waiting: ["bd-2", "bd-3"]).execution, .landing)
        XCTAssertEqual(landing(.open(needsYou: false), swarm: IntakeSwarmView(stalled: ["bd-2"], quiet: ["bd-2"])).execution, .landing)
        XCTAssertEqual(landing(.open(needsYou: false), swarm: IntakeSwarmView(pause: .byHand, runnable: true)).execution, .landing)
    }

    /// Its alert after 30 minutes would be lost behind a landing that asks for nobody.
    func testASwarmThatPausedItselfIsNotHiddenByItsLanding() {
        let paused = IntakeSwarmView(pause: .system(banner: "x", since: now - 1_800), runnable: true, hasLanePaused: true)
        for live in [statuses("closed", "open", "open"), allClosed] {
            let s = landing(.open(needsYou: false), live, swarm: paused)
            XCTAssertEqual(s.execution, .paused)
            XCTAssertTrue(s.needsAttention(now: now))
            XCTAssertEqual(landing(.open(needsYou: true), live, swarm: paused).execution, .landing, "that one needs you now")
        }
    }

    func testItIsNotCompletedWhileMainLacksItsWork() {
        XCTAssertEqual(landing(.open(needsYou: false), allClosed).execution, .landing)
        XCTAssertEqual(landing(.due, allClosed).execution, .landing)
        XCTAssertNil(landing(.due, allClosed).attentionAt)
        let left = landing(.left, allClosed, swarm: IntakeSwarmView(pause: .byHand))
        XCTAssertEqual(left.execution, .paused, "nothing lands it")
        XCTAssertNil(left.attentionAt, "the person stopped it")
        XCTAssertEqual(landing(.left, allClosed, swarm: nil).execution, .paused, "before the reconciler's first pass too")
        XCTAssertEqual(landing(nil, allClosed).execution, .completed)
    }

    func testWorkThatIsNotOnMainYetChangesNothingWhileTasksAreOpen() {
        for owed in [IntakeLanding.due, .left] {
            XCTAssertEqual(landing(owed, swarm: IntakeSwarmView(active: ["bd-2"])), landing(nil, swarm: IntakeSwarmView(active: ["bd-2"])))
        }
    }

    func testALandingShowsBeforeTheTasksAreRead() {
        func unread(_ blocked: Set<String>) -> IntakeDisplayStatus {
            IntakeDisplayStatus.derive(released(), taskStatuses: nil, blockedTasks: blocked, landing: .open(needsYou: true))
        }
        XCTAssertEqual(unread([]).execution, .landing)
        XCTAssertTrue(unread([]).needsAttention(now: now))
        XCTAssertEqual(unread(["bd-1"]).execution, .blocked)
    }

    // MARK: - Code on another branch

    /// br calls these tasks ready, so it read Starting for ever and alerted nobody.
    func testTasksThatWaitOnlyForCodeReadWaiting() {
        let view = IntakeSwarmView(waitingSince: now - 86_400, waitingForCode: ["bd-2": "Router", "bd-3": "Router"])
        let s = landing(nil, swarm: view)
        XCTAssertEqual(s.execution, .waiting)
        XCTAssertEqual(s.word, "Waiting", "code is no gate")
        XCTAssertEqual(s.waitingOn, ["Router"], "the phone names it too")
        XCTAssertEqual(s.waitingLine, "Waiting for Router to reach this branch")
        XCTAssertTrue(s.needsAttention(now: now))
        var early = view; early.waitingSince = now - 86_399
        XCTAssertFalse(landing(nil, swarm: early).needsAttention(now: now))
    }

    func testATaskThatCanStartIsNotHiddenByOneThatWaitsForCode() {
        XCTAssertEqual(landing(nil, swarm: IntakeSwarmView(runnable: true, waitingForCode: ["bd-2": "Router"])).execution, .starting)
        XCTAssertEqual(landing(nil, swarm: IntakeSwarmView(active: ["bd-3"], waitingForCode: ["bd-2": "Router"])).execution, .executing)
        XCTAssertEqual(landing(nil, swarm: IntakeSwarmView(pause: .byHand, runnable: true, waitingForCode: ["bd-2": "Router"])).execution, .paused)
    }

    /// Resume is what gets it on again, and its alert must not wait a day.
    func testAPauseByTheSystemHoldsWorkThatWaitsForCode() {
        let paused = IntakeSwarmView(pause: .system(banner: "x", since: now - 1_800), waitingSince: now - 1_800, hasLanePaused: true,
                                     waitingForCode: ["bd-2": "Router", "bd-3": "Router"])
        for owed in [nil, IntakeLanding.due, .open(needsYou: false)] {
            let s = landing(owed, swarm: paused)
            XCTAssertEqual(s.execution, .paused, "\(String(describing: owed))")
            XCTAssertTrue(s.needsAttention(now: now))
            XCTAssertFalse(s.needsAttention(now: now - 1), "30 minutes")
        }
        XCTAssertEqual(landing(.open(needsYou: true), swarm: paused).execution, .landing, "that one needs you now")
        var byHand = paused; byHand.pause = .byHand
        XCTAssertEqual(landing(nil, swarm: byHand).execution, .waiting, "a pause by hand holds nothing that could run")
    }

    func testAGateIsNamedBeforeCode() {
        let s = landing(nil, swarm: IntakeSwarmView(waitingForCode: ["bd-2": "Router"]), waiting: ["bd-3"], on: ["Sign-off"])
        XCTAssertEqual(s.execution, .waiting)
        XCTAssertEqual(s.waitingOn, ["Sign-off", "Router"])
        XCTAssertEqual(s.word, "Waiting on gate")
        XCTAssertEqual(s.waitingLine, "Waiting on Sign-off, and for Router to reach this branch")
    }

    func testTheWaitingLine() {
        func line(_ code: [String], gates: [String] = []) -> String? {
            let tasks = Dictionary(uniqueKeysWithValues: zip(["bd-1", "bd-2", "bd-3"], code))
            return IntakeDisplayStatus.derive(released(), taskStatuses: statuses("open", "open", "open"), waitingTasks: Set(["bd-1", "bd-2", "bd-3"]).subtracting(tasks.keys),
                                              waitingOn: gates, swarm: IntakeSwarmView(waitingForCode: tasks), now: now).waitingLine
        }
        XCTAssertEqual(line(["Router"]), "Waiting for Router to reach this branch")
        XCTAssertEqual(line(["Store", "Router"]), "Waiting for Router and Store to reach this branch")
        XCTAssertEqual(line(["Store", "Router", "Ask"]), "Waiting for Ask and 2 more to reach this branch")
        XCTAssertEqual(line([], gates: ["Sign-off"]), "Waiting on Sign-off")
        XCTAssertNil(line([]))
        XCTAssertEqual(honest(swarm: IntakeSwarmView(), waiting: ["bd-1", "bd-2", "bd-3"]).word, "Waiting on gate")
    }
}
