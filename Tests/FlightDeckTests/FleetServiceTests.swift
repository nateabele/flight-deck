import Combine
import Network
import XCTest
import IntakeKit
import FleetKit
@testable import FlightDeck

/// The seam test: a real client, a real socket, and a real `SessionStore` at the far end.
/// This is the test that says slice 1a's spine works.
@MainActor
final class FleetServiceTests: XCTestCase {
    /// Held for the length of the test, not just for `standUp()`: it owns the preferences
    /// store the service reads its keys back out of, and a harness released here would take
    /// that with it.
    private var harness: FleetTestHarness?
    private var service: FleetService?
    private var client: FleetClient?

    /// Same reason as `DisplayDrawableGuardTests`: `SessionStore.provider` is `weak`, so an
    /// unretained `StubProvider` would deallocate mid-test.
    private var retainedProviders: [StubProvider] = []

    override func tearDown() async throws {
        client?.disconnect()
        service?.stop()
        client = nil
        service = nil
        harness = nil
    }

    /// The stand-up itself lives in `FleetTestHarness` — the timeline's loopback test needs
    /// exactly this fleet, and two ways to stand one up is how the two halves drift. The
    /// tuple stays so none of the tests below change.
    private func standUp() async throws -> (SessionStore, FleetDeviceKey, NWEndpoint.Port) {
        let harness = FleetTestHarness()
        self.harness = harness
        self.service = harness.service
        return (harness.store, harness.key, try await harness.start())
    }

    /// The same, plus the live claude login a New Session menu row needs to resolve against.
    /// Without one `NewSessionOptionsProjection.account` answers nil and the handler falls back
    /// to the project's default — the path that was never broken — so a test that skips this
    /// exercises everything except the line it means to.
    private func standUpWithALogin() async throws
        -> (SessionStore, PreferencesStore, FleetDeviceKey, NWEndpoint.Port) {
        let harness = FleetTestHarness()
        self.harness = harness
        self.service = harness.service
        harness.preferences.preferences.accounts = [
            AgentAccount(agent: .claude, displayName: "Work",
                         home: URL(fileURLWithPath: "/w/home-work"))
        ]
        return (harness.store, harness.preferences, harness.key, try await harness.start())
    }

    func testAConnectingClientIsHandedTheLiveFleet() async throws {
        let (store, key, port) = try await standUp()
        let session = store.newSession(in: URL(fileURLWithPath: "/w/alpha"))

        let arrived = expectation(description: "snapshot")
        var snapshot: FleetSnapshot?
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .snapshot(_, let fleet, .initial, _) = frame {
                snapshot = fleet
                arrived.fulfill()
            }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        // `await fulfillment`, not `wait(for:)`: this method's synchronous prefix runs as a
        // Task job on the MainActor's executor, which is backed by `DispatchQueue.main` — the
        // same queue `FleetSocketServer`/`FleetClient` use to deliver every callback. A
        // `wait(for:)` spin blocks that job in place without suspending it, so the executor
        // never admits the very callbacks the wait is blocking on: the socket frame would
        // never arrive and the expectation would never fulfill. `fulfillment` is a genuine
        // suspension point, so the Task job ends and the queue drains normally.
        await fulfillment(of: [arrived], timeout: 10)

        XCTAssertEqual(snapshot?.projects.first?.name, "alpha")
        XCTAssertEqual(snapshot?.projects.first?.sessions.map(\.id), [session.id])
    }

    func testAMutationAfterAttachingReachesTheClient() async throws {
        let (store, key, port) = try await standUp()
        let session = store.newSession(in: URL(fileURLWithPath: "/w/alpha"))

        let renamed = expectation(description: "rename reached the client")
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .event(_, .renamed(session.id, "elsewhere", .user)) = frame {
                renamed.fulfill()
            }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)

