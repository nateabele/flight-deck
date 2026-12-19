import FleetKit
import XCTest
@testable import FlightDeckMobile

/// The seams voice mode hangs off `FleetModel`. Driven through a real loopback
/// `FleetSocketServer`, the pattern `FleetModelTests` uses, because `FleetModel.connector` is
/// private and `FleetConnector` is concrete.
@MainActor
final class FleetModelVoiceSeamTests: XCTestCase {
    private var server: FleetSocketServer!

    override func tearDown() async throws {
        server?.stop()
        server = nil
        try await super.tearDown()
    }

    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ value: T) { self.value = value }
        func mutate(_ body: (inout T) -> Void) { lock.lock(); body(&value); lock.unlock() }
        var current: T { lock.lock(); defer { lock.unlock() }; return value }
    }

    private let sessionID = UUID()
    private let hello = Box<[ServerFrame]>([])

    private func connectedModel(
        commands: Box<[FleetCommand]>? = nil, openPrompt: WireOpenPrompt? = nil,
        call: OpenPromptIdentity? = nil
    ) async throws -> FleetModel {
        let key = FleetDeviceKey.mint()
        let server = FleetSocketServer()
        self.server = server
        let fleet = FleetSnapshot(projects: [
            WireProject(
                id: UUID(), name: "me", path: "/Users/me",
                sessions: [WireSession(
                    id: sessionID, title: "Home", agent: "claude",
                    activity: openPrompt == nil ? nil : "waiting",
                    openPromptCall: call ?? openPrompt.map { .call($0.callID) } ?? .unreported,
                    openPrompt: openPrompt
                )]
            )
        ])
        hello.mutate { $0 = [.snapshot(seq: 0, fleet: fleet, reason: .initial)] }
        server.onHello = { [hello] _, _ in hello.current }
        server.onCommand = { _, cid, command, reply in
            commands?.mutate { $0.append(command) }
            reply(.ack(cid: cid))
        }
        server.onRequest = { _, _, _, _ in }
        let port = try await server.start(keys: [key], port: nil)

        let store = InMemoryPairedMacStore()
        store.save(PairedMac(
            key: key, macName: "Studio", serviceName: "voice-seam-tests._flightdeck._tcp",
            endpoints: ["127.0.0.1:\(port.rawValue)"]
        ))
        let model = FleetModel(store: store)
        try await waitUntil { model.voiceSessions.count == 1 }
        XCTAssertEqual(model.voiceSessions.count, 1, "the fixture fleet never arrived")
        return model
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// A tab nobody opened has no `SessionTimelineModel`, and `promptTyped` used to reach only
    /// those. Voice sends from the lock screen, so the hook must fire regardless.
    func testPromptTypedReachesVoiceHookWithoutTimelineModel() async throws {
        let model = try await connectedModel()
        var seen: [(UUID, UUID)] = []
        model.onPromptTyped = { seen.append(($0, $1)) }
        let token = UUID()

        server.broadcast(.event(seq: 1, .promptTyped(id: sessionID, token: token)))
        try await waitUntil { !seen.isEmpty }

        XCTAssertEqual(seen.count, 1)
        XCTAssertEqual(seen.first?.0, sessionID)
        XCTAssertEqual(seen.first?.1, token)
    }

    /// As `testPromptTypedReachesVoiceHookWithoutTimelineModel`: a prompt spoken from the lock
    /// screen has no timeline model, and its expiry is exactly what voice has to announce.
    func testPromptExpiredReachesVoiceHookWithoutTimelineModel() async throws {
        let model = try await connectedModel()
        var seen: [(UUID, UUID)] = []
        model.onPromptExpired = { seen.append(($0, $1)) }
        let token = UUID()

        server.broadcast(.event(seq: 1, .promptExpired(id: sessionID, token: token)))
        try await waitUntil { !seen.isEmpty }

        XCTAssertEqual(seen.count, 1)
        XCTAssertEqual(seen.first?.0, sessionID)
        XCTAssertEqual(seen.first?.1, token)
    }

    /// The first update after a (re)connect is a baseline, not a change: `previous` is nil, so
    /// the listener does not announce everything that moved while the phone was away.
    func testSessionsChangedGivesNilPreviousAfterReconnect() async throws {
        let model = try await connectedModel()
        var calls: [(previous: [WireSession]?, next: [WireSession])] = []
        model.onSessionsChanged = { calls.append(($0, $1)) }

        model.reconnect()
        try await waitUntil { !calls.isEmpty }
        XCTAssertEqual(calls.first?.previous?.count, nil, "the update after a reconnect is a baseline")
        XCTAssertEqual(calls.first?.next.count, 1)

        server.broadcast(.event(seq: 1, .sessionRemoved(id: sessionID)))
        try await waitUntil { calls.count >= 2 }
        XCTAssertEqual(calls.last?.previous?.count, 1, "a later update carries the list it replaced")
    }

    /// A resume that is already current is answered `.caughtUp` alone and never calls
    /// `onFleet`. The window must still close, or the first real change after it would read as
    /// a baseline (`previous == nil`) and be swallowed.
    func testResumeCaughtUpWithoutUpdateDoesNotSwallowNextChange() async throws {
        let model = try await connectedModel()
        var calls: [(previous: [WireSession]?, next: [WireSession])] = []
        model.onSessionsChanged = { calls.append(($0, $1)) }

        hello.mutate { $0 = [.caughtUp] }
        model.reconnect()
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertTrue(calls.isEmpty, "a caught-up resume changes nothing")

        server.broadcast(.event(seq: 1, .sessionRemoved(id: sessionID)))
        try await waitUntil { !calls.isEmpty }
        XCTAssertEqual(calls.first?.previous?.count, 1, "the first real change must carry its previous list")
        XCTAssertEqual(calls.first?.next.count, 0)
    }

    /// Every event of a replay happened while the phone was away: all baseline, not just the
    /// first. The change after `.caughtUp` is the first real one.
    func testReplayedEventsDuringResyncAreAllBaseline() async throws {
        let model = try await connectedModel()
        var calls: [(previous: [WireSession]?, next: [WireSession])] = []
        model.onSessionsChanged = { calls.append(($0, $1)) }

        hello.mutate {
            $0 = [
                .event(seq: 1, .unreadChanged(id: sessionID, isUnread: true)),
                .event(seq: 2, .unreadChanged(id: sessionID, isUnread: false)),
                .caughtUp,
            ]
        }
        model.reconnect()
        try await waitUntil { calls.count >= 2 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(calls.count, 2)
        XCTAssertTrue(calls.allSatisfy { $0.previous == nil }, "every replayed event is baseline")

        server.broadcast(.event(seq: 3, .unreadChanged(id: sessionID, isUnread: true)))
        try await waitUntil { calls.count >= 3 }
        XCTAssertNotNil(calls.last?.previous, "the first change after caughtUp is real")
    }

    /// A session nobody opened has no timeline model, so a needs-you read-out must find its
    /// dialog elsewhere. When the Mac carries it on the session, that is the answer, with no
    /// page fetched.
    func testFetchOpenPromptUsesWireCarriedPromptWithoutTimelineModel() async throws {
        let wire = WireOpenPrompt(callID: "toolu_1", kind: "permission", tool: "Bash", summary: "ls")
        let model = try await connectedModel(openPrompt: wire)
        XCTAssertNil(model.openPrompt(for: sessionID), "no timeline model was opened")
        var found: OpenPrompt??
        model.fetchOpenPrompt(for: sessionID) { found = .some($0) }
        try await waitUntil { found != nil }
        XCTAssertEqual(found, .some(.permission(callID: "toolu_1", tool: "Bash", summary: "ls")))
    }

    /// The read-out must not speak a dialog the Mac has left: the same veto the timeline card
    /// applies (`SessionTimelineModel.shown`). A named call that is not this one, or `.noPrompt`,
    /// hides it; voice would otherwise offer "Allow?" for a command nobody is being asked about.
    func testFetchOpenPromptAppliesTheMacsVeto() async throws {
        let wire = WireOpenPrompt(callID: "toolu_1", kind: "permission", tool: "Bash", summary: "ls")
        for call: OpenPromptIdentity in [.call("toolu_2"), .noPrompt] {
            let model = try await connectedModel(openPrompt: wire, call: call)
            var found: OpenPrompt??
            model.fetchOpenPrompt(for: sessionID) { found = .some($0) }
            try await waitUntil { found != nil }
            XCTAssertEqual(found, .some(nil), "a dialog the Mac does not name (\(call)) is not read out")
            server.stop()
        }
    }

    /// **The "replied with code" bug.** Voice asks for the reply at busy -> idle, the instant the
    /// open timeline screen's own refresh leaves, so that screen's feed still holds the user's
    /// turn and not the reply. Reading it found no reply and said "<title> replied with code.
    /// It's on screen." for every voice turn on a session whose screen had been opened. The
    /// voice read must ask the Mac, not trust the feed.
    func testLatestItemsFetchesInsteadOfReadingAnOpenTimelineModelsStaleFeed() async throws {
        let served = Box<[TimelineItem]>([
            TimelineItem(id: "10#0", kind: .userTurn, status: .complete, body: .init(text: "Where was geo?")),
        ])
        let model = try await connectedModel()
        server.onRequest = { [sessionID] _, cid, request, reply in
            guard case .timeline = request else { return }
            let items = served.current
            reply(.page(cid: cid, TimelinePage(session: sessionID, items: items, start: 10,
                                               end: 10 + items.count, hasMore: false, reset: false,
                                               source: "fixture")))
        }
        let timeline = model.timelineModel(for: sessionID)
        timeline.loadLatest()
        try await waitUntil { timeline.feed.items.count == 1 }
        XCTAssertEqual(timeline.feed.items.count, 1, "the open screen never loaded the user's turn")

        // The reply lands on the Mac; the screen has not fetched it yet.
        served.mutate { $0.append(TimelineItem(id: "11#0", kind: .assistantText, status: .complete,
                                               body: .init(text: "On the old Launch Details rows."))) }

        var result: Result<[TimelineItem], FleetRequestError>?
        model.latestItems(for: sessionID) { result = $0 }
        try await waitUntil { result != nil }
        let items = try XCTUnwrap(try result?.get())
        XCTAssertEqual(SpokenText.lastReply(in: items), "On the old Launch Details rows.")
    }

    func testInterruptSendsInterruptSession() async throws {
        let commands = Box<[FleetCommand]>([])
        let model = try await connectedModel(commands: commands)
        var result: Result<Void, FleetRequestError>?

        model.interrupt(sessionID) { result = $0 }
        try await waitUntil { result != nil }

        XCTAssertEqual(commands.current, [.interruptSession(id: sessionID)])
        guard case .success? = result else { return XCTFail("interrupt answered \(String(describing: result))") }
    }
}
