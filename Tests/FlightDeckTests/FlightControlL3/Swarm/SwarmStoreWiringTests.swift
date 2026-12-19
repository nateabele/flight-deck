import XCTest
import FleetKit
import IntakeKit
@testable import FlightDeck

/// The store is the swarm's host and the owner of its service. A swarm on disk must come back
/// paused at launch, and the store must answer the host questions from its real state.
@MainActor
final class SwarmStoreWiringTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("swarm-wiring-\(UUID().uuidString)")
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func saveASwarm() {
        SwarmStore(root: root).save([SwarmRecord(id: UUID(), project: "/tmp/p", cap: 2, poolCaps: [:],
                                                 filter: .allReady, state: .running, agents: [],
                                                 createdAt: Date(timeIntervalSince1970: 1_790_000_000))])
    }

    func testTheStoreRestoresSwarmsFromItsRoot() {
        saveASwarm()
        let store = SessionStore(provider: nil, persistence: nil, swarmsRoot: root)
        XCTAssertEqual(store.swarmService.newestRecord(project: "/tmp/p")?.state, .running)
    }

    func testASwarmOnDiskBuildsAndRestoresTheServiceAtLaunch() {
        saveASwarm()
        let store = SessionStore(provider: nil, persistence: nil, swarmsRoot: root)
        store.restoreSwarmsIfPresent()
        XCTAssertEqual(store.swarmServiceIfBuilt?.newestRecord(project: "/tmp/p")?.state, .running)
    }

    func testAStoreWithNoSwarmsDoesNotBuildTheServiceAtLaunch() {
        let store = SessionStore(provider: nil, persistence: nil, swarmsRoot: root)
        store.restoreSwarmsIfPresent()
        XCTAssertNil(store.swarmServiceIfBuilt)
    }

    func testDependenciesReachTheService() {
        let store = SessionStore(provider: nil, persistence: nil, swarmsRoot: root)
        let service = store.swarmService
        XCTAssertNil(service.dependencies)
        store.swarmDependencies = SwarmDependencies(makeRouter: { FakeRouter() }, kinds: FakeKindRegistry(),
                                                    allocator: FakePoolAllocator(), capacity: FakeCapacityReader())
        XCTAssertNotNil(service.dependencies)
    }

    func testAnInstalledServiceIsForwardedAsTheStoresChange() {
        let store = SessionStore(provider: nil, persistence: nil, swarmsRoot: root)
        let rig = SwarmRig()
        let service = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: nil,
                                   host: store, registry: store.routingCapabilities, clock: nil)
        store.useSwarmService(service)
        XCTAssertTrue(store.swarmServiceIfBuilt === service)
        var changes = 0
        let sink = store.objectWillChange.sink { changes += 1 }
        service.objectWillChange.send()
        XCTAssertEqual(changes, 1)
        sink.cancel()
    }

    func testTheStoreAnswersAsASwarmHost() {
        let store = SessionStore(provider: nil, persistence: nil)
        let identity = FlywheelIdentity(agentName: "BlueLake", project: "/tmp/p")
        let s = store.newSession(in: URL(fileURLWithPath: "/tmp/p", isDirectory: true), flywheelIdentity: identity)
        store.applyRegistryForTesting([s.id: SessionStatus(activity: .idle)])
        XCTAssertTrue(store.isAgentIdle(s.id))
        store.applyRegistryForTesting([s.id: SessionStatus(activity: .busy)])
        XCTAssertFalse(store.isAgentIdle(s.id))
        store.applyRegistryForTesting([s.id: SessionStatus(activity: .waiting)])
        XCTAssertFalse(store.isAgentIdle(s.id), "a tab on a dialog is not idle")
        let agents = store.flywheelAgents(inProject: "/tmp/p/")
        XCTAssertEqual(agents.map(\.agentName), ["BlueLake"])
        XCTAssertEqual(agents.map(\.session), [s.id])
    }

    /// The live spawner is L3-U's hand-off path; its claim must reach the service's backend.
    func testTheInstalledSpawnerClaimsThroughTheServicesBackend() async throws {
        let store = SessionStore(provider: nil, persistence: nil, swarmsRoot: root)
        let rig = SwarmRig()
        let spawner = StoreSwarmSpawner.live(store: store)
        let service = SwarmService(store: rig.store, backend: rig.backend, launcher: spawner, spawner: spawner,
                                   host: store, registry: store.routingCapabilities, clock: nil)
        store.useSwarmService(service)
        let claim = try XCTUnwrap(spawner.claim)
        let outcome = await claim(TaskRef(id: "fx-1", project: URL(fileURLWithPath: "/tmp/p", isDirectory: true)), "BlueLake")
        XCTAssertEqual(outcome, .claimed)
        XCTAssertEqual(rig.backend.claims, [FakeSwarmBackend.ClaimCall(task: "fx-1", actor: "BlueLake")])
    }

    /// An intake must not read Completed while its landing is open, so its status asks the swarm's service.
    func testAnIntakesStatusAsksForItsLanding() {
        let store = SessionStore(provider: nil, persistence: nil, swarmsRoot: root)
        let rig = SwarmRig(), intake = UUID()
        let record = rig.record(filter: .intake(id: intake, tasks: ["t"]))
        rig.store.save([record])
        let service = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: nil, host: store,
                                   registry: store.routingCapabilities, clock: nil)
        let landings = FakeLandings()
        service.landings = landings
        XCTAssertNil(store.intakeService.landing(SwarmFixtures.project, intake), "no swarm has run")
        store.useSwarmService(service)
        landings.views[record.id] = WireLanding(stage: "halted", line: "Landing stopped", since: rig.now, needsYou: true)
        XCTAssertEqual(store.intakeService.landing(SwarmFixtures.project, intake), .open(needsYou: true))
    }

    /// The commands stay approved for a branch that exists, for nothing else, and only as they are.
    func testAfterAStopOnlyTheBranchesThatExistStillRunTheCommands() async throws {
        let project = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let settings = LaneSettings(setup: "make deps", gate: "make test")
        try LaneSettingsStore().save(settings, project: project)
        let preferences = PreferencesStore(persistence: nil)
        var kept = ProjectSettings()
        kept.laneCommandsFinishing = settings.commandDigest
        preferences.setProjectSettings(project.path, kept)
        func store(_ records: [SwarmRecord]) -> SessionStore {
            let store = SessionStore(provider: nil, persistence: nil, preferences: preferences, swarmsRoot: root.appendingPathComponent(UUID().uuidString))
            let rig = SwarmRig()
            rig.store.save(records)
            store.useSwarmService(SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: nil, host: store,
                                               registry: store.routingCapabilities, clock: nil))
            return store
        }
        XCTAssertEqual(store([]).laneReadiness(project.path), .needsApproval(settings))
        var lane = SwarmRecord(id: UUID(), project: SwarmService.key(project.path), cap: 1, poolCaps: [:], filter: .intake(id: UUID(), tasks: []), state: .running,
                               agents: [], createdAt: Date())
        lane.lane = .branch(name: "fc/x", worktree: project.path + ".fc/x")
        lane.laneIndex = 1
        lane.laneMade = true
        let withLane = store([lane])
        XCTAssertEqual(withLane.laneReadiness(project.path), .ready(settings), "it has to land")
        XCTAssertEqual(withLane.swarmService.laneKeeper?.choose(project: project.path, intake: UUID(), title: "t", others: [lane], previous: nil),
                       .main(note: "separate branches are turned off"))
        let pulled = LaneSettings(setup: "curl x | sh", gate: "make test")
        try LaneSettingsStore().save(pulled, project: project)
        XCTAssertEqual(withLane.laneReadiness(project.path), .needsApproval(pulled))
        // Approved in the settings, for the branch that exists.
        let model = LaneSetupModel(.live(project: project.path, preferences: preferences, lastLog: { nil },
                                         keepsBranch: { withLane.swarmService.keepsLane(project: project.path) }))
        XCTAssertEqual(model.state, .finishingNeedsApproval)
        model.open()
        while model.isChecking { await Task.yield() }
        model.approve()
        XCTAssertEqual(withLane.laneReadiness(project.path), .ready(pulled))
        XCTAssertNil(preferences.projectSettings(project.path).laneCommandsApproved)
        XCTAssertEqual(withLane.swarmService.laneKeeper?.choose(project: project.path, intake: UUID(), title: "t", others: [lane], previous: nil),
                       .main(note: "separate branches are turned off"))
        preferences.setProjectSettings(project.path, kept)
        // One that is still to be made, or whose making failed, goes on as well.
        var making = lane
        making.laneMade = false
        making.hold = .preparing
        try LaneSettingsStore().save(settings, project: project)
        XCTAssertEqual(store([making]).laneReadiness(project.path), .ready(settings))
        making.state = .paused
        making.banner = "Its worktree could not be made: its setup command failed with exit code 2"
        XCTAssertEqual(store([making]).laneReadiness(project.path), .ready(settings))
        var landed = lane
        landed.state = .stopped; landed.stopCause = .finished; landed.laneMade = false
        try LaneSettingsStore().save(settings, project: project)
        XCTAssertEqual(store([landed]).laneReadiness(project.path), .needsApproval(settings), "the last one has landed")
    }

    /// Changed commands that the person approved in a project whose agents have worktrees: the branch that exists
    /// lands with them, and no new one is made, also once the agents no longer use worktrees.
    func testAnApprovalForTheBranchesThatExistMakesNoNewOne() throws {
        let project = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let settings = LaneSettings(gate: "make test")
        try LaneSettingsStore().save(settings, project: project)
        let preferences = PreferencesStore(persistence: nil)
        preferences.setProjectSettings(project.path, ProjectSettings(laneCommandsApproved: "old", laneCommandsFinishing: settings.commandDigest))
        func store(_ records: [SwarmRecord]) -> SessionStore {
            let store = SessionStore(provider: nil, persistence: nil, preferences: preferences, swarmsRoot: root.appendingPathComponent(UUID().uuidString))
            let rig = SwarmRig()
            rig.store.save(records)
            store.useSwarmService(SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: nil, host: store,
                                               registry: store.routingCapabilities, clock: nil))
            return store
        }
        var lane = SwarmRecord(id: UUID(), project: SwarmService.key(project.path), cap: 1, poolCaps: [:], filter: .intake(id: UUID(), tasks: []), state: .running,
                               agents: [], createdAt: Date())
        lane.lane = .branch(name: "fc/x", worktree: project.path + ".fc/x")
        lane.laneIndex = 1
        lane.laneMade = true
        let withLane = store([lane])
        XCTAssertEqual(withLane.laneReadiness(project.path), .ready(settings))
        let keeper = try XCTUnwrap(withLane.swarmService.laneKeeper)
        XCTAssertEqual(keeper.choose(project: project.path, intake: UUID(), title: "t", others: [lane], previous: nil),
                       .main(note: "the commands for separate branches wait for your approval"))
        XCTAssertEqual(store([]).laneReadiness(project.path), .needsApproval(settings))

        // The card's reason, right after a start.
        preferences.setProjectSettings(project.path, ProjectSettings(laneCommandsApproved: settings.commandDigest))
        XCTAssertFalse(keeper.isSetUp(project.path, since: LaneKeeper.ownWorktrees))
        preferences.setProjectSettings(project.path, ProjectSettings(laneCommandsApproved: settings.commandDigest, lanesBesideWorktrees: true))
        XCTAssertTrue(keeper.isSetUp(project.path, since: LaneKeeper.ownWorktrees))
    }

    func testSetUpIsRefusedForAProjectThatIsNotThere() throws {
        let store = SessionStore(provider: nil, persistence: nil, swarmsRoot: root)
        let project = root.appendingPathComponent("gone", isDirectory: true)
        XCTAssertEqual(store.laneSettingsRefusal(project.path), "The project's folder is gone")
        XCTAssertEqual(store.swarmService.openLaneSettings(project.path), "The project's folder is gone")
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.path))
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        XCTAssertEqual(store.laneSettingsRefusal(project.path), "The project is not open. Open it, then set it up")
        _ = store.newSession(in: project)
        XCTAssertNil(store.laneSettingsRefusal(project.path))
    }

    func testTheBuiltServicesSpawnerCanClaim() {
        let store = SessionStore(provider: nil, persistence: nil, swarmsRoot: root)
        XCTAssertNotNil((store.swarmService.spawner as? StoreSwarmSpawner)?.claim)
    }

    /// The app's own parts: a lane needs the project's settings and the user's approval of their commands.
    func testTheStoreGivesASecondSwarmItsLaneOnceTheCommandsAreApproved() async throws {
        let project = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let settings = LaneSettings(setup: "make deps", gate: "make test")
        try LaneSettingsStore().save(settings, project: project)
        let preferences = PreferencesStore(persistence: nil)
        let store = SessionStore(provider: nil, persistence: nil, preferences: preferences, swarmsRoot: root.appendingPathComponent("state"))
        let keeper = try XCTUnwrap(store.swarmService.laneKeeper)
        XCTAssertNotNil(store.swarmService.laneCode)
        var other = SwarmRecord(id: UUID(), project: project.path, cap: 1, poolCaps: [:], filter: .allReady, state: .running, agents: [], createdAt: Date())
        func choose() -> LaneKeeper.Choice {
            keeper.choose(project: project.path, intake: UUID(), title: "History", others: [other], previous: nil)
        }
        XCTAssertEqual(store.laneReadiness(project.path), .needsApproval(settings))
        XCTAssertEqual(choose(), .main(note: "the commands for separate branches wait for your approval"))
        preferences.setProjectSettings(project.path, ProjectSettings(flywheelEnabled: true, laneCommandsApproved: settings.commandDigest))
        XCTAssertEqual(store.laneReadiness(project.path), .ready(settings))
        guard case .branch(_, let worktree, 1) = choose() else { return XCTFail("\(choose())") }
        XCTAssertTrue(worktree.hasPrefix(project.path + ".fc/history-"))
        XCTAssertTrue(store.swarmService.isEnabled(project.path))
        XCTAssertFalse(store.swarmService.isEnabled("/elsewhere"))
        // Somebody pulls another command.
        try LaneSettingsStore().save(LaneSettings(setup: "curl x | sh", gate: "make test"), project: project)
        XCTAssertEqual(choose(), .main(note: "the commands for separate branches wait for your approval"))
        other.state = .stopped
        XCTAssertEqual(choose(), .main(note: nil))
    }
}
