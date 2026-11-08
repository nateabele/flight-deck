import XCTest
@testable import FlightDeck

/// Companion to `DisplayDrawableGuardTests`, which pins what happens when the display cannot
/// be woken. This pins what happens when it can.
@MainActor
final class DisplayWakeTests: XCTestCase {
    private final class Reporter: AgentLaunchFailureReporting {
        var reported: [AgentLaunchError] = []
        func report(_ error: AgentLaunchError) { reported.append(error) }
    }

    /// Starts un-drawable and becomes drawable the moment the waker is used, which is the
    /// real sequence compressed: declare activity, then the display comes up.
    private final class Waker: DisplayWaking, @unchecked Sendable {
        private let onWake: @Sendable () -> Void
        private let lock = NSLock()
        private var _calls = 0
        private var _succeeds: Bool
        var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
        var succeeds: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _succeeds }
            set { lock.lock(); _succeeds = newValue; lock.unlock() }
        }
        init(succeeds: Bool, onWake: @escaping @Sendable () -> Void = {}) {
            self._succeeds = succeeds
            self.onWake = onWake
        }
        func wakeAndWaitForDrawable(timeout: TimeInterval) -> Bool {
            lock.lock(); _calls += 1; lock.unlock()
            if succeeds { onWake() }
            return succeeds
        }
    }

    private final class MutableDisplay: DisplayInspecting, @unchecked Sendable {
        private let lock = NSLock()
        private var _drawable: Bool
        init(_ drawable: Bool) { _drawable = drawable }
        var isDrawable: Bool { lock.lock(); defer { lock.unlock() }; return _drawable }
        func set(_ v: Bool) { lock.lock(); _drawable = v; lock.unlock() }
    }

    private var tmp: URL { URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true) }
    // `SessionStore.provider` is weak; an unretained stub would deallocate immediately and
    // silently turn these into "no provider" tests. Same reason as `DisplayDrawableGuardTests`.
    private var retainedProviders: [StubProvider] = []

    private func makeStore(
        drawable: Bool, wakeSucceeds: Bool
    ) -> (SessionStore, Reporter, Waker) {
        let provider = StubProvider()
        retainedProviders.append(provider)
        let store = SessionStore(provider: provider, persistence: nil)
        let reporter = Reporter()
        let display = MutableDisplay(drawable)
        let waker = Waker(succeeds: wakeSucceeds, onWake: { display.set(true) })
        store.launchFailureReporter = reporter
        store.display = display
        store.displayWaker = waker
        return (store, reporter, waker)
    }

    /// The point of the whole change: asleep is no longer a refusal.
    func testASleepingDisplayIsWokenAndTheSessionIsCreated() {
        let (store, reporter, waker) = makeStore(drawable: false, wakeSucceeds: true)
        _ = store.newSession(in: tmp)
        XCTAssertEqual(waker.calls, 1)
        XCTAssertTrue(reporter.reported.isEmpty, "a woken display must not report a failure")
        XCTAssertEqual(store.repos.flatMap(\.sessions).count, 1)
    }

    /// The guard is not removed, only made exceptional. A wake that fails must refuse exactly
    /// as before rather than birth an inert tab.
    func testAFailedWakeStillRefusesExactlyAsBefore() {
        let (store, reporter, waker) = makeStore(drawable: false, wakeSucceeds: false)
        _ = store.newSession(in: tmp)
        XCTAssertEqual(waker.calls, 1)
        XCTAssertEqual(reporter.reported, [.terminalUnavailable(displayAsleep: true)])
        XCTAssertTrue(store.repos.flatMap(\.sessions).isEmpty)
    }

    /// The awake path must stay free — no assertion, no blocking, on every ordinary creation.
    func testAnAwakeDisplayIsNeverWoken() {
        let (store, _, waker) = makeStore(drawable: true, wakeSucceeds: true)
        _ = store.newSession(in: tmp)
        XCTAssertEqual(waker.calls, 0)
        XCTAssertEqual(store.repos.flatMap(\.sessions).count, 1)
    }

    /// Seeding runs inline inside `SessionStore.init`. Waking there would light the screen up
    /// on an unattended relaunch and block startup while doing it.
    func testSeedingNeverWakesTheDisplay() {
        let (store, _, waker) = makeStore(drawable: false, wakeSucceeds: true)
        store.seedInitialSession(homeURL: tmp)
        XCTAssertEqual(waker.calls, 0, "app launch is not someone asking for a terminal")
        XCTAssertTrue(store.repos.flatMap(\.sessions).isEmpty)
    }

    /// With no provider there is no libghostty, so there is no drawable to need and nothing
    /// to wake. Pinned so the suite's fixtures never start poking the display.
    func testWithNoProviderNothingIsWoken() {
        let store = SessionStore(provider: nil, persistence: nil)
        let waker = Waker(succeeds: true)
        store.display = MutableDisplay(false)
        store.displayWaker = waker
        _ = store.newSession(in: tmp)
        XCTAssertEqual(waker.calls, 0)
        XCTAssertEqual(store.repos.flatMap(\.sessions).count, 1)
    }

    /// codex does not route through `newSession(in:)`, so it needs its own guard — and
    /// therefore its own wake. R1 of the original guard missed this path.
    func testCreateSessionWakesASleepingDisplay() async {
        let (store, _, waker) = makeStore(drawable: false, wakeSucceeds: true)
        _ = await store.createSession(agent: .claude, in: tmp.path)
        XCTAssertEqual(waker.calls, 1)
    }

    func testCreateSessionStillFailsWhenTheWakeFails() async {
        let (store, _, waker) = makeStore(drawable: false, wakeSucceeds: false)
        let result = await store.createSession(agent: .claude, in: tmp.path)
        XCTAssertEqual(waker.calls, 1)
        guard case .failure(let error) = result else {
            return XCTFail("a display that will not wake must still refuse")
        }
        XCTAssertEqual(error, .terminalUnavailable(displayAsleep: true))
    }

    /// The blocking wake cannot see the display come back on the main actor (`DisplayWaker`),
    /// so a launch that can await must never reach it.
    func testCreateSessionAwaitsTheWakeInsteadOfBlocking() async {
        final class AsyncOnlyWaker: DisplayWaking, @unchecked Sendable {
            let display: MutableDisplay
            init(_ display: MutableDisplay) { self.display = display }
            func wakeAndWaitForDrawable(timeout: TimeInterval) -> Bool {
                XCTFail("a launch must use the async wake")
                return false
            }
            func wakeAndWaitForDrawable(timeout: TimeInterval) async -> Bool {
                display.set(true)
                return true
            }
        }
        let provider = StubProvider()
        retainedProviders.append(provider)
        let store = SessionStore(provider: provider, persistence: nil)
        let display = MutableDisplay(false)
        store.display = display
        store.displayWaker = AsyncOnlyWaker(display)

        guard case .success = await store.createSession(agent: .claude, in: tmp.path) else {
            return XCTFail("a display that wakes must not refuse the launch")
        }
        XCTAssertEqual(store.repos.flatMap(\.sessions).count, 1)
    }

    /// Signing in bypasses `createSession` entirely, so it too needs its own wake.
    func testOpenSignInSessionWakesASleepingDisplay() {
        let (store, _, waker) = makeStore(drawable: false, wakeSucceeds: true)
        let account = AgentAccount(
            agent: .claude, displayName: "Work",
            home: URL(fileURLWithPath: "/tmp/claude-work")
        )
        _ = store.openSignInSession(
            for: account, in: tmp.path,
            using: LoginInvocation(command: "claude", inject: nil)
        )
        XCTAssertEqual(waker.calls, 1)
    }

    /// Restart Terminal on an inert tab. Reachable while the display is asleep — that is
    /// precisely the state that produced the inert tab in the first place.
    func testRespawnWakesASleepingDisplay() {
        let (store, _, waker) = makeStore(drawable: true, wakeSucceeds: true)
        let session = store.newSession(in: tmp)
        (store.display as? MutableDisplay)?.set(false)
        _ = store.respawnSurface(for: session.id)
        XCTAssertEqual(waker.calls, 1)
    }

    func testRespawnStillReportsDisplayAsleepWhenTheWakeFails() {
        let provider = StubProvider()
        retainedProviders.append(provider)
        let store = SessionStore(provider: provider, persistence: nil)
        let display = MutableDisplay(true)
        store.display = display
        store.displayWaker = Waker(succeeds: false)
        let session = store.newSession(in: tmp)
        display.set(false)
        XCTAssertEqual(store.respawnSurface(for: session.id), .displayAsleep)
    }

    /// The wiring that makes the wake real, mirroring `testTheRealProbeIsWiredIn`. Deleting
    /// the assignment in `convenience init` is otherwise undetectable: the inert default
    /// silently turns every sleeping display back into a refusal, and no test fails.
    func testTheRealWakerIsWiredIn() {
        let store = SessionStore(ghostty: nil, persistence: nil)
        XCTAssertTrue(store.displayWaker is DisplayWaker)
    }

    /// A deliberately weak check: `DisplayState` is a stateless struct that always reads
    /// `CGMainDisplayID()`, so no two instances of it can disagree and identity cannot be
    /// asserted. This pins the narrower thing that matters — that the wired waker polls a
    /// real display probe, not a stub or the inert default — which is what building it around
    /// the store's own probe is for.
    func testTheWiredWakerPollsTheStoresOwnProbe() throws {
        let store = SessionStore(ghostty: nil, persistence: nil)
        let waker = try XCTUnwrap(store.displayWaker as? DisplayWaker)
        XCTAssertTrue(waker.display is DisplayState)
    }

    /// A mutable clock so the cooldown can be driven without sleeping.
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var _now: Date
        init(_ now: Date = Date()) { _now = now }
        func advance(by interval: TimeInterval) { lock.lock(); _now.addTimeInterval(interval); lock.unlock() }
        func now() -> Date { lock.lock(); defer { lock.unlock() }; return _now }
    }

    /// A burst of taps while the display cannot wake must cost one timeout, not one per tap.
    func testASecondAttemptInsideTheCooldownDoesNotRewake() {
        let (store, _, waker) = makeStore(drawable: false, wakeSucceeds: false)
        let clock = Clock()
        store.now = clock.now
        XCTAssertFalse(store.ensureTerminalCreatable())
        XCTAssertEqual(waker.calls, 1)
        clock.advance(by: SessionStore.wakeRetryCooldown - 1)
        XCTAssertFalse(store.ensureTerminalCreatable())
        XCTAssertEqual(waker.calls, 1, "still inside the cooldown; must not re-attempt the wake")
    }

    /// Once the cooldown elapses, a display that might have come back is worth trying again.
    func testAnAttemptAfterTheCooldownRewakes() {
        let (store, _, waker) = makeStore(drawable: false, wakeSucceeds: false)
        let clock = Clock()
        store.now = clock.now
        XCTAssertFalse(store.ensureTerminalCreatable())
        XCTAssertEqual(waker.calls, 1)
        clock.advance(by: SessionStore.wakeRetryCooldown)
        XCTAssertFalse(store.ensureTerminalCreatable())
        XCTAssertEqual(waker.calls, 2, "the cooldown has elapsed; the wake must be retried")
    }

    /// A successful wake clears the memo, so a later, unrelated failure is not suppressed by a
    /// cooldown left over from a wake that actually worked.
    func testASuccessfulWakeClearsTheMemo() {
        let provider = StubProvider()
        retainedProviders.append(provider)
        let store = SessionStore(provider: provider, persistence: nil)
        let display = MutableDisplay(false)
        let waker = Waker(succeeds: true, onWake: { display.set(true) })
        store.display = display
        store.displayWaker = waker
        let clock = Clock()
        store.now = clock.now
        XCTAssertTrue(store.ensureTerminalCreatable())
        XCTAssertEqual(waker.calls, 1)

        // The display sleeps again immediately; a suppressed memo from the earlier success
        // would silently skip this wake attempt.
        display.set(false)
        waker.succeeds = false
        XCTAssertFalse(store.ensureTerminalCreatable())
        XCTAssertEqual(waker.calls, 2, "the earlier success must not suppress this attempt")
    }

    /// Same cooldown, same memo, threaded through the async funnel used by the phone's
    /// `.newSession`.
    func testTheAsyncFunnelAlsoRespectsTheCooldown() async {
        let (store, _, waker) = makeStore(drawable: false, wakeSucceeds: false)
        let clock = Clock()
        store.now = clock.now
        let first = await store.awaitTerminalCreatable()
        XCTAssertFalse(first)
        XCTAssertEqual(waker.calls, 1)
        clock.advance(by: SessionStore.wakeRetryCooldown - 1)
        let second = await store.awaitTerminalCreatable()
        XCTAssertFalse(second)
        XCTAssertEqual(waker.calls, 1, "still inside the cooldown; must not re-attempt the wake")
        clock.advance(by: 1)
        let third = await store.awaitTerminalCreatable()
        XCTAssertFalse(third)
        XCTAssertEqual(waker.calls, 2, "the cooldown has elapsed; the wake must be retried")
    }

    // MARK: - Restore

    private final class FakePersistence: SessionPersisting {
        var stored: SessionSnapshot?
        func load() -> SessionSnapshot? { stored }
        func save(_ snapshot: SessionSnapshot) { stored = snapshot }
    }

    /// Records whether the display was drawable at the moment each surface was asked for —
    /// the thing libghostty actually depends on. Returns nil like `StubProvider`, so no real
    /// surface is ever built.
    private final class DrawabilityRecordingProvider: SurfaceProvider {
        let display: DisplayInspecting
        var drawableAtCreation: [Bool] = []
        init(display: DisplayInspecting) { self.display = display }
        func makeSurface(_ config: Ghostty.SurfaceConfiguration) -> Ghostty.SurfaceView? {
            drawableAtCreation.append(display.isDrawable)
            return nil
        }
        func tick() {}
        var defaultFontSize: Float { 12 }
    }
    private var retainedRecorders: [DrawabilityRecordingProvider] = []

    private func restoringStore(
        tabs: Int, drawable: Bool, wakeSucceeds: Bool
    ) -> (SessionStore, DrawabilityRecordingProvider, Waker) {
        let persistence = FakePersistence()
        persistence.stored = SessionSnapshot(
            sessions: (0..<tabs).map { SessionSnapshot.Entry(id: UUID(), title: "t\($0)", workingDirectory: tmp.path) },
            selectedSessionID: nil, sessionCounter: tabs
        )
        let display = MutableDisplay(drawable)
        let provider = DrawabilityRecordingProvider(display: display)
        retainedRecorders.append(provider)
        let store = SessionStore(provider: provider, persistence: persistence)
        let waker = Waker(succeeds: wakeSucceeds, onWake: { display.set(true) })
        store.display = display
        store.displayWaker = waker
        return (store, provider, waker)
    }

    /// The 2026-09-30 release swap: relaunched with the display asleep, every one of 61
    /// restored tabs failed `ghostty_surface_new` and came up empty. A relaunch that restores
    /// a deck must wake the display before it builds a single surface — once, not per tab.
    func testRestoreWakesASleepingDisplayBeforeBuildingAnySurface() {
        let (store, provider, waker) = restoringStore(tabs: 3, drawable: false, wakeSucceeds: true)
        XCTAssertTrue(store.restore())
        XCTAssertEqual(waker.calls, 1, "one wake for the whole deck")
        XCTAssertEqual(provider.drawableAtCreation, [true, true, true],
                       "every restored surface must be built against a drawable display")
    }

    func testRestoreNeverWakesAnAwakeDisplay() {
        let (store, provider, waker) = restoringStore(tabs: 2, drawable: true, wakeSucceeds: true)
        XCTAssertTrue(store.restore())
        XCTAssertEqual(waker.calls, 0)
        XCTAssertEqual(provider.drawableAtCreation, [true, true])
    }

    /// A failed wake must not cost the user their tabs: they come back inert, exactly as
    /// before this change, and Restart Terminal remains the remedy. A deck that silently
    /// vanished would be far worse than one that needs a respawn.
    func testRestoreKeepsEveryTabWhenTheWakeFails() {
        let (store, provider, waker) = restoringStore(tabs: 2, drawable: false, wakeSucceeds: false)
        XCTAssertTrue(store.restore())
        XCTAssertEqual(waker.calls, 1)
        XCTAssertEqual(store.repos.flatMap(\.sessions).count, 2)
        XCTAssertEqual(provider.drawableAtCreation, [false, false])
    }

    /// Nothing to rebuild, nothing to wake for: a snapshot of projects with no sessions must
    /// not light the screen.
    func testRestoreWithNoSessionsDoesNotWake() {
        let persistence = FakePersistence()
        persistence.stored = SessionSnapshot(
            sessions: [], projects: [.init(path: tmp.path, isCollapsed: false)], sessionCounter: 0
        )
        let display = MutableDisplay(false)
        let provider = DrawabilityRecordingProvider(display: display)
        retainedRecorders.append(provider)
        let store = SessionStore(provider: provider, persistence: persistence)
        let waker = Waker(succeeds: true, onWake: { display.set(true) })
        store.display = display
        store.displayWaker = waker
        XCTAssertTrue(store.restore())
        XCTAssertEqual(waker.calls, 0)
    }
}