        let attached = expectation(description: "attached")
        // Poll rather than sleep: `attachedSlots` is the service's own published fact.
        let observer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                if self.service?.attachedSlots.count == 1 { attached.fulfill() }
            }
        }
        // See the comment on the first test: `await fulfillment`, not `wait(for:)`, so the
        // MainActor's DispatchQueue.main-backed executor actually drains while we wait.
        await fulfillment(of: [attached], timeout: 10)
        observer.invalidate()

        store.rename(session.id, to: "elsewhere")
        await fulfillment(of: [renamed], timeout: 10)
    }

    func testMarkingReadFromAClientClearsTheMarkOnTheMac() async throws {
        let (store, key, port) = try await standUp()
        let a = store.newSession(in: URL(fileURLWithPath: "/w/alpha"))
        let b = store.newSession(in: URL(fileURLWithPath: "/w/alpha"))
        store.selectSession(b.id)
        store.markUnread(a.id)
        XCTAssertTrue(store.unreadIdle.contains(a.id))

        let acked = expectation(description: "ack")
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .snapshot = frame { _ = client.send(.markRead(id: a.id)) }
            if case .ack = frame { acked.fulfill() }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [acked], timeout: 10)

        // Unread is one fleet-wide fact, not a per-device one (§8): reading on the phone
        // clears the dot on the Mac, which is what the mark means.
        XCTAssertFalse(store.unreadIdle.contains(a.id))
    }

    /// **A new session lands in the project the phone tapped, not the one the Mac has
    /// selected.** The regression this pins shipped and was reported from a phone within the
    /// hour: the handler routed through `SessionStore.createFromMenu`, which is the menu bar's
    /// entry point and chooses a directory itself — the active tab's, else the last active
    /// project — because a menu click carries no project with it. A tap on the phone does
    /// carry one, and it was being thrown away.
    ///
    /// Asserted through the socket rather than against the store directly, because the
    /// discarded argument was in the wire handler and a store-level test could not have seen
    /// it: `createFromMenu` did exactly what it says on its own tin.
    func testANewSessionFromThePhoneLandsInTheProjectItNamed() async throws {
        let (store, _, key, port) = try await standUpWithALogin()
        // Two projects, and the Mac's selection deliberately parked in the WRONG one — which
        // is the state that made the bug visible and the state a phone is normally used in.
        let elsewhere = store.newSession(in: URL(fileURLWithPath: "/w/elsewhere"))
        _ = store.newSession(in: URL(fileURLWithPath: "/w/target"))
        store.selectSession(elsewhere.id)

        let target = try XCTUnwrap(
            store.repos.first { $0.url.path == "/w/target" },
            "the project the phone will name"
        )
        let before = target.sessions.count

        let acked = expectation(description: "ack")
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            // **Agent and account index, not a bare project.** Both nil takes the default
            // path, which was never broken — the discarded project was on the menu-row path,
            // so a test that sends nothing here passes without touching the fix.
            if case .snapshot = frame {
                _ = client.send(.newSession(project: target.id, agent: "claude", accountIndex: 0))
            }
            if case .session = frame { acked.fulfill() }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [acked], timeout: 10)

        let after = try XCTUnwrap(store.repos.first { $0.url.path == "/w/target" })
        XCTAssertEqual(after.sessions.count, before + 1, "the tab belongs to the project tapped")
        XCTAssertEqual(
            store.repos.first { $0.url.path == "/w/elsewhere" }?.sessions.count, 1,
            "and not to whichever project the Mac happened to have selected"
        )
    }

    /// **A phone tap on an agent with no account launches THAT agent.** The Mac's menu gives
    /// such an agent a flat built-in row (index 0, no account name). Before it did, the tap's
    /// `(agent, 0)` resolved to nothing and the handler fell back to the project's default
    /// agent — so tapping "New Codex Session" opened a claude tab. Through the socket, because
    /// the row-to-launch translation lives in the wire handler.
    func testANewSessionFromThePhoneForAnAgentWithNoAccountLaunchesThatAgent() async throws {
        let (store, _, key, port) = try await standUpWithALogin()   // claude only; codex has none
        // Codex has no login here, so `createSession` resolves it to account nil. Without these
        // it builds a real stack and starts `codex app-server`, which a host without codex
        // cannot answer.
        store.overrideAdapter(StubCodexAdapter(thread: UUID()), for: .codex, account: nil)
        store.overrideRuntime(FakeAgentRuntime(), for: .codex, account: nil)
        _ = store.newSession(in: URL(fileURLWithPath: "/w/target"))
        let target = try XCTUnwrap(store.repos.first { $0.url.path == "/w/target" })
        let before = Set(target.sessions.map(\.id))

        let acked = expectation(description: "ack")
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .snapshot = frame {
                _ = client.send(.newSession(project: target.id, agent: "codex", accountIndex: 0))
            }
            if case .session = frame { acked.fulfill() }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [acked], timeout: 10)

        let after = try XCTUnwrap(store.repos.first { $0.url.path == "/w/target" })
        let added = after.sessions.filter { !before.contains($0.id) }
        XCTAssertEqual(added.map(\.agent), [.codex], "the agent tapped, not the project's default")
        XCTAssertEqual(added.first?.accountID, nil, "no account to name: its built-in home")
    }

    func testACommandNamingASessionThatIsGoneIsRefusedNotIgnored() async throws {
        let (_, key, port) = try await standUp()
        let refused = expectation(description: "err")
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .snapshot = frame { _ = client.send(.markRead(id: UUID())) }
            if case .err(_, "unknown_session", _) = frame { refused.fulfill() }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [refused], timeout: 10)
    }

    /// A stub the display guard treats as asleep — same shape as `DisplayDrawableGuardTests`'s
    /// own `Display`, redeclared here rather than shared because both files already keep their
    /// own private test doubles.
    private struct Display: DisplayInspecting { var isDrawable: Bool }

    /// `.newSession` was answered from `SessionStore.canCreateTerminal` at the wire handler
    /// (`FleetService.swift`'s `"terminal_unavailable"` code) with no test ever having sent the
    /// command that reaches it — `DisplayDrawableGuardTests` covers the store-level guard, but
    /// nothing covered the phone actually being told about a refusal. A provider is required:
    /// with none, `canCreateTerminal` is unconditionally true and this command would succeed.
    func testANewSessionFromThePhoneIsRefusedWhenTheDisplayCannotBeDrawnTo() async throws {
        let provider = StubProvider()
        retainedProviders.append(provider)
        let store = SessionStore(provider: provider, persistence: nil)
        store.display = Display(isDrawable: true)
        _ = store.newSession(in: URL(fileURLWithPath: "/w/target"))
        let project = try XCTUnwrap(store.repos.first?.id)
        // Flipped only after the project exists: the guard under test is `canCreateTerminal`,
        // not the project lookup that runs ahead of it in the handler.
        store.display = Display(isDrawable: false)

        let harness = FleetTestHarness(store: store)
        self.harness = harness
        self.service = harness.service
        let (_, key, port) = (harness.store, harness.key, try await harness.start())

        let refused = expectation(description: "err")
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .snapshot = frame {
                _ = client.send(.newSession(project: project, agent: nil, accountIndex: nil))
            }
            if case .err(_, "terminal_unavailable", _) = frame { refused.fulfill() }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [refused], timeout: 10)
        XCTAssertEqual(store.repos.first?.sessions.count, 1, "no second tab was created")
    }

    /// The reopen twin of the test above. A reopen builds a terminal too, and one built with the
    /// display asleep came back with no terminal at all while spending the history entry that
    /// was the only way back to it (the Publish tab, 2026-10-14). Refused instead, with the
    /// entry kept for a reopen that can work.
    func testAReopenFromThePhoneIsRefusedWhenTheDisplayCannotBeDrawnTo() async throws {
        let provider = StubProvider()
        retainedProviders.append(provider)
        let store = SessionStore(provider: provider, persistence: nil)
        store.display = Display(isDrawable: true)
        let doomed = store.newSession(in: URL(fileURLWithPath: "/w/target"))
        _ = store.newSession(in: URL(fileURLWithPath: "/w/target"))
        store.closeSession(doomed.id)
        XCTAssertEqual(store.recentlyClosedSessions.map(\.session.id), [doomed.id], "precondition")
        store.display = Display(isDrawable: false)

        let harness = FleetTestHarness(store: store)
        self.harness = harness
        self.service = harness.service
        let (_, key, port) = (harness.store, harness.key, try await harness.start())

        let refused = expectation(description: "err")
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .snapshot = frame {
                _ = client.send(.reopenClosed(session: doomed.id))
            }
            if case .err(_, "terminal_unavailable", _) = frame { refused.fulfill() }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [refused], timeout: 10)
        XCTAssertEqual(store.repos.first?.sessions.count, 1, "no inert tab was rebuilt")
        XCTAssertEqual(store.recentlyClosedSessions.map(\.session.id), [doomed.id],
                       "the history entry survives for a reopen that can work")
    }

    /// A waker that fails the test the moment it is asked to do anything, for a test whose
    /// entire point is that it must never be reached.
    private final class MustNotBeCalledWaker: DisplayWaking, @unchecked Sendable {
        func wakeAndWaitForDrawable(timeout: TimeInterval) -> Bool {
            XCTFail("an unknown project must be refused before any wake is attempted")
            return false
        }
        func wakeAndWaitForDrawable(timeout: TimeInterval) async -> Bool {
            XCTFail("an unknown project must be refused before any wake is attempted")
            return false
        }
    }

    /// **The ordering `apply`'s own `.newSession` arm documents — "after the project lookup,
    /// so an unknown project still says so rather than being masked by this" — must survive
    /// `onCommand`'s deferral too.** Without the project gated alongside `canCreateTerminal`
    /// in `FleetService.onCommand`, a stale phone snapshot naming a project the Mac has since
    /// closed would, on a sleeping display, physically wake the screen for a command that was
    /// always going to be refused, and would answer `terminal_unavailable` instead of
    /// `unknown_project` if the wake happened to fail — exactly the masking that comment
    /// forbids. A provider is required, same reason as the test above: with none,
    /// `canCreateTerminal` is unconditionally true and this display state would never gate
    /// anything.
    func testANewSessionForAnUnknownProjectWithTheDisplayAsleepAnswersUnknownProjectNotTerminalUnavailable() async throws {
        let provider = StubProvider()
        retainedProviders.append(provider)
        let store = SessionStore(provider: provider, persistence: nil)
        store.display = Display(isDrawable: false)
        store.displayWaker = MustNotBeCalledWaker()

        let harness = FleetTestHarness(store: store)
        self.harness = harness
        self.service = harness.service
        let (_, key, port) = (harness.store, harness.key, try await harness.start())

        let refused = expectation(description: "unknown_project")
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .snapshot = frame {
                // No project in this store has this id — `store.repos` was never seeded.
                _ = client.send(.newSession(project: UUID(), agent: nil, accountIndex: nil))
            }
            if case .err(_, let code, _) = frame {
                XCTAssertEqual(code, "unknown_project")
                refused.fulfill()
            }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [refused], timeout: 10)
    }

    /// A plan verdict is answered once the gate has been driven, so a session with no plan
    /// open is refused to the caller, not acked and logged.
    func testAPlanVerdictWithNoOpenPlanIsRefusedToTheCaller() async throws {
        let provider = StubProvider()
        retainedProviders.append(provider)
        let harness = FleetTestHarness(store: SessionStore(provider: provider, persistence: nil))
        self.harness = harness
        self.service = harness.service
        let (key, port) = (harness.key, try await harness.start())

        let refused = expectation(description: "not_waiting")
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .snapshot = frame {
                _ = client.send(.resolvePlan(id: UUID(), token: UUID(), call: "c", approve: true, feedback: nil))
            }
            if case .ack = frame { XCTFail("acked a plan verdict that reached no gate") }
            if case .err(_, let code, _) = frame {
                XCTAssertEqual(code, "not_waiting")
                refused.fulfill()
            }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [refused], timeout: 10)
    }

    /// A stub the display guard can flip mid-test — `Display` above is a `let`-only struct,
    /// which cannot express "becomes drawable once woken" from inside a `DisplayWaking`.
    private final class MutableDisplay: DisplayInspecting, @unchecked Sendable {
        private let lock = NSLock()
        private var _drawable: Bool
        init(_ drawable: Bool) { _drawable = drawable }
        var isDrawable: Bool { lock.lock(); defer { lock.unlock() }; return _drawable }
        func set(_ v: Bool) { lock.lock(); _drawable = v; lock.unlock() }
    }

    /// A waker that succeeds and, like the real one, leaves the display actually drawable —
    /// same shape as `DisplayWakeTests`'s own `Waker`, redeclared here rather than shared for
    /// the same reason `Display` above is. Flipping `display` on success matters here and not
    /// just in `DisplayWakeTests`: `store.newSession(inProject:)` calls `ensureTerminalCreatable`
    /// again internally, and a waker that returned `true` without making `isDrawable` true
    /// would be woken twice for one tap.
    private final class Waker: DisplayWaking, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls = 0
        var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
        private let onWake: @Sendable () -> Void
        init(onWake: @escaping @Sendable () -> Void) { self.onWake = onWake }
        func wakeAndWaitForDrawable(timeout: TimeInterval) -> Bool {
            lock.lock(); _calls += 1; lock.unlock()
            onWake()
            return true
        }
        // The phone's `.newSession` reaches `awaitTerminalCreatable`, which calls this
        // overload, not the sync one above — so this is the one the test below actually
        // exercises. Both are kept in sync (pun unavoidable) since `DisplayWaking` requires
        // both and nothing here needs them to differ.
        func wakeAndWaitForDrawable(timeout: TimeInterval) async -> Bool {
            lock.lock(); _calls += 1; lock.unlock()
            onWake()
            return true
        }
    }

    /// The companion to the refusal above: a phone `+` reaching an asleep display must
    /// attempt a wake, not refuse outright — this is `Finding 1`'s regression test.
    /// `onCommand`'s gate reads `canCreateTerminal` only to decide whether a wake is worth
    /// attempting; it is `awaitTerminalCreatable` that must actually be called, and a `Waker`
    /// that always succeeds is what tells the two apart: a handler that stopped there,
    /// content with the plain read, would never make this display drawable and the phone
    /// would still be refused.
    func testANewSessionFromThePhoneWakesTheDisplayAndSucceeds() async throws {
        let provider = StubProvider()
        retainedProviders.append(provider)
        let store = SessionStore(provider: provider, persistence: nil)
        store.display = Display(isDrawable: true)
        _ = store.newSession(in: URL(fileURLWithPath: "/w/target"))
        let project = try XCTUnwrap(store.repos.first?.id)
        // Flipped only after the project exists, same as the refusal test above.
        let display = MutableDisplay(false)
        store.display = display
        let waker = Waker(onWake: { display.set(true) })
        store.displayWaker = waker

        let harness = FleetTestHarness(store: store)
        self.harness = harness
        self.service = harness.service
        let (_, key, port) = (harness.store, harness.key, try await harness.start())

        let acked = expectation(description: "ack")
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .snapshot = frame {
                _ = client.send(.newSession(project: project, agent: nil, accountIndex: nil))
            }
            if case .err(_, "terminal_unavailable", _) = frame {
                XCTFail("a display that can be woken must not be refused")
            }
            if case .session = frame { acked.fulfill() }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [acked], timeout: 10)
        XCTAssertEqual(waker.calls, 1)
        XCTAssertEqual(store.repos.first?.sessions.count, 2, "the woken display got its tab")
    }

    /// A waker whose async twin genuinely awaits before flipping the display, rather than
    /// resolving on the calling turn the way `Waker` above does. This is the case
    /// `onCommand`'s reply-callback shape exists for: the sync twin is never called here, so a
    /// test that passed only because `await` happened to resolve immediately would not tell
    /// the two apart.
    private final class SlowWaker: DisplayWaking, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls = 0
        var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
        private let onWake: @Sendable () -> Void
        init(onWake: @escaping @Sendable () -> Void) { self.onWake = onWake }
        func wakeAndWaitForDrawable(timeout: TimeInterval) -> Bool {
            XCTFail("the phone's creation path must use the async twin, never the blocking one")
            return false
        }
        func wakeAndWaitForDrawable(timeout: TimeInterval) async -> Bool {
            lock.lock(); _calls += 1; lock.unlock()
            try? await Task.sleep(nanoseconds: 20_000_000)
            onWake()
            return true
        }
    }

    /// The point of Task 1: a slow wake must not block anything, and the phone still gets
    /// answered once it completes. `SlowWaker` genuinely suspends inside its async twin, so
    /// this fails against an `onCommand` shape that cannot answer after an `await` — the
    /// return-value shape that preceded the reply-callback one — the same way it would fail
    /// if the handler still called the synchronous `wakeAndWaitForDrawable`.
    func testANewSessionFromThePhoneAwaitsASlowWakeAndStillSucceeds() async throws {
        let provider = StubProvider()
        retainedProviders.append(provider)
        let store = SessionStore(provider: provider, persistence: nil)
        store.display = Display(isDrawable: true)
        _ = store.newSession(in: URL(fileURLWithPath: "/w/target"))
        let project = try XCTUnwrap(store.repos.first?.id)
        // Flipped only after the project exists, same as the tests above.
        let display = MutableDisplay(false)
        store.display = display
        let waker = SlowWaker(onWake: { display.set(true) })
        store.displayWaker = waker

        let harness = FleetTestHarness(store: store)
        self.harness = harness
        self.service = harness.service
        let (_, key, port) = (harness.store, harness.key, try await harness.start())

        let acked = expectation(description: "ack")
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .snapshot = frame {
                _ = client.send(.newSession(project: project, agent: nil, accountIndex: nil))
            }
            if case .err(_, "terminal_unavailable", _) = frame {
                XCTFail("a display that can be woken must not be refused")
            }
            if case .session = frame { acked.fulfill() }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [acked], timeout: 10)
        XCTAssertEqual(waker.calls, 1)
        XCTAssertEqual(store.repos.first?.sessions.count, 2, "the woken display got its tab")
    }

    /// **The wire half of the same bug `OpenConversationTests` pins at the store level.** With
    /// the Mac already sitting on an unrelated tab, `search.open` for a conversation whose
    /// account assignment is dangling must come back `err(launch_failed)` — never
    /// `session(cid:, id)` naming the tab that merely happened to be selected beforehand. The
    /// earlier shape here read `store.selectedSessionID` after the call and would have replied
    /// with `elsewhere`'s id on exactly this path; this test fails against that shape and
    /// passes against `FleetService.openConversation`'s `Result`-based one.
    ///
    /// Built by hand rather than through `FleetTestHarness`/`standUp()`: those wire the
    /// `PreferencesStore` only to `FleetService`, not to the `SessionStore` underneath it
    /// (`SessionStore(provider:persistence:)` leaves `preferences` at its default `nil`), so
    /// `launchAccount` takes its `guard let preferences else { return .success(nil) }` escape
    /// and a dangling assignment can never be reached at all. This fixture wires the same
    /// `PreferencesStore` into both, the way the real app does.
    func testAnOpenConversationRequestWhoseLaunchFailsIsRefusedNotConfusedWithAPreviouslySelectedTab() async throws {
        let preferences = PreferencesStore(persistence: nil)
        preferences.preferences.storedProjectSettings = [
            "/w/alpha": ProjectSettings(accounts: [.claude: .account(UUID())])
        ]
        let store = SessionStore(provider: nil, persistence: nil, preferences: preferences)
        let key = FleetDeviceKey.mint()
        preferences.upsert(
            PairedDevice(slot: key.slot, name: "test device", secret: key.secret,
                        pairedAt: Date(), lastSeenAt: nil, armedUntil: nil)
        )
        let service = FleetService(store: store, preferences: preferences, armer: PairingArmer())
        self.service = service
        let port = try await service.start(port: nil)

        let elsewhere = store.newSession(in: URL(fileURLWithPath: "/w/elsewhere"))
        store.selectSession(elsewhere.id)

        let conversation = UUID()
        let refused = expectation(description: "err")
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .snapshot = frame {
                _ = client.send(.openConversation(
                    conversationID: conversation.uuidString, projectPath: "/w/alpha"
                ))
            }
            if case .session = frame {
                XCTFail("a refused launch must never be reported as a session")
            }
            if case .err(_, "launch_failed", _) = frame { refused.fulfill() }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [refused], timeout: 10)

        XCTAssertEqual(store.selectedSessionID, elsewhere.id,
                       "selection is untouched by the refusal — the previously-selected tab a stale read would have named")
    }

    /// `lock.request` is local-only: a phone's gets `out_of_scope` for every op, and the local
    /// socket's a lock reply, which refuses a person nothing.
    func testALockRequestIsRefusedToAPhoneAndAnsweredLocally() async throws {
        let (_, key, port) = try await standUp()
        let phone = FleetClient(key: key)
        self.client = phone
        var replies: [Int: ServerFrame] = [:]
        let ready = expectation(description: "snapshot")
        let answered = expectation(description: "three replies"); answered.expectedFulfillmentCount = 3
        phone.onFrame = { frame in
            if case .snapshot = frame { ready.fulfill() }
            if let cid = frame.correlationID, case .err = frame { replies[cid] = frame; answered.fulfill() }
        }
        phone.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [ready], timeout: 10)
        let cids = ["edit", "add", "teleport"].map { phone.send(FleetRequest.lock(WireLockRequest(op: $0, paths: ["/p/a"]))) }
        await fulfillment(of: [answered], timeout: 10)
        for cid in cids { XCTAssertEqual(replies[cid], .err(cid: cid, code: "out_of_scope")) }

        let socket = "/tmp/fdlk-\(UUID().uuidString.prefix(8)).sock"
        try await service?.startLocal(at: URL(fileURLWithPath: socket))
        let local = FleetClient(localCaller: nil)
        defer { local.disconnect() }
        var localReplies: [Int: ServerFrame] = [:]
        let localReady = expectation(description: "local snapshot")
        let localAnswered = expectation(description: "local replies"); localAnswered.expectedFulfillmentCount = 3
        local.onFrame = { frame in
            if case .snapshot = frame { localReady.fulfill() }
            if case .lock(let cid, _) = frame { localReplies[cid] = frame; localAnswered.fulfill() }
        }
        local.connect(toLocal: socket, lastSeq: 0)
        await fulfillment(of: [localReady], timeout: 10)
        let localCIDs = ["edit", "add", "teleport"].map { local.send(FleetRequest.lock(WireLockRequest(op: $0, paths: ["/p/a"]))) }
        await fulfillment(of: [localAnswered], timeout: 10)
        for cid in localCIDs {
            guard case .lock(_, let reply)? = localReplies[cid] else { XCTFail("no lock reply"); continue }
            XCTAssertEqual(reply.status, "unmanaged")
        }
    }

    /// `landing.request` is local-only: a phone's gets `out_of_scope` for every op, and the local
    /// socket's `not_implemented` until the landing service exists.
    func testALandingRequestIsRefusedToAPhoneAndNotImplementedLocally() async throws {
        let (_, key, port) = try await standUp()
        let socket = "/tmp/fdld-\(UUID().uuidString.prefix(8)).sock"
        try await service?.startLocal(at: URL(fileURLWithPath: socket))
        let phone = FleetClient(key: key), local = FleetClient(localCaller: nil)
        self.client = phone
        defer { local.disconnect() }
        for (peer, code) in [(phone, "out_of_scope"), (local, "not_implemented")] {
            var replies: [Int: String] = [:]
            let ready = expectation(description: "snapshot")
            let answered = expectation(description: "three replies"); answered.expectedFulfillmentCount = 3
            peer.onFrame = { frame in
                if case .snapshot = frame { ready.fulfill() }
                if case .err(let cid, let code, _) = frame { replies[cid] = code; answered.fulfill() }
            }
            if peer === phone {
                peer.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
            } else {
                peer.connect(toLocal: socket, lastSeq: 0)
            }
            await fulfillment(of: [ready], timeout: 10)
            let cids = ["status", "retry", "teleport"].map { peer.send(FleetRequest.landing(WireLandingRequest(op: $0))) }
            await fulfillment(of: [answered], timeout: 10)
            XCTAssertEqual(cids.map { replies[$0] }, [code, code, code])
        }
    }

    /// "Agents in tabs may manage Flight Control: Nothing" stops a tab's `retry` at the socket, with the
    /// code every other refusal uses, and neither the Integrator's answers nor a question.
    func testATabMayNotRetryALandingWhenFlightControlIsReadOnly() async throws {
        _ = try await standUp()
        let service = try XCTUnwrap(service)
        let socket = "/tmp/fdlr-\(UUID().uuidString.prefix(8)).sock"
        try await service.startLocal(at: URL(fileURLWithPath: socket))
        service.scopeLevel = { .full }
        let tab = FleetClient(localCaller: ControlEnvironment.token(for: UUID(), secret: service.controlSecret))
        defer { tab.disconnect() }
        let ready = expectation(description: "snapshot")
        var replies: [Int: String] = [:], answered: XCTestExpectation?
        tab.onFrame = { frame in
            if case .snapshot = frame { ready.fulfill() }
            if case .err(let cid, let code, _) = frame { replies[cid] = code; answered?.fulfill() }
        }
        tab.connect(toLocal: socket, lastSeq: 0)
        await fulfillment(of: [ready], timeout: 10)
        for (setting, retry) in [(FlightControlScopeLevel.readOnly, "out_of_scope"), (.followsLevel, "not_implemented")] {
            service.flightControlLevel = { setting }
            let three = expectation(description: "three replies"); three.expectedFulfillmentCount = 3
            answered = three
            let cids = ["retry", "resolved", "status"].map { tab.send(FleetRequest.landing(WireLandingRequest(op: $0))) }
            await fulfillment(of: [three], timeout: 10)
            XCTAssertEqual(cids.map { replies[$0] }, [retry, "not_implemented", "not_implemented"], "\(setting)")
        }
    }

    // MARK: - The `landing` execution, for a phone that does not know it

    /// Every frame that carries an intake's `execution`, for an intake in `state` whose landing
    /// `landingNeedsYou`. A partial release always needs attention, whatever its landing does.
    private func executionFrames(_ execution: String, state: String = "released", landingNeedsYou: Bool? = nil) -> [ServerFrame] {
        let project = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, at = Date(timeIntervalSince1970: 0)
        let summary = WireIntakeSummary(id: project, title: "t", state: state, needsAttention: state == "partiallyReleased", createdAt: at,
                                        execution: execution, landingNeedsYou: landingNeedsYou)
        let wire = WireProject(id: project, name: "p", path: "/p", intakes: [summary])
        let review = WireReleaseReview(state: state, summary: "s", canRelease: false, releaseButton: "b", confirmation: "c",
                                       execution: execution, landingNeedsYou: landingNeedsYou)
        return [.event(seq: 1, .projectIntakes(project: project, intakes: [summary])), .event(seq: 2, .projectAdded(wire, at: 0)),
                .snapshot(seq: 3, fleet: FleetSnapshot(projects: [wire]), reason: .initial),
                .intakeDetail(cid: 4, WireIntakeDetail(etag: "e", project: project, summary: summary, intent: "i", servedAt: at)),
                .intakeReview(cid: 5, review), .intakeTasks(cid: 6, WireIntakeTasks(review: review))]
    }

    /// A phone from before either capability, and one shipped before landings, which claims the rest.
    private let phonesWithoutLanding: [Set<String>] = [[], Set(FleetCapability.supported).subtracting([FleetCapability.landingState])]
    /// The last is this build's phone.
    private let phonesWithLanding: [Set<String>] = [[FleetCapability.landingState],
                                                    [FleetCapability.landingState, FleetCapability.executionStates],
                                                    Set(FleetCapability.supported)]

    /// What every kind of phone gets for a landing that `needsYou`, in every frame.
    private func assertLanding(needsYou: Bool?, reads expected: String, line: UInt = #line) {
        for state in ["released", "partiallyReleased"] {
            let landing = executionFrames("landing", state: state, landingNeedsYou: needsYou)
            let older = executionFrames(expected, state: state, landingNeedsYou: needsYou)
            for caps in phonesWithoutLanding {
                XCTAssertEqual(landing.map { FleetService.adapted($0, caps: caps) }, older, "\(state) \(caps)", line: line)
            }
            for caps in phonesWithLanding {
                XCTAssertEqual(landing.map { FleetService.adapted($0, caps: caps) }, landing, "\(state) \(caps)", line: line)
            }
        }
    }

    /// A partial release included: the intake needs attention, its landing does not.
    func testAPhoneThatDoesNotKnowLandingSeesExecuting() {
        assertLanding(needsYou: false, reads: "executing")
        assertLanding(needsYou: nil, reads: "executing")
    }

    func testAPhoneThatDoesNotKnowLandingSeesBlockedWhenItNeedsYou() {
        assertLanding(needsYou: true, reads: "blocked")
    }

    /// The two capabilities are independent: neither one stands for the other's values.
    func testLandingChangesNothingForTheOtherExecutionStates() {
        for state in ["released", "partiallyReleased"] {
            let stalled = executionFrames("stalled", state: state), blocked = executionFrames("blocked", state: state)
            XCTAssertEqual(stalled.map { FleetService.adapted($0, caps: [FleetCapability.executionStates]) }, stalled)
            XCTAssertEqual(stalled.map { FleetService.adapted($0, caps: [FleetCapability.landingState]) }, blocked)
            XCTAssertEqual(stalled.map { FleetService.adapted($0, caps: []) }, blocked)
        }
    }

    // MARK: - The client-selection rule: a command from a client never moves the desk's tab

    /// **The reported bug, at the wire.** With the Mac sitting on an unrelated tab, a phone `+`
    /// tap must file its tab without also reactivating it on the desktop — that yanks the desk's
    /// focus off whatever is on screen for a change nobody at the desk asked for. Asserting the
    /// tab really was created is what keeps this from passing on a silently swallowed command.
    func testANewSessionFromThePhoneLeavesTheDesksSelectionAlone() async throws {
        let (store, key, port) = try await standUp()
        _ = store.newSession(in: URL(fileURLWithPath: "/w/target"))
        let elsewhere = store.newSession(in: URL(fileURLWithPath: "/w/elsewhere"))
        store.selectSession(elsewhere.id)
        let project = try XCTUnwrap(store.repos.first { $0.url.path == "/w/target" }?.id)

        let acked = expectation(description: "ack")
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .snapshot = frame {
                _ = client.send(.newSession(project: project, agent: nil, accountIndex: nil))
            }
            if case .session = frame { acked.fulfill() }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [acked], timeout: 10)

        XCTAssertEqual(
            store.repos.first { $0.url.path == "/w/target" }?.sessions.count, 2,
            "the phone's + really created a tab"
        )
        XCTAssertEqual(store.selectedSessionID, elsewhere.id,
                       "a client's + must not move the desk's selection off elsewhere")
    }

    /// A reopen builds a terminal, so it needs the display, and `apply` is synchronous. The wake
    /// has to be awaited before it: `SlowWaker` fails the test if the blocking twin is reached.
    func testAReopenFromThePhoneAwaitsTheWakeAndBringsTheTabBack() async throws {
        let provider = StubProvider()
        retainedProviders.append(provider)
        let store = SessionStore(provider: provider, persistence: nil)
        store.display = Display(isDrawable: true)
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        _ = store.newSession(in: directory)
        let closed = store.newSession(in: directory)
        store.closeSession(closed.id)
        let display = MutableDisplay(false)
        store.display = display
        let waker = SlowWaker(onWake: { display.set(true) })
        store.displayWaker = waker

        let harness = FleetTestHarness(store: store)
        self.harness = harness
        self.service = harness.service
        let (_, key, port) = (harness.store, harness.key, try await harness.start())

        let acked = expectation(description: "ack")
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .snapshot = frame { _ = client.send(.reopenClosed(session: closed.id)) }
            if case .err(_, "terminal_unavailable", _) = frame {
                XCTFail("a display that can be woken must not be refused")
            }
            if case .ack = frame { acked.fulfill() }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [acked], timeout: 10)
        XCTAssertEqual(waker.calls, 1)
        XCTAssertTrue(store.repos.flatMap(\.sessions).contains { $0.id == closed.id })
    }

    /// The same rule for the reported path itself: a phone reopening a tab must not reactivate
    /// it on the desktop. `store.repos` is checked to confirm the reopen actually happened —
    /// the failure mode this exists to catch is a selection assertion that would pass just as
    /// happily against a command that silently did nothing.
    func testAReopenFromThePhoneLeavesTheDesksSelectionAlone() async throws {
        let (store, key, port) = try await standUp()
        let closed = store.newSession(in: URL(fileURLWithPath: "/w/target"))
        let elsewhere = store.newSession(in: URL(fileURLWithPath: "/w/elsewhere"))
        store.closeSession(closed.id)
        store.selectSession(elsewhere.id)

        let acked = expectation(description: "ack")
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .snapshot = frame {
                _ = client.send(.reopenClosed(session: closed.id))
            }
            if case .ack = frame { acked.fulfill() }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [acked], timeout: 10)

        XCTAssertTrue(store.repos.flatMap(\.sessions).contains { $0.id == closed.id },
                     "the phone's reopen really brought the tab back")
        XCTAssertEqual(store.selectedSessionID, elsewhere.id,
                       "a client's reopen must not move the desk's selection off elsewhere")
    }

    /// **Where the bug actually lived.** `:448` above pins the refused half of `search.open`;
    /// this pins the successful half — a conversation resumed fresh, not merely selected among
    /// already-open tabs, which is the branch `SessionStore.openConversation` reaches for most
    /// phone searches.
    func testASuccessfulSearchOpenFromThePhoneLeavesTheDesksSelectionAlone() async throws {
        let (store, key, port) = try await standUp()
        _ = store.newSession(in: URL(fileURLWithPath: "/w/alpha"))
        let elsewhere = store.newSession(in: URL(fileURLWithPath: "/w/elsewhere"))
        store.selectSession(elsewhere.id)
        let conversation = UUID()

        let opened = expectation(description: "session")
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .snapshot = frame {
                _ = client.send(.openConversation(
                    conversationID: conversation.uuidString, projectPath: "/w/alpha"
                ))
            }
            if case .err = frame { XCTFail("this launch must succeed") }
            if case .session = frame { opened.fulfill() }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [opened], timeout: 10)

        XCTAssertEqual(
            store.repos.first { $0.url.path == "/w/alpha" }?.sessions.count, 2,
            "the phone's search.open really resumed a tab"
        )
        XCTAssertEqual(store.selectedSessionID, elsewhere.id,
                       "a client's search.open must not move the desk's selection off elsewhere")
    }

    /// **The common case, and the one round 1 missed.** Most phone searches land on a
    /// conversation that already has an open tab. `FleetService.openConversation` builds
    /// `SearchActivation.plan`'s `openSessions` fresh from `store.repos` every call, so that
    /// match happens in `plan` itself and this reaches `openConversation`'s `.select` branch —
    /// not the already-live recheck further down (that recheck exists for a caller that fills
    /// `openSessions` wrong, which is not how `FleetService` is wired, so it is not reachable
    /// from this level; `OpenConversationTests` exercises it directly by calling
    /// `store.openConversation(.resume(...))` for a conversation id that is already live).
    /// Asserting the reply still carries the live tab's id is what keeps this from passing on a
    /// request the Mac quietly refused: the phone still needs that id to navigate its own side
    /// even though the Mac's selection does not move.
    func testASearchOpenForAnAlreadyOpenTabLeavesTheDesksSelectionAlone() async throws {
        let (store, key, port) = try await standUp()
        // A session's `pinnedConversationID` defaults to its own id (see `Session.init`),
        // which is exactly "this tab, already open" — no separate pinning call needed.
        let alreadyOpen = store.newSession(in: URL(fileURLWithPath: "/w/alpha"))
        let elsewhere = store.newSession(in: URL(fileURLWithPath: "/w/elsewhere"))
        store.selectSession(elsewhere.id)

        var repliedID: UUID?
        let opened = expectation(description: "session")
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .snapshot = frame {
                _ = client.send(.openConversation(
                    conversationID: alreadyOpen.pinnedConversationID.uuidString,
                    projectPath: "/w/alpha"
                ))
            }
            if case .err = frame { XCTFail("this launch must succeed") }
            if case .session(_, let id) = frame {
                repliedID = id
                opened.fulfill()
            }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [opened], timeout: 10)

        XCTAssertEqual(repliedID, alreadyOpen.id,
                       "the phone still needs the live tab's id to navigate its own side")
        XCTAssertEqual(store.selectedSessionID, elsewhere.id,
                       "a client's search.open must not move the desk's selection off elsewhere, even onto a tab already open")
    }

    /// **The phone half of resuming as the right agent.** `FleetService.openConversation`
    /// builds its own `SearchResult` from `conversationNames()` and
    /// `transcriptLocation(forConversation:)` rather than reading one out of a completed
    /// search — before this, neither call site populated agent, working directory or
    /// transcript path, so a phone's `search.open` for a codex conversation resumed as claude
    /// in the project root exactly as if that agent had never run. Overriding the codex
    /// adapter/runtime keeps this test from ever asking a real codex app-server anything —
    /// `resumeExisting` defers codex identity negotiation to a background task (see
    /// `SessionStore.openConversation`), which reaches this stub instead of a live process.
    func testASearchOpenForACodexConversationResumesItAsCodexInItsOwnDirectory() async throws {
        let (store, key, port) = try await standUp()
        store.overrideAdapter(StubCodexAdapter(thread: UUID()), for: .codex, account: nil)
        store.overrideRuntime(FakeAgentRuntime(), for: .codex, account: nil)
        _ = store.newSession(in: URL(fileURLWithPath: "/w/alpha"))

        // A real directory, not a synthetic path under `/w` like every other fixture here:
        // `SessionStore.openConversation`'s default `directoryExists` is a live filesystem
        // check, and a worktree that "went away" falls back to the project root by design —
        // exactly the fallback this test must NOT trigger while proving the pass-through.
        let worktree = FileManager.default.temporaryDirectory
            .appendingPathComponent("flightdeck-fleet-service-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: worktree) }

        let index = StubSearchIndex()
        let conversation = UUID().uuidString.lowercased()
        index.conversations[conversation] = IndexedConversation(
            name: "worktree session", projectPath: "/w/alpha", agent: "codex"
        )
        index.transcriptLocations[conversation] = (
            workingDirectory: worktree.path,
            transcriptPath: "/Users/me/.codex/sessions/2026/09/21/rollout-abc.jsonl",
            agent: "codex"
        )
        store.searchIndex = index

        let opened = expectation(description: "session")
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .snapshot = frame {
                _ = client.send(.openConversation(
                    conversationID: conversation, projectPath: "/w/alpha"
                ))
            }
            if case .err = frame { XCTFail("this launch must succeed") }
            if case .session = frame { opened.fulfill() }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [opened], timeout: 10)

        let resumed = try XCTUnwrap(
            store.repos.first { $0.url.path == "/w/alpha" }?.sessions.first {
                $0.pinnedConversationID.uuidString.lowercased() == conversation
            },
            "the phone's search.open really resumed the codex conversation into a tab"
        )
        XCTAssertEqual(resumed.agent, .codex)
        XCTAssertEqual(resumed.transcriptDirectory, worktree.path)
        XCTAssertEqual(
            resumed.transcriptPath, "/Users/me/.codex/sessions/2026/09/21/rollout-abc.jsonl"
        )
    }

    /// **Agent comes from `transcriptLocation`, not `conversationNames()`.** A naming pass
    /// leaves the `conversation` table unwritten for a conversation it could not name — an
    /// `exec`-provenance codex rollout, say — while `source`, which `transcriptLocation`
    /// reads, is written for every ingested message regardless. Reading `agent` off
    /// `conversationNames()` here would resume this conversation as claude on the phone while
    /// the desk, which reads the same `source` row, resumes it as codex — a divergence rather
    /// than a shared fallback. `index.conversations` is left empty on purpose, so the only way
    /// this test can pass claude-by-default is by consulting the row that IS populated.
    func testASearchOpenPrefersTheSourceRowsAgentOverAnUnnamedConversation() async throws {
        let (store, key, port) = try await standUp()
        store.overrideAdapter(StubCodexAdapter(thread: UUID()), for: .codex, account: nil)
        store.overrideRuntime(FakeAgentRuntime(), for: .codex, account: nil)
        _ = store.newSession(in: URL(fileURLWithPath: "/w/alpha"))

        let worktree = FileManager.default.temporaryDirectory
            .appendingPathComponent("flightdeck-fleet-service-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: worktree) }

        let index = StubSearchIndex()
        let conversation = UUID().uuidString.lowercased()
        // No `index.conversations[conversation]` entry — the naming pass never named this one.
        index.transcriptLocations[conversation] = (
            workingDirectory: worktree.path,
            transcriptPath: "/Users/me/.codex/sessions/2026/09/21/rollout-exec.jsonl",
            agent: "codex"
        )
        store.searchIndex = index

        let opened = expectation(description: "session")
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .snapshot = frame {
                _ = client.send(.openConversation(
                    conversationID: conversation, projectPath: "/w/alpha"
                ))
            }
            if case .err = frame { XCTFail("this launch must succeed") }
            if case .session = frame { opened.fulfill() }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [opened], timeout: 10)

        let resumed = try XCTUnwrap(
            store.repos.first { $0.url.path == "/w/alpha" }?.sessions.first {
                $0.pinnedConversationID.uuidString.lowercased() == conversation
            },
            "the phone's search.open really resumed the unnamed conversation into a tab"
        )
        XCTAssertEqual(resumed.agent, .codex, "an unnamed conversation must not default to claude")
    }

    /// **The judgement call, pinned so it cannot be simplified away.** With nothing selected on
    /// the Mac, there is no focus for a client action to steal, and the alternative is a sidebar
    /// showing tabs over an empty pane — so a client action selects anyway, exactly as a desk
    /// action would.
    func testANewSessionFromThePhoneSelectsWhenTheDeskHasNoSelection() async throws {
        let (store, key, port) = try await standUp()
        _ = store.newSession(in: URL(fileURLWithPath: "/w/target"))
        store.selectedSessionID = nil
        let project = try XCTUnwrap(store.repos.first?.id)

        let acked = expectation(description: "ack")
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .snapshot = frame {
                _ = client.send(.newSession(project: project, agent: nil, accountIndex: nil))
            }
            if case .session = frame { acked.fulfill() }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [acked], timeout: 10)

        let created = try XCTUnwrap(store.repos.first?.sessions.last, "the phone's + really created a tab")
        XCTAssertEqual(store.selectedSessionID, created.id,
                       "a client action selects when nothing else has focus to steal")
    }

    /// **The second, riding-along behaviour change.** Not selecting also means not marking
    /// read — `selectedSessionID`'s `didSet` is what clears `unreadIdle`, so a reopen that
    /// leaves the desk's selection alone must also leave the reopened tab's unread mark alone.
    /// `markUnread` seeds the mark directly (it does not require the session to be currently
    /// live), which is what lets this test isolate the read-state consequence from the reopen
    /// itself.
    func testAReopenFromThePhoneLeavesTheReopenedTabUnread() async throws {
        let (store, key, port) = try await standUp()
        let closed = store.newSession(in: URL(fileURLWithPath: "/w/target"))
        let elsewhere = store.newSession(in: URL(fileURLWithPath: "/w/elsewhere"))
        store.closeSession(closed.id)
        store.selectSession(elsewhere.id)
        store.markUnread(closed.id)
        XCTAssertTrue(store.unreadIdle.contains(closed.id), "fixture assumption")

        let acked = expectation(description: "ack")
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .snapshot = frame {
                _ = client.send(.reopenClosed(session: closed.id))
            }
            if case .ack = frame { acked.fulfill() }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [acked], timeout: 10)

        XCTAssertTrue(store.repos.flatMap(\.sessions).contains { $0.id == closed.id },
                     "the phone's reopen really brought the tab back")
        XCTAssertTrue(store.unreadIdle.contains(closed.id),
                     "a phone reopen must not silently mark the tab read on the Mac")
    }

    /// `WireSearchHits.indexing` must reflect whatever backfill `FleetService.indexingProgress`
    /// currently holds, and must be `nil` the instant nothing is running — reporting `0 of 0`
    /// permanently would put a meaningless footer on the phone. A working `StubSearchIndex` is
    /// installed so the reply travels the `.searchHits` path at all — see
    /// `testASearchRequestWithNoIndexIsRefusedRatherThanAnsweredEmpty` below for the nil case,
    /// which this test used to (wrongly) share a harness with; this one exercises only the
    /// progress plumbing, not the index itself.
    func testASearchReplyCarriesIndexingProgressWhileABackfillIsInFlightAndNilOtherwise() async throws {
        let (store, key, port) = try await standUp()
        store.searchIndex = StubSearchIndex()

        let inFlight = expectation(description: "in flight")
        var duringBackfill: WireIndexingProgress?
        service?.indexingProgress = SearchIndexBuilder.Progress(indexed: 312, total: 484)
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .snapshot = frame { _ = client.send(.search(query: "hello", limit: 10)) }
            if case .searchHits(_, let hits) = frame {
                duringBackfill = hits.indexing
                inFlight.fulfill()
            }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [inFlight], timeout: 10)
        XCTAssertEqual(duringBackfill, WireIndexingProgress(done: 312, total: 484))

        // The backfill finishes: `AppDelegate` clears the progress the same way it does at
        // the end of `SearchIndexBuilder.build`.
        service?.indexingProgress = nil
        let afterwards = expectation(description: "afterwards")
        var afterBackfill: WireIndexingProgress? = WireIndexingProgress(done: 1, total: 1)
        client.onFrame = { frame in
            if case .searchHits(_, let hits) = frame {
                afterBackfill = hits.indexing
                afterwards.fulfill()
            }
        }
        _ = client.send(.search(query: "hello", limit: 10))
        await fulfillment(of: [afterwards], timeout: 10)
        XCTAssertNil(afterBackfill, "an absent backfill must not leave a stale footer on screen")
    }

    // MARK: An unavailable index must be refused, never answered as empty

    /// **The regression this exists for.** `try? store.searchIndex?.search(...) ?? []`
    /// collapsed "no index open" into an empty hit list, which `SessionSearchModel.apply`
    /// reads as `.empty` and renders as "No Results" — a claim about the corpus the Mac is in
    /// no position to make (spec §9), reachable for the life of the process whenever
    /// `AppDelegate`'s `try? SQLiteSearchIndex(at:)` fails. `store.searchIndex` is nil by
    /// default in this harness — nothing needs to be configured to reach it. This test would
    /// fail against the old `try?`-collapsing line, which answered `.searchHits(hits: [])`
    /// here instead of refusing.
    func testASearchRequestWithNoIndexIsRefusedRatherThanAnsweredEmpty() async throws {
        let (_, key, port) = try await standUp()

        let arrived = expectation(description: "reply")
        var reply: ServerFrame?
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .snapshot = frame { _ = client.send(.search(query: "hello", limit: 10)) }
            if case .searchHits = frame { reply = frame; arrived.fulfill() }
            if case .err = frame { reply = frame; arrived.fulfill() }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [arrived], timeout: 10)

        guard case .err(_, let code, _) = reply else {
            return XCTFail("a search with no index must be refused, not answered: \(String(describing: reply))")
        }
        XCTAssertEqual(code, "index_unavailable")
    }

    /// The other half of the same collapse: an index that is open but whose read itself
    /// throws — a locked or corrupt file — must be refused the same way as no index at all,
    /// not answered with whatever `try?` happened to swallow into `[]`.
    func testASearchRequestWhenTheIndexThrowsIsRefusedRatherThanAnsweredEmpty() async throws {
        let (store, key, port) = try await standUp()
        let index = StubSearchIndex()
        index.shouldThrow = true
        store.searchIndex = index

        let arrived = expectation(description: "reply")
        var reply: ServerFrame?
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .snapshot = frame { _ = client.send(.search(query: "hello", limit: 10)) }
            if case .searchHits = frame { reply = frame; arrived.fulfill() }
            if case .err = frame { reply = frame; arrived.fulfill() }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [arrived], timeout: 10)

        guard case .err(_, let code, _) = reply else {
            return XCTFail("a throwing index must be refused, not answered: \(String(describing: reply))")
        }
        XCTAssertEqual(code, "index_unavailable")
    }

    /// The same collapse existed in `conversationCatalogue()`, with the milder consequence the
    /// finding names — the name half of search silently loses all history — but it is the
    /// identical lie: an empty catalogue reads as "the Mac has no history for you at all"
    /// rather than "the Mac could not read its index right now".
    func testAConversationsRequestWithNoIndexIsRefusedRatherThanAnsweredEmpty() async throws {
        let (_, key, port) = try await standUp()

        let arrived = expectation(description: "reply")
        var reply: ServerFrame?
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .snapshot = frame { _ = client.send(.conversations) }
            if case .conversations = frame { reply = frame; arrived.fulfill() }
            if case .err = frame { reply = frame; arrived.fulfill() }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [arrived], timeout: 10)

        guard case .err(_, let code, _) = reply else {
            return XCTFail("a conversations request with no index must be refused, not answered: \(String(describing: reply))")
        }
        XCTAssertEqual(code, "index_unavailable")
    }

    /// Cloud sessions reach the phone's catalogue whatever the sidebar holds — they open by
    /// teleport, not by resuming in a project — flagged, once each, and hidden only when the
    /// linked local conversation is itself in the catalogue (`SearchCandidates.cloudRow`).
    ///
    /// Three sessions: one never teleported (shows); one whose local copy is indexed in an
    /// OPEN project (hidden — the local entry stands in for it); one whose local copy is in a
    /// project no longer in the sidebar (shows — hiding it would list the conversation zero
    /// times, since the local half drops a closed project's entries).
    func testTheCatalogueCarriesCloudSessionsRegardlessOfOpenProjects() async throws {
        let (store, _, key, port) = try await standUpWithALogin()
        _ = store.newSession(in: URL(fileURLWithPath: "/w/open"))
        let localOpen = UUID()
        let localClosed = UUID()
        let updated = Date(timeIntervalSince1970: 1_800_000_000)
        func stored(_ id: String, linkedTo local: UUID? = nil) -> StoredCloudSession {
            StoredCloudSession(
                summary: CloudSessionSummary(
                    id: CloudSessionID(rawValue: id), title: id, repo: "owner/repo",
                    branch: "main", baseRevision: nil, state: .running,
                    createdAt: updated, updatedAt: updated, origin: nil
                ),
                owners: ["acct"], lastSequence: nil, projectPath: nil, textAsOf: nil,
                links: local.map { [CloudLink(
                    cloudID: CloudSessionID(rawValue: id), localConversationID: $0,
                    accountID: "acct", checkoutPath: "/c", worktreePath: "/c/w",
                    teleportedAt: updated
                )] } ?? []
            )
        }
        func wire(_ id: String) -> WireConversation {
            WireConversation(
                id: id, name: id, projectPath: "", origin: .cloud,
                repo: "owner/repo", branch: "main", cloudState: "running", updatedAt: updated
            )
        }
        let index = StubSearchIndex()
        index.conversations = [
            // `conversationNames()` lists cloud sessions too; the catalogue must not list
            // this one a second time as a local conversation.
            "cse_shown": IndexedConversation(name: "cse_shown", projectPath: "", agent: "claude"),
            localOpen.uuidString.lowercased():
                IndexedConversation(name: "teleported", projectPath: "/w/open", agent: "claude"),
            localClosed.uuidString.lowercased():
                IndexedConversation(name: "teleported", projectPath: "/w/closed", agent: "claude"),
        ]
        index.cloud = [
            stored("cse_shown"),
            stored("cse_hidden", linkedTo: localOpen),
            stored("cse_closed", linkedTo: localClosed),
        ]
        store.searchIndex = index

        let arrived = expectation(description: "reply")
        var catalogue: WireConversationCatalogue?
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .snapshot = frame { _ = client.send(.conversations) }
            if case .conversations(_, let reply) = frame { catalogue = reply; arrived.fulfill() }
            if case .err = frame { arrived.fulfill() }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [arrived], timeout: 10)

        let conversations = try XCTUnwrap(catalogue?.conversations)
        XCTAssertEqual(
            conversations.filter { $0.origin == .cloud }, [wire("cse_closed"), wire("cse_shown")]
        )
        XCTAssertEqual(
            conversations.filter { $0.origin == nil }.map(\.id), [localOpen.uuidString.lowercased()]
        )
    }

    /// The catalogue names each tab's PINNED conversation, not its tab id. A codex tab, or a
    /// claude tab after an in-session `/resume`, is pinned to a different id than the tab's —
    /// and the phone needs the real one to tell an open session's transcript hits from a
    /// closed conversation's.
    func testSessionConversationsNameEachTabsPinnedConversation() {
        let resumed = UUID()
        let fresh = Session(title: "fresh", workingDirectory: "/w/alpha")
        let repinned = Session(
            title: "resumed", workingDirectory: "/w/alpha", pinnedConversationID: resumed
        )

        XCTAssertEqual(FleetService.sessionConversations([fresh, repinned]), [
            fresh.id.uuidString: fresh.id.uuidString.lowercased(),
            repinned.id.uuidString: resumed.uuidString.lowercased(),
        ])
    }

    // MARK: Phone presence

    /// **A viewer must lose its badge when ITS connection goes, not only when the last phone
    /// on the Mac disconnects.**
    ///
    /// `viewingByClient` is keyed by connection id, and the `.viewing` handler says why in as
    /// many words: "one phone reconnecting is two connections". The prune did not agree — it
    /// was `if slots.isEmpty { removeAll() }`, which fires only when the very last attachment
    /// goes, so any client that left while another stayed attached kept its entry forever.
    ///
    /// That is not a corner case; it is every wake of every phone. The handset rebuilds its
    /// connector on returning from the background (`RedialOnReturn` on the iOS side), so the
    /// old connection dies and a new one arrives with a new id — and with a second phone
    /// attached, or simply with the new connection landing before the old one is reaped,
    /// `slots` never passes through empty. The Mac went on drawing "a phone is viewing this
    /// session" for a connection that no longer existed.
    ///
    /// **Two distinct paired devices, and the SECOND one is the one dropped.** Two same-slot
    /// connections viewing different sessions would still discriminate a per-client prune from
    /// a per-slot one — per-client drops only the dead connection's session; a slot with
    /// another connection still attached would look untouched to a per-slot prune, and the
    /// dead one's session would stay. The two strategies collapse into each other only when
    /// both connections on the same slot are viewing the same session, which is not the case
    /// worth isolating here. Two distinct devices sidesteps the slot question entirely, and
    /// dropping the second rather than the first is the same care
    /// `FleetSlotAttributionTests.testDroppingOneDeviceLeavesTheOtherOnItsOwnSlot` takes, for
    /// the same reason — a wrong implementation that recomputes from the last-registered
    /// client happens to look right when you drop the first.
    ///
    /// No sessions are created in the store: the `.viewing` handler deliberately has no
    /// `sessionExists` guard, so two bare UUIDs are the honest fixture.
    func testPresenceDropsWithItsOwnClientAndLeavesTheOtherViewerAlone() async throws {
        let preferences = PreferencesStore(persistence: nil)
        let store = SessionStore(provider: nil, persistence: nil, preferences: preferences)
        let staying = FleetDeviceKey.mint()
        let leaving = FleetDeviceKey.mint()
        for key in [staying, leaving] {
            preferences.upsert(PairedDevice(
                slot: key.slot, name: "phone", secret: key.secret,
                pairedAt: Date(), lastSeenAt: nil, armedUntil: nil
            ))
        }
        let service = FleetService(store: store, preferences: preferences, armer: PairingArmer())
        self.service = service
        let port = try await service.start(port: nil)

        let watched = UUID()
        let abandoned = UUID()

        // Sequenced rather than raced, so "the second device" is unambiguous.
        let stayingClient = viewer(staying, viewing: watched, port: port)
        self.client = stayingClient
        await presence(on: service, reaches: "the first viewer") { $0.contains(watched) }

        let leavingClient = viewer(leaving, viewing: abandoned, port: port)
        await presence(on: service, reaches: "the second viewer") { $0.contains(abandoned) }

        XCTAssertEqual(service.phoneActiveSessions, [watched, abandoned],
                       "the premise: two phones, each on its own session")

        leavingClient.disconnect()
        await presence(on: service, reaches: "the departed viewer pruned") { !$0.contains(abandoned) }

        XCTAssertEqual(
            service.phoneActiveSessions, [watched],
            "only the client that left loses its badge — the phone still attached is still watching"
        )
    }

    /// A client that reports itself viewing `session` the moment it is attached.
    private func viewer(
        _ key: FleetDeviceKey, viewing session: UUID, port: NWEndpoint.Port
    ) -> FleetClient {
        let client = FleetClient(key: key)
        client.onFrame = { frame in
            if case .snapshot = frame { _ = client.send(.viewing(session: session)) }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        return client
    }

    /// Waits for `phoneActiveSessions` to satisfy `predicate`.
    ///
    /// Checked once up front as well as subscribed, because `@Published` emits on `willSet`:
    /// a state already reached before the sink is installed produces no further element, and
    /// waiting for one that will never come is a ten-second timeout rather than a pass.
    private func presence(
        on service: FleetService, reaches description: String,
        _ predicate: @escaping @Sendable (Set<UUID>) -> Bool
    ) async {
        if predicate(service.phoneActiveSessions) { return }
        let met = expectation(description: description)
        // The predicate can be satisfied by more than one publish — a second phone attaching
        // after the first already matched — and an over-fulfilled expectation is a failure.
        met.assertForOverFulfill = false
        let token = service.$phoneActiveSessions.sink { if predicate($0) { met.fulfill() } }
        await fulfillment(of: [met], timeout: 10)
        token.cancel()
    }
}

