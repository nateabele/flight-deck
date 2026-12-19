import FleetKit
import XCTest
@testable import FlightDeckMobile

final class IntakeStyleTests: XCTestCase {
    private func s(_ state: String, attention: Bool = false, now: String? = nil, run: String? = nil,
                   created: Double = 0, questions: Int? = nil, released: Int? = nil,
                   done: Int? = nil, total: Int? = nil, execution: String? = nil,
                   tasksDone: Int? = nil) -> WireIntakeSummary {
        WireIntakeSummary(id: UUID(), title: "T", state: state, needsAttention: attention, now: now,
                          runStatus: run, agentsDone: done, agentsTotal: total, questionCount: questions,
                          releasedTaskCount: released, createdAt: Date(timeIntervalSinceReferenceDate: created),
                          execution: execution, releasedTasksDone: tasksDone)
    }

    // Release only means planning finished: the row follows the tasks.
    func testAReleasedIntakeIsExecutingBlockedOrCompletedByItsTasks() {
        XCTAssertEqual(IntakeRowStyle.stateWord(s("released", execution: "executing")), "Executing")
        XCTAssertEqual(IntakeRowStyle.stateWord(s("released", execution: "blocked")), "Blocked")
        XCTAssertEqual(IntakeRowStyle.stateWord(s("released", execution: "completed")), "Completed")
        XCTAssertEqual(IntakeRowStyle.pill(s("released", execution: "executing")), "Executing")
    }

    func testNewExecutionGlyphs() {
        XCTAssertEqual(IntakeRowStyle.glyph(s("released", execution: "starting")), IntakeGlyph(symbol: "airplane", tone: .live))
        XCTAssertEqual(IntakeRowStyle.glyph(s("released", execution: "unstaffed")), IntakeGlyph(symbol: "exclamationmark", tone: .attention))
        XCTAssertEqual(IntakeRowStyle.glyph(s("released", execution: "stalled")),
                       IntakeGlyph(symbol: "exclamationmark.triangle.fill", tone: .attention))
        XCTAssertEqual(IntakeRowStyle.glyph(s("released", execution: "waitingOnYou")),
                       IntakeGlyph(symbol: "person.fill.questionmark", tone: .attention))
        XCTAssertEqual(IntakeRowStyle.glyph(s("released", execution: "waiting")), IntakeGlyph(symbol: "hourglass", tone: .quiet))
        for (execution, word) in [("starting", "Starting"), ("unstaffed", "Unstaffed"), ("stalled", "Stalled"),
                                  ("waitingOnYou", "Waiting on you")] {
            XCTAssertEqual(IntakeRowStyle.pill(s("released", execution: execution)), word)
        }
        XCTAssertEqual(IntakeRowStyle.fact(s("released", released: 4, execution: "stalled", tasksDone: 1), clock: nil), "1 of 4 tasks done")
    }

    func testOnlyCompletedGetsTheCheckmark() {
        XCTAssertEqual(IntakeRowStyle.glyph(s("released", execution: "completed")), IntakeGlyph(symbol: "checkmark", tone: .quiet))
        XCTAssertNotEqual(IntakeRowStyle.glyph(s("released", execution: "executing")).symbol, "checkmark")
        XCTAssertEqual(IntakeRowStyle.glyph(s("released", execution: "executing")).tone, .live)
        XCTAssertNotEqual(IntakeRowStyle.glyph(s("released", execution: "blocked")).symbol, "checkmark")
        XCTAssertEqual(IntakeRowStyle.glyph(s("released", execution: "blocked")).tone, .attention)
        // A paused swarm runs nothing: not a checkmark, and it wants a person.
        XCTAssertEqual(IntakeRowStyle.stateWord(s("released", execution: "paused")), "Paused")
        XCTAssertEqual(IntakeRowStyle.glyph(s("released", execution: "paused")).symbol, "pause.fill")
        XCTAssertEqual(IntakeRowStyle.glyph(s("released", execution: "paused")).tone, .attention)
        XCTAssertNotEqual(IntakeRowStyle.glyph(s("partiallyReleased", execution: "executing")).symbol, "checkmark")
    }

