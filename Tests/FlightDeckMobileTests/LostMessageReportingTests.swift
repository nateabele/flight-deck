import FleetKit
import XCTest
@testable import FlightDeckMobile

/// A stand-in that leaves every verb outstanding until the test answers it. Each file rolls its
/// own, as `SessionTimelineDeliveredTests` explains.
@MainActor
private final class StubFleet: TimelinePaging, PromptSending, PromptAnswering, PresenceReporting {
    private var pendingAcks: [(Result<Void, FleetRequestError>) -> Void] = []
    func viewing(_ session: UUID?) {}
    func markRead(_ id: UUID) {}
    func timelinePage(
        _ request: FleetRequest,
        then completion: @escaping (Result<TimelinePage, FleetRequestError>) -> Void
    ) {}
    func sendPrompt(
        _ command: FleetCommand,
        then completion: @escaping (Result<Void, FleetRequestError>) -> Void
    ) {
        // `FleetConnector` answers `.disconnected` before returning when there is no link.
        if let now = answerSynchronously { completion(now) } else { pendingAcks.append(completion) }
    }
    var answerSynchronously: Result<Void, FleetRequestError>?
    func answerPrompt(
        _ command: FleetCommand,
        then completion: @escaping (Result<Void, FleetRequestError>) -> Void
    ) {}
    func answer(_ result: Result<Void, FleetRequestError>) { pendingAcks.removeFirst()(result) }
}

private final class Clock: @unchecked Sendable {
    var now = Date(timeIntervalSince1970: 5_000_000)
    func advance(_ seconds: TimeInterval) { now.addTimeInterval(seconds) }
}

/// The session screen's model handing a lost message to the sink.
@MainActor
final class SessionTimelineLostMessageTests: XCTestCase {
    private let session = UUID()
    private let clock = Clock()
    private let fleet = StubFleet()
    private var reports: [LostMessageReport] = []
    private var model: SessionTimelineModel!

    override func setUp() {
        super.setUp()
        let clock = self.clock
        model = SessionTimelineModel(sessionID: session, fleet: fleet)
        // The clock jumps between single observations here to stand for an awake phone, so
        // the detector's suspension rule (`Thresholds.asleepAfter`) is off; its own tests
        // cover it.
        var thresholds = LostMessageDetector.Thresholds()
        thresholds.asleepAfter = .infinity
        model.lostDetector = LostMessageDetector(thresholds: thresholds, clock: { clock.now })
        model.lostMessageContext = { [session] _ in
            .init(session: session, activity: "idle", waitingFor: nil, connection: "connected",
                  connectedSince: Date(timeIntervalSince1970: 4_000_000), appBuild: "9 (9)")
        }
        model.lostMessageSink = { [unowned self] in self.reports.append($0) }
    }

    override func tearDown() async throws {
        model.cancelOutstandingWork()
    }

    /// The link died with the frame in flight: the Mac may have it or not. Lost only if
    /// nothing says otherwise within an unanswered send's allowance.
    func testASendThatFailsAtTheTransportIsReportedAsNoAck() {
        model.send("hello there")
        fleet.answer(.failure(.disconnected))
        XCTAssertTrue(reports.isEmpty, "the Mac may still type it and say so")
        clock.advance(30)
        model.observeLostMessages()
        XCTAssertEqual(reports.map(\.stage), ["noAck"])
        XCTAssertEqual(reports.first?.session, session)
        XCTAssertEqual(reports.first?.textPreview, "hello there")
        XCTAssertEqual(reports.first?.appBuild, "9 (9)")
    }

    /// **The 2026-11-13 report.** The link died ten seconds after the send. The Mac typed the
    /// prompt 1.5 s later and said so (`promptTyped`), so nothing was lost and nothing is
    /// reported.
    func testAnInFlightDropTheMacTypesAnywayIsNotReported() {
        model.send("hello there")
        let token = try! XCTUnwrap(model.outbox.entries.first?.id)
        clock.advance(10)
        fleet.answer(.failure(.disconnected))
        clock.advance(2)
        model.promptTyped(token)
        model.observeLostMessages()
        clock.advance(25)
        model.observeLostMessages()
        XCTAssertTrue(reports.isEmpty)
        XCTAssertEqual(model.outbox.entries.first?.state, .delivered)
    }

    /// Typed while the phone had no link: the frame never left, the reader is told "wasn't
    /// sent" with a retry, and nothing was lost. Reporting it would open a fix agent on the Mac
    /// for every message sent from a lift.
    func testASendRefusedForWantOfALinkIsNotReported() {
        fleet.answerSynchronously = .failure(.disconnected)
        model.send("hello there")
        XCTAssertTrue(reports.isEmpty)
        clock.advance(3_600)
        model.observeLostMessages()
        XCTAssertTrue(reports.isEmpty)
    }

