import XCTest
@testable import FleetKit

/// When a message the phone sent has gone missing, and how it says so.
final class LostMessageDetectorTests: XCTestCase {
    /// The clock the detector reads, advanced by hand. A class so the closure the detector
    /// holds sees the advance.
    private final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_000_000)
        func advance(_ seconds: TimeInterval) { now.addTimeInterval(seconds) }
    }

    private let session = UUID()
    private let clock = Clock()
    private var detector: LostMessageDetector!
    private var outbox = PromptOutbox()

    override func setUp() {
        super.setUp()
        let clock = self.clock
        // These tests jump the clock between single observations to stand for an awake phone
        // ticking all the way through, so the suspension rule is turned off here. The
        // "a phone that was asleep" tests below tick for real, with the production thresholds.
        var thresholds = LostMessageDetector.Thresholds()
        thresholds.asleepAfter = .infinity
        detector = LostMessageDetector(thresholds: thresholds, clock: { clock.now })
    }

    private func context(
        activity: String? = "busy", waitingFor: String? = nil, connected: Bool = true,
        sessionOpen: Bool = true
    ) -> LostMessageDetector.Context {
        .init(
            session: session, activity: activity, waitingFor: waitingFor,
            connection: connected ? "connected" : "lost",
            connectedSince: connected ? Date(timeIntervalSince1970: 900_000) : nil,
            appBuild: "1.2 (34)", sessionOpen: sessionOpen
        )
    }

    @discardableResult
    private func observe(_ ctx: LostMessageDetector.Context? = nil) -> [LostMessageReport] {
        detector.observe(outbox.entries, context: ctx ?? context())
    }

    // MARK: noAck

    func testASendStillUnansweredAfterThirtySecondsIsReportedAsNoAck() {
        let token = UUID()
        outbox.add(id: token, text: "ship it", alreadyShowing: [])
        XCTAssertTrue(observe().isEmpty)

        clock.advance(29)
        XCTAssertTrue(observe().isEmpty, "29 s is inside the allowance")

        clock.advance(1)
        let reports = observe()
        XCTAssertEqual(reports.map(\.stage), ["noAck"])
        XCTAssertEqual(reports.first?.messageToken, token)
        XCTAssertEqual(reports.first?.session, session)
    }

    /// A transport failure is "no answer came", not "the Mac does not have it", so it gets the
    /// same allowance an unanswered send gets, on a live link, before it is called lost.
    func testATransportFailureIsReportedAsNoAckOnceTheAllowanceRunsOnALiveLink() {
        let token = UUID()
        outbox.add(id: token, text: "hello", alreadyShowing: [])
        observe()
        clock.advance(15)
        outbox.fail(token, "Your Mac didn't confirm it got this.", canRetry: false,
                    origin: .transport)

        XCTAssertTrue(observe().isEmpty, "15 s since the send is inside the allowance")
        clock.advance(14)
        XCTAssertTrue(observe().isEmpty, "29 s is still inside it")
        clock.advance(1)
        let reports = observe()
        XCTAssertEqual(reports.map(\.stage), ["noAck"])
        XCTAssertEqual(reports.first?.failureReason, "Your Mac didn't confirm it got this.")
    }

    /// **The 2026-11-13 report.** The link died ten seconds after the send, during a Mac-side
    /// stall, with the frame already written. The Mac typed the prompt 1.5 s later and
    /// replayed `promptTyped` when the phone reconnected. Reporting the failure the moment it
    /// was filed accused a message that landed. The clock does not run while there is no link,
    /// because the phone cannot hear `promptTyped` then, and it restarts when a link comes up.
    func testALinkThatDiesWithTheFrameInFlightIsNotReportedWhenTheMacTypesItAfterAll() {
        let token = UUID()
        outbox.add(id: token, text: "hello", alreadyShowing: [])
        observe()
        clock.advance(10)
        outbox.fail(token, "Not connected to your Mac, so this wasn't sent.", canRetry: true,
                    origin: .transport)
        XCTAssertTrue(observe(context(connected: false)).isEmpty,
                      "an in-flight drop is not yet a lost message")

        clock.advance(60)
        XCTAssertTrue(observe(context(connected: false)).isEmpty,
                      "no link, so no promptTyped could have arrived: nothing is late")

        // Back on a link that came up just now, and the Mac's replay says it typed it.
        let reconnected = LostMessageDetector.Context(
            session: session, activity: "busy", waitingFor: nil, connection: "connected",
            connectedSince: clock.now, appBuild: "1.2 (34)"
        )
        XCTAssertTrue(observe(reconnected).isEmpty, "a fresh link gets the full allowance")
        clock.advance(3)
        outbox.deliver(token)
        clock.advance(60)
        XCTAssertTrue(observe(reconnected).isEmpty,
                      "typed into a busy agent: the Mac had it all along, nothing was lost")
    }

    /// And if the link comes back and nothing says the Mac has it, it IS reported, once the
    /// allowance runs from the reconnect.
    func testAnInFlightDropWithNoWordAfterReconnectingIsReportedAsNoAck() {
        let token = UUID()
        outbox.add(id: token, text: "hello", alreadyShowing: [])
        observe()
        clock.advance(10)
        outbox.fail(token, "lost", canRetry: true, origin: .transport)
        observe(context(connected: false))
        clock.advance(20)
        let reconnected = LostMessageDetector.Context(
            session: session, activity: "busy", waitingFor: nil, connection: "connected",
            connectedSince: clock.now, appBuild: "1.2 (34)"
        )
        XCTAssertTrue(observe(reconnected).isEmpty)
        clock.advance(29)
        XCTAssertTrue(observe(reconnected).isEmpty)
        clock.advance(1)
        XCTAssertEqual(observe(reconnected).map(\.stage), ["noAck"])
    }

    /// Never sent for want of a link, and the reader was told so: not a lost message, now or
    /// after any wait.
    func testAnOfflineRefusalIsNeverReported() {
        let token = UUID()
        outbox.add(id: token, text: "hello", alreadyShowing: [])
        observe()
        outbox.fail(token, "Not connected to your Mac, so this wasn't sent.", canRetry: true,
                    origin: .offline)
        XCTAssertTrue(observe(context(connected: false)).isEmpty)
        clock.advance(3_600)
        XCTAssertTrue(observe().isEmpty)
    }

    func testAnAckedSendIsNeverReportedAsNoAck() {
        let token = UUID()
        outbox.add(id: token, text: "hello", alreadyShowing: [])
        observe()
        clock.advance(5)
        outbox.accept(token)
        clock.advance(40)
        XCTAssertTrue(observe().isEmpty, "busy session, accepted: the Mac may still be holding it")
    }

    // MARK: neverDelivered

    func testAcceptedThenSixtySecondsOfIdleIsReportedAsNeverDelivered() {
        let token = UUID()
        outbox.add(id: token, text: "hello", alreadyShowing: [])
        outbox.accept(token)
        XCTAssertTrue(observe(context(activity: "idle")).isEmpty)

        clock.advance(59)
        XCTAssertTrue(observe(context(activity: "idle")).isEmpty)

        clock.advance(1)
        let reports = observe(context(activity: "idle"))
        XCTAssertEqual(reports.map(\.stage), ["neverDelivered"])
        XCTAssertEqual(reports.first?.activity, "idle")
    }

    func testWaitingCountsAsNotBusyAndKeepsItsReason() {
        let token = UUID()
        outbox.add(id: token, text: "hello", alreadyShowing: [])
        outbox.accept(token)
        observe(context(activity: "waiting", waitingFor: "approve Bash"))
        clock.advance(60)
        let reports = observe(context(activity: "waiting", waitingFor: "approve Bash"))
        XCTAssertEqual(reports.first?.waitingFor, "approve Bash")
    }

    /// **The fixture that distinguishes.** The Mac holds a prompt through a long turn; sitting
    /// accepted for ten minutes in a session that stays busy is the Mac doing its job.
    func testABusySessionNeverTriggersTheIdleRule() {
        let token = UUID()
        outbox.add(id: token, text: "hello", alreadyShowing: [])
        outbox.accept(token)
        for _ in 0..<10 {
            XCTAssertTrue(observe(context(activity: "busy")).isEmpty)
            clock.advance(60)
        }
    }

    func testABusyInterludeRestartsTheIdleClock() {
        let token = UUID()
        outbox.add(id: token, text: "hello", alreadyShowing: [])
        outbox.accept(token)
        observe(context(activity: "idle"))
        clock.advance(50)
        observe(context(activity: "busy"))
        clock.advance(50)
        XCTAssertTrue(observe(context(activity: "idle")).isEmpty, "idle only just resumed")
        clock.advance(59)
        XCTAssertTrue(observe(context(activity: "idle")).isEmpty)
        clock.advance(1)
        XCTAssertEqual(observe(context(activity: "idle")).map(\.stage), ["neverDelivered"])
    }

    func testFifteenMinutesAcceptedIsReportedWhateverTheActivity() {
        let token = UUID()
        outbox.add(id: token, text: "hello", alreadyShowing: [])
        outbox.accept(token)
        observe(context(activity: "busy"))
        clock.advance(899)
        XCTAssertTrue(observe(context(activity: "busy")).isEmpty)
        clock.advance(1)
        XCTAssertEqual(observe(context(activity: "busy")).map(\.stage), ["neverDelivered"])
    }

    /// A phone that was offline cannot have heard `promptTyped`, and its activity is stale.
    /// Nothing is reported while the link is down.
    func testTimeSpentDisconnectedDoesNotCountAgainstTheMac() {
        let token = UUID()
        outbox.add(id: token, text: "hello", alreadyShowing: [])
        outbox.accept(token)
        observe(context(activity: "idle", connected: false))
        clock.advance(600)
        XCTAssertTrue(observe(context(activity: "idle", connected: false)).isEmpty)
    }

    // MARK: neverApplied

    func testDeliveredButNotRetiredAfterNinetySecondsIdleIsReportedAsNeverApplied() {
        let token = UUID()
        outbox.add(id: token, text: "hello", alreadyShowing: [])
        outbox.accept(token)
        observe()
        clock.advance(10)
        outbox.deliver(token)
        observe(context(activity: "idle"))
        clock.advance(89)
        XCTAssertTrue(observe(context(activity: "idle")).isEmpty)
        clock.advance(1)
        let report = observe(context(activity: "idle")).first
        XCTAssertEqual(report?.stage, "neverApplied")
        XCTAssertEqual(report?.sentAt, Date(timeIntervalSince1970: 1_000_000))
        XCTAssertEqual(report?.acceptedAt, Date(timeIntervalSince1970: 1_000_000))
        XCTAssertEqual(report?.deliveredAt, Date(timeIntervalSince1970: 1_000_010))
    }

    /// **The 2026-11-06 report.** Typed into an agent two minutes into one Bash call (a
    /// vitest run of up to 4 × 200 s). Claude Code queued it (`queue-operation enqueue` in
    /// the transcript 55 ms after `promptTyped`) and writes a queued prompt to the transcript
    /// only when the running tool call returns. The phone reported `neverApplied` 90 s
    /// after delivery while the session was still busy with that same call.
    func testABusySessionHoldsATypedMessageWithoutItBeingLost() {
        let token = UUID()
        outbox.add(id: token, text: "hello", alreadyShowing: [])
        outbox.accept(token)
        outbox.deliver(token)
        observe(context(activity: "busy"))
        clock.advance(170)
        XCTAssertTrue(observe(context(activity: "busy")).isEmpty)
        clock.advance(10 * 60)
        XCTAssertTrue(observe(context(activity: "busy")).isEmpty)
    }

    func testAPermissionPromptHoldsATypedMessageToo() {
        let token = UUID()
        outbox.add(id: token, text: "hello", alreadyShowing: [])
        outbox.accept(token)
        outbox.deliver(token)
        observe(context(activity: "waiting", waitingFor: "permission"))
        clock.advance(10 * 60)
        XCTAssertTrue(observe(context(activity: "waiting", waitingFor: "permission")).isEmpty)
    }

    /// The tool call returns, the turn ends, and the queued message still has not shown up:
    /// an idle agent takes a queued prompt at once, so this one is lost.
    func testIdleAfterTheBusyTurnEndsStartsTheClock() {
        let token = UUID()
        outbox.add(id: token, text: "hello", alreadyShowing: [])
        outbox.accept(token)
        outbox.deliver(token)
        observe(context(activity: "busy"))
        clock.advance(5 * 60)
        XCTAssertTrue(observe(context(activity: "idle")).isEmpty)
        clock.advance(89)
        XCTAssertTrue(observe(context(activity: "idle")).isEmpty)
        clock.advance(1)
        XCTAssertEqual(observe(context(activity: "idle")).map(\.stage), ["neverApplied"])
    }

    func testABusyInterludeRestartsTheNeverAppliedClock() {
        let token = UUID()
        outbox.add(id: token, text: "hello", alreadyShowing: [])
        outbox.accept(token)
        outbox.deliver(token)
        observe(context(activity: "idle"))
        clock.advance(60)
        observe(context(activity: "busy"))
        clock.advance(10)
        observe(context(activity: "idle"))
        clock.advance(80)
        XCTAssertTrue(observe(context(activity: "idle")).isEmpty)
        clock.advance(10)
        XCTAssertEqual(observe(context(activity: "idle")).map(\.stage), ["neverApplied"])
    }

    func testThirtyMinutesDeliveredIsReportedWhateverTheActivity() {
        let token = UUID()
        outbox.add(id: token, text: "hello", alreadyShowing: [])
        outbox.accept(token)
        outbox.deliver(token)
        observe()
        clock.advance(30 * 60 - 1)
        XCTAssertTrue(observe().isEmpty)
        clock.advance(1)
        XCTAssertEqual(observe().map(\.stage), ["neverApplied"])
    }

    /// **The 2026-11-13 report, second half.** Once the replay keeps `promptTyped` for a session
    /// closed in the gap (`FleetReplayFoldTests.testASessionRemovedInTheGapKeepsItsPromptOutcomes`),
    /// the row reaches `.delivered` — and then nothing can retire it: `reconcile` runs on a
    /// transcript fetch, and a fetch for a closed session is `unknown_session`. Left alone the
    /// ceiling would file `neverApplied` thirty minutes on, about a message the Mac typed and
    /// the agent acted on (the message was "…and then close this session"). Whether a typed
    /// message landed is a question for a transcript the phone can no longer read, so a closed
    /// session ends the accusation.
    func testATypedMessageWhoseSessionHasClosedIsNeverReported() {
        let token = UUID()
        outbox.add(id: token, text: "close this session", alreadyShowing: [])
        outbox.accept(token)
        outbox.deliver(token)
        let closed = context(activity: nil, sessionOpen: false)
        observe(closed)
        clock.advance(31 * 60)
        XCTAssertTrue(observe(closed).isEmpty)
    }

    /// The other side of that line, kept on purpose. Closing a tab drops its prompt queue
    /// (`SessionStore`'s close path) without a `promptExpired`, so a message still `.accepted`
    /// when its session closes really was never typed, and saying so is the detector's job.
    func testAQueuedMessageWhoseSessionHasClosedIsStillReported() {
        let token = UUID()
        outbox.add(id: token, text: "hello", alreadyShowing: [])
        outbox.accept(token)
        let closed = context(activity: nil, sessionOpen: false)
        observe(closed)
        clock.advance(15 * 60)
        XCTAssertEqual(observe(closed).map(\.stage), ["neverDelivered"])
    }

    func testAnEntryReconcileRetiresIsNeverReported() {
        let token = UUID()
        outbox.add(id: token, text: "hello", alreadyShowing: [])
        outbox.accept(token)
        outbox.deliver(token)
        observe()
        outbox.reconcile(with: [TimelineItem(id: "1#0", kind: .userTurn, status: .complete,
                                             body: .init(text: "hello"))])
        clock.advance(600)
        XCTAssertTrue(observe().isEmpty)
    }

    // MARK: a phone that was asleep

    /// A detector with the production thresholds, ticked the way `SessionTimelineModel`
    /// ticks it: every five seconds while the app runs, and not at all while iOS has it
    /// suspended.
    private func awakeDetector() -> LostMessageDetector {
        let clock = self.clock
        return LostMessageDetector(clock: { clock.now })
    }

    private func tick(
        _ detector: inout LostMessageDetector, for seconds: TimeInterval, activity: String = "busy"
    ) -> [LostMessageReport] {
        var reports: [LostMessageReport] = []
        var elapsed: TimeInterval = 0
        while elapsed < seconds {
            clock.advance(5)
            elapsed += 5
            reports += detector.observe(outbox.entries, context: context(activity: activity))
        }
        return reports
    }

    /// **The 2026-11-04 report.** Sent, typed into a busy agent, and the phone was locked
    /// seconds later. The agent took the message mid-turn 23 s after it was typed, but the
    /// phone was suspended and fetched nothing. It woke 17 minutes later. Its socket still
    /// said `connected` (iOS had not yet noticed it was dead), so `connectedSince` gave no
    /// cover, and the first tick reported `neverApplied` before any fetch could run.
    /// Time the phone could not observe is not time the Mac was late.
    func testTimeThePhoneSpentSuspendedDoesNotCountAgainstTheMac() {
        var detector = awakeDetector()
        let token = UUID()
        outbox.add(id: token, text: "hello", alreadyShowing: [])
        outbox.accept(token)
        outbox.deliver(token)
        let idle = context(activity: "idle")
        XCTAssertTrue(detector.observe(outbox.entries, context: idle).isEmpty)
        XCTAssertTrue(tick(&detector, for: 10, activity: "idle").isEmpty)

        clock.advance(17 * 60)
        XCTAssertTrue(detector.observe(outbox.entries, context: idle).isEmpty,
                      "the first observation after a suspension must not report")
        XCTAssertTrue(tick(&detector, for: 85, activity: "idle").isEmpty)
        XCTAssertEqual(tick(&detector, for: 5, activity: "idle").map(\.stage), ["neverApplied"],
                       "still missing after a full awake allowance: that one is lost")
    }

    func testASuspensionRestartsTheNoAckAllowanceToo() {
        var detector = awakeDetector()
        outbox.add(id: UUID(), text: "hello", alreadyShowing: [])
        XCTAssertTrue(detector.observe(outbox.entries, context: context()).isEmpty)
        clock.advance(10 * 60)
        XCTAssertTrue(detector.observe(outbox.entries, context: context()).isEmpty)
        XCTAssertTrue(tick(&detector, for: 25).isEmpty)
        XCTAssertEqual(tick(&detector, for: 5).map(\.stage), ["noAck"])
    }

    func testIdleSeenBeforeASuspensionIsNotIdleAfterIt() {
        var detector = awakeDetector()
        let token = UUID()
        outbox.add(id: token, text: "hello", alreadyShowing: [])
        outbox.accept(token)
        XCTAssertTrue(detector.observe(outbox.entries, context: context(activity: "idle")).isEmpty)
        clock.advance(10 * 60)
        XCTAssertTrue(detector.observe(outbox.entries, context: context(activity: "idle")).isEmpty)
    }

    /// The ticker's own cadence is never mistaken for a suspension.
    func testAnAwakePhoneTickingEveryFiveSecondsStillReportsOnTime() {
        var detector = awakeDetector()
        let token = UUID()
        outbox.add(id: token, text: "hello", alreadyShowing: [])
        outbox.accept(token)
        outbox.deliver(token)
        XCTAssertTrue(detector.observe(outbox.entries, context: context(activity: "idle")).isEmpty)
        XCTAssertTrue(tick(&detector, for: 85, activity: "idle").isEmpty)
        XCTAssertEqual(tick(&detector, for: 5, activity: "idle").map(\.stage), ["neverApplied"])
    }

    // MARK: failed

    func testAMacFailureIsReportedAsFailedWithItsReason() {
        let token = UUID()
        outbox.add(id: token, text: "hello", alreadyShowing: [])
        outbox.accept(token)
        observe()
        outbox.fail(token, "Your Mac stayed busy and didn't send this in time.", origin: .mac)
        let reports = observe()
        XCTAssertEqual(reports.map(\.stage), ["failed"])
        XCTAssertEqual(reports.first?.failureReason, "Your Mac stayed busy and didn't send this in time.")
        XCTAssertNotNil(reports.first?.failedAt)
    }

    // MARK: once per stage

    func testEachStageIsReportedAtMostOncePerEntry() {
        outbox.add(id: UUID(), text: "hello", alreadyShowing: [])
        observe()
        clock.advance(30)
        XCTAssertEqual(observe().count, 1)
        clock.advance(300)
        XCTAssertTrue(observe().isEmpty)
        XCTAssertTrue(observe().isEmpty)
    }

    func testARetriedSendCanLoseAgainAtALaterStageButNotTheSameOne() {
        let token = UUID()
        outbox.add(id: token, text: "hello", alreadyShowing: [])
        observe()
        outbox.fail(token, "The link dropped", canRetry: true, origin: .transport)
        observe()
        clock.advance(30)
        XCTAssertEqual(observe().map(\.stage), ["noAck"])

        outbox.retry(token)
        observe()
        clock.advance(31)
        XCTAssertTrue(observe().isEmpty, "noAck was already filed for this message")

        outbox.accept(token)
        outbox.deliver(token)
        observe(context(activity: "idle"))
        clock.advance(90)
        XCTAssertEqual(observe(context(activity: "idle")).map(\.stage), ["neverApplied"])
    }

    // MARK: the report's content

    func testTheReportCarriesTheTextLengthAndTheFirst200Characters() {
        let text = String(repeating: "é", count: 250)
        outbox.add(id: UUID(), text: text, alreadyShowing: [])
        observe()
        clock.advance(30)
        let report = observe().first
        XCTAssertEqual(report?.textLength, 250)
        XCTAssertEqual(report?.textPreview, String(repeating: "é", count: 200))
        XCTAssertEqual(report?.appBuild, "1.2 (34)")
        XCTAssertEqual(report?.detectedAt, clock.now)
    }
}