// MARK: - search.open for a cloud session

/// A phone's or the CLI's `search.open` naming a Claude Code Web session (`cse_…`): planned by
/// the same `SessionStore.searchActivation` ⌘K uses, then teleported, resumed, selected or
/// refused with a code the client can act on. No `git`, no `claude`: the worktree seam returns
/// a path and the store has no surface provider.
extension FleetServiceTests {
    nonisolated private static let cloudID = "cse_01FleetOpen"
    private static let updated = Date(timeIntervalSince1970: 1_800_000_000)

    private func stored(
        repo: String? = "acme/app", owner: String? = SessionStore.builtInClaudeAccountID,
        projectPath: String? = nil, links: [CloudLink] = []
    ) -> StoredCloudSession {
        StoredCloudSession(
            summary: CloudSessionSummary(
                id: CloudSessionID(rawValue: Self.cloudID), title: "Fix the login", repo: repo,
                branch: "main", baseRevision: nil, state: .idle,
                createdAt: Self.updated, updatedAt: Self.updated, origin: nil
            ),
            owners: owner.map { [$0] } ?? [], lastSequence: nil, projectPath: projectPath,
            textAsOf: nil, links: links
        )
    }

    /// Stands up the fleet with `cloud` in the index, sends one `search.open`, and returns the
    /// reply with the store it landed in.
    private func openCloud(
        _ cloud: [StoredCloudSession], id: String = cloudID, projectPath: String = "",
        allowPicker: Bool = true, prepare: (SessionStore) -> Void = { _ in }
    ) async throws -> (ServerFrame, SessionStore) {
        let (store, key, port) = try await standUp()
        let index = StubSearchIndex()
        index.cloud = cloud
        store.searchIndex = index
        store.prepareTeleportWorktree = { checkout, _, _ in "\(checkout)/.claude/worktrees/teleport-fleetope" }
        prepare(store)

        let answered = expectation(description: "reply")
        var reply: ServerFrame?
        let client = FleetClient(key: key)
        self.client = client
        client.onFrame = { frame in
            if case .snapshot = frame {
                _ = client.send(.openConversation(
                    conversationID: id, projectPath: projectPath, allowPicker: allowPicker
                ))
            }
            switch frame {
            case .session, .err: reply = frame; answered.fulfill()
            default: break
            }
        }
        client.connect(to: .hostPort(host: "127.0.0.1", port: port), lastSeq: 0)
        await fulfillment(of: [answered], timeout: 10)
        return (try XCTUnwrap(reply), store)
    }