    func testARefusalFromTheMacIsReportedAsFailed() {
        model.send("hello there")
        fleet.answer(.failure(.server(code: "not_running")))
        XCTAssertEqual(reports.map(\.stage), ["failed"])
        XCTAssertEqual(reports.first?.failureReason, "There's no agent running in this tab right now.")
    }

    func testAnAckedMessageIsReportedWhenItIsNeverTypedAndTheSessionSitsIdle() {
        model.send("hello there")
        fleet.answer(.success(()))
        XCTAssertTrue(reports.isEmpty)
        clock.advance(61)
        model.observeLostMessages()
        XCTAssertEqual(reports.map(\.stage), ["neverDelivered"])
    }

    func testTheTickerNoticesALossNothingAnnounces() async throws {
        model.lostMessageTick = .milliseconds(10)
        model.send("hello there")
        fleet.answer(.success(()))
        clock.advance(61)
        let deadline = ContinuousClock.now + .seconds(5)
        while reports.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(reports.map(\.stage), ["neverDelivered"])
    }

    func testADeliveredMessageTheTranscriptNeverShowsIsReportedAsNeverApplied() {
        model.send("hello there")
        let token = model.outbox.entries[0].id
        fleet.answer(.success(()))
        model.promptTyped(token)
        clock.advance(91)
        model.observeLostMessages()
        XCTAssertEqual(reports.map(\.stage), ["neverApplied"])
        XCTAssertEqual(reports.first?.messageToken, token)
    }

    func testAModelWithNoSinkDetectsNothingAndDoesNotCrash() {
        model.lostMessageSink = nil
        model.send("hello there")
        fleet.answer(.failure(.disconnected))
        XCTAssertTrue(reports.isEmpty)
    }
}

/// `FleetModel`'s queue of reports on their way to the Mac.
@MainActor
final class FleetModelLostMessageTests: XCTestCase {
    private typealias Done = (Result<Void, FleetRequestError>) -> Void

    private var sent: [(command: FleetCommand, done: Done)] = []
    private var model: FleetModel!
    private var linkUp = true

    override func setUp() {
        super.setUp()
        model = FleetModel.fixture()
        model.lostMessageLinkIsUp = { [unowned self] in self.linkUp }
        model.lostMessageSender = { [unowned self] command, done in self.sent.append((command, done)) }
    }

    private func report() -> LostMessageReport {
        LostMessageReport(
            messageToken: UUID(), session: UUID(), stage: "noAck", failureReason: nil, textLength: 1,
            textPreview: "x", sentAt: Date(timeIntervalSince1970: 0), acceptedAt: nil, deliveredAt: nil,
            failedAt: nil, detectedAt: Date(timeIntervalSince1970: 1), activity: nil, waitingFor: nil,
            connection: "connected", appBuild: "1")
    }

    private func token(_ command: FleetCommand) -> UUID? {
        if case .reportLostMessage(let token, _) = command { return token } else { return nil }
    }

    func testAReportGoesOutAsClientLostMessageAndIsDroppedOnceAcked() {
        model.reportLostMessage(report())
        XCTAssertEqual(sent.count, 1)
        XCTAssertNotNil(token(sent[0].command))
        sent[0].done(.success(()))
        XCTAssertTrue(model.lostMessageQueue.unsent.isEmpty)
    }

    func testAReportMadeWhileOfflineWaitsAndGoesOutOnTheNextConnection() {
        linkUp = false
        model.reportLostMessage(report())
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(model.lostMessageQueue.unsent.count, 1)

        linkUp = true
        model.flushLostMessages()
        XCTAssertEqual(sent.count, 1)
    }

    func testAnUnackedReportIsResentUnderTheSameTokenAndNotWhileOnTheWire() {
        model.reportLostMessage(report())
        model.flushLostMessages()
        XCTAssertEqual(sent.count, 1, "already on the wire")

        let first = token(sent[0].command)
        sent[0].done(.failure(.disconnected))
        model.flushLostMessages()
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(token(sent[1].command), first, "a resend reuses the report's token so the Mac dedupes")
    }

    /// An older Mac drops the socket on this op; the phone must not reconnect and do it again
    /// for ever.
    func testItStopsSendingAfterTheLinkDiesTwiceWithAReportOnIt() {
        model.reportLostMessage(report())
        sent[0].done(.failure(.disconnected))
        model.flushLostMessages()
        sent[1].done(.failure(.disconnected))
        model.flushLostMessages()
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(model.lostMessageQueue.unsent.count, 1, "kept, not sent")
    }

    func testARefusalDropsTheReportInsteadOfRetryingIt() {
        model.reportLostMessage(report())
        sent[0].done(.failure(.server(code: "unhandled")))
        XCTAssertTrue(model.lostMessageQueue.unsent.isEmpty)
    }

    func testTheQueueHoldsAtMostFifty() {
        linkUp = false
        for _ in 0..<60 { model.reportLostMessage(report()) }
        XCTAssertEqual(model.lostMessageQueue.unsent.count, 50)
    }
}
