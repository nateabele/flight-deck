import XCTest
@testable import FlightDeck

/// `SessionStore.newClaudeTab(in:...)`, the helper every user-facing claude tab-creation entry
/// point (⌘N's context-menu counterpart, Add Project, the project header's "New Session" and a
/// folder drop) goes through. Same harness as `FlywheelSpawnTests`, one level up: the tab those
/// entry points open in a Flight Control project is named, and one in any other project is not.
@MainActor
final class NewClaudeTabFlywheelTests: XCTestCase {
    private final class FakeRunner: FlywheelProcessRunner, @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [[String]] = []
        var argv: [[String]] { lock.withLock { recorded } }
        func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
            lock.withLock { recorded.append([exe] + args) }
            return (#"{"agent":{"name":"BlueFalcon"},"inbox":[]}"#, 0)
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

    /// Same tempdir convention `FlywheelSpawnTests.project()` uses: a directory that really exists.
    private func project() -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        return root
    }

    private func makeStore(
        preferences: PreferencesStore, runner: FakeRunner
    ) -> SessionStore {
        let provider = StubProvider()
        retainedProviders.append(provider)
        let store = SessionStore(
            provider: provider, persistence: nil, preferences: preferences,
            flywheelSetup: FlywheelSetup(runner: runner), flywheelObserveReads: FlywheelReadCommands(runner: runner)
        )
        store.launchFailureReporter = reporter
        store.transcriptsRootOverride = project()
        store.codexIndexURLOverride = roots.last!.appendingPathComponent("session_index.jsonl")
        return store
    }

    func testATabInAFlightControlProjectIsNamedWithoutRunningAnything() async throws {
        let url = project()
        let preferences = PreferencesStore(persistence: nil)
        preferences.setProjectSettings(url.path, ProjectSettings(flywheelEnabled: true))
        let fake = FakeRunner()
        let store = makeStore(preferences: preferences, runner: fake)

        _ = store.newClaudeTab(in: url)

        // `newClaudeTab` cannot hand back the tab synchronously: it files it through
        // `createSession`, which is async. Poll for the `Task` it fired, the same idiom
        // `AgentRoutingTests`/`SessionStorePlanGateIntegrationTests` use for a store mutation
        // that lands a turn later.
        for _ in 0..<100 where store.repos.flatMap(\.sessions).isEmpty { await Task.yield() }

        let tab = try XCTUnwrap(store.repos.flatMap(\.sessions).first)
        XCTAssertNotNil(tab.flywheelIdentity?.agentName)
        XCTAssertEqual(tab.flywheelIdentity?.environment["AGENT_NAME"], tab.flywheelIdentity?.agentName)
        XCTAssertEqual(fake.argv, [], "starting a tab runs no other program")
    }

    func testNonFlywheelProjectStaysOnTheSyncPathWithNoName() {
        let url = project()
        let preferences = PreferencesStore(persistence: nil)   // no flywheelEnabled anywhere
        let fake = FakeRunner()
        let store = makeStore(preferences: preferences, runner: fake)

        let created = store.newClaudeTab(in: url)

        // Synchronous and already filed, unlike the Flight Control branch above.
        XCTAssertEqual(store.repos.flatMap(\.sessions).map(\.id), [created.id])
        XCTAssertNil(created.flywheelIdentity)
        XCTAssertEqual(fake.argv, [])
    }
}