    /// Waiting is not an error: a quiet hourglass, never the checkmark, and the fact names what it waits on.
    func testWaitingIsAQuietHourglassThatNamesWhatItWaitsOn() {
        XCTAssertEqual(IntakeRowStyle.stateWord(s("released", execution: "waiting")), "Waiting on gate")
        XCTAssertEqual(IntakeRowStyle.stateWord(s("partiallyReleased", execution: "waiting")), "Partly released · Waiting on gate")
        XCTAssertEqual(IntakeRowStyle.glyph(s("released", execution: "waiting")), IntakeGlyph(symbol: "hourglass", tone: .quiet))
        XCTAssertEqual(IntakeRowStyle.fact(s("released", released: 43, execution: "waiting", tasksDone: 29), clock: nil),
                       "29 of 43 tasks done")
        var named = s("released", released: 43, execution: "waiting", tasksDone: 29)
        named.waitingOn = "Sign-off"
        XCTAssertEqual(IntakeRowStyle.fact(named, clock: nil), "29 of 43 tasks done · waits on Sign-off")
        // An older phone has no word for it and falls back to the state's own.
        XCTAssertEqual(IntakeRowStyle.stateWord(s("released", execution: "someFutureStatus")), "Released")
    }

    func testAPartialReleaseKeepsSayingSoWhileItsTasksProgress() {
        XCTAssertEqual(IntakeRowStyle.stateWord(s("partiallyReleased", execution: "executing")), "Partly released · Executing")
        XCTAssertEqual(IntakeRowStyle.stateWord(s("partiallyReleased", execution: "blocked")), "Partly released · Blocked")
        XCTAssertEqual(IntakeRowStyle.stateWord(s("partiallyReleased", execution: "completed")), "Partly released · Completed")
        XCTAssertEqual(IntakeRowStyle.stateWord(s("partiallyReleased")), "Partly released")
    }

    func testTheFactCountsTheTasksDone() {
        XCTAssertEqual(IntakeRowStyle.fact(s("released", released: 6, execution: "executing", tasksDone: 2), clock: nil), "2 of 6 tasks done")
        XCTAssertEqual(IntakeRowStyle.fact(s("released", released: 6, execution: "blocked", tasksDone: 0), clock: nil), "0 of 6 tasks done")
        XCTAssertEqual(IntakeRowStyle.fact(s("released", released: 43, execution: "paused", tasksDone: 23), clock: nil), "23 of 43 tasks done")
        XCTAssertEqual(IntakeRowStyle.fact(s("released", released: 6, execution: "completed", tasksDone: 6), clock: nil), "All 6 tasks done")
        XCTAssertEqual(IntakeRowStyle.fact(s("released", released: 1, execution: "completed", tasksDone: 1), clock: nil), "1 task done")
        // Not read yet, or from an older Mac: what it always said.
        XCTAssertEqual(IntakeRowStyle.fact(s("released", released: 6, execution: "executing"), clock: nil), "Released 6 tasks")
        XCTAssertEqual(IntakeRowStyle.fact(s("released", released: 6), clock: nil), "Released 6 tasks")
    }

    func testAnOlderMacsReleasedRowStillRenders() {
        XCTAssertEqual(IntakeRowStyle.stateWord(s("released")), "Released")
        XCTAssertEqual(IntakeRowStyle.stateWord(s("released", execution: "someFutureStatus")), "Released")
    }

    // MARK: Landing

    private func landing(needsYou: Bool?, state: String = "released", attention: Bool? = nil) -> WireIntakeSummary {
        var s = s(state, attention: attention ?? (needsYou == true), released: 8, execution: "landing", tasksDone: 3)
        s.landingNeedsYou = needsYou
        return s
    }

