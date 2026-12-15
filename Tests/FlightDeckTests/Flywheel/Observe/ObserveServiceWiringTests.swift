import Combine
import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// Task 12 fix round: real `SessionStore`-level Observe integration tests. The predecessor
/// this replaces drove `FlywheelObserveService` directly — which just re-tested Task 7's
/// `FlywheelObserveServiceTests` and could never go RED against the actual `SessionStore`
/// wiring (the mount points `RootView`/`ObserveDrawer` call: `enableFlywheel(for:)`,
/// `focusedObserveAgent()`, `selectObserveSession(forBeadID:)`, `jumpToObserveRootCause()`).
/// Mirrors `FlywheelEnableFlowTests`' harness (a real `SessionStore`, fake provider/reporter)
/// plus the shared `MultiRunner` fake (`ObserveTestSupport.swift`), injected through the
/// `flywheelObserveReads` seam this fix round added to `SessionStore`'s designated init —
/// so every assertion here asserts on argv without spawning real `br`.
@MainActor
final class ObserveServiceWiringTests: XCTestCase {
    private final class StubProvider: SurfaceProvider {
        func makeSurface(_ config: Ghostty.SurfaceConfiguration) -> Ghostty.SurfaceView? { nil }
        func tick() {}
        var defaultFontSize: Float { 12 }
    }

    private final class SpyReporter: AgentLaunchFailureReporting {
        var reported: [AgentLaunchError] = []
        func report(_ error: AgentLaunchError) { reported.append(error) }
    }

