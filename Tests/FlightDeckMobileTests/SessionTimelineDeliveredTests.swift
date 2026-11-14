import FleetKit
import XCTest
@testable import FlightDeckMobile

/// A stand-in that answers both verbs on demand. Modelled on `SessionTimelinePromptTests`'
/// `StubFleet` — each file rolls its own because the protocol conformance is trivial and a
/// shared one would be a dependency across files that otherwise know nothing of each other.
@MainActor
private final class StubFleet: TimelinePaging, PromptSending, PromptAnswering, PresenceReporting {
    private(set) var viewingReports: [UUID?] = []
    func viewing(_ session: UUID?) { viewingReports.append(session) }

    private(set) var requests: [FleetRequest] = []
    private(set) var commands: [FleetCommand] = []
    private var pendingPages: [(Result<TimelinePage, FleetRequestError>) -> Void] = []
    private var pendingAcks: [(Result<Void, FleetRequestError>) -> Void] = []

    var promptTokens: [UUID] {
        commands.compactMap { if case .prompt(_, let t, _, _) = $0 { return t } else { return nil } }
    }

    func timelinePage(
        _ request: FleetRequest,
        then completion: @escaping (Result<TimelinePage, FleetRequestError>) -> Void
    ) {
        requests.append(request)
        pendingPages.append(completion)
    }

    func markRead(_ id: UUID) {}

    func sendPrompt(
        _ command: FleetCommand,
        then completion: @escaping (Result<Void, FleetRequestError>) -> Void
    ) {
        commands.append(command)
        pendingAcks.append(completion)
    }

    var sent: FleetCommand?

    func answerPrompt(
        _ command: FleetCommand,
        then completion: @escaping (Result<Void, FleetRequestError>) -> Void
    ) {
        sent = command
    }

    func answerCommand(_ result: Result<Void, FleetRequestError>, line: UInt = #line) {
        guard !pendingAcks.isEmpty else {
            return XCTFail("no command was sent", line: line)
        }
        pendingAcks.removeFirst()(result)
    }

    func answerPage(_ result: Result<TimelinePage, FleetRequestError>, line: UInt = #line) {
        guard !pendingPages.isEmpty else {
            return XCTFail("no page was requested", line: line)
        }
        pendingPages.removeFirst()(result)
    }

    /// Spins the main actor until a page request is outstanding, then answers it. The same
    /// device as `SessionTimelineBlockedTests.StubPager.answerWhenAsked` — a background chase
    /// sleeps between attempts, so a test driving it cannot know exactly when the next request
    /// will exist.
    func answerWhenAsked(
        _ result: Result<TimelinePage, FleetRequestError>, line: UInt = #line
    ) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while pendingPages.isEmpty {
            guard ContinuousClock.now < deadline else {
                return XCTFail("no page was ever asked for", line: line)
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
        pendingPages.removeFirst()(result)
    }
}

/// `SessionTimelineModel.promptTyped(_:)` — the phone's side of `FleetEvent.promptTyped`,
/// which reports the exact moment the Mac typed a queued prompt into the agent. See
/// `PromptOutbox.deliver`.
@MainActor
final class SessionTimelineDeliveredTests: XCTestCase {
    private let session = UUID()

    private func model(_ fleet: StubFleet) -> SessionTimelineModel {
        SessionTimelineModel(sessionID: session, fleet: fleet)
    }

    /// `.accepted` is the state a `promptTyped` event always arrives on top of: the Mac has
    /// already acked, and this is the report that it went further and actually typed the
    /// thing in.
    func testPromptTypedMovesAnAcceptedEntryToDelivered() {
        let fleet = StubFleet()
        let model = model(fleet)
        model.send("ship it")
        fleet.answerCommand(.success(()))
        let token = try! XCTUnwrap(fleet.promptTokens.first)

        model.promptTyped(token)

        XCTAssertEqual(model.outbox.entries.map(\.state), [.delivered])
    }

