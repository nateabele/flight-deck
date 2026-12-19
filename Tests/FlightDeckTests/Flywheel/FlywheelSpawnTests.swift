import XCTest
@testable import IntakeKit
@testable import FlightDeck

/// Flight Deck names the agents it starts: a tab in a Flight Control project gets a name before
/// its pty forks, carried on its `Session`, and starting it runs no other program. Covers both
/// `createSession` branches: claude's synchronous delegation to `newSession`, and codex's
/// `prepare`-then-rebuild.
///
/// A name is never reused. br records claims by name, so a recycled one would make a dead agent's
/// in-progress task look live. The reuse tests leave exactly one name free, so they do not depend
/// on what the random source says.
@MainActor
final class FlywheelSpawnTests: XCTestCase {
    // MARK: - Fixtures

    /// Records every command the store runs.
    private final class FakeRunner: FlywheelProcessRunner, @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [[String]] = []
        var argv: [[String]] { lock.withLock { recorded } }
        func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
            lock.withLock { recorded.append([exe] + args) }
            return (#"{"agent":{"name":"BlueFalcon"},"inbox":[]}"#, 0)
        }
    }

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

    /// Awake when a launch starts and asleep from its second look on: a display that slept while
    /// the launch was under way.
    private final class DozingDisplay: DisplayInspecting, @unchecked Sendable {
        private let lock = NSLock()
        private var looks = 0
        private var woken = false
        var isDrawable: Bool { lock.withLock { looks += 1; return woken || looks == 1 } }
        func wake() { lock.withLock { woken = true } }
    }

    private struct NoWake: DisplayWaking {
        func wakeAndWaitForDrawable(timeout: TimeInterval) -> Bool { false }
        func wakeAndWaitForDrawable(timeout: TimeInterval) async -> Bool { false }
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

    private final class FakePersistence: SessionPersisting {
        var stored: SessionSnapshot?
        func load() -> SessionSnapshot? { stored }
        func save(_ snapshot: SessionSnapshot) { stored = snapshot }
    }

    private var reporter = SpyReporter()
    private var retainedProviders: [StubProvider] = []
    private var roots: [URL] = []
    private let runner = FakeRunner()
    /// The one name the reuse tests leave free.
    private let free = "CopperDuck"

    override func tearDownWithError() throws {
        for root in roots { try? FileManager.default.removeItem(at: root) }
    }

    /// A project directory that really exists.
    private func project() -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        return root
    }

    private func flightControlOn(_ urls: URL...) -> PreferencesStore {
        let preferences = PreferencesStore(persistence: nil)
        for url in urls { preferences.setProjectSettings(url.path, ProjectSettings(flywheelEnabled: true)) }
        return preferences
    }

    private func makeStore(_ preferences: PreferencesStore, persistence: SessionPersisting? = nil,
                           reads: FlywheelProcessRunner? = nil) -> SessionStore {
        let provider = StubProvider()
        retainedProviders.append(provider)
        let store = SessionStore(
            provider: provider, persistence: persistence, preferences: preferences,
            flywheelSetup: FlywheelSetup(runner: runner), flywheelObserveReads: FlywheelReadCommands(runner: reads ?? runner)
        )
        store.launchFailureReporter = reporter
        store.transcriptsRootOverride = project()
        store.codexIndexURLOverride = roots.last!.appendingPathComponent("session_index.jsonl")
        return store
    }

    private func open(_ store: SessionStore, in url: URL, agent: AgentID = .claude) async throws -> Session {
        let id = try await store.createSession(agent: agent, in: url.path, selecting: false).get()
        return try XCTUnwrap(store.repos.flatMap(\.sessions).first { $0.id == id })
    }

    /// Every name Flight Deck can make but `free`, split: `some` for the test to file where it is
    /// testing, and the rest already filed as assignees in the project's task graph.
    private func takeEveryNameButFree(_ some: Int, in url: URL, _ store: SessionStore) async throws -> [String] {
        let names = AgentNames.pairs.filter { $0 != free }.shuffled()
        var graph = GraphSnapshot()
        for (n, name) in names.dropFirst(some).enumerated() {
            graph.beads["t\(n)"] = BeadSnapshot(id: "t\(n)", title: "T", status: "in_progress", assignee: name)
        }
        let read = graph
        let watcher = ReleasedTaskWatcher(project: url, ids: ["t0"], clock: nil, read: { read })
        await watcher.drain()
        XCTAssertNotNil(watcher.graph, "the fixture's graph must have been read")
        // A released intake owning the same ids, so a clock beat keeps this watcher.
        var intake = Intake(projectPath: url.path, intent: "x")
        intake.state = .released
        intake.release = ReleaseRecord(releasedAt: SwarmFixtures.at, appliedSteps: 1, idMap: ["n0": "t0"])
        try IntakeStore(root: store.resolvedIntakesRoot).save(intake)
        roots.append(store.resolvedIntakesRoot)
        store.intakeService.executionWatches[IntakeService.projectKey(url.path)] = ExecutionWatch(watcher: watcher, ids: ["t0"])
        XCTAssertNotNil(store.intakeService.projectGraph(url.path))
        return Array(names.prefix(some))
    }

    private func assertTwoWords(_ name: String?, line: UInt = #line) throws {
        let name = try XCTUnwrap(name, line: line)
        XCTAssertNotNil(name.range(of: "^[A-Z][a-z]+[A-Z][a-z]+$", options: .regularExpression), name, line: line)
    }

    // MARK: - Naming a new tab

    func testANewTabIsNamedWithoutRunningAnything() async throws {
        let url = project()
        let preferences = flightControlOn(url)
        let store = makeStore(preferences)

        let tab = try await open(store, in: url)

        XCTAssertEqual(runner.argv, [], "starting a tab runs no other program")
        let identity = try XCTUnwrap(tab.flywheelIdentity)
        XCTAssertNotEqual(identity.agentName, "BlueFalcon", "the name is Flight Deck's, not a command's answer")
        try assertTwoWords(identity.agentName)
        XCTAssertEqual(identity.project, url.standardizedFileURL.path)
        XCTAssertEqual(preferences.sessionEnvironment(for: nil, flywheel: identity, inherited: [:])["AGENT_NAME"],
                       identity.agentName)
    }

    func testATabWithFlightControlOffHasNoName() async throws {
        let url = project()
        let tab = try await open(makeStore(PreferencesStore(persistence: nil)), in: url)
        XCTAssertNil(tab.flywheelIdentity)
        XCTAssertEqual(runner.argv, [])
    }

    func testACodexTabIsNamedToo() async throws {
        let url = project()
        let preferences = flightControlOn(url)
        let store = makeStore(preferences)
        // Keyed by the account `createSession` resolves, which is preferences' seeded built-in
        // codex account rather than nil once a real `PreferencesStore` is in play. Under nil the
        // override is never found and `createSession` starts a real `codex app-server`.
        store.overrideAdapter(
            CodexAdapter(rpc: CodexRPC(transport: ThreadStartingTransport()), rolloutExists: { _ in true }),
            for: .codex, account: preferences.account(for: .codex, project: url.path)?.id
        )

        let tab = try await open(store, in: url, agent: .codex)

        XCTAssertEqual(runner.argv, [])
        try assertTwoWords(tab.flywheelIdentity?.agentName)
    }

    /// The swarm's real shape: launches started together in one project.
    func testTwoTabsStartedTogetherGetDifferentNames() async throws {
        let url = project()
        let store = makeStore(flightControlOn(url))

        async let first = store.createSession(agent: .claude, in: url.path, selecting: false)
        async let second = store.createSession(agent: .claude, in: url.path, selecting: false)
        _ = try await [first.get(), second.get()]

        let names = store.repos.flatMap(\.sessions).compactMap(\.flywheelIdentity?.agentName)
        XCTAssertEqual(names.count, 2)
        XCTAssertEqual(Set(names).count, 2, "\(names)")
    }

    // MARK: - A name is never reused

    func testAnAssigneesNameIsNeverReused() async throws {
        let url = project()
        let store = makeStore(flightControlOn(url))
        _ = try await takeEveryNameButFree(0, in: url, store)

        let tab = try await open(store, in: url)

        XCTAssertEqual(tab.flywheelIdentity?.agentName, free)
    }

    /// A name is taken from the moment it is given out, before any tab carries it: that is what
    /// keeps two launches under way at once apart.
    func testANameGivenOutIsNeverGivenOutAgain() async throws {
        let url = project()
        let store = makeStore(flightControlOn(url))
        _ = try await takeEveryNameButFree(0, in: url, store)

        XCTAssertEqual(store.flywheelIdentity(forNewTabIn: url.path)?.agentName, free)
        let second = try XCTUnwrap(store.flywheelIdentity(forNewTabIn: url.path)?.agentName)

        XCTAssertTrue(second.last?.isNumber == true, "every pair is taken now, so \(second) needs a number")
        XCTAssertTrue(store.repos.isEmpty, "no tab carries either name")
    }

    /// A stopped swarm's agents keep their claims, so its names are as taken as a running one's.
    func testANameASwarmRecordHoldsIsNeverReused() async throws {
        let url = project()
        let store = makeStore(flightControlOn(url))
        let names = try await takeEveryNameButFree(200, in: url, store)
        let rig = SwarmRig()
        rig.store.save([SwarmRecord(id: UUID(), project: url.path, cap: 2, poolCaps: [:], filter: .allReady,
                                    state: .stopped, agents: names.map {
                                        SwarmAgentRecord(session: UUID(), agentName: $0, block: SwarmFixtures.block(),
                                                         lease: nil, task: nil, state: .done, stateSince: SwarmFixtures.at)
                                    }, createdAt: SwarmFixtures.at)])
        store.useSwarmService(SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: nil,
                                           host: store, registry: store.routingCapabilities, clock: nil))
        XCTAssertEqual(store.swarmServiceIfBuilt?.allRecords.first?.agents.count, 200)

        let tab = try await open(store, in: url)

        XCTAssertEqual(tab.flywheelIdentity?.agentName, free)
    }

    /// A project with no released intake has no graph, but Observe, where it is watching, reads
    /// who holds the in-progress tasks.
    func testAnObservedTasksAssigneeIsNeverReused() async throws {
        let url = project()
        let reads = MultiRunner()
        let store = makeStore(flightControlOn(url), reads: reads)
        let names = try await takeEveryNameButFree(200, in: url, store)
        let issues = names.enumerated().map {
            #"{"id":"o\#($0.offset)","title":"T","status":"in_progress","assignee":"\#($0.element)"}"#
        }
        reads.responses["br list --status"] = (#"{"issues":[\#(issues.joined(separator: ","))]}"#, 0)
        store.observeService.enable(project: url.path, watchPaths: [])
        for _ in 0..<2_000 where store.observeService.projection(forProject: url.path) == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(store.observeService.projection(forProject: url.path)?.beadsByID.count, 200)

        let tab = try await open(store, in: url)

        XCTAssertEqual(tab.flywheelIdentity?.agentName, free)
    }

    /// Open tabs, tabs closed this run and a closed project's tabs, all of them opened last run.
    /// Closing a project files one history entry that the recently-closed list leaves out.
    func testARestoredTabsNameIsNeverReusedWhetherOpenOrClosed() async throws {
        let closing = project(), url = project()
        let persistence = FakePersistence()
        let store = makeStore(flightControlOn(closing, url), persistence: persistence)
        let names = try await takeEveryNameButFree(30, in: url, store)
        persistence.stored = SessionSnapshot(sessions: names.enumerated().map { n, name in
            SessionSnapshot.Entry(id: UUID(), title: "t", workingDirectory: (n < 10 ? closing : url).path,
                                  flywheelAgentName: name)
        })
        XCTAssertTrue(store.restore())
        XCTAssertEqual(store.repos.flatMap(\.sessions).count, 30)
        for name in names[10..<20] {
            store.closeSession(try XCTUnwrap(store.session(project: url.standardizedFileURL.path, agentName: name)).id)
        }
        store.closeProject(try XCTUnwrap(store.repos.first { $0.url.standardizedFileURL == closing.standardizedFileURL }).id)
        XCTAssertEqual(store.repos.flatMap(\.sessions).count, 10)

        let tab = try await open(store, in: url)

        XCTAssertEqual(tab.flywheelIdentity?.agentName, free)
    }

    // MARK: - A saved name survives

    /// Saved names are whatever an earlier version chose, not only what Flight Deck would make.
    func testARestoredTabKeepsItsName() throws {
        let url = project()
        let saved = ["BlueFalcon", "copper-duck_2.x", "Zebra"]
        let persistence = FakePersistence()
        persistence.stored = SessionSnapshot(sessions: saved.map {
            SessionSnapshot.Entry(id: UUID(), title: "t", workingDirectory: url.path, flywheelAgentName: $0)
        })
        let store = makeStore(flightControlOn(url), persistence: persistence)

        XCTAssertTrue(store.restore())

        let tabs = store.repos.flatMap(\.sessions)
        XCTAssertEqual(tabs.map { $0.flywheelIdentity?.agentName }, saved)
        XCTAssertEqual(tabs.map { $0.flywheelIdentity?.environment["AGENT_NAME"] }, saved)
        // Anything that writes the snapshot writes the same names back.
        store.setCollapsed(true, forProjectAt: try XCTUnwrap(store.repos.first).id)
        XCTAssertEqual(persistence.stored?.sessions.map(\.flywheelAgentName), saved)
        XCTAssertEqual(runner.argv, [], "a restored tab registers its name nowhere")
    }

    // MARK: - The launch around it

    /// The phone's and the CLI's plain `+` in a Flight Control project. It used to return
    /// `newClaudeTab`'s placeholder, which FleetService reported as `launch_failed` while the
    /// real launch went on and opened a tab anyway.
    func testAPlainNewTabInAFlywheelProjectWaitsForItsLaunchAndNamesTheTab() async throws {
        let url = project()
        let store = makeStore(flightControlOn(url))
        _ = try await open(store, in: url)
        let projectID = try XCTUnwrap(store.repos.first?.id)

        let result = await store.newSession(inProject: projectID)

        guard case .success(let id) = result else { return XCTFail("expected a tab, got \(String(describing: result))") }
        XCTAssertTrue(store.sessionExists(id), "the id returned must be a real tab, not a placeholder")
        XCTAssertEqual(store.repos.first?.sessions.count, 2)
        XCTAssertNotNil(store.repos.first?.sessions.first { $0.id == id }?.flywheelIdentity)
    }

    /// The other half of the same fix: a real failure carries its reason back to the caller.
    func testAPlainNewTabThatFailsReturnsTheReason() async throws {
        let url = project()
        let store = makeStore(flightControlOn(url))
        _ = try await open(store, in: url)
        let projectID = try XCTUnwrap(store.repos.first?.id)
        store.display = DozingDisplay()
        store.displayWaker = NoWake()

        let result = await store.newSession(inProject: projectID)

        guard case .failure(let refusal) = result else { return XCTFail("expected a refusal, got \(String(describing: result))") }
        guard case .terminalUnavailable? = refusal.error else { return XCTFail("\(String(describing: refusal.error))") }
        XCTAssertEqual(store.repos.first?.sessions.count, 1, "a failed launch opens no tab")
    }

    /// A display that sleeps during the launch opens no tab. That used to come back as `.success`
    /// with the id of a draft that was never filed, so the caller had no reason to give.
    func testADisplayThatSleepsDuringTheLaunchIsAFailureNotASuccess() async {
        let url = project()
        let store = makeStore(flightControlOn(url))
        store.display = DozingDisplay()
        store.displayWaker = NoWake()

        guard case .failure(.terminalUnavailable) = await store.createSession(agent: .claude, in: url.path, selecting: false) else {
            return XCTFail("no tab was opened, so this must not be a success")
        }
        XCTAssertTrue(store.repos.allSatisfy { $0.sessions.isEmpty })
    }

    /// The 2026-11-08 refusal: the display slept during the launch, the wake worked, and the
    /// launch was refused anyway because it blocked the main actor while it waited.
    func testADisplayThatSleepsDuringTheLaunchIsWokenWithoutBlockingAndTheTabOpens() async throws {
        final class AsyncOnlyWaker: DisplayWaking, @unchecked Sendable {
            let display: DozingDisplay
            init(_ display: DozingDisplay) { self.display = display }
            func wakeAndWaitForDrawable(timeout: TimeInterval) -> Bool {
                XCTFail("a launch must use the async wake")
                return false
            }
            func wakeAndWaitForDrawable(timeout: TimeInterval) async -> Bool {
                display.wake()
                return true
            }
        }
        let url = project()
        let store = makeStore(flightControlOn(url))
        let display = DozingDisplay()
        store.display = display
        store.displayWaker = AsyncOnlyWaker(display)

        let tab = try await open(store, in: url)

        XCTAssertTrue(store.sessionExists(tab.id))
    }

    // MARK: - The worker mark

    /// The mark guided mode tells a worker by (`Session.isSwarmWorker`), through the real spawner
    /// and both creation branches. Only the spawner's tabs get it: a person's tab in the same
    /// Flight Control project has a name too, and must stay gated.
    func testOnlyATabTheSwarmOpensIsMarkedAsAWorker() async throws {
        let url = project()
        let preferences = flightControlOn(url)
        let store = makeStore(preferences)
        store.overrideAdapter(
            CodexAdapter(rpc: CodexRPC(transport: ThreadStartingTransport()), rolloutExists: { _ in true }),
            for: .codex, account: preferences.account(for: .codex, project: url.path)?.id
        )
        let spawner = StoreSwarmSpawner.live(store: store)

        for agent in [AgentID.claude, .codex] {
            let block = ExecutionBlock(kind: "tests", agent: agent, model: "m", knobs: [:], pool: "p",
                                       source: AssignmentSource(by: .rule, reason: "r", at: Date()))
            let ref = try await spawner.createAgent(task: TaskRef(id: "fx-a", project: url), block: block, lease: nil).get()
            XCTAssertEqual(store.session(for: ref.id)?.isSwarmWorker, true, "\(agent)")

            let byHand = try await open(store, in: url, agent: agent)
            XCTAssertNotNil(byHand.flywheelIdentity, "\(agent)")
            XCTAssertFalse(byHand.isSwarmWorker, "\(agent)")
        }
    }
}