    private func code(_ frame: ServerFrame) -> String? {
        if case .err(_, let code, _) = frame { return code }
        return nil
    }

    func testOpenCloudIDTeleports() async throws {
        var desk: UUID?
        let (reply, store) = try await openCloud([stored(projectPath: "/w/app")]) { store in
            let elsewhere = store.newSession(in: URL(fileURLWithPath: "/w/elsewhere"))
            store.selectSession(elsewhere.id)
            desk = elsewhere.id
        }

        guard case .session(_, let id) = reply else { return XCTFail("expected a tab, got \(reply)") }
        XCTAssertEqual(store.selectedSessionID, desk, "a phone's open never moves the desk's selection")
        let tab = try XCTUnwrap(store.repos.flatMap(\.sessions).first { $0.id == id })
        XCTAssertEqual(tab.cloudSessionID, CloudSessionID(rawValue: Self.cloudID))
        XCTAssertEqual(tab.workingDirectory, "/w/app", "teleported into the checkout the index matched")
    }

    func testOpenCloudWithProjectPathUsesIt() async throws {
        let (reply, store) = try await openCloud(
            [stored(projectPath: "/w/app")], projectPath: "/w/other-clone", allowPicker: false
        )

        guard case .session(_, let id) = reply else { return XCTFail("expected a tab, got \(reply)") }
        XCTAssertEqual(store.repos.flatMap(\.sessions).first { $0.id == id }?.workingDirectory, "/w/other-clone")
    }

