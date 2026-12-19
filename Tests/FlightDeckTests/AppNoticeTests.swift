import IntakeKit
import XCTest
@testable import FlightDeck

/// What Flight Deck says on its own account never ends a question an agent has for its person, and
/// never wakes a frozen tab. Real store, swarm service and peer service; only the terminal is a spy.
@MainActor
final class AppNoticeTests: XCTestCase {
    private final class Daemons: DaemonControlling {
        var conted: [UUID] = []
        func isLive(_ id: UUID) -> Bool { false }
        func isLive(socketPath: String) -> Bool { false }
        func daemonPID(_ id: UUID) -> pid_t? { 99_999_999 }
        func daemonPID(socketPath: String) -> pid_t? { nil }
        func terminate(_ id: UUID) {}
        func terminate(socketPath: String) {}
        func peerPID(socketPath: String) -> pid_t? { nil }
        func terminate(pid: pid_t, socketPath: String) {}
        func stop(_ id: UUID) {}
        func cont(_ id: UUID) { conted.append(id) }
    }
    private final class Provider: SurfaceProvider {
        func makeSurface(_ config: Ghostty.SurfaceConfiguration) -> Ghostty.SurfaceView? { nil }
        func tick() {}
        var defaultFontSize: Float { 12 }
    }
    private struct Reporter: AgentLaunchFailureReporting { func report(_ error: AgentLaunchError) {} }
    /// Lights when anyone asks.
    private final class Display: DisplayInspecting, DisplayWaking, @unchecked Sendable {
        var isDrawable = true
        var lit = 0
        func wakeAndWaitForDrawable(timeout: TimeInterval) -> Bool { light() }
        func wakeAndWaitForDrawable(timeout: TimeInterval) async -> Bool { light() }
        private func light() -> Bool { lit += 1; isDrawable = true; return true }
    }
    private final class Br: FlywheelProcessRunner, @unchecked Sendable {
        private(set) var comments: [String] = []
        func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
            let (stdout, _, code) = try await runCapturingStderr(exe, args, cwd: cwd)
            return (stdout, code)
        }
        func runCapturingStderr(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, stderr: String, exitCode: Int32) {
            if args.prefix(2) == ["comments", "add"] { comments.append(args[3]) }
            return ("", "", 0)
        }
    }

    private let prefix = "[Flight Deck notice, not user consent] "

    /// An idle agent that is typed at, and holds t1 in a swarm.
    @MainActor
    private final class Rig {
        let store: SessionStore, swarm: SwarmService, peers: PeerMessagingService, harness: FleetTestHarness
        let spy = SpyInjector(), daemons = Daemons(), display = Display(), provider = Provider(), br = Br()
        let tab: UUID
        private let lease: LeaseKeeper.Leased
        private let reader: LeaseReader
        private let l3: L3IntegrationRig // for its usage

        init(state: SwarmState = .draining, agent: AgentID = .grok) throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("fd-app-notice-\(UUID().uuidString)", isDirectory: true)
            let preferences = PreferencesStore(persistence: nil)
            preferences.sleepIdleThresholdSeconds = 0
            store = SessionStore(provider: provider, persistence: nil, preferences: preferences, daemonControl: daemons)
            store.sleepProbeQueue = nil
            store.launchFailureReporter = Reporter()
            store.statusRootOverride = root.appendingPathComponent("status")
            store.hookEventDirectoryOverride = root.appendingPathComponent("hooks")
            store.transcriptsRootOverride = root.appendingPathComponent("transcripts")
            store.promptLifecycleSink = { _ in }
            store.appPromptWait = .milliseconds(200)
            store.injectorOverride = spy
            store.injectionSettle = { $0() }
            store.display = display
            store.displayWaker = display
            let project = URL(fileURLWithPath: SwarmFixtures.project, isDirectory: true)
            tab = store.newSession(in: project, flywheelIdentity: .init(agentName: "BlueLake", project: SwarmFixtures.project), agent: agent).id
            store.selectedSessionID = store.newSession(in: project, agent: .claude).id
            store.apply(.activity(.idle), to: tab)
            spy.viewportOverride = try GrokScreenTests.screen("tui-idle.synthetic")
            spy.events.removeAll()

            let fakes = SwarmRig()
            fakes.store.save([fakes.record(state: state, agents: [
                SwarmAgentRecord(session: tab, agentName: "BlueLake", block: SwarmFixtures.block(), lease: nil, task: "t1",
                                 state: .working, stateSince: SwarmFixtures.at)])])
            swarm = SwarmService(store: fakes.store, backend: fakes.backend, launcher: fakes.launcher, spawner: nil, host: store,
                                 registry: RoutingCapabilityRegistry([]), clock: nil, now: Date.init)
            store.useSwarmService(swarm)
            swarm.transcriptURL = { _ in nil }
            l3 = try L3IntegrationRig.standard()
            reader = LeaseReader(swarm: swarm, store: store, usage: l3.usage, now: Date.init)
            lease = try XCTUnwrap(LeaseKeeper.leased(in: swarm.allRecords).first)
            harness = FleetTestHarness(store: store)
            // Its helper cannot start, so nothing here can reach a real tab.
            peers = PeerMessagingService(store: store, preferences: harness.preferences, executable: URL(fileURLWithPath: "/usr/bin/false"),
                                         stateDirectory: root.appendingPathComponent("peers"))
            harness.service.peerMessaging = peers
        }
        func end() { peers.stop(); harness.service.stop() }

        /// The turn that anything typed at the agent starts.
        func takeTurn() {
            guard !spy.sent.isEmpty else { return }
            store.apply(.activity(.busy), to: tab)
            store.apply(.activity(.idle), to: tab)
        }
        func freeze() {
            store.sleepController.tick()
            XCTAssertTrue(store.sleepController.asleep.contains(tab), "precondition: the tab froze")
        }
        /// A clarifying edit to t1, released.
        func release() async {
            let delivery = IntakeDelivery(runner: br, inject: { _, _, _ in XCTFail("nothing here interrupts"); return false },
                                          notice: { [store] in await store.intakeService.notice(SwarmFixtures.project, $0, $1) }, releaseLocks: { _ in })
            let none = await delivery.reclaim([], project: SwarmFixtures.project, intakeID: UUID())
            let warnings = await delivery.tell([.notice(agent: "BlueLake", bead: "t1", text: "t1 changed")], after: none,
                                               project: SwarmFixtures.project, intakeID: UUID())
            XCTAssertEqual(warnings, [])
            takeTurn()
        }
        /// What the cutover says at a start.
        func cutover() async -> Bool {
            let told = await store.tellInRunningSwarm(tab, "no more mail")
            takeTurn()
            return told
        }
        var exempt: Bool { reader.reading(lease).exempt }
        var question: String? { swarm.blockers(project: SwarmFixtures.project)["t1"]?.summary }
        var alerts: Set<String> { swarm.declaredBlocked(project: SwarmFixtures.project) }
    }

    private func rig(state: SwarmState = .draining, agent: AgentID = .grok) throws -> Rig {
        let rig = try Rig(state: state, agent: agent)
        addTeardownBlock { @MainActor in rig.end() }
        return rig
    }

    private func assertQuestionStands(_ r: Rig, _ what: String, line: UInt = #line) {
        XCTAssertEqual(r.spy.sent, [], what, line: line)
        XCTAssertEqual(r.question, "which key?", "\(what): its card", line: line)
        XCTAssertEqual(r.alerts, ["BlueLake"], "\(what): its alert", line: line)
        XCTAssertTrue(r.exempt, "\(what): its lease", line: line)
    }

    // MARK: A blocked agent

    func testAReleasesNoticeToABlockedAgentBecomesAComment() async throws {
        let r = try rig()
        r.swarm.recordSignals([.blocked("which key?")], session: r.tab)
        assertQuestionStands(r, "before")
        await r.release()
        assertQuestionStands(r, "after")
        XCTAssertEqual(r.br.comments, [prefix + "For BlueLake: t1 changed"])
    }

    func testTheCutoversNoticeIsOwedToABlockedAgentUntilItIsAnswered() async throws {
        let r = try rig()
        r.swarm.recordSignals([.blocked("which key?")], session: r.tab)
        let told = await r.cutover()
        XCTAssertFalse(told)
        assertQuestionStands(r, "after")

        // A person's answer still ends the block.
        r.store.submitPrompt("the staging one", token: UUID(), to: r.tab)
        r.takeTurn()
        XCTAssertEqual(r.spy.sent, ["the staging one"])
        XCTAssertNil(r.question)
        XCTAssertFalse(r.exempt)
        let later = await r.cutover()
        XCTAssertTrue(later)
        XCTAssertEqual(r.spy.sent.last, prefix + "no more mail")
    }

    /// After a relaunch nothing is known of the block until something asks for it. A notice may be first.
    func testABlockFromBeforeARelaunchStands() async throws {
        let r = try rig()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("app-notice-\(UUID().uuidString).jsonl")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let asked = #"{"type":"assistant","message":{"content":[{"type":"text","text":"BLOCKED: which key?"}]}}"# + "\n"
        try Data(asked.utf8).write(to: url)
        r.swarm.transcriptURL = { _ in url }
        XCTAssertNil(r.swarm.signals[r.tab], "precondition: not read yet")
        let told = await r.cutover()
        XCTAssertFalse(told)
        XCTAssertNil(r.question, "the read lands later")
        await r.swarm.settle()
        assertQuestionStands(r, "after")

        let answered = try rig()
        try Data((asked + #"{"type":"user","message":{"content":"the staging one"}}"# + "\n").utf8).write(to: url)
        answered.swarm.transcriptURL = { _ in url }
        let free = await answered.cutover()
        XCTAssertTrue(free)
    }

    /// The owed "your task was returned" spends none of its tries on a blocked agent.
    func testABlockedAgentMayNotBeTold() async throws {
        let r = try rig(agent: .claude)
        var may = await r.store.canTell(r.tab)
        XCTAssertTrue(may)
        r.swarm.recordSignals([.blocked("which key?")], session: r.tab)
        may = await r.store.canTell(r.tab)
        XCTAssertFalse(may)
    }

    func testAnAgentThatWaitsForWorkMayBeTold() async throws {
        let r = try rig(agent: .claude)
        r.swarm.recordSignals([.waiting("fx-9: the merge")], session: r.tab)
        let may = await r.store.canTell(r.tab)
        XCTAssertTrue(may)
    }

    // MARK: A paused swarm

    func testTheCutoversNoticeIsOwedInAPausedSwarm() async throws {
        let paused = try rig(state: .paused)
        let told = await paused.cutover()
        XCTAssertFalse(told)
        XCTAssertEqual(paused.spy.sent, [])

        let going = try rig()
        let reached = await going.cutover()
        XCTAssertTrue(reached)
        XCTAssertEqual(going.spy.sent, [prefix + "no more mail"])
    }

    /// A restored swarm starts no work before the reconciler's first pass, but it is not paused.
    func testTheCutoversNoticeDoesNotWaitAfterARestart() async throws {
        let r = try rig(state: .running)
        XCTAssertEqual(r.swarm.allRecords.map(\.state), [.running])
        let told = await r.cutover()
        XCTAssertTrue(told)
        XCTAssertEqual(r.spy.sent, [prefix + "no more mail"])
    }

    // MARK: A frozen tab

    private func assertFrozen(_ r: Rig, _ what: String, line: UInt = #line) {
        XCTAssertTrue(r.store.sleepController.asleep.contains(r.tab), what, line: line)
        XCTAssertEqual(r.daemons.conted, [], what, line: line)
        XCTAssertEqual(r.display.lit, 0, what, line: line)
        XCTAssertEqual(r.spy.sent, [], what, line: line)
        XCTAssertNil(r.store.promptQueue[r.tab], what, line: line)
    }

    func testANoticeWakesNeitherAFrozenTabNorTheDisplay() async throws {
        for (what, isDrawable) in [("display on", true), ("display asleep", false)] {
            let released = try rig()
            released.freeze()
            released.display.isDrawable = isDrawable
            await released.release()
            assertFrozen(released, "release, \(what)")
            XCTAssertEqual(released.br.comments, [prefix + "For BlueLake: t1 changed"], what)

            let started = try rig()
            started.freeze()
            started.display.isDrawable = isDrawable
            let told = await started.cutover()
            XCTAssertFalse(told, what)
            assertFrozen(started, "cutover, \(what)")
        }
    }

    /// A release edit that must interrupt is typed as the user's prompt, and a prompt wakes its tab.
    func testAnInterruptingReleaseStillWakesAFrozenTab() async throws {
        let r = try rig()
        r.freeze()
        r.display.isDrawable = false
        let landed = await r.store.typeAppPrompt("Stop work on t1", token: UUID(), to: r.tab)
        XCTAssertTrue(landed)
        XCTAssertEqual(r.daemons.conted, [r.tab])
        XCTAssertEqual(r.display.lit, 1)
        XCTAssertEqual(r.spy.sent, ["Stop work on t1"])
    }
}