    /// `promptTyped` arrives off the socket, entirely outside `fetch`'s success path — the
    /// only other place `rebuild()` runs. Without its own call, a just-delivered ghost would
    /// sit in `outbox.entries` unseen in `model.rendered` until an unrelated fetch happened to
    /// land, which is the regression `rebuild()`'s doc comment claims cannot happen.
    func testPromptTypedMakesTheGhostAppearInRenderedWithoutAnotherFetch() {
        let fleet = StubFleet()
        let model = model(fleet)
        model.open()
        fleet.answerPage(.success(TimelinePage(
            session: session, items: [], start: 0, end: 0, hasMore: false, reset: false
        )))
        model.send("ship it")
        fleet.answerCommand(.success(()))
        let token = try! XCTUnwrap(fleet.promptTokens.first)
        let renderedBefore = model.rendered
        let rebuildsBefore = model.rebuildCount

        model.promptTyped(token)

        XCTAssertEqual(model.rebuildCount, rebuildsBefore + 1,
                       "the delivery itself must recompute rendered exactly once")
        XCTAssertEqual(model.rendered.count, renderedBefore.count + 1,
                       "the delivered entry becomes a ghost row in rendered")
        XCTAssertTrue(model.rendered.last?.isGhost ?? false,
                      "the new row is the ghost, not a real transcript item")
    }

    /// A "nothing new" page for the given session — the ordinary shape of a poll that lands
    /// while the ghost is still waiting on its own turn.
    private func emptyPage() -> TimelinePage {
        TimelinePage(session: session, items: [], start: 0, end: 0, hasMore: false, reset: false)
    }