    /// M9, the phone's half: the first owner is signed out here, the second is listing — the
    /// teleport runs as the second rather than refusing.
    func testOpenCloudPrefersAnOwnerThatIsListing() async throws {
        let shared = StoredCloudSession(
            summary: stored().summary, owners: [UUID().uuidString, SessionStore.builtInClaudeAccountID],
            lastSequence: nil, projectPath: "/w/app", textAsOf: nil, links: []
        )
        let (reply, store) = try await openCloud([shared]) { store in
            store.cloudOwnersListed = [SessionStore.builtInClaudeAccountID]
        }

        guard case .session(_, let id) = reply else { return XCTFail("expected a tab, got \(reply)") }
        XCTAssertEqual(store.repos.flatMap(\.sessions).first { $0.id == id }?.cloudSessionID?.rawValue, Self.cloudID)
    }

    func testOpenUnknownCloudIDIsUnknownConversation() async throws {
        let (reply, store) = try await openCloud([stored()], id: "cse_nobody")

        XCTAssertEqual(code(reply), "unknown_conversation")
        XCTAssertTrue(store.repos.isEmpty)
    }

    func testOpenCloudUnmatchedRepliesNeedsMac() async throws {
        var asked: [TeleportPlan] = []
        let (reply, store) = try await openCloud([stored()]) { _ in
            self.service?.chooseTeleportCheckout = { asked.append($0) }
        }

        XCTAssertEqual(code(reply), "needs_mac")
        XCTAssertEqual(asked.map(\.cloudID.rawValue), [Self.cloudID], "the Mac's own picker was asked")
        XCTAssertTrue(store.repos.isEmpty, "nothing opens until a folder is chosen")
    }