    private func swarm(_ intake: UUID, _ landing: WireLanding?, lane: String? = "fc/history-1a2b3c4d") -> WireSwarm {
        WireSwarm(state: "running", summary: "swarm 2/3", banner: nil, agents: [], meters: [], waiting: 0,
                  id: UUID(), intake: intake, lane: lane, landing: landing)
    }

    private let stopped = WireLanding(stage: "halted", line: "Landing stopped: main changed the same files 3 times",
                                      wave: 2, since: Date(timeIntervalSinceReferenceDate: 0), needsYou: true)

    func testALandingSaysSoAndKeepsTheTaskCount() {
        let going = landing(needsYou: false)
        XCTAssertEqual(IntakeRowStyle.pill(going), "Landing")
        XCTAssertEqual(IntakeRowStyle.fact(going, clock: nil), "3 of 8 tasks done")
        XCTAssertEqual(IntakeRowStyle.glyph(going), IntakeGlyph(symbol: "airplane.arrival", tone: .quiet))
        // Stopped, its other tasks can go on: the same word and count, and only the colour asks.
        let stopped = landing(needsYou: true)
        XCTAssertEqual(IntakeRowStyle.pill(stopped), "Landing")
        XCTAssertEqual(IntakeRowStyle.fact(stopped, clock: nil), "3 of 8 tasks done")
        XCTAssertEqual(IntakeRowStyle.glyph(stopped).tone, .attention)
    }

    /// Both facts took three lines of the row. The intake's own screen has room for them.
    func testAPartialReleasesRowSaysOnlyLandingAndItsScreenSaysBoth() {
        let partial = landing(needsYou: false, state: "partiallyReleased")
        XCTAssertEqual(IntakeRowStyle.pill(partial), "Landing")
        XCTAssertEqual(IntakeRowStyle.stateWord(partial), "Partly released · Landing")
        XCTAssertEqual(IntakeRowStyle.pill(s("partiallyReleased", execution: "executing")), "Partly released · Executing")
    }

    func testAnUnknownExecutionDrawsAsRunningAndCountsItsTasks() {
        let newer = s("released", released: 6, execution: "someFutureStatus", tasksDone: 2)
        XCTAssertEqual(IntakeRowStyle.glyph(newer), IntakeGlyph(symbol: "bolt.fill", tone: .live))
        XCTAssertEqual(IntakeRowStyle.fact(newer, clock: nil), "2 of 6 tasks done")
    }

    func testAStoppedLandingsBannerIsTheMacsOwnLine() {
        let before = landing(needsYou: false)
        var after = before; after.landingNeedsYou = true; after.needsAttention = true
        func banners(_ swarms: [WireSwarm]) -> [IntakeBanner] {
            BannerPolicy.banners(previous: [before.id: before], next: [after], swarms: swarms, project: "Project A", onScreen: nil)
        }
        XCTAssertEqual(banners([swarm(UUID(), nil), swarm(after.id, stopped)]),
                       [IntakeBanner(id: after.id, project: "Project A", title: "Landing stopped: main changed the same files 3 times",
                                     subtitle: "Project A · T", isLanding: true)])
        // The swarm travels in its own event. Until it comes, the phone has no line, or the line of a
        // landing that still went on: neither may be given as the reason.
        let noLine = [IntakeBanner(id: after.id, project: "Project A", title: "T is waiting: its landing stopped",
                                   subtitle: "Project A · 3 of 8 tasks done", isLanding: true)]
        var going = stopped; going.line = "Landing wave 2 · running tests"; going.needsYou = false
        XCTAssertEqual(banners([]), noLine)
        XCTAssertEqual(banners([swarm(after.id, going)]), noLine)
        for blank in ["", "   "] {
            var silent = stopped; silent.line = blank
            XCTAssertEqual(banners([swarm(after.id, silent)]), noLine, "a blank line is no line")
        }
    }