    /// The direct regression test for the reported bug: a delivered ghost must retire on its
    /// own, from `chaseDelivery`'s background retries, with no screen-scoped trigger firing at
    /// all — nothing here ever calls `updateStatus`, `linkResumed`, or re-opens the screen.
    func testChaseDeliveryRetiresGhostWithNoOtherTrigger() async throws {
        let fleet = StubFleet()
        let model = model(fleet)
        model.deliveryChaseRetries = [.milliseconds(1), .milliseconds(1), .milliseconds(1)]
        model.send("ship it")
        fleet.answerCommand(.success(()))
        let token = try XCTUnwrap(fleet.promptTokens.first)
        // If an assertion below fails before the chase retires the entry on its own, this stops
        // it rather than leaving a background `Task` polling `loadNewer()` for up to fifteen
        // minutes of task time inside the same process running the rest of the suite.
        defer { model.dismiss(token) }

        model.promptTyped(token)
        XCTAssertEqual(model.outbox.entries.map(\.state), [.delivered])

        // The fetch `send`'s own success handler kicked off, then two of the chase's own
        // retries, all landing with nothing new yet.
        await fleet.answerWhenAsked(.success(emptyPage()))
        await fleet.answerWhenAsked(.success(emptyPage()))
        // Finally, the matching turn shows up in the transcript.
        await fleet.answerWhenAsked(.success(.init(
            session: session,
            items: [TimelineItem(
                id: "10#0", kind: .userTurn, status: .complete, body: .init(text: "ship it")
            )],
            start: 0, end: 10, hasMore: false, reset: false
        )))

        let deadline = ContinuousClock.now + .seconds(5)
        while !model.outbox.entries.isEmpty {
            guard ContinuousClock.now < deadline else {
                return XCTFail("the chase never retired the ghost")
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    /// No orphaned `Task` keeps calling `loadNewer()` once a chased entry is dismissed — proven
    /// by the fleet's request count plateauing rather than continuing to grow across several
    /// more of the schedule's rounds.
    func testChaseStopsOnceDismissed() async throws {
        let fleet = StubFleet()
        let model = model(fleet)
        model.deliveryChaseRetries = Array(repeating: .milliseconds(30), count: 6)
        model.send("ship it")
        fleet.answerCommand(.success(()))
        let token = try XCTUnwrap(fleet.promptTokens.first)
        // Belt-and-braces alongside the `dismiss(token)` call below: if an assertion fails
        // first, this still stops the chase rather than leaving it running in the background.
        defer { model.dismiss(token) }

        model.promptTyped(token)
        // The send's own post-ack fetch, then one round of the chase's own retries — both
        // landing with nothing new.
        await fleet.answerWhenAsked(.success(emptyPage()))
        await fleet.answerWhenAsked(.success(emptyPage()))

        let countAtDismiss = fleet.requests.count
        model.dismiss(token)

        // Give the chase several more scheduled rounds' worth of real time to prove it does
        // not ask again.
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(fleet.requests.count, countAtDismiss,
                       "a dismissed ghost's chase must not keep polling")
        XCTAssertTrue(model.outbox.entries.isEmpty)
    }

    /// Two prompts delivered concurrently retire independently: the first's matching turn
    /// landing must not stop, block, or otherwise interfere with the second's own chase.
    func testConcurrentDeliveriesRetireIndependently() async throws {
        let fleet = StubFleet()
        let model = model(fleet)
        model.deliveryChaseRetries = Array(repeating: .milliseconds(1), count: 6)

        model.send("first")
        fleet.answerCommand(.success(()))
        let tokenA = try XCTUnwrap(fleet.promptTokens.first)
        await fleet.answerWhenAsked(.success(emptyPage())) // first's own post-ack fetch

        model.send("second")
        fleet.answerCommand(.success(()))
        let tokenB = try XCTUnwrap(fleet.promptTokens.last)
        await fleet.answerWhenAsked(.success(emptyPage())) // second's own post-ack fetch
        // If an assertion below fails before both chases retire on their own, this stops both
        // rather than leaving either polling `loadNewer()` in the background for the rest of
        // the suite's run.
        defer {
            model.dismiss(tokenA)
            model.dismiss(tokenB)
        }

        model.promptTyped(tokenA)
        model.promptTyped(tokenB)
        XCTAssertEqual(Set(model.outbox.entries.map(\.id)), [tokenA, tokenB])

        // Only "first"'s turn shows up — tokenA retires, tokenB's chase must keep going alone.
        await fleet.answerWhenAsked(.success(.init(
            session: session,
            items: [TimelineItem(
                id: "10#0", kind: .userTurn, status: .complete, body: .init(text: "first")
            )],
            start: 0, end: 10, hasMore: false, reset: false
        )))

        let deadlineA = ContinuousClock.now + .seconds(5)
        while model.outbox.entries.contains(where: { $0.id == tokenA }) {
            guard ContinuousClock.now < deadlineA else {
                return XCTFail("tokenA's chase never retired it")
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertEqual(model.outbox.entries.map(\.id), [tokenB],
                       "only the matched entry retires; the other keeps chasing on its own")

        // "second"'s turn shows up later — tokenB retires too, from its own chase.
        await fleet.answerWhenAsked(.success(.init(
            session: session,
            items: [TimelineItem(
                id: "20#0", kind: .userTurn, status: .complete, body: .init(text: "second")
            )],
            start: 10, end: 20, hasMore: false, reset: false
        )))

        let deadlineB = ContinuousClock.now + .seconds(5)
        while !model.outbox.entries.isEmpty {
            guard ContinuousClock.now < deadlineB else {
                return XCTFail("tokenB's chase never retired it")
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    // MARK: - A turn above the first page the phone reads

    /// The anchor of the newest page request, or nil.
    private func lastAnchor(_ fleet: StubFleet) -> TimelineAnchor? {
        guard case .timeline(_, let anchor, _, _)? = fleet.requests.last else { return nil }
        return anchor
    }

    /// An assistant record stamped `seconds` from now, in claude's spelling.
    private func record(_ id: String, _ text: String, in seconds: TimeInterval) -> TimelineItem {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return TimelineItem(id: id, kind: .assistantText, status: .complete,
                            body: .init(text: text), at: f.string(from: Date().addingTimeInterval(seconds)))
    }

    /// **The 2026-11-14 report, on the phone.** The first message to a tab the phone had just
    /// opened, so there was no transcript yet (`unreadable`) when it was sent. The phone was
    /// suspended before the turn landed, and its first successful read was the newest page,
    /// every record of which the agent wrote after the turn. The turn was above that page,
    /// nothing read upwards, and an hour later the detector reported the message
    /// `neverApplied`, though the agent had answered it.
    func testTheFirstMessageToANewTabIsFoundAboveTheFirstPageThePhoneReads() throws {
        let fleet = StubFleet()
        let model = model(fleet)
        // Out of the way: this is about what one read leads to, not about the chase's timing.
        model.deliveryChaseRetries = [.seconds(3600)]
        model.open()
        fleet.answerPage(.failure(.server(code: "unreadable")))
        model.send("Why is fd-abduco pegging my CPU?")
        fleet.answerCommand(.success(()))
        fleet.answerPage(.failure(.server(code: "unreadable"))) // the post-ack read: still no file
        let token = try XCTUnwrap(fleet.promptTokens.first)
        defer { model.dismiss(token) }
        model.promptTyped(token)

        model.loadNewer()
        XCTAssertEqual(lastAnchor(fleet), .latest)
        fleet.answerPage(.success(TimelinePage(
            session: session,
            items: [record("8000#0", "Daemon 1157 is spinning.", in: 95),
                    record("8600#0", "It never reads while it writes.", in: 97)],
            start: 8000, end: 9100, hasMore: true, reset: false
        )))

        XCTAssertEqual(model.outbox.entries.map(\.state), [.delivered],
                       "nothing on the newest page confirms it")
        XCTAssertEqual(lastAnchor(fleet), .before(8000),
                       "the turn can only be above the page, so the phone reads upwards")
        fleet.answerPage(.success(TimelinePage(
            session: session,
            items: [TimelineItem(id: "1200#0", kind: .userTurn, status: .complete,
                                 body: .init(text: "Why is fd-abduco pegging my CPU?")),
                    record("1900#0", "Looking.", in: 3)],
            start: 0, end: 8000, hasMore: false, reset: false
        )))

        XCTAssertTrue(model.outbox.entries.isEmpty, "the turn above the first page retires it")
    }

    /// **Every ordinary send must cost no history read.** Filed on a feed that had read the
    /// transcript, the turn lands after what the feed holds and the forward reads find it, so
    /// older history on the Mac is no reason to fetch it.
    func testAMessageSentOnALoadedFeedReadsNoHistory() throws {
        let fleet = StubFleet()
        let model = model(fleet)
        model.deliveryChaseRetries = [.seconds(3600)]
        model.open()
        fleet.answerPage(.success(TimelinePage(
            session: session, items: [record("8000#0", "Busy.", in: -2)],
            start: 8000, end: 9100, hasMore: true, reset: false
        )))
        model.send("ship it")
        fleet.answerCommand(.success(()))
        let token = try XCTUnwrap(fleet.promptTokens.first)
        defer { model.dismiss(token) }
        model.promptTyped(token)
        XCTAssertEqual(lastAnchor(fleet), .after(9100))
        fleet.answerPage(.success(TimelinePage(
            session: session, items: [record("9100#0", "Still busy.", in: 1)],
            start: 9100, end: 9800, hasMore: false, reset: false
        )))

        XCTAssertEqual(fleet.requests.count, 2, "the opening read and the post-ack read, nothing else")
        XCTAssertEqual(model.outbox.entries.map(\.state), [.delivered])
    }

    /// A page from a different file throws the feed away and starts again from `.latest`,
    /// which jumps the same way a first read does, so a message filed against the old feed
    /// has to be looked for above the new one too.
    func testAMessageFiledBeforeTheFileWasReplacedIsFoundAboveTheNewFeed() throws {
        let fleet = StubFleet()
        let model = model(fleet)
        model.deliveryChaseRetries = [.seconds(3600)]
        let old = "1:1:1", new = "1:2:2"
        model.open()
        fleet.answerPage(.success(TimelinePage(
            session: session, items: [record("100#0", "Before.", in: -30)],
            start: 100, end: 200, hasMore: false, reset: false, source: old
        )))
        model.send("start over")
        fleet.answerCommand(.success(()))
        let token = try XCTUnwrap(fleet.promptTokens.first)
        defer { model.dismiss(token) }
        model.promptTyped(token)
        fleet.answerPage(.success(TimelinePage(
            session: session, items: [], start: 200, end: 200, hasMore: false, reset: false,
            source: new
        )))
        XCTAssertEqual(lastAnchor(fleet), .latest, "a replaced file starts again from the end")
        fleet.answerPage(.success(TimelinePage(
            session: session, items: [record("8000#0", "In the new file.", in: 95)],
            start: 8000, end: 9100, hasMore: true, reset: false, source: new
        )))

        XCTAssertEqual(lastAnchor(fleet), .before(8000))
        fleet.answerPage(.success(TimelinePage(
            session: session,
            items: [TimelineItem(id: "300#0", kind: .userTurn, status: .complete,
                                 body: .init(text: "start over"))],
            start: 0, end: 8000, hasMore: false, reset: false, source: new
        )))

        XCTAssertTrue(model.outbox.entries.isEmpty)
    }
}