    /// M5, the Mac's half: a `--project` naming a worktree or subfolder of the checkout teleports
    /// from the main checkout.
    func testOpenCloudWithASubfolderProjectTeleportsFromTheMainCheckout() async throws {
        var mapped: [String] = []
        let (reply, store) = try await openCloud([stored()], projectPath: "/w/app/src", allowPicker: false) { _ in
            self.service?.mainCheckout = { mapped.append($0); return "/w/app" }
        }

        guard case .session(_, let id) = reply else { return XCTFail("expected a tab, got \(reply)") }
        XCTAssertEqual(mapped, ["/w/app/src"])
        XCTAssertEqual(store.repos.flatMap(\.sessions).first { $0.id == id }?.workingDirectory, "/w/app")
    }

    func testAllowPickerFalseRepliesNeedsCheckout() async throws {
        var asked = 0
        let (reply, store) = try await openCloud([stored()], allowPicker: false) { _ in
            self.service?.chooseTeleportCheckout = { _ in asked += 1 }
        }

        XCTAssertEqual(code(reply), "needs_checkout")
        guard case .err(_, _, let message) = reply else { return XCTFail("\(reply)") }
        XCTAssertEqual(message, "acme/app", "M7: the repo, so the CLI can name it")
        XCTAssertEqual(asked, 0, "a CLI cannot see the Mac's screen, so no picker opens")
        XCTAssertTrue(store.repos.isEmpty)
    }