    /// The intake needed you for its landing already, so `needsAttention` does not change when something
    /// else needs you as well. That something is news all the same.
    func testAnotherReasonIsStillAnnouncedWhileALandingNeedsYou() {
        func titles(_ from: WireIntakeSummary, _ to: WireIntakeSummary) -> [String] {
            BannerPolicy.banners(previous: [from.id: from], next: [to], swarms: [swarm(to.id, stopped)],
                                 project: "p", onScreen: nil).map(\.title)
        }
        for state in ["released", "partiallyReleased"] {
            let before = landing(needsYou: true, state: state, attention: true)
            for (execution, words) in [("blocked", "is blocked"), ("waitingOnYou", "is waiting on you")] {
                // With the landing's flag, and without: the field is only for an intake that reads Landing.
                for flag in [true, nil] as [Bool?] {
                    var after = before; after.execution = execution; after.landingNeedsYou = flag
                    XCTAssertEqual(titles(before, after), ["T \(words)"], "\(state) \(execution)")
                    XCTAssertEqual(titles(after, after), [], "the same reason again is not news")
                }
            }
        }
        let before = landing(needsYou: true)
        for (execution, words) in [("stalled", "has stalled"), ("unstaffed", "has tasks with no agent")] {
            var after = before; after.execution = execution; after.landingNeedsYou = nil
            XCTAssertEqual(titles(before, after), ["T \(words)"])
        }
        // A partial release always needs attention: that it goes on again is not a reason.
        let partial = landing(needsYou: true, state: "partiallyReleased", attention: true)
        for execution in ["executing", "paused", "completed", "stalled"] {
            var after = partial; after.execution = execution; after.landingNeedsYou = nil
            XCTAssertEqual(titles(partial, after), [], execution)
        }
    }

    /// A partial release always needs attention, so its landing stopping is the only change there is.
    func testAStoppedLandingIsAnnouncedOnceForAPartialReleaseToo() {
        let before = landing(needsYou: nil, state: "partiallyReleased", attention: true)
        var after = before; after.landingNeedsYou = true
        func titles(_ from: WireIntakeSummary, _ to: WireIntakeSummary) -> [String] {
            BannerPolicy.banners(previous: [from.id: from], next: [to], swarms: [swarm(to.id, stopped)],
                                 project: "p", onScreen: nil).map(\.title)
        }
        XCTAssertEqual(titles(before, after), [stopped.line])
        XCTAssertEqual(titles(after, after), [], "already stopped: no second banner")
        XCTAssertEqual(titles(after, before), [], "it goes on again: nothing to announce")
    }

    func testALandingThatGoesOnByItselfRaisesNoBanner() {
        let before = s("released", released: 8, execution: "executing", tasksDone: 3)
        var after = before; after.execution = "landing"; after.landingNeedsYou = false
        XCTAssertEqual(BannerPolicy.banners(previous: [before.id: before], next: [after], project: "p", onScreen: nil), [])
    }

    func testRowsOrderNeedsYouThenFlyingThenTheRestNewestFirst() {
        let old = s("released", created: 1), attention = s("needsAnswers", attention: true, created: 2),
            running = s("shaping", run: "running", created: 3), paused = s("shaping", run: "paused", created: 4),
            newer = s("released", created: 5)
        XCTAssertEqual(IntakeRowStyle.ordered([old, attention, running, paused, newer]).map(\.id),
                       [attention.id, paused.id, running.id, newer.id, old.id])
    }

    func testTheBadgeCountsNeedsYouAndIsAbsentAtZero() {
        XCTAssertEqual(IntakeRowStyle.plansNeedingYou([s("review", attention: true), s("needsAnswers", attention: true), s("shaping")]), 2)
        XCTAssertEqual(IntakeRowStyle.plansNeedingYou([s("review", attention: true)]), 1)
        XCTAssertEqual(IntakeRowStyle.plansNeedingYou([s("shaping")]), 0)
        XCTAssertEqual(IntakeRowStyle.plansNeedingYou(nil), 0)
    }

