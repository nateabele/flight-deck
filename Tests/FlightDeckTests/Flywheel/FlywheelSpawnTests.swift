import IntakeKit
import XCTest
@testable import FlightDeck

/// Task 7a: booting an Agent-Mail identity BEFORE the pty forks, and stamping it on the
/// `Session` `createSession` returns — the wiring `FlywheelCoordinator` (Task 2),
/// `Session.flywheelIdentity` (Task 5) and `sessionEnvironment(for:flywheel:)` (Task 6) existed
/// for but nothing yet called. Covers both `createSession` branches: claude's synchronous
/// delegation to `newSession`, and codex's `prepare`-then-rebuild.
///
/// Driven at the full `createSession` level throughout — the existing `AccountLaunchTests` /
/// `CodexLaunchFailureTests` harness (a real `SessionStore` with a fake reporter/provider, and
/// for codex a scripted `CodexTransport` behind `overrideAdapter`) makes that practical without
/// touching a real `am` or a real `codex` process.
@MainActor
final class FlywheelSpawnTests: XCTestCase {
    // MARK: - Fixtures

    /// Records every `am` invocation and answers with a canned identity, the same shape
    /// `FlywheelCoordinatorTests`' private fixture uses.
    private final class FakeRunner: FlywheelProcessRunner, @unchecked Sendable {
        var stdout: String
        var exitCode: Int32
        private(set) var argv: [[String]] = []
        init(stdout: String, exitCode: Int32 = 0) { self.stdout = stdout; self.exitCode = exitCode }
        func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
            argv.append([exe] + args)
            return (stdout, exitCode)
        }
    }

    /// Refuses a second `am` while one runs, as the real mailbox lock does.
    private final class OverlapRefusingRunner: FlywheelProcessRunner, @unchecked Sendable {
        private let lock = NSLock()
        private var held = false
        private var refused = 0
        var overlaps: Int { lock.withLock { refused } }
        func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
            let acquired = lock.withLock { () -> Bool in
                if held { refused += 1; return false }
                held = true
                return true
            }
            guard acquired else { return ("", 1) }
            try await Task.sleep(nanoseconds: 20_000_000)
            lock.withLock { held = false }
            return (blueFalconJSON, 0)
        }
    }

    private static let blueFalconJSON = #"{"agent":{"name":"BlueFalcon"},"inbox":[]}"#

    /// Answers `thread/start` and accepts everything else, so a codex creation completes
    /// without a process — the same fixture `AccountLaunchTests.ThreadStartingTransport` uses.
    private final class ThreadStartingTransport: CodexTransport {
        var onLine: ((String) -> Void)?
        func send(_ line: String) {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let method = obj["method"] as? String, let id = obj["id"] as? Int else { return }
            switch method {
            case "thread/start":
                onLine?(#"{"id":\#(id),"result":{"thread":{"id":"\#(UUID().uuidString)","path":"/r/t.jsonl"}}}"#)
            default:
                onLine?(#"{"id":\#(id),"result":{}}"#)
            }
        }
    }

    private final class SpyReporter: AgentLaunchFailureReporting {
        var reported: [AgentLaunchError] = []
        func report(_ error: AgentLaunchError) { reported.append(error) }
    }

    private final class StubProvider: SurfaceProvider {
        func makeSurface(_ config: Ghostty.SurfaceConfiguration) -> Ghostty.SurfaceView? { nil }
        func tick() {}
        var defaultFontSize: Float { 12 }
    }

    private var reporter = SpyReporter()
    private var retainedProviders: [StubProvider] = []
    private var roots: [URL] = []

    override func tearDownWithError() throws {
        for root in roots { try? FileManager.default.removeItem(at: root) }
    }

    /// A project directory that really exists, standardized the same way `PreferencesStore.key`
    /// and `bootFlywheelIdentityIfNeeded` both do — `launchAccount`'s account-home check is not
    /// under test here, but a tempdir keeps every fixture below honest about paths regardless.
    private func project() -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        return root
    }

    private func makeStore(
        preferences: PreferencesStore, coordinator: FlywheelCoordinator
    ) -> SessionStore {
        let provider = StubProvider()
        retainedProviders.append(provider)
        let store = SessionStore(
            provider: provider, persistence: nil, preferences: preferences,
            flywheelCoordinator: coordinator
        )
        store.launchFailureReporter = reporter
        store.transcriptsRootOverride = project()
        store.codexIndexURLOverride = roots.last!.appendingPathComponent("session_index.jsonl")
        return store
    }

    // MARK: - `createSession`, claude branch

    func testClaudeSessionInAFlywheelProjectIsStampedWithTheBootedIdentity() async throws {
        let url = project()
        let preferences = PreferencesStore(persistence: nil)
        preferences.setProjectSettings(url.path, ProjectSettings(flywheelEnabled: true))
        let fake = FakeRunner(stdout: Self.blueFalconJSON)
        let store = makeStore(preferences: preferences, coordinator: FlywheelCoordinator(runner: fake))

        let result = await store.createSession(agent: .claude, in: url.path)

        guard case .success(let id) = result else { return XCTFail("expected a tab") }
        let tab = try XCTUnwrap(store.repos.flatMap(\.sessions).first { $0.id == id })
        XCTAssertEqual(tab.flywheelIdentity?.agentName, "BlueFalcon")
        XCTAssertEqual(
            preferences.sessionEnvironment(for: nil, flywheel: tab.flywheelIdentity, inherited: [:])["AGENT_NAME"],
            "BlueFalcon"
        )
        XCTAssertEqual(fake.argv.count, 1, "exactly one `am` boot, before the pty forks")
    }

    func testClaudeSessionInANonFlywheelProjectStampsNothingAndNeverCallsAm() async throws {
        let url = project()
        let preferences = PreferencesStore(persistence: nil)   // no flywheelEnabled anywhere
        let fake = FakeRunner(stdout: Self.blueFalconJSON)
        let store = makeStore(preferences: preferences, coordinator: FlywheelCoordinator(runner: fake))

        let result = await store.createSession(agent: .claude, in: url.path)

        guard case .success(let id) = result else { return XCTFail("expected a tab") }
        let tab = try XCTUnwrap(store.repos.flatMap(\.sessions).first { $0.id == id })
        XCTAssertNil(tab.flywheelIdentity)
        XCTAssertTrue(fake.argv.isEmpty, "a non-flywheel project must never shell out to `am`")
    }

    func testABootFailureRefusesTheTabAndLeavesNoOrphanedSession() async {
        let url = project()
        let preferences = PreferencesStore(persistence: nil)
        preferences.setProjectSettings(url.path, ProjectSettings(flywheelEnabled: true))
        let fake = FakeRunner(stdout: "", exitCode: 1)
        let store = makeStore(preferences: preferences, coordinator: FlywheelCoordinator(runner: fake))

        let result = await store.createSession(agent: .claude, in: url.path)

        guard case .failure = result else { return XCTFail("expected a failure") }
        XCTAssertTrue(store.repos.flatMap(\.sessions).isEmpty,
                      "a boot failure must leave no tab behind, exactly like any other launch refusal")
        XCTAssertEqual(reporter.reported.count, 1, "the refusal must reach the user")
    }

    /// The swarm's real shape: several launches at once in one project, against an `am` that
    /// refuses to overlap. All of them must get a tab.
    func testABurstOfClaudeSessionsAllBootBecauseBootsTakeTurns() async {
        let url = project()
        let preferences = PreferencesStore(persistence: nil)
        preferences.setProjectSettings(url.path, ProjectSettings(flywheelEnabled: true))
        let runner = OverlapRefusingRunner()
        let store = makeStore(preferences: preferences, coordinator: FlywheelCoordinator(runner: runner))

        async let first = store.createSession(agent: .claude, in: url.path, selecting: false)
        async let second = store.createSession(agent: .claude, in: url.path, selecting: false)
        async let third = store.createSession(agent: .claude, in: url.path, selecting: false)
        let results = await [first, second, third]

        for result in results {
            guard case .success = result else { return XCTFail("every launch should boot: \(result)") }
        }
        XCTAssertEqual(runner.overlaps, 0)
    }

    /// The phone's and the CLI's plain `+` in an Agent Mail project. It used to return
    /// `newClaudeTab`'s placeholder, which FleetService reported as `launch_failed` while the
    /// real launch went on and opened a tab anyway.
    func testAPlainNewTabInAFlywheelProjectWaitsForItsLaunchAndNamesTheTab() async throws {
        let url = project()
        let preferences = PreferencesStore(persistence: nil)
        preferences.setProjectSettings(url.path, ProjectSettings(flywheelEnabled: true))
        let fake = FakeRunner(stdout: Self.blueFalconJSON)
        let store = makeStore(preferences: preferences, coordinator: FlywheelCoordinator(runner: fake))
        guard case .success = await store.createSession(agent: .claude, in: url.path, selecting: false) else {
            return XCTFail("the fixture's first tab should launch")
        }
        let projectID = try XCTUnwrap(store.repos.first?.id)

        let result = await store.newSession(inProject: projectID)

        guard case .success(let id) = result else { return XCTFail("expected a tab, got \(String(describing: result))") }
        XCTAssertTrue(store.sessionExists(id), "the id returned must be a real tab, not a placeholder")
        XCTAssertEqual(store.repos.first?.sessions.count, 2)
    }

    /// The other half of the same fix: a real failure carries its reason back to the caller.
    func testAPlainNewTabWhoseBootFailsReturnsTheReason() async throws {
        let url = project()
        let preferences = PreferencesStore(persistence: nil)
        preferences.setProjectSettings(url.path, ProjectSettings(flywheelEnabled: true))
        let fake = FakeRunner(stdout: Self.blueFalconJSON)
        let store = makeStore(preferences: preferences, coordinator: FlywheelCoordinator(runner: fake))
        guard case .success = await store.createSession(agent: .claude, in: url.path, selecting: false) else {
            return XCTFail("the fixture's first tab should launch")
        }
        let projectID = try XCTUnwrap(store.repos.first?.id)
        fake.stdout = ""
        fake.exitCode = 1

        let result = await store.newSession(inProject: projectID)

        guard case .failure(let refusal) = result else { return XCTFail("expected a refusal, got \(String(describing: result))") }
        let reason = try XCTUnwrap(refusal.error?.errorDescription)
        XCTAssertTrue(reason.contains("Agent Mail start-session failed"), reason)
        XCTAssertEqual(store.repos.first?.sessions.count, 1, "a failed launch opens no tab")
    }

    /// A display that sleeps during the boot opens no tab. That used to come back as `.success`
    /// with the id of a draft that was never filed, so the caller had no reason to give.
    func testADisplayThatSleepsDuringTheBootIsAFailureNotASuccess() async {
        final class SleepingDisplay: DisplayInspecting, @unchecked Sendable {
            private let lock = NSLock()
            private var awake = true
            var isDrawable: Bool { lock.withLock { awake } }
            func sleep() { lock.withLock { awake = false } }
        }
        struct NoWake: DisplayWaking {
            func wakeAndWaitForDrawable(timeout: TimeInterval) -> Bool { false }
            func wakeAndWaitForDrawable(timeout: TimeInterval) async -> Bool { false }
        }
        final class SleepOnBoot: FlywheelProcessRunner, @unchecked Sendable {
            let display: SleepingDisplay
            init(_ display: SleepingDisplay) { self.display = display }
            func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
                display.sleep()
                return (#"{"agent":{"name":"BlueFalcon"},"inbox":[]}"#, 0)
            }
        }
        let url = project()
        let preferences = PreferencesStore(persistence: nil)
        preferences.setProjectSettings(url.path, ProjectSettings(flywheelEnabled: true))
        let display = SleepingDisplay()
        let store = makeStore(preferences: preferences, coordinator: FlywheelCoordinator(runner: SleepOnBoot(display)))
        store.display = display
        store.displayWaker = NoWake()

        guard case .failure(.terminalUnavailable) = await store.createSession(agent: .claude, in: url.path, selecting: false) else {
            return XCTFail("no tab was opened, so this must not be a success")
        }
        XCTAssertTrue(store.repos.isEmpty || store.repos.allSatisfy { $0.sessions.isEmpty })
    }

    /// The 2026-11-08 refusal: the display slept during the boot, the wake worked, and the launch
    /// was refused anyway because it blocked the main actor while it waited.
    func testADisplayThatSleepsDuringTheBootIsWokenWithoutBlockingAndTheTabOpens() async {
        final class SleepingDisplay: DisplayInspecting, @unchecked Sendable {
            private let lock = NSLock()
            private var awake = true
            var isDrawable: Bool { lock.withLock { awake } }
            func set(_ value: Bool) { lock.withLock { awake = value } }
        }
        final class AsyncOnlyWaker: DisplayWaking, @unchecked Sendable {
            let display: SleepingDisplay
            init(_ display: SleepingDisplay) { self.display = display }
            func wakeAndWaitForDrawable(timeout: TimeInterval) -> Bool {
                XCTFail("a launch must use the async wake")
                return false
            }
            func wakeAndWaitForDrawable(timeout: TimeInterval) async -> Bool {
                display.set(true)
                return true
            }
        }
        final class SleepOnBoot: FlywheelProcessRunner, @unchecked Sendable {
            let display: SleepingDisplay
            init(_ display: SleepingDisplay) { self.display = display }
            func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
                display.set(false)
                return (#"{"agent":{"name":"BlueFalcon"},"inbox":[]}"#, 0)
            }
        }
        let url = project()
        let preferences = PreferencesStore(persistence: nil)
        preferences.setProjectSettings(url.path, ProjectSettings(flywheelEnabled: true))
        let display = SleepingDisplay()
        let store = makeStore(preferences: preferences, coordinator: FlywheelCoordinator(runner: SleepOnBoot(display)))
        store.display = display
        store.displayWaker = AsyncOnlyWaker(display)

        guard case .success(let id) = await store.createSession(agent: .claude, in: url.path, selecting: false) else {
            return XCTFail("a display that wakes must not refuse the launch")
        }
        XCTAssertTrue(store.sessionExists(id))
    }

    /// The swarm banner and the alert both read this. It named Codex for every agent.
    func testAClaudeBootFailureIsNotLabelledCodex() async {
        let url = project()
        let preferences = PreferencesStore(persistence: nil)
        preferences.setProjectSettings(url.path, ProjectSettings(flywheelEnabled: true))
        let fake = FakeRunner(stdout: "", exitCode: 1)
        let store = makeStore(preferences: preferences, coordinator: FlywheelCoordinator(runner: fake))

        guard case .failure(let error) = await store.createSession(agent: .claude, in: url.path) else {
            return XCTFail("expected a failure")
        }
        let text = error.errorDescription ?? ""
        XCTAssertTrue(text.hasPrefix("Could not start the Claude session:"), text)
        XCTAssertFalse(text.contains("Codex"), text)
    }

    // MARK: - `createSession`, codex branch

    func testCodexSessionInAFlywheelProjectIsStampedWithTheBootedIdentity() async throws {
        let url = project()
        let preferences = PreferencesStore(persistence: nil)
        preferences.setProjectSettings(url.path, ProjectSettings(flywheelEnabled: true))
        let fake = FakeRunner(stdout: Self.blueFalconJSON)
        let store = makeStore(preferences: preferences, coordinator: FlywheelCoordinator(runner: fake))
        // Keyed by the account `createSession` resolves, which is preferences' seeded built-in
        // codex account rather than nil once a real `PreferencesStore` is in play (see
        // `testACodexBootFailureRefusesTheTabAndTearsDownTheAppServer`). Under nil the override
        // is never found and `createSession` starts a real `codex app-server`.
        let accountID = preferences.account(for: .codex, project: url.path)?.id
        store.overrideAdapter(
            CodexAdapter(rpc: CodexRPC(transport: ThreadStartingTransport()), rolloutExists: { _ in true }),
            for: .codex, account: accountID
        )

        let result = await store.createSession(agent: .codex, in: url.path)

        guard case .success(let id) = result else { return XCTFail("expected a tab") }
        let tab = try XCTUnwrap(store.repos.flatMap(\.sessions).first { $0.id == id })
        XCTAssertEqual(tab.flywheelIdentity?.agentName, "BlueFalcon")
        // `[exe, "macros", "start-session", "--project", <path>, "--program", <program>, ...]`
        // — the same argv shape `FlywheelCoordinatorTests` pins.
        XCTAssertEqual(fake.argv.first?[safeFlywheelIndex: 6], "codex-cli",
                       "codex boots under its own `--program`, not claude's")
    }

    /// The mark guided mode tells a worker by (`Session.isSwarmWorker`), through the real spawner
    /// and both creation branches. Only the spawner's tabs get it: a person's tab in the same
    /// Agent Mail project has an identity too, and must stay gated.
    func testOnlyATabTheSwarmOpensIsMarkedAsAWorker() async throws {
        let url = project()
        let preferences = PreferencesStore(persistence: nil)
        preferences.setProjectSettings(url.path, ProjectSettings(flywheelEnabled: true))
        let store = makeStore(preferences: preferences,
                              coordinator: FlywheelCoordinator(runner: FakeRunner(stdout: Self.blueFalconJSON)))
        let accountID = preferences.account(for: .codex, project: url.path)?.id
        store.overrideAdapter(
            CodexAdapter(rpc: CodexRPC(transport: ThreadStartingTransport()), rolloutExists: { _ in true }),
            for: .codex, account: accountID
        )
        let spawner = StoreSwarmSpawner.live(store: store)

        for agent in [AgentID.claude, .codex] {
            let block = ExecutionBlock(kind: "tests", agent: agent, model: "m", knobs: [:], pool: "p",
                                       source: AssignmentSource(by: .rule, reason: "r", at: Date()))
            let ref = try await spawner.createAgent(task: TaskRef(id: "fx-a", project: url), block: block, lease: nil).get()
            XCTAssertEqual(store.session(for: ref.id)?.isSwarmWorker, true, "\(agent)")

            let byHand = try await store.createSession(agent: agent, in: url.path).get()
            XCTAssertEqual(store.session(for: byHand)?.isSwarmWorker, false, "\(agent)")
        }
    }

    /// The codex-branch counterpart of `testABootFailureRefusesTheTabAndLeavesNoOrphanedSession`.
    /// `prepare` succeeds (codex genuinely named a thread) and ONLY THEN does the boot fail —
    /// the ordering `createSession`'s codex branch uses — so this also pins that a thread
    /// negotiated just before a refused creation does not leave `codexCreationsInFlight` or the
    /// app-server dangling. The stack is built explicitly first (`adapter(for:account:)`,
    /// same trick `CodexLaunchFailureTests.testTheDeferredTeardownRunsOnceTheCreationFinishes`
    /// uses) so `hasCodexStackForTesting` going true→false is actually informative rather than
    /// trivially false because nothing was ever built.
    func testACodexBootFailureRefusesTheTabAndTearsDownTheAppServer() async {
        let url = project()
        let preferences = PreferencesStore(persistence: nil)
        preferences.setProjectSettings(url.path, ProjectSettings(flywheelEnabled: true))
        let fake = FakeRunner(stdout: "", exitCode: 1)
        let store = makeStore(preferences: preferences, coordinator: FlywheelCoordinator(runner: fake))
        // `createSession` keys its stack/adapter/teardown off `instance(for: draft).account`,
        // which `resolvedAccountID` resolves to preferences' seeded built-in codex account —
        // NOT nil — the moment a real `PreferencesStore` (rather than no preferences at all)
        // is in play. Building the fixture under that same id, rather than nil, is what makes
        // `hasCodexStackForTesting` going true→false actually pin the real teardown instead of
        // leaving an unrelated nil-keyed stack stranded while `createSession` tears down a
        // different one.
        let accountID = preferences.account(for: .codex, project: url.path)?.id
        _ = store.adapter(for: .codex, account: accountID)
        XCTAssertTrue(store.hasCodexStackForTesting, "the fixture must actually build a stack to tear down")
        store.overrideAdapter(
            CodexAdapter(rpc: CodexRPC(transport: ThreadStartingTransport()), rolloutExists: { _ in true }),
            for: .codex, account: accountID
        )

        let result = await store.createSession(agent: .codex, in: url.path)

        guard case .failure = result else { return XCTFail("expected a failure") }
        XCTAssertTrue(store.repos.flatMap(\.sessions).isEmpty,
                      "a boot failure after a successful `prepare` must still leave no tab behind")
        XCTAssertFalse(store.hasCodexStackForTesting,
                       "a failed creation must not leave the app-server running with no codex tab — "
                       + "codexCreationsInFlight must have unwound to 0 for `stopCodexIfUnused` to fire")
        XCTAssertEqual(reporter.reported.count, 1, "the refusal must reach the user")
    }

    // MARK: - `bootFlywheelIdentityIfNeeded` directly

    func testBootFlywheelIdentityIfNeededReturnsNilAndCallsAmZeroTimesWhenTheFlagIsOff() async throws {
        let preferences = PreferencesStore(persistence: nil)
        let fake = FakeRunner(stdout: Self.blueFalconJSON)
        let store = makeStore(preferences: preferences, coordinator: FlywheelCoordinator(runner: fake))

        let identity = try await store.bootFlywheelIdentityIfNeeded(agent: .claude, project: "/p")

        XCTAssertNil(identity)
        XCTAssertTrue(fake.argv.isEmpty)
    }

    func testBootFlywheelIdentityIfNeededReturnsTheBootedIdentityWhenTheFlagIsOn() async throws {
        let url = project()
        let preferences = PreferencesStore(persistence: nil)
        preferences.setProjectSettings(url.path, ProjectSettings(flywheelEnabled: true))
        let fake = FakeRunner(stdout: Self.blueFalconJSON)
        let store = makeStore(preferences: preferences, coordinator: FlywheelCoordinator(runner: fake))

        let identity = try await store.bootFlywheelIdentityIfNeeded(agent: .claude, project: url.path)

        XCTAssertEqual(identity?.agentName, "BlueFalcon")
    }

    func testBootFlywheelIdentityIfNeededThrowsOnABootError() async throws {
        let url = project()
        let preferences = PreferencesStore(persistence: nil)
        preferences.setProjectSettings(url.path, ProjectSettings(flywheelEnabled: true))
        let fake = FakeRunner(stdout: "", exitCode: 1)
        let store = makeStore(preferences: preferences, coordinator: FlywheelCoordinator(runner: fake))

        await XCTAssertThrowsErrorAsync(
            try await store.bootFlywheelIdentityIfNeeded(agent: .claude, project: url.path)
        )
    }
}

private extension Array where Element == String {
    /// Bounds-safe indexing for the argv-shape assertion above, so a mismatched argv fails the
    /// assertion rather than crashing the test run.
    subscript(safeFlywheelIndex index: Int) -> String? { indices.contains(index) ? self[index] : nil }
}