    func testOpenCloudWithoutRepoRepliesNoRepository() async throws {
        let (reply, store) = try await openCloud([stored(repo: nil, projectPath: "/w/app")])

        XCTAssertEqual(code(reply), "no_repository")
        XCTAssertTrue(store.repos.isEmpty)
    }

    func testOpenCloudWithoutAccountRepliesAccountUnavailable() async throws {
        let (reply, _) = try await openCloud([stored(owner: nil, projectPath: "/w/app")])
        XCTAssertEqual(code(reply), "account_unavailable")
    }

    /// Listed by an account this Mac no longer has: planning passes, the teleport refuses.
    func testOpenCloudOwnedByAGoneAccountRepliesAccountUnavailable() async throws {
        let (reply, store) = try await openCloud([stored(owner: UUID().uuidString, projectPath: "/w/app")])
        XCTAssertEqual(code(reply), "account_unavailable")
        XCTAssertTrue(store.repos.isEmpty)
    }

    /// Ruling 1, the phone's half: a session already teleported here, whose local transcript
    /// exists and is as new as the cloud, resumes that conversation rather than teleporting a
    /// second copy.
    func testOpenLinkedCurrentCloudSessionResumesInsteadOfTeleporting() async throws {
        let local = UUID()
        let worktree = "/w/app/.claude/worktrees/teleport-earlier1"
        let link = CloudLink(
            cloudID: CloudSessionID(rawValue: Self.cloudID), localConversationID: local,
            accountID: SessionStore.builtInClaudeAccountID, checkoutPath: "/w/app",
            worktreePath: worktree, teleportedAt: Self.updated.addingTimeInterval(60)
        )
        let prepared = Counter()
        let (reply, store) = try await openCloud([stored(projectPath: "/w/app", links: [link])]) { store in
            let transcript = ClaudeSession.transcriptURL(
                sessionID: local, workingDirectory: worktree,
                projectsRoot: store.transcriptsRoot(forAccount: nil)
            )
            store.transcriptFileExists = { $0 == transcript }
            store.prepareTeleportWorktree = { _, _, _ in prepared.value += 1; return "/unused" }
            store.teleportWorktreeExists = { _ in true }
        }

        guard case .session(_, let id) = reply else { return XCTFail("expected a tab, got \(reply)") }
        let tab = try XCTUnwrap(store.repos.flatMap(\.sessions).first { $0.id == id })
        XCTAssertEqual(tab.pinnedConversationID, local, "the local copy resumed")
        XCTAssertEqual(tab.cloudSessionID, CloudSessionID(rawValue: Self.cloudID), "a resume that remembers its session")
        XCTAssertEqual(prepared.value, 0, "no worktree for a second teleport")
    }

    /// I2, the phone's half: `search.open` with the LOCAL conversation id of a teleported
    /// conversation resumes it as the teleport it is — owning account and cloud session carried.
    func testOpenLocalIDOfATeleportedConversationKeepsItsCloudSession() async throws {
        let local = UUID()
        let link = CloudLink(
            cloudID: CloudSessionID(rawValue: Self.cloudID), localConversationID: local,
            accountID: SessionStore.builtInClaudeAccountID, checkoutPath: "/w/app",
            worktreePath: "/w/app/.claude/worktrees/teleport-earlier1", teleportedAt: Self.updated
        )
        let (reply, store) = try await openCloud(
            [stored(projectPath: "/w/app", links: [link])], id: local.uuidString.lowercased(),
            projectPath: "/w/app"
        ) { store in store.teleportWorktreeExists = { _ in true } }

        guard case .session(_, let id) = reply else { return XCTFail("expected a tab, got \(reply)") }
        let tab = try XCTUnwrap(store.repos.flatMap(\.sessions).first { $0.id == id })
        XCTAssertEqual(tab.pinnedConversationID, local)
        XCTAssertEqual(tab.cloudSessionID, CloudSessionID(rawValue: Self.cloudID))
        XCTAssertNil(tab.accountID, "the built-in home that teleported it")
    }

