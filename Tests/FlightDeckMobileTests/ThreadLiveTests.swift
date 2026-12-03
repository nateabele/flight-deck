import FleetKit
import XCTest
@testable import FlightDeckMobile

/// The ask thread's live state, as logic: the answering timer, how a turn is drawn, when Stop
/// shows and what it is doing, the amber "no word" pill, and what the composer says. What the
/// cards look like is `ThreadRenderHarness`'s.
@MainActor
final class ThreadLiveTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func turn(_ seq: Int, ended: Bool = false, stopped: Bool? = nil, steps: [WireThreadStep]? = nil,
                      id: String? = nil) -> WireThreadTurn {
        WireThreadTurn(seq: seq, messageID: id ?? "m\(seq)", you: "q\(seq)", checkpoint: 1, startedAt: t0,
                       endedAt: ended ? t0.addingTimeInterval(232) : nil, steps: steps, stopped: stopped)
    }

    private func summary(_ status: String, agent: String? = "Claude") -> WireThreadSummary {
        WireThreadSummary(id: UUID(), title: "Why SQLite?", status: status, agentName: agent)
    }

    private func page(_ status: String, _ turns: [WireThreadTurn]) -> WireThreadPage {
        WireThreadPage(thread: summary(status), turns: turns)
    }

    // MARK: - Words and clock

    func testElapsedReadsAsMinutesAndSeconds() {
        XCTAssertEqual(ThreadClock.elapsed(0), "0:00")
        XCTAssertEqual(ThreadClock.elapsed(9.9), "0:09")
        XCTAssertEqual(ThreadClock.elapsed(221), "3:41")
        XCTAssertEqual(ThreadClock.elapsed(3_725), "1:02:05")
        XCTAssertEqual(ThreadClock.elapsed(-5), "0:00", "a clock that runs backwards never shows a minus")
    }

    /// The Mac's clock leads or trails the phone's by the offset the detail's `servedAt` gave; the
    /// timer is measured on the Mac's, so a phone five minutes slow still starts at 0:00.
    func testTheTimerCorrectsForTheMacsClock() {
        let phoneNow = t0.addingTimeInterval(10)
        XCTAssertEqual(ThreadClock.running(since: t0, now: phoneNow, macOffset: 0), 10)
        XCTAssertEqual(ThreadClock.running(since: t0, now: phoneNow.addingTimeInterval(-300), macOffset: 300), 10,
                       "a phone five minutes slow")
        XCTAssertEqual(ThreadClock.running(since: t0, now: t0.addingTimeInterval(-3), macOffset: 0), 0)
    }

    func testStatusWordsAndThePills() {
        XCTAssertEqual(ThreadStyle.statusWords("answering"), "Answering")
        XCTAssertEqual(ThreadStyle.answeringPill(elapsed: 221), "Answering · 3:41")
        XCTAssertEqual(ThreadStyle.stoppedPill(ran: 232), "Stopped by you · 3:52")
        XCTAssertEqual(ThreadStyle.stoppedPill(ran: nil), "Stopped by you")
        XCTAssertEqual(ThreadClock.silenceWords(120), "No word from your Mac for 2 m")
        XCTAssertEqual(ThreadClock.silenceWords(179), "No word from your Mac for 2 m")
        XCTAssertEqual(ThreadClock.silenceWords(3_900), "No word from your Mac for 1 h 5 m")
    }

    func testARanTurnsDurationIsEndMinusStart() {
        XCTAssertEqual(ThreadClock.ran(turn(1, ended: true)), 232)
        XCTAssertNil(ThreadClock.ran(turn(1)))
    }

    func testTheAskedLineNamesTheSectionOrTheWholePlan() {
        let when = ThreadClock.timeOfDay(t0)
        XCTAssertEqual(ThreadAskedLine.words(anchor: nil, at: t0), "About the whole plan · You · \(when)")
        XCTAssertEqual(ThreadAskedLine.words(anchor: WireThreadAnchor(quote: "q", section: "## 1. Scope"), at: t0),
                       "1. Scope · You · \(when)")
        XCTAssertEqual(ThreadAskedLine.words(anchor: WireThreadAnchor(quote: "q"), at: nil), "You")
    }

    // MARK: - Turn phases

    func testAPhaseIsDecidedByTheTurnAndWhichOneRuns() {
        XCTAssertEqual(ThreadTurnPhase.of(turn(1), running: 1), .answering)
        XCTAssertEqual(ThreadTurnPhase.of(turn(2), running: 1), .queued)
        XCTAssertEqual(ThreadTurnPhase.of(turn(1, ended: true), running: nil), .finished)
        XCTAssertEqual(ThreadTurnPhase.of(turn(1, ended: true, stopped: true), running: nil), .stopped)
        XCTAssertEqual(ThreadTurnPhase.of(turn(3, id: "divider:4"), running: 1), .divider)
        // Open and not running (the thread rests, a runner died): waiting, never "answering".
        XCTAssertEqual(ThreadTurnPhase.of(turn(1), running: nil), .queued)
    }

    func testOnlyTheOldestOpenTurnOfAnAnsweringThreadRuns() {
        let model = ThreadPageModel()
        model.apply(page("answering", [turn(1, ended: true), turn(2), turn(3)]))
        XCTAssertEqual(model.runningTurn?.seq, 2)
        XCTAssertEqual(model.phase(model.turns[2]), .queued, "a message sent mid-turn waits")
        model.apply(page("open", [turn(2, ended: true), turn(3)]))
        XCTAssertNil(model.runningTurn, "a thread that is not answering runs nothing")
    }

    func testTheQuestionIsTheFirstMessageElseTheTitle() {
        let model = ThreadPageModel()
        XCTAssertEqual(model.question, "")
        model.apply(WireThreadPage(thread: summary("open"), turns: [turn(1, ended: true)]))
        XCTAssertEqual(model.question, "q1")
        let bare = ThreadPageModel()
        bare.apply(WireThreadPage(thread: summary("open"), turns: [
            WireThreadTurn(seq: 1, messageID: "divider:2", reply: "Now reading", checkpoint: 1, startedAt: t0, endedAt: t0)]))
        XCTAssertEqual(bare.question, "Why SQLite?")
        XCTAssertEqual(model.agentName, "Claude")
        let old = ThreadPageModel()
        old.apply(WireThreadPage(thread: summary("open", agent: nil)))
        XCTAssertEqual(old.agentName, "Agent")
    }

    // MARK: - Steps

    /// A stopped turn keeps the steps it had finished: the Mac sends none for an ended turn, so
    /// the phone holds the last list it saw, and drops the step that was only in progress.
    func testAStoppedTurnKeepsTheStepsItHadDone() {
        let model = ThreadPageModel()
        let steps = [WireThreadStep(label: "Read PLAN.md", done: true), WireThreadStep(label: "Searched for “x”", done: true),
                     WireThreadStep(label: "Reading notes.md", done: false)]
        model.apply(page("answering", [turn(1, steps: steps)]))
        XCTAssertEqual(model.steps(of: model.turns[0]), steps, "running: the whole list, current step last")
        model.apply(page("open", [turn(1, ended: true, stopped: true)]))
        XCTAssertEqual(model.phase(model.turns[0]), .stopped)
        XCTAssertEqual(model.steps(of: model.turns[0]).map(\.label), ["Read PLAN.md", "Searched for “x”"])
    }

    /// An older Mac sends no steps: nothing is made up to fill the card.
    func testNoStepsFromTheMacMeansNoSteps() {
        let model = ThreadPageModel()
        model.apply(page("answering", [turn(1)]))
        XCTAssertNil(model.turns[0].steps)
        XCTAssertEqual(model.steps(of: model.turns[0]), [])
        model.apply(page("open", [turn(1, ended: true, stopped: true)]))
        XCTAssertEqual(model.steps(of: model.turns[0]), [], "stopped with nothing seen: nothing kept")
    }

    // MARK: - Stop

    func testStopShowsOnlyWhenTheMacCanStopAndATurnRuns() {
        let running = turn(2)
        func state(supported: Bool = true, canAsk: Bool = true, _ running: WireThreadTurn?, stopping: Int? = nil) -> ThreadStopState {
            .of(supported: supported, canAsk: canAsk, running: running, stoppingTurn: stopping)
        }
        XCTAssertEqual(state(running), .ready)
        XCTAssertEqual(state(supported: false, running), .hidden, "an older Mac has no stop")
        XCTAssertEqual(state(canAsk: false, running), .hidden)
        XCTAssertEqual(state(nil), .hidden)
        XCTAssertEqual(state(turn(2, ended: true)), .hidden)
    }

    /// "Stopping…" holds for the turn Stop was pressed on, until that turn is over; a later turn
    /// starts ready again.
    func testStoppingHoldsForTheTurnItWasPressedOn() {
        XCTAssertEqual(ThreadStopState.of(supported: true, canAsk: true, running: turn(2), stoppingTurn: 2), .stopping)
        XCTAssertEqual(ThreadStopState.of(supported: true, canAsk: true, running: turn(3), stoppingTurn: 2), .ready)
        XCTAssertEqual(ThreadStopState.of(supported: true, canAsk: true, running: nil, stoppingTurn: 2), .hidden)
    }

    // MARK: - Liveness

    func testTheMacGoingQuietTurnsThePillAmberAfterTwoMinutes() {
        var clock = t0
        let model = ThreadPageModel(now: { clock })
        model.apply(page("answering", [turn(1)]))
        XCTAssertNil(model.silence(at: t0.addingTimeInterval(119)), "under two minutes: still just working")
        XCTAssertEqual(model.silence(at: t0.addingTimeInterval(120)), 120)
        // A fresh page resets it.
        clock = t0.addingTimeInterval(130)
        model.apply(page("answering", [turn(1)]))
        XCTAssertNil(model.silence(at: t0.addingTimeInterval(200)))
    }

    /// Failures do not count as word: `apply(error)` leaves the last page's time alone.
    func testAFailedPollDoesNotCountAsWord() {
        let model = ThreadPageModel(now: { self.t0 })
        model.apply(page("answering", [turn(1)]))
        model.apply(.disconnected)
        XCTAssertEqual(model.silence(at: t0.addingTimeInterval(300)), 300)
    }

    func testSilenceMeansNothingWhenTheThreadIsNotAnswering() {
        let model = ThreadPageModel(now: { self.t0 })
        XCTAssertNil(model.silence(at: t0.addingTimeInterval(500)), "no page yet")
        model.apply(page("open", [turn(1, ended: true)]))
        XCTAssertNil(model.silence(at: t0.addingTimeInterval(500)))
    }

    // MARK: - Composer

    func testTheComposerSaysWhatAMidTurnMessageWillDo() {
        XCTAssertEqual(ThreadComposerCopy.placeholder(answering: true), "Add to your question…")
        XCTAssertEqual(ThreadComposerCopy.caption(answering: true), "Sent after this answer finishes")
        XCTAssertEqual(ThreadComposerCopy.placeholder(answering: false), "Reply to the agent")
        XCTAssertNil(ThreadComposerCopy.caption(answering: false))
    }

    /// Found driving the screen: the bubble's label was just "You: text", so VoiceOver (and a UI
    /// test) never heard that a message was still queued.
    func testAQueuedBubbleIsSpokenAsQueued() {
        XCTAssertEqual(ThreadBubble.spoken(text: "More?", queued: true, time: nil), "You: More?, Queued")
        XCTAssertEqual(ThreadBubble.spoken(text: "More?", queued: false, time: nil), "You: More?")
        XCTAssertEqual(ThreadBubble.caption(queued: true, time: t0), "Queued · \(ThreadClock.timeOfDay(t0))")
        XCTAssertNil(ThreadBubble.caption(queued: false, time: nil))
    }

    func testTheStopCommandIsKeyedOnItsTurn() {
        let thread = UUID()
        XCTAssertNotEqual(IntakeAction.threadStop(thread, turn: 1), .threadStop(thread, turn: 2))
        XCTAssertEqual(IntakeAction.threadStop(thread, turn: 1), .threadStop(thread, turn: 1))
    }
}