    func testFactsSayWhatTheRowIsWaitingOn() {
        XCTAssertEqual(IntakeRowStyle.fact(s("needsAnswers", attention: true, questions: 3), clock: nil), "3 questions")
        XCTAssertEqual(IntakeRowStyle.fact(s("needsAnswers", attention: true, questions: 1), clock: nil), "1 question")
        XCTAssertEqual(IntakeRowStyle.fact(s("released", released: 6), clock: nil), "Released 6 tasks")
        XCTAssertEqual(IntakeRowStyle.fact(s("shaping", now: "Refine 2", run: "running", done: 1, total: 2), clock: "4:12"),
                       "Refine 2 · 4:12 · 1 of 2 agents")
    }

    func testPresetNamesSayTaskNeverBead() {
        XCTAssertEqual(IntakeRowStyle.presetName("bead"), "Single task")
        XCTAssertEqual(IntakeRowStyle.presetName("featurePlan"), "Feature plan")
        XCTAssertEqual(IntakeRowStyle.presetName("fullPlan"), "Full plan")
        XCTAssertEqual(IntakeRowStyle.presetName("sketch"), "Sketch")
        XCTAssertNil(IntakeRowStyle.presetName(nil))
    }

    func testGlyphsColourOnlyExceptions() {
        XCTAssertEqual(IntakeRowStyle.glyph(s("needsAnswers", attention: true)).tone, .attention)
        XCTAssertEqual(IntakeRowStyle.glyph(s("failed", attention: true)).tone, .failure)
        XCTAssertEqual(IntakeRowStyle.glyph(s("shaping", run: "running")).tone, .live)
        XCTAssertEqual(IntakeRowStyle.glyph(s("released")).tone, .quiet)
    }

    func testAnUnknownStateRendersDegradedNotBlank() {
        XCTAssertFalse(IntakeRowStyle.pill(s("someFutureState")).isEmpty)
    }

    func testShapingSaysItsRunStatusOnceInWords() {
        let running = s("shaping", now: "Refine 2", run: "running", done: 1, total: 2)
        XCTAssertEqual(IntakeRowStyle.stateWord(running), "Shaping")
        XCTAssertEqual(IntakeRowStyle.pill(running), "Shaping", "the pill is the state, not the round name")
        XCTAssertEqual(IntakeRowStyle.fact(running, clock: "12:54"), "Refine 2 · 12:54 · 1 of 2 agents",
                       "the round name appears once, in the fact")

        let paused = s("shaping", now: "Refine 2", run: "paused")
        XCTAssertEqual(IntakeRowStyle.glyph(paused), IntakeGlyph(symbol: "pause.fill", tone: .quiet))
        XCTAssertEqual(IntakeRowStyle.stateWord(paused), "Paused", "paused whether or not it needs you")
        XCTAssertEqual(IntakeRowStyle.pill(paused), "Paused")
        let pausedForYou = s("shaping", attention: true, now: "Refine 2", run: "paused")
        XCTAssertEqual(IntakeRowStyle.glyph(pausedForYou), IntakeGlyph(symbol: "pause.fill", tone: .attention))
        XCTAssertEqual(IntakeRowStyle.stateWord(pausedForYou), "Paused")

        let stopped = s("shaping", now: "Refine 2", run: "stopped")
        XCTAssertEqual(IntakeRowStyle.stateWord(stopped), "Stopped")
        XCTAssertEqual(IntakeRowStyle.pill(stopped), "Stopped")
        XCTAssertEqual(IntakeRowStyle.stateWord(s("shaping", run: "failed")), "Failed")
        XCTAssertEqual(IntakeRowStyle.stateWord(s("shaping", run: "idle")), "Shaping")
        XCTAssertEqual(IntakeRowStyle.stateWord(s("shaping")), "Shaping")
    }