    /// Ruling 7, the phone's half: once a teleport tab is open, opening the session again
    /// answers with that tab rather than a second one.
    func testOpenCloudSessionWithAnOpenTeleportTabAnswersThatTab() async throws {
        let (first, store) = try await openCloud([stored(projectPath: "/w/app")])
        guard case .session(_, let opened) = first else { return XCTFail("expected a tab, got \(first)") }

        let again = expectation(description: "second reply")
        var second: ServerFrame?
        let client = try XCTUnwrap(self.client)
        client.onFrame = { frame in
            switch frame {
            case .session, .err: second = frame; again.fulfill()
            default: break
            }
        }
        _ = client.send(.openConversation(conversationID: Self.cloudID, projectPath: ""))
        await fulfillment(of: [again], timeout: 10)

        guard case .session(_, let id) = second else { return XCTFail("expected a tab, got \(String(describing: second))") }
        XCTAssertEqual(id, opened)
        XCTAssertEqual(store.repos.flatMap(\.sessions).count, 1)
    }
}

// MARK: - Swarm ids on swarm.pause / resume / stop

extension FleetServiceTests {
    /// A project with two idle intake swarms (restored from disk, so no launch runs), served over
    /// the local socket. Returns the rig, the project id and the two swarm ids, oldest first.
    private func standUpTwoSwarms() async throws -> (SwarmRig, SwarmService, UUID, UUID, UUID, String) {
        let rig = SwarmRig()
        let first = rig.record(cap: 2, filter: .intake(id: UUID(), tasks: []), state: .idle)
        var second = rig.record(cap: 3, filter: .intake(id: UUID(), tasks: []), state: .idle)
        second.createdAt = first.createdAt.addingTimeInterval(1)
        rig.store.save([first, second])
        let store = SessionStore(provider: nil, persistence: nil)
        let session = store.newSession(in: rig.projectURL)
        let repo = store.repos.first { $0.sessions.contains { $0.id == session.id } }!.id
        let swarms = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: nil,
                                  host: rig.host, registry: RoutingCapabilityRegistry([]), clock: nil, now: { rig.now })
        swarms.dependencies = SwarmDependencies(makeRouter: { [router = rig.router] in router }, kinds: rig.kinds,
                                                allocator: rig.allocator, capacity: rig.capacity)
        store.useSwarmService(swarms)
        await swarms.settle()
        let harness = FleetTestHarness(store: store)
        self.harness = harness
        self.service = harness.service
        let path = "/tmp/fdsw-\(UUID().uuidString.prefix(8)).sock"
        try await harness.service.startLocal(at: URL(fileURLWithPath: path))
        return (rig, swarms, repo, first.id, second.id, path)
    }

    /// Sends one command over a fresh local client and returns its reply.
    private func reply(to command: FleetCommand, at path: String) async -> ServerFrame? {
        let client = FleetClient(localCaller: nil)
        self.client = client
        var answer: ServerFrame?
        let ready = expectation(description: "snapshot"), replied = expectation(description: "reply")
        client.onFrame = { frame in
            if case .snapshot = frame { ready.fulfill() }
            if frame.correlationID != nil { answer = frame; replied.fulfill() }
        }
        client.connect(toLocal: path, lastSeq: 0)
        await fulfillment(of: [ready], timeout: 5)
        let cid = client.send(command)
        await fulfillment(of: [replied], timeout: 5)
        XCTAssertEqual(answer?.correlationID, cid)
        return answer
    }

    func testASwarmPauseWithAnIdPausesOnlyThatSwarm() async throws {
        let (_, swarms, repo, first, second, path) = try await standUpTwoSwarms()
        let answer = await reply(to: .swarmPause(project: repo, swarm: second), at: path)
        guard case .ack = answer else { return XCTFail("expected an ack, got \(String(describing: answer))") }
        XCTAssertEqual(swarms.record(id: second)?.state, .paused)
        XCTAssertEqual(swarms.record(id: first)?.state, .idle, "the other swarm is left alone")
    }

    func testASwarmPauseWithoutAnIdPausesEverySwarm() async throws {
        let (_, swarms, repo, first, second, path) = try await standUpTwoSwarms()
        let answer = await reply(to: .swarmPause(project: repo), at: path)
        guard case .ack = answer else { return XCTFail("expected an ack, got \(String(describing: answer))") }
        XCTAssertEqual(swarms.record(id: first)?.state, .paused)
        XCTAssertEqual(swarms.record(id: second)?.state, .paused)
    }

    func testASwarmIdFromAnotherProjectIsRefused() async throws {
        let (_, swarms, _, first, _, path) = try await standUpTwoSwarms()
        let store = try XCTUnwrap(harness?.store)
        let other = store.newSession(in: URL(fileURLWithPath: "/w/elsewhere", isDirectory: true))
        let otherRepo = try XCTUnwrap(store.repos.first { $0.sessions.contains { $0.id == other.id } }?.id)
        let answer = await reply(to: .swarmPause(project: otherRepo, swarm: first), at: path)
        guard case .err(_, let code, _) = answer else { return XCTFail("expected a refusal, got \(String(describing: answer))") }
        XCTAssertEqual(code, "no_swarm")
        XCTAssertEqual(swarms.record(id: first)?.state, .idle)
    }
}

/// Written from the teleport worktree seam, which runs off the main actor.
private final class Counter: @unchecked Sendable { var value = 0 }

/// A minimal `SearchIndex` for exercising `FleetService`'s wiring without a real SQLite file.
/// `shouldThrow` flips `search`/`conversationNames` into throwing, the shape a corrupt or
/// mid-migration index takes — the state `FleetService`'s `try? index.search(...)` must turn
/// into `index_unavailable` rather than an empty answer.
private final class StubSearchIndex: SearchIndex {
    var hits: [TranscriptHit] = []
    var conversations: [String: IndexedConversation] = [:]
    var cloud: [StoredCloudSession] = []
    var transcriptLocations:
        [String: (workingDirectory: String, transcriptPath: String, agent: String)] = [:]
    var shouldThrow = false

    func ingest(_: [IndexedMessage], for: TranscriptRef, offset: UInt64?) throws {}
    func readOffset(for: URL) -> UInt64 { 0 }
    func setConversationName(_: String, projectPath: String, agent: String, for: String) throws {}
    func prune(keepingSources: Set<URL>, projects: Set<String>) throws {}
    func messageCount(forConversation: String) throws -> Int { 0 }
    func upsertCloudSessions(_: [CloudSessionSummary], account: String, listedAt: Date) throws {}
    func finishCloudListing(account: String, listed: Set<CloudSessionID>) throws {}
    func retainCloudOwners(_ accounts: Set<String>) throws {}
    func ingestCloudMessages(
        _: [CloudIndexedMessage], for: CloudSessionID, lastSequence: Int, textAsOf: Date
    ) throws {}
    func cloudSessions() throws -> [StoredCloudSession] { cloud }
    func setCloudProjectPath(_: String?, for: CloudSessionID) throws {}
    func recordCloudLink(_: CloudLink) throws {}
    func cloudLink(forLocalConversation id: UUID) throws -> CloudLink? {
        cloud.flatMap(\.links).filter { $0.localConversationID == id }.max { $0.teleportedAt < $1.teleportedAt }
    }

    func search(_ query: String, projects: [String], limit: Int) throws -> [TranscriptHit] {
        if shouldThrow { throw StubSearchIndexError.boom }
        return hits
    }

    func conversationNames() throws -> [String: IndexedConversation] {
        if shouldThrow { throw StubSearchIndexError.boom }
        return conversations
    }

    func transcriptLocation(
        forConversation id: String
    ) throws -> (workingDirectory: String, transcriptPath: String, agent: String)? {
        if shouldThrow { throw StubSearchIndexError.boom }
        return transcriptLocations[id]
    }
}

private enum StubSearchIndexError: Error { case boom }

/// A codex adapter that never touches a real app-server, mirroring
/// `OpenConversationTests`'s own stub — duplicated rather than shared, the same call this
/// file already makes for `StubSearchIndex`.
private struct StubCodexAdapter: AgentAdapter {
    static let id: AgentID = .codex
    nonisolated static var profile: any AgentProfile { AgentProfiles.profile(for: .codex) }
    static let textChannel: AgentTextChannel? = nil
    static let renameTyping: AgentRenameTyping? = nil
    static let dialogDriver: AgentDialogDriver? = nil
    static let negotiatesIdentity = true
    static let needsRuntimeStart = true
    static let hasStatusRegistry = false
    nonisolated static func sanitizedTitle(_ raw: String) -> String? {
        CodexAdapter.sanitizedTitle(raw)
    }
    nonisolated static func title(fromTranscriptAt url: URL) -> String? {
        CodexAdapter.title(fromTranscriptAt: url)
    }
    nonisolated static func timelineItems(inLine line: String, at offset: Int) -> [TimelineItem] {
        CodexAdapter.timelineItems(inLine: line, at: offset)
    }
    nonisolated static let homeMarkerFile = CodexAdapter.homeMarkerFile
    nonisolated static func identity(fromHomeData data: Data) -> AccountIdentity? {
        CodexAdapter.identity(fromHomeData: data)
    }
    static let openPromptReader: AgentOpenPromptReader? = CodexAdapter.openPromptReader
    static let searchCorpus: AgentSearchCorpus? = CodexAdapter.searchCorpus
    static let cloudCatalog: AgentCloudCatalog? = nil
    static let promptResponder: AgentPromptResponder? = CodexAdapter.promptResponder
    static let turnRecovery: AgentTurnRecovery? = CodexAdapter.turnRecovery
    let thread: UUID

    func prepare(for session: Session, options: AgentOptions) async throws -> AgentBinding {
        AgentBinding(conversationID: thread, transcriptURL: nil)
    }
    func binding(for session: Session) -> AgentBinding {
        AgentBinding(conversationID: session.pinnedConversationID, transcriptURL: nil)
    }
    func location(for session: Session) -> AgentLocation {
        AgentLocation(workingDirectory: session.transcriptDirectory, binding: binding(for: session))
    }
    func launchCommand(_ b: AgentBinding, _: Session, _: AgentOptions) -> String { "" }
    func resumeCommand(_ b: AgentBinding, _ s: Session, _ o: AgentOptions) -> String { "" }
    func rename(_: AgentBinding, to: String) async throws {}
    func loginInvocation(for account: AgentAccount) -> LoginInvocation {
        LoginInvocation(command: "", inject: nil)
    }
}