    /// `enableFlywheel(for:)`'s own setup step (`FlywheelSetup.enable`, guard/hook install)
    /// runs BEFORE `startObserving`, so it must succeed for any read this suite fakes to run:
    /// hence the real repository. The runner is for what else setup runs.
    private final class FakeRunner: FlywheelProcessRunner, @unchecked Sendable {
        var exitCode: Int32
        init(exitCode: Int32 = 0) { self.exitCode = exitCode }
        func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
            ("", exitCode)
        }
    }

    private var reporter = SpyReporter()
    private var retainedProviders: [StubProvider] = []
    private var roots: [URL] = []
    private var rig: HookRig!

    override func setUpWithError() throws { rig = try HookRig() }
    override func tearDownWithError() throws {
        rig.cleanUp()
        for root in roots { try? FileManager.default.removeItem(at: root) }
    }

    /// A real repository with `.beads/`, so `enableFlywheel`/the probe treat it as a flywheel
    /// project.
    private func flywheelRepo() -> URL {
        try? FileManager.default.createDirectory(
            at: rig.repo.appendingPathComponent(".beads"), withIntermediateDirectories: true
        )
        return rig.repo.standardizedFileURL
    }

    private func plainRepo() -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        return root
    }

    /// `reads` is always a `MultiRunner`-backed `FlywheelReadCommands` here — the seam this
    /// fix round added (`SessionStore`'s `flywheelObserveReads` init parameter) so a test can
    /// assert on argv without a real `br` on PATH.
    private func makeStore(reads: FlywheelReadCommands) -> SessionStore {
        let provider = StubProvider()
        retainedProviders.append(provider)
        let store = SessionStore(
            provider: provider, persistence: nil, preferences: PreferencesStore(persistence: nil),
            flywheelSetup: rig.setup(FakeRunner()), flywheelObserveReads: reads, swarmsRoot: plainRepo()
        )
        store.launchFailureReporter = reporter
        let scratch = plainRepo()
        store.transcriptsRootOverride = scratch
        store.codexIndexURLOverride = scratch.appendingPathComponent("session_index.jsonl")
        return store
    }

    // MARK: 1. Enable populates the focused projection

    /// `enableFlywheel(for:)` → `startObserving` → `observeService.enable` fires a
    /// fire-and-forget priming `repollNow()` (`FlywheelObserveService.swift:63-67`), so the
    /// projection lands a beat after `enableFlywheel` itself returns — poll for it the same
    /// way `NewClaudeTabFlywheelTests` polls for its async boot.
    func testEnablePopulatesFocusedProjection() async throws {
        let repo = flywheelRepo()
        let fake = MultiRunner()
        let store = makeStore(reads: FlywheelReadCommands(runner: fake, brPath: "br"))
        let project = FlywheelObserveService.key(repo.path)

        // Constructed the way `FlywheelIdentityPersistenceTests.swift:22` builds an
        // identity-bearing session, filed via the real, synchronous `newSession(in:...)`
        // seam (not the async flywheel-boot path `NewClaudeTabFlywheelTests` exercises —
        // that derives the identity from a boot; this test hands one in directly).
        let session = store.newSession(
            in: repo, flywheelIdentity: FlywheelIdentity(agentName: "BlueFalcon", project: project)
        )
        store.selectedSessionID = session.id

        await store.enableFlywheel(for: repo)
        for _ in 0..<100 where store.focusedObserveAgent() == nil { await Task.yield() }

        let agent = try XCTUnwrap(store.focusedObserveAgent())
        XCTAssertEqual(agent.name, "BlueFalcon")
        XCTAssertTrue(fake.argv.contains { $0.contains(repo.path + "/.beads/beads.db") }, "the read must be scoped to the enabled project")
    }

    // MARK: 2. selectObserveSession(forBeadID:) resolves to the right tab

    /// Two tabs in the SAME enabled project, under different agent identities — the DAG
    /// overlay's real shape: the focused tab is BlueFalcon's, and clicking a node owned by
    /// RedOtter must move the selection to RedOtter's tab, not leave it on BlueFalcon's or
    /// go nowhere. Proves `selectObserveSession(forBeadID:)`'s bead → assignee → session
    /// resolution end to end through `SessionStore`.
    func testSelectObserveSessionMovesSelectionToTheBeadsAssigneeTab() async throws {
        let repo = flywheelRepo()
        let fake = MultiRunner()
        fake.responses["br list --status"] = (
            #"{"issues":[{"id":"bd-1","title":"t","status":"in_progress","assignee":"RedOtter"}]}"#, 0
        )
        let store = makeStore(reads: FlywheelReadCommands(runner: fake, brPath: "br"))
        let project = FlywheelObserveService.key(repo.path)

        let focused = store.newSession(
            in: repo, flywheelIdentity: FlywheelIdentity(agentName: "BlueFalcon", project: project)
        )
        let target = store.newSession(
            in: repo, selecting: false,
            flywheelIdentity: FlywheelIdentity(agentName: "RedOtter", project: project)
        )
        store.selectedSessionID = focused.id

        await store.enableFlywheel(for: repo)
        for _ in 0..<100 where store.observeService.projection(forProject: project)?.agents.first(where: { $0.bead != nil }) == nil {
            await Task.yield()
        }

        store.selectObserveSession(forBeadID: "bd-1")

        XCTAssertEqual(store.selectedSessionID, target.id)
    }

    /// `jumpToObserveRootCause()`'s real algorithm (Fix 2) requires `DependencyGraphLayout`
    /// to find a `.blocked` node with a `.stalled` node reachable via `depEdges` — but
    /// `FlywheelReadCommands.depEdges(project:)` is a permanent Task 2 nil-stub (never
    /// touches the runner at all) and `FlywheelWatcher.repollNow()` hardcodes
    /// `depEdges: nil` into every snapshot it builds regardless of what a fake runner would
    /// answer for a `br dep`/edges call. That means **no `SessionStore`-level test can ever
    /// seed non-empty edges through the live `enable` → `observeService` →
    /// `FlywheelWatcher` → `FlywheelReadCommands` pipeline with the fakes this suite has** —
    /// there is no test seam that injects a `FlywheelProjection`/edges directly (`projections`
    /// is `@Published private(set)`, and `FlywheelObserveService` exposes no seed hook). A
    /// true root-cause-jump assertion is therefore NOT reachable at the `SessionStore`
    /// boundary today; see task-12-fix-1-report.md. What IS honestly testable through this
    /// pipeline is the consequence of that gap: even a `.blocked` bead never produces a jump,
    /// because there is never an edge to make it reachable from a `.stalled` node.
    func testJumpToRootCauseIsANoOpGivenTheLiveReadPipelinesPermanentlyEmptyEdges() async throws {
        let repo = flywheelRepo()
        let fake = MultiRunner()
        fake.responses["br list --status"] = (
            #"{"issues":[{"id":"bd-1","title":"t","status":"blocked","assignee":"BlueFalcon"}]}"#, 0
        )
        let store = makeStore(reads: FlywheelReadCommands(runner: fake, brPath: "br"))
        let project = FlywheelObserveService.key(repo.path)

        let session = store.newSession(
            in: repo, flywheelIdentity: FlywheelIdentity(agentName: "BlueFalcon", project: project)
        )
        store.selectedSessionID = session.id

        await store.enableFlywheel(for: repo)
        for _ in 0..<100 where store.focusedObserveAgent()?.bead == nil { await Task.yield() }

        let before = store.selectedSessionID
        store.jumpToObserveRootCause()

        XCTAssertEqual(store.selectedSessionID, before, "no edges ⇒ no reachable root cause ⇒ selection unchanged")
    }

    // MARK: 3. Zero-cost guarantee

    /// A project that never called `enableFlywheel` must never touch `observeService` at
    /// all — driven through `SessionStore` (an ordinary tab, never enabled), not the bare
    /// service, so this actually exercises the wiring rather than re-testing Task 7.
    func testDisabledProjectIssuesNoObserveReadsThroughSessionStore() async throws {
        let repo = plainRepo()
        let fake = MultiRunner()
        let store = makeStore(reads: FlywheelReadCommands(runner: fake, brPath: "br"))
        _ = store.newSession(in: repo)

        try? await Task.sleep(for: .milliseconds(150))

        XCTAssertTrue(fake.argv.isEmpty, "a project that was never enabled must issue zero br reads")
    }

    // MARK: 4. Agents from tabs, files from the lock table

    /// A store with Flight Control on, its clock, and what its br was asked.
    @MainActor private final class Live {
        let store: SessionStore
        let repo: URL
        let br: MultiRunner
        let backend = FakeSwarmBackend(log: SwarmCallLog())
        var swarm: SwarmService!
        var now = Date(timeIntervalSince1970: 1_790_000_000)
        init(store: SessionStore, repo: URL, br: MultiRunner) { self.store = store; self.repo = repo; self.br = br }
        var project: String { FlywheelObserveService.key(repo.path) }
        var projection: FlywheelProjection? { store.observeService.projection(forProject: repo.path) }
        func row(_ name: String) -> FlywheelProjection.Agent? { projection?.agents.first { $0.name == name } }
        func files(_ name: String) -> String? {
            ObserveLaneModel.lanes(for: row(name), unavailable: []).first { $0.lane == .files }?.detail
        }
        func beat() { now += 2; store.observeService.drain() }
        func tab(_ name: String) -> UUID {
            store.newSession(in: repo, flywheelIdentity: FlywheelIdentity(agentName: name, project: project)).id
        }
        @discardableResult
        func lock(_ op: String, _ paths: String..., as session: UUID, all: Bool? = nil) async -> String {
            await store.lockService.handle(.init(op: op, paths: paths.map { repo.path + "/" + $0 }, all: all), caller: .session(session)).status
        }
    }

    private var live: [Live] = []
    override func tearDown() async throws {
        for each in live where each.swarm != nil { await each.store.lockService.settle() }
        live = []
    }

    /// `agents` are tabs that each hold a task of a swarm (paused, so it starts nothing).
    private func start(_ names: [String]) async -> (Live, [UUID]) {
        let br = MultiRunner()
        br.responses["br list --status"] = (#"{"issues":[]}"#, 0)
        let each = Live(store: makeStore(reads: FlywheelReadCommands(runner: br, brPath: "br")), repo: flywheelRepo(), br: br)
        live.append(each)
        each.store.now = { [weak each] in each?.now ?? Date() }
        let ids = names.map { each.tab($0) }
        let saved = SwarmStore(root: plainRepo())
        saved.save([SwarmRecord(id: UUID(), project: each.repo.path, cap: 4, poolCaps: [:], filter: .allReady, state: .paused,
                                agents: zip(ids, names).map {
                                    SwarmAgentRecord(session: $0, agentName: $1, block: SwarmFixtures.block(), lease: nil,
                                                     task: "t-\($1)", state: .working, stateSince: each.now)
                                }, createdAt: each.now)])
        each.swarm = SwarmService(store: saved, backend: each.backend, launcher: FakeSwarmAgentLauncher(log: SwarmCallLog()), spawner: nil,
                                  host: each.store, registry: each.store.routingCapabilities, clock: nil, now: { [weak each] in each?.now ?? Date() })
        each.store.useSwarmService(each.swarm)
        await each.store.enableFlywheel(for: each.repo)
        XCTAssertEqual(reporter.reported.count, 0)
        each.store.lockService.prepare(project: each.repo.path)
        await each.store.lockService.settle()
        for _ in 0..<400 where each.projection == nil { try? await Task.sleep(for: .milliseconds(5)) }
        await each.swarm.settle()
        return (each, ids)
    }

    private typealias Op = WireLockRequest.Op

    func testEveryFlightControlTabHasARow() async throws {
        let (each, _) = await start(["CopperDuck"])
        let byHand = each.tab("BlueLake")       // a tab the user opened: no swarm, no task
        _ = each.store.newSession(in: each.repo)                             // no Flight Control name
        _ = each.store.newSession(in: plainRepo(), flywheelIdentity: FlywheelIdentity(agentName: "GreenElk", project: "/tmp/elsewhere"))
        each.store.selectedSessionID = byHand
        each.beat()
        XCTAssertEqual(each.projection?.agents.map(\.name), ["CopperDuck", "BlueLake"])
        XCTAssertEqual(each.store.focusedObserveAgent()?.name, "BlueLake", "its drawer shows")
        each.store.closeSession(byHand)
        each.store.selectedSessionID = each.store.session(project: each.project, agentName: "CopperDuck")?.id
        each.beat()
        XCTAssertEqual(each.projection?.agents.map(\.name), ["CopperDuck"])
    }

    func testTheFilesLaneShowsHeldAndWaiting() async throws {
        let (each, ids) = await start(["CopperDuck", "BlueLake"])
        each.store.selectedSessionID = ids[1]
        let taken = await each.lock(Op.edit, "a.swift", as: ids[0])
        let refused = await each.lock(Op.edit, "a.swift", as: ids[1])
        XCTAssertEqual([taken, refused], ["ok", "held"])
        each.beat()
        XCTAssertEqual(each.row("CopperDuck")?.holds, ["a.swift"])
        XCTAssertEqual(each.row("CopperDuck")?.waitsOn, [])
        XCTAssertEqual(each.row("BlueLake")?.holds, [])
        XCTAssertEqual(each.row("BlueLake")?.waitsOn.map(\.file), ["a.swift"])
        XCTAssertEqual(each.files("CopperDuck"), "held ✓ a.swift")
        XCTAssertTrue(each.files("BlueLake")?.hasPrefix("waiting ◔ a.swift · held by CopperDuck") == true, each.files("BlueLake") ?? "no row")
        XCTAssertEqual(each.swarm.contest(for: ids[1])?.file, "a.swift")

        await each.lock(Op.release, "a.swift", as: ids[0])
        each.beat()
        XCTAssertEqual(each.files("CopperDuck"), "no held or waited-on files")
        XCTAssertEqual(each.files("BlueLake"), "no held or waited-on files")
        XCTAssertNil(each.swarm.contest(for: ids[1]), "the file is free")
    }

    /// The row's Contested and the drawer's waiting are one thing: an agent that went on to another
    /// file waits no more, though the first is still locked.
    func testAnAgentThatMovesOnIsNotContested() async throws {
        let (each, ids) = await start(["CopperDuck", "BlueLake"])
        each.store.selectedSessionID = ids[1]
        await each.lock(Op.edit, "a.swift", as: ids[0])
        await each.lock(Op.edit, "a.swift", as: ids[1])
        each.beat()
        XCTAssertNotNil(each.swarm.contest(for: ids[1]))
        await each.lock(Op.edit, "b.swift", as: ids[1])
        each.beat()
        XCTAssertEqual(each.files("BlueLake"), "held ✓ b.swift")
        XCTAssertNil(each.swarm.contest(for: ids[1]))
    }

    func testALockChangeNeverReachesTheSwarm() async throws {
        let (each, ids) = await start(["CopperDuck", "BlueLake"])
        each.store.selectedSessionID = ids[0]
        var polls = 0
        let real = try XCTUnwrap(each.store.observeService.onProjectionsChanged)
        each.store.observeService.onProjectionsChanged = { polls += 1; real($0) }
        let br = each.br.argv.count
        let asked = [each.backend.readyCalls, each.backend.statusCalls, each.backend.statusListCalls, each.backend.openNeedsCalls]
        for file in ["a.swift", "b.swift", "c.swift"] {
            await each.lock(Op.edit, file, as: ids[0])
            each.beat()
            XCTAssertEqual(each.row("CopperDuck")?.holds.last, file)
        }
        await each.lock(Op.release, as: ids[0], all: true)
        each.beat()
        XCTAssertEqual(each.row("CopperDuck")?.holds, [])
        try await Task.sleep(for: .milliseconds(300))
        await each.swarm.settle()
        XCTAssertEqual(polls, 0)
        XCTAssertEqual(each.br.argv.count, br)
        XCTAssertEqual([each.backend.readyCalls, each.backend.statusCalls, each.backend.statusListCalls, each.backend.openNeedsCalls], asked)
    }

    /// A drawer on a tab of another project, or none: the locks are not read until it is back.
    func testLocksAreReadOnlyForTheDrawerOnScreen() async throws {
        let (each, ids) = await start(["CopperDuck", "BlueLake"])
        var reads = 0
        let real = each.store.observeService.localLanes
        each.store.observeService.localLanes = { reads += 1; return real($0) }
        each.store.selectedSessionID = each.store.newSession(in: plainRepo()).id
        await each.lock(Op.edit, "a.swift", as: ids[0])
        for _ in 0..<5 { each.beat() }
        XCTAssertEqual(reads, 0)
        each.store.selectedSessionID = ids[0]
        each.beat()
        XCTAssertEqual(each.row("CopperDuck")?.holds, ["a.swift"])
        each.store.selectProject(try XCTUnwrap(each.store.repos.first { $0.url.path == each.repo.path }).id)
        reads = 0
        for _ in 0..<5 { each.beat() }
        XCTAssertEqual(reads, 0, "a project's own view covers the drawer")
    }

    private final class Recording: Notifying {
        var notified: [UUID] = []
        var withdrawn: [UUID] = []
        func requestAuthorization() {}
        func notify(sessionID: UUID, title: String, subtitle: String, body: String) { notified.append(sessionID) }
        func withdraw(sessionID: UUID) { withdrawn.append(sessionID) }
    }

    /// With no drawer on that project: a stalled agent that blocks another is notified of, and the
    /// notification goes when the file is freed.
    func testAWaiterNotifiesWithNoDrawerOpen() async throws {
        let (each, ids) = await start(["CopperDuck", "BlueLake"])
        let recording = Recording()
        let notifier = FlywheelNotifier(notifier: recording, now: { [weak each] in each?.now ?? Date() })
        notifier.route = { [weak store = each.store] in store?.session(project: $0, agentName: $1)?.id }
        each.store.flywheelNotifier = notifier
        each.store.selectedSessionID = each.store.newSession(in: plainRepo()).id
        // Idle since long before now: a holder that will not clear it by itself.
        each.store.applyRegistryForTesting([ids[0]: SessionStatus(activity: .idle), ids[1]: SessionStatus(activity: .busy)])
        each.now += 1_200
        await each.lock(Op.edit, "a.swift", as: ids[0])
        each.beat()
        XCTAssertEqual(recording.notified, [], "nobody waits for it")
        await each.lock(Op.edit, "a.swift", as: ids[1])
        each.beat()
        XCTAssertEqual(recording.notified, [ids[0]])
        await each.lock(Op.release, "a.swift", as: ids[0])
        each.beat()
        XCTAssertEqual(recording.withdrawn, [ids[0]])
    }

    /// CopperDuck stopped long ago and holds a file it has not committed. BlueLake works.
    private func stalledHolder() async throws -> (Live, [UUID], Recording) {
        let (each, ids) = await start(["CopperDuck", "BlueLake"])
        let recording = Recording()
        let notifier = FlywheelNotifier(notifier: recording, now: { [weak each] in each?.now ?? Date() })
        notifier.route = { [weak store = each.store] in store?.session(project: $0, agentName: $1)?.id }
        each.store.flywheelNotifier = notifier
        each.store.selectedSessionID = ids[1]
        each.store.applyRegistryForTesting([ids[0]: SessionStatus(activity: .idle), ids[1]: SessionStatus(activity: .busy)])
        for file in ["a.swift", "b.swift"] { try "changed".write(to: each.repo.appendingPathComponent(file), atomically: true, encoding: .utf8) }
        each.now += 1_200
        await each.lock(Op.edit, "a.swift", as: ids[0])
        return (each, ids, recording)
    }

    /// Refused, told to work in another file, does, and tries the first again: one notification.
    func testAnAgentThatGoesAndComesBackNotifiesOnce() async throws {
        let (each, ids, recording) = try await stalledHolder()
        for _ in 0..<4 {
            let refused = await each.lock(Op.edit, "a.swift", as: ids[1])
            XCTAssertEqual(refused, "held")
            each.beat()
            let other = await each.lock(Op.edit, "b.swift", as: ids[1])
            XCTAssertEqual(other, "ok")
            each.beat()
        }
        XCTAssertEqual(recording.notified, [ids[0]])
        XCTAssertEqual(recording.withdrawn, [ids[0]])

        each.now += 600
        let still = await each.lock(Op.edit, "a.swift", as: ids[1])
        XCTAssertEqual(still, "held")
        each.beat()
        XCTAssertEqual(recording.notified, [ids[0], ids[0]], "ten minutes on it still needs a person")
    }

    /// One `lock wait` ends, and the agent takes a while to start the next.
    func testAPauseBetweenWaitsIsOneNotification() async throws {
        let (each, ids, recording) = try await stalledHolder()
        for _ in 0..<4 {
            for _ in 0..<3 {
                let waits = await each.lock(Op.wait, "a.swift", as: ids[1])
                XCTAssertEqual(waits, "held")
                each.beat()
            }
            each.now += 30
            each.beat()
        }
        XCTAssertEqual(recording.notified, [ids[0]])
        XCTAssertEqual(recording.withdrawn, [])
    }

    /// The drawer's waiting and the row's Contested say the same, whichever way the agent was refused.
    func testTheDrawerAndTheRowAgree() async throws {
        let (each, ids, _) = try await stalledHolder()
        func waits(_ expected: Bool, _ when: String, line: UInt = #line) {
            each.beat()
            XCTAssertEqual(each.row("BlueLake")?.waitsOn.map(\.file), expected ? ["a.swift"] : [], when, line: line)
            XCTAssertEqual(each.swarm.contest(for: ids[1])?.file, expected ? "a.swift" : nil, when, line: line)
        }
        func lock(_ op: String, _ path: String) async { _ = await each.lock(op, path, as: ids[1]) }
        func commit(_ paths: String...) async -> String {
            await each.store.lockService.handle(.init(op: Op.check, paths: paths, checkout: each.repo.path), caller: .session(ids[1])).status
        }
        waits(false, "before")
        await lock(Op.wait, "a.swift")
        waits(true, "in lock wait")
        each.now += 60
        waits(true, "between two waits")
        await lock(Op.edit, "b.swift")
        waits(false, "in another file")
        await lock(Op.edit, "a.swift")
        waits(true, "refused an edit")
        await lock(Op.edit, "b.swift")
        let refused = await commit("a.swift", "b.swift")
        XCTAssertEqual(refused, "held")
        waits(true, "refused a commit")
        each.now += 601
        waits(false, "gave up")
        await lock(Op.wait, "a.swift")
        waits(true, "in lock wait again")
        await each.lock(Op.release, "a.swift", as: ids[0])
        waits(false, "free")
    }

    /// The same refusal again is not published by the swarm, so what Observe finds must be.
    func testARowContestedAgainByTheSameLockIsDrawnAgain() async throws {
        let (each, ids, _) = try await stalledHolder()
        await each.lock(Op.edit, "a.swift", as: ids[1])
        each.beat()
        await each.lock(Op.edit, "b.swift", as: ids[1])
        each.beat()
        XCTAssertNil(each.swarm.contest(for: ids[1]))
        await each.lock(Op.edit, "a.swift", as: ids[1])
        var published = 0
        let sink = each.store.objectWillChange.sink { published += 1 }
        each.beat()
        XCTAssertNotNil(each.swarm.contest(for: ids[1]))
        XCTAssertEqual(published, 1)
        sink.cancel()
    }

    /// Refused, notified; worked elsewhere, withdrawn; refused again inside the ten minutes, silent; and
    /// then in `lock wait` for good, where no lock changes any more.
    func testAnAgentStuckAfterItCameBackIsNotifiedOfWhenTheTenMinutesEnd() async throws {
        let (each, ids, recording) = try await stalledHolder()
        each.store.selectedSessionID = each.store.newSession(in: plainRepo()).id
        let began = each.now
        await each.lock(Op.edit, "a.swift", as: ids[1])
        each.beat()
        XCTAssertEqual(recording.notified, [ids[0]])
        await each.lock(Op.edit, "b.swift", as: ids[1])
        each.beat()
        XCTAssertEqual(recording.withdrawn, [ids[0]])
        await each.lock(Op.edit, "a.swift", as: ids[1])
        each.beat()
        XCTAssertEqual(recording.notified.count, 1)

        let br = each.br.argv.count
        var at: [TimeInterval] = []
        for _ in 0..<120 {                                    // twenty minutes
            let waits = await each.lock(Op.wait, "a.swift", as: ids[1])
            XCTAssertEqual(waits, "held")
            each.now += 8
            let before = recording.notified.count
            each.beat()
            if recording.notified.count > before { at.append(each.now.timeIntervalSince(began)) }
        }
        XCTAssertEqual(at.count, 1, "once, for as long as it stands")
        XCTAssertGreaterThanOrEqual(at.first ?? 0, 600)
        XCTAssertLessThanOrEqual(at.first ?? 0, 675)
        XCTAssertEqual(recording.withdrawn.count, 1)
        XCTAssertEqual(each.br.argv.count, br)
    }

    /// Going and coming back for half an hour: one notification in any ten minutes.
    func testAnAgentThatKeepsComingBackIsNotifiedOfAtMostOnceInTenMinutes() async throws {
        let (each, ids, recording) = try await stalledHolder()
        var at: [Date] = []
        for step in 0..<60 {
            await each.lock(Op.edit, step % 2 == 0 ? "a.swift" : "b.swift", as: ids[1])
            each.now += 28
            let before = recording.notified.count
            each.beat()
            if recording.notified.count > before { at.append(each.now) }
        }
        XCTAssertEqual(at.count, 3)
        for (one, next) in zip(at, at.dropFirst()) { XCTAssertGreaterThanOrEqual(next.timeIntervalSince(one), 600) }
    }

    /// The same silence by another way: the holder stops only after the other has begun to wait.
    func testAHolderThatStopsWhileAnotherWaitsIsNotifiedOf() async throws {
        let (each, ids, recording) = try await stalledHolder()
        each.store.applyRegistryForTesting([ids[0]: SessionStatus(activity: .busy), ids[1]: SessionStatus(activity: .busy)])
        await each.lock(Op.edit, "a.swift", as: ids[1])
        each.beat()
        each.store.applyRegistryForTesting([ids[0]: SessionStatus(activity: .idle), ids[1]: SessionStatus(activity: .busy)])
        for _ in 0..<80 {
            await each.lock(Op.wait, "a.swift", as: ids[1])
            each.now += 8
            each.beat()
        }
        XCTAssertEqual(recording.notified, [ids[0]])
    }
}