    func testOnlyAWorkingIntakesClockTicksEverySecond() {
        XCTAssertFalse(IntakeRowStyle.clockIsIdle(s("shaping", run: "running")))
        XCTAssertFalse(IntakeRowStyle.clockIsIdle(s("triaging")))
        XCTAssertTrue(IntakeRowStyle.clockIsIdle(s("shaping", run: "paused")))
        XCTAssertTrue(IntakeRowStyle.clockIsIdle(s("shaping", run: "stopped")))
        XCTAssertTrue(IntakeRowStyle.clockIsIdle(s("failed", run: "failed")))
    }

    // MARK: Banner (Review Focus #3)

    func testABannerFiresOnlyOnATransitionIntoNeedsYou() {
        let before = s("triaging")
        var after = before; after.state = "needsAnswers"; after.needsAttention = true; after.questionCount = 3
        XCTAssertEqual(BannerPolicy.banners(previous: [before.id: before], next: [after], project: "larkOS", onScreen: nil),
                       [IntakeBanner(id: after.id, project: "larkOS", title: "T needs answers", subtitle: "larkOS · 3 questions")])
        XCTAssertEqual(BannerPolicy.banners(previous: [after.id: after], next: [after], project: "larkOS", onScreen: nil), [],
                       "already waiting: no banner")
        XCTAssertEqual(BannerPolicy.banners(previous: [:], next: [after], project: "larkOS", onScreen: nil), [],
                       "never seen before (a snapshot, a reconnect): no banner")
        XCTAssertEqual(BannerPolicy.banners(previous: [before.id: before], next: [after], project: "larkOS", onScreen: after.id), [],
                       "its own screen is open: no banner")
    }

    func testBannerWordsPerState() {
        let base = s("triaging")
        for (state, words) in [("review", "is ready for review"), ("awaitingChoice", "is ready to plan"),
                               ("failed", "failed"), ("interrupted", "was interrupted"), ("shaping", "is paused"),
                               ("released", "is waiting: its swarm paused")] {
            var next = base; next.state = state; next.needsAttention = true
            XCTAssertEqual(BannerPolicy.banners(previous: [base.id: base], next: [next], project: "p", onScreen: nil).first?.title,
                           "T \(words)")
        }
    }

    func testABannerWithNoFactNamesOnlyTheProject() {
        let before = s("shaping", run: "running")
        var after = before; after.state = "review"; after.needsAttention = true; after.runStatus = nil
        XCTAssertEqual(BannerPolicy.banners(previous: [before.id: before], next: [after], project: "larkOS", onScreen: nil).first?.subtitle,
                       "larkOS", "the title already says it is ready for review")
    }

    // MARK: Clock (Review Focus #1)

    func testSkewedClockNeverGoesNegative() {
        let since = Date(timeIntervalSinceReferenceDate: 100)
        XCTAssertEqual(ClockPolicy.elapsed(since: since, now: Date(timeIntervalSinceReferenceDate: 95), offset: 0, frozenAt: nil), 0)
        XCTAssertEqual(ClockPolicy.elapsed(since: since, now: Date(timeIntervalSinceReferenceDate: 95), offset: 10, frozenAt: nil), 5)
    }

    func testADisconnectedClockFreezes() {
        let since = Date(timeIntervalSinceReferenceDate: 0)
        XCTAssertEqual(ClockPolicy.elapsed(since: since, now: Date(timeIntervalSinceReferenceDate: 500), offset: 0,
                                           frozenAt: Date(timeIntervalSinceReferenceDate: 60)), 60)
    }

    func testClockTextAndIdleTicks() {
        XCTAssertEqual(ClockPolicy.text(0), "0:00")
        XCTAssertEqual(ClockPolicy.text(252), "4:12")
        XCTAssertEqual(ClockPolicy.text(3723), "1:02:03")
        XCTAssertEqual(ClockPolicy.tickInterval(elapsed: 30, idle: true), 1)
        XCTAssertEqual(ClockPolicy.tickInterval(elapsed: 61, idle: true), 60)
        XCTAssertEqual(ClockPolicy.tickInterval(elapsed: 600, idle: false), 1)
    }
}
