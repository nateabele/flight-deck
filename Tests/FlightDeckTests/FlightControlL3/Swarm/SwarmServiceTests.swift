import XCTest
import IntakeKit
@testable import FlightDeck

/// The service is the swarm's single owner: one live swarm per intake, restored swarms reconciled
/// once, clock ticks throttled, the Observe task set routed to the right controller, and the
/// record updates L3-U's hand-off driver needs.
@MainActor
final class SwarmServiceTests: XCTestCase {
    private func service(_ rig: SwarmRig, clock: WatchClock? = nil) -> SwarmService {
        let service = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher,
                                   spawner: FakeSwarmSpawner(), host: rig.host,
                                   registry: RoutingCapabilityRegistry([]), clock: clock,
                                   now: { [unowned rig] in rig.now })
        service.dependencies = SwarmDependencies(makeRouter: { [router = rig.router] in router }, kinds: rig.kinds,
                                                 allocator: rig.allocator, capacity: rig.capacity)
        return service
    }

    func testLaunchCreatesARunningSwarmAndFillsIt() async throws {
        let rig = SwarmRig(); rig.leases("codex-subs", 1)
        rig.backend.ready = [SwarmFixtures.task("fx-1", SwarmFixtures.block())]
        let s = service(rig)
        let record = try XCTUnwrap(s.launch(project: SwarmFixtures.project, cap: 2, poolCaps: [:], filter: .allReady))
        await s.settle()
        XCTAssertEqual(record.state, .running)
        XCTAssertEqual(rig.backend.claims.map(\.task), ["fx-1"])
        XCTAssertEqual(rig.store.load().first?.agents.count, 1, "every change is persisted")
    }

    /// At most one live swarm per (project, intake), and one with no intake per project.
    func testOneLiveSwarmPerIntakeAndOneWithNoIntake() async {
        let rig = SwarmRig(); rig.backend.ready = ["t1", "t2", "fx-1"].map { SwarmFixtures.task($0, SwarmFixtures.block()) }
        let s = service(rig)
        let p = SwarmFixtures.project
        let a = UUID(), b = UUID()
        XCTAssertNotNil(s.launch(project: p, cap: 1, poolCaps: [:], filter: .intake(id: a, tasks: ["t1"])))
        XCTAssertNil(s.launch(project: p, cap: 1, poolCaps: [:], filter: .intake(id: a, tasks: ["t1"])), "A runs already")
        XCTAssertNotNil(s.launch(project: p, cap: 1, poolCaps: [:], filter: .intake(id: b, tasks: ["t2"])))
        XCTAssertNotNil(s.launch(project: p, cap: 1, poolCaps: [:], filter: .allReady))
        XCTAssertNil(s.launch(project: p + "/", cap: 1, poolCaps: [:], filter: .allReady),
                     "the same project by another spelling is still the same project")
        XCTAssertEqual(s.records(forProject: p).count, 3)
        XCTAssertEqual(Set(s.liveRecords(forProject: p).map(\.intake)), [a, b, nil])
        await s.settle()   // the launch's tick reads `rig`; it must finish before the rig goes
    }

    /// Two running intake swarms in one project, each waiting for a lease (none is given).
    private func twoIntakeSwarms(_ rig: SwarmRig, _ s: SwarmService) throws -> (a: SwarmRecord, b: SwarmRecord) {
        rig.backend.ready = ["t1", "t2"].map { SwarmFixtures.task($0, SwarmFixtures.block()) }
        let a = try XCTUnwrap(s.launch(project: SwarmFixtures.project, cap: 1, poolCaps: [:], filter: .intake(id: UUID(), tasks: ["t1"])))
        rig.now += 1
        let b = try XCTUnwrap(s.launch(project: SwarmFixtures.project, cap: 1, poolCaps: [:], filter: .intake(id: UUID(), tasks: ["t2"])))
        return (a, b)
    }

    func testPauseBySwarmIdTouchesOnlyThatSwarm() async throws {
        let rig = SwarmRig(); let s = service(rig)
        let (a, b) = try twoIntakeSwarms(rig, s)
        await s.settle()
        XCTAssertTrue(s.pause(swarm: a.id))
        XCTAssertEqual(s.record(id: a.id)?.state, .paused)
        XCTAssertEqual(s.record(id: b.id)?.state, .running)
        XCTAssertTrue(s.resume(swarm: a.id))
        await s.settle()
        XCTAssertEqual(s.record(id: a.id)?.state, .running)
        XCTAssertFalse(s.pause(swarm: UUID()), "no such swarm")
    }

    func testTheProjectFormPausesEverySwarm() async throws {
        let rig = SwarmRig(); let s = service(rig)
        let (a, b) = try twoIntakeSwarms(rig, s)
        await s.settle()
        XCTAssertTrue(s.pause(project: SwarmFixtures.project))
        XCTAssertEqual(s.record(id: a.id)?.state, .paused)
        XCTAssertEqual(s.record(id: b.id)?.state, .paused)
        XCTAssertFalse(s.pause(project: "/tmp/none"))
        XCTAssertTrue(s.stop(project: SwarmFixtures.project))
        XCTAssertTrue(s.liveRecords(forProject: SwarmFixtures.project).isEmpty)
        XCTAssertFalse(s.stop(project: SwarmFixtures.project), "nothing live is left to stop")
    }

    func testSetMembersReplacesTheListAndKeepsTheIntake() async throws {
        let rig = SwarmRig(); let s = service(rig)
        rig.backend.ready = ["t1", "t2", "t3"].map { SwarmFixtures.task($0, SwarmFixtures.block()) }
        let intake = UUID()
        let record = try XCTUnwrap(s.launch(project: SwarmFixtures.project, cap: 1, poolCaps: [:],
                                            filter: .intake(id: intake, tasks: ["t1"])))
        await s.settle()
        XCTAssertTrue(s.setMembers(swarm: record.id, tasks: ["t2", "t3"], waitingOn: ["Sign-off"], autoCap: nil))
        await s.settle()
        let updated = try XCTUnwrap(s.record(id: record.id))
        XCTAssertEqual(updated.filter, .intake(id: intake, tasks: ["t2", "t3"]))
        XCTAssertEqual(updated.waitingOn, ["Sign-off"])
        XCTAssertFalse(s.setMembers(swarm: record.id, tasks: ["t2", "t3"], waitingOn: ["Sign-off"], autoCap: nil),
                       "nothing changed")
    }

    func testRecordHoldingTaskFindsTheRightSwarm() async {
        let rig = SwarmRig()
        let a = SwarmRecord(id: UUID(), project: SwarmFixtures.project, cap: 1, poolCaps: [:],
                            filter: .intake(id: UUID(), tasks: ["t1"]), state: .paused,
                            agents: [rig.agent("BlueLake", state: .working, task: "t1")], createdAt: SwarmFixtures.at)
        let b = SwarmRecord(id: UUID(), project: SwarmFixtures.project, cap: 1, poolCaps: [:],
                            filter: .intake(id: UUID(), tasks: ["t2"]), state: .paused,
                            agents: [rig.agent("GreenFox", state: .working, task: "t2")],
                            createdAt: SwarmFixtures.at.addingTimeInterval(1))
        rig.store.save([a, b])
        let s = service(rig)
        await s.settle()
        XCTAssertEqual(s.record(holdingTask: "t1", project: SwarmFixtures.project)?.id, a.id)
        XCTAssertEqual(s.record(holdingTask: "t2", project: SwarmFixtures.project + "/")?.id, b.id)
        XCTAssertNil(s.record(holdingTask: "t9", project: SwarmFixtures.project))
        XCTAssertNil(s.record(holdingTask: "t1", project: "/tmp/none"))
    }

    func testOnTickGetsEveryAgentOnceAcrossTwoSwarms() async {
        let rig = SwarmRig()
        let a = SwarmRecord(id: UUID(), project: SwarmFixtures.project, cap: 1, poolCaps: [:],
                            filter: .intake(id: UUID(), tasks: ["t1"]), state: .paused,
                            agents: [rig.agent("BlueLake", state: .working, task: "t1")], createdAt: SwarmFixtures.at)
        let b = SwarmRecord(id: UUID(), project: SwarmFixtures.project, cap: 1, poolCaps: [:],
                            filter: .intake(id: UUID(), tasks: ["t2"]), state: .paused,
                            agents: [rig.agent("GreenFox", state: .working, task: "t2")],
                            createdAt: SwarmFixtures.at.addingTimeInterval(1))
        rig.store.save([a, b])
        let clock = WatchClock(appIsActive: { true })
        let s = service(rig, clock: clock)
        await s.settle()
        var ticked: [[String]] = []
        s.onTick = { ticked.append($0.map(\.agentName)) }
        rig.now += SwarmService.tickInterval
        clock.fire(); await s.settle()
        XCTAssertEqual(ticked.count, 1)
        XCTAssertEqual(ticked.first?.sorted(), ["BlueLake", "GreenFox"])
    }

    /// Turn Off stops every swarm in the project, with cause `.turnedOff`, and gives back each one's claims.
    func testTurnOffStopsEverySwarmInTheProject() async {
        let rig = SwarmRig()
        let a = SwarmRecord(id: UUID(), project: SwarmFixtures.project, cap: 1, poolCaps: [:],
                            filter: .intake(id: UUID(), tasks: ["t1"]), state: .paused,
                            agents: [rig.agent("BlueLake", state: .working, task: "t1")], createdAt: SwarmFixtures.at)
        let b = SwarmRecord(id: UUID(), project: SwarmFixtures.project, cap: 1, poolCaps: [:],
                            filter: .intake(id: UUID(), tasks: ["t2"]), state: .paused,
                            agents: [rig.agent("GreenFox", state: .working, task: "t2")],
                            createdAt: SwarmFixtures.at.addingTimeInterval(1))
        rig.backend.statuses["t1"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
        rig.backend.statuses["t2"] = TaskStatusReading(status: "in_progress", assignee: "GreenFox")
        rig.store.save([a, b])
        let s = service(rig)
        await s.settle()
        let reopened = await s.turnOff(project: SwarmFixtures.project)
        XCTAssertEqual(reopened, ["t1", "t2"])
        XCTAssertEqual(s.records(forProject: SwarmFixtures.project).map(\.state), [.stopped, .stopped])
        XCTAssertEqual(s.records(forProject: SwarmFixtures.project).map(\.stopCause), [.turnedOff, .turnedOff])
    }

    /// F1: a drain with no agent working stops the swarm as "drained" by itself; Turn Off must
    /// still record its own cause on a paused swarm with only idle agents, or with none.
    func testTurnOffRecordsItsCauseOnSwarmsWithNoWorkingAgent() async {
        let rig = SwarmRig()
        let idle = SwarmRecord(id: UUID(), project: SwarmFixtures.project, cap: 1, poolCaps: [:],
                               filter: .intake(id: UUID(), tasks: ["t1"]), state: .paused,
                               agents: [rig.agent("BlueLake", state: .idle)], createdAt: SwarmFixtures.at)
        let empty = SwarmRecord(id: UUID(), project: SwarmFixtures.project, cap: 1, poolCaps: [:],
                                filter: .allReady, state: .paused, agents: [],
                                createdAt: SwarmFixtures.at.addingTimeInterval(1))
        rig.store.save([idle, empty])
        let s = service(rig)
        await s.settle()
        XCTAssertNotNil(s.controller(id: idle.id), "stopped through its controller")
        _ = await s.turnOff(project: SwarmFixtures.project)
        XCTAssertEqual(s.record(id: idle.id)?.state, .stopped)
        XCTAssertEqual(s.record(id: idle.id)?.stopCause, .turnedOff)
        XCTAssertEqual(s.record(id: empty.id)?.state, .stopped)
        XCTAssertEqual(s.record(id: empty.id)?.stopCause, .turnedOff)
    }

    /// F2: a retired agent keeps `task`. The newer swarm's agent gave t1 back; the older swarm's
    /// agent claimed it since and holds it now.
    func testRecordHoldingTaskPrefersAnAgentStillInItsSwarm() async {
        let rig = SwarmRig()
        let holder = SwarmRecord(id: UUID(), project: SwarmFixtures.project, cap: 1, poolCaps: [:],
                                 filter: .intake(id: UUID(), tasks: ["t1"]), state: .paused,
                                 agents: [rig.agent("GreenFox", state: .working, task: "t1")], createdAt: SwarmFixtures.at)
        let gaveBack = SwarmRecord(id: UUID(), project: SwarmFixtures.project, cap: 1, poolCaps: [:],
                                   filter: .intake(id: UUID(), tasks: ["t1"]), state: .paused,
                                   agents: [rig.agent("BlueLake", state: .done, task: "t1")],
                                   createdAt: SwarmFixtures.at.addingTimeInterval(1))
        rig.store.save([holder, gaveBack])
        let s = service(rig)
        await s.settle()
        XCTAssertEqual(s.record(holdingTask: "t1", project: SwarmFixtures.project)?.id, holder.id)
    }

    /// F3: a stopped swarm's agent keeps the task it last held. Someone else holds it now, so
    /// Turn Off must not reopen it.
    func testTurnOffNeverReopensATaskSomeoneElseHoldsNow() async {
        let rig = SwarmRig()
        let old = SwarmRecord(id: UUID(), project: SwarmFixtures.project, cap: 1, poolCaps: [:],
                              filter: .intake(id: UUID(), tasks: ["t1"]), state: .stopped,
                              agents: [rig.agent("BlueLake", state: .done, task: "t1")], createdAt: SwarmFixtures.at)
        let live = SwarmRecord(id: UUID(), project: SwarmFixtures.project, cap: 1, poolCaps: [:],
                               filter: .intake(id: UUID(), tasks: ["t2"]), state: .paused,
                               agents: [rig.agent("GreenFox", state: .working, task: "t2")],
                               createdAt: SwarmFixtures.at.addingTimeInterval(1))
        rig.backend.statuses["t1"] = TaskStatusReading(status: "in_progress", assignee: "SomeoneElse")
        rig.backend.statuses["t2"] = TaskStatusReading(status: "in_progress", assignee: "GreenFox")
        rig.store.save([old, live])
        let s = service(rig)
        await s.settle()
        let reopened = await s.turnOff(project: SwarmFixtures.project)
        XCTAssertEqual(reopened, ["t2"])
        XCTAssertEqual(rig.backend.returned, ["t2"])
    }

    /// Two live records with one key cannot normally happen; if a file has them, the older stops.
    func testARestoredDuplicateKeyStopsTheOlderSwarm() async {
        let rig = SwarmRig()
        let intake = UUID()
        let older = SwarmRecord(id: UUID(), project: SwarmFixtures.project, cap: 1, poolCaps: [:],
                                filter: .intake(id: intake, tasks: ["t1"]), state: .paused,
                                agents: [rig.agent("BlueLake", state: .idle)], createdAt: SwarmFixtures.at)
        let newer = SwarmRecord(id: UUID(), project: SwarmFixtures.project, cap: 1, poolCaps: [:],
                                filter: .intake(id: intake, tasks: ["t1"]), state: .paused, agents: [],
                                createdAt: SwarmFixtures.at.addingTimeInterval(1))
        rig.store.save([newer, older])
        let s = service(rig)
        await s.settle()
        XCTAssertEqual(s.record(id: older.id)?.state, .stopped)
        XCTAssertEqual(s.record(id: older.id)?.agents.first?.state, .done)
        XCTAssertEqual(s.record(id: newer.id)?.state, .paused)
        XCTAssertEqual(s.liveRecord(project: SwarmFixtures.project, intake: intake)?.id, newer.id)
        XCTAssertEqual(rig.store.log(swarm: older.id).last?.detail, "a newer swarm runs this intake")
        XCTAssertEqual(rig.store.load().first { $0.id == older.id }?.state, .stopped, "saved stopped")
    }

    func testARelaunchAfterStopReplacesTheStoppedSwarm() async throws {
        let rig = SwarmRig()
        let s = service(rig)
        let first = try XCTUnwrap(s.launch(project: SwarmFixtures.project, cap: 1, poolCaps: [:], filter: .allReady))
        await s.settle()
        XCTAssertEqual(s.newestRecord(project: SwarmFixtures.project)?.state, .stopped, "nothing ready: it stopped itself")
        let second = try XCTUnwrap(s.launch(project: SwarmFixtures.project, cap: 1, poolCaps: [:], filter: .allReady))
        XCTAssertNotEqual(first.id, second.id)
        await s.settle()
    }

    func testWithoutDependenciesNothingLaunches() {
        let rig = SwarmRig()
        let s = service(rig); s.dependencies = nil
        XCTAssertNil(s.launch(project: SwarmFixtures.project, cap: 1, poolCaps: [:], filter: .allReady))
    }

    /// A restored swarm is reconciled once and stays running; it starts no work until the
    /// reconciler's first pass calls `releaseRestored()`. A swarm paused by hand before the
    /// restart stays paused after it.
    func testRestoredSwarmsStayRunningAndStartNothingUntilReleased() async throws {
        let rig = SwarmRig()
        var a = rig.agent("BlueLake", state: .starting); a.pendingClaim = "fx-1"
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
        rig.leases("codex-subs", 2)
        rig.backend.ready = [SwarmFixtures.task("fx-2", SwarmFixtures.block())]
        let restarted = rig.record(state: .running, agents: [a])
        let byHand = SwarmRecord(id: UUID(), project: SwarmFixtures.project, cap: 1, poolCaps: [:],
                                 filter: .intake(id: UUID(), tasks: ["t2"]), state: .paused, agents: [],
                                 createdAt: SwarmFixtures.at.addingTimeInterval(1))
        rig.store.save([restarted, byHand])
        let s = service(rig)
        XCTAssertTrue(s.awaitingFirstPass)
        await s.settle()
        let controller = try XCTUnwrap(s.controller(id: restarted.id))
        await rig.run(controller)
        XCTAssertEqual(s.record(id: restarted.id)?.state, .running)
        XCTAssertNil(s.record(id: restarted.id)?.banner)
        XCTAssertEqual(rig.backend.claims, [])
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
        let again = s.dependencies; s.dependencies = again   // a re-set must not reconcile again
        await s.settle()
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
        XCTAssertEqual(rig.backend.claims, [], "a rebuild starts nothing either")

        await s.releaseRestored()
        await s.settle()
        XCTAssertFalse(s.awaitingFirstPass)
        XCTAssertEqual(rig.backend.claims.map(\.task), ["fx-2"])
        XCTAssertEqual(s.record(id: byHand.id)?.state, .paused, "paused by hand before the restart")
        XCTAssertNil(s.record(id: byHand.id)?.banner)
    }

    /// Routing dependencies that arrive after the first pass: the restored swarm is reconciled,
    /// then starts work at once, since the pass it waited for is over.
    func testARestoredSwarmBuiltAfterTheFirstPassResumesAfterItsReconcile() async {
        let rig = SwarmRig()
        var a = rig.agent("BlueLake", state: .starting); a.pendingClaim = "fx-1"
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
        rig.store.save([rig.record(state: .running, agents: [a])])
        let s = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher,
                             spawner: FakeSwarmSpawner(), host: rig.host,
                             registry: RoutingCapabilityRegistry([]), clock: nil, now: { [unowned rig] in rig.now })
        await s.releaseRestored()
        XCTAssertEqual(s.newestRecord(project: SwarmFixtures.project)?.state, .running, "no controller yet")
        s.dependencies = SwarmDependencies(makeRouter: { [router = rig.router] in router }, kinds: rig.kinds,
                                           allocator: rig.allocator, capacity: rig.capacity)
        await s.settle()
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
        XCTAssertNotEqual(s.newestRecord(project: SwarmFixtures.project)?.state, .paused)
        XCTAssertNil(s.newestRecord(project: SwarmFixtures.project)?.banner)
    }

    func testProjectionsDriveCompletion() async throws {
        let rig = SwarmRig(); rig.leases("codex-subs", 1)
        rig.backend.ready = [SwarmFixtures.task("fx-1", SwarmFixtures.block())]
        let s = service(rig)
        _ = s.launch(project: SwarmFixtures.project, cap: 1, poolCaps: [:], filter: .allReady)
        await s.settle()
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "closed", assignee: "Agent1")
        let projection = FlywheelProjection.project(
            FlywheelSnapshot(agents: [], beads: [], reservations: nil, depEdges: nil, events: nil),
            now: rig.now, stallThreshold: 600, previous: nil)
        await s.applyProjections([FlywheelObserveService.key(SwarmFixtures.project): projection])
        XCTAssertEqual(s.newestRecord(project: SwarmFixtures.project)?.agents.first?.lastTask, "fx-1")
    }

    private func report(_ tasks: [String]) -> [String: FlywheelProjection] {
        let beads = tasks.map { FlywheelReadCommands.RawBead(id: $0, title: $0, status: "in_progress", assignee: nil) }
        return [SwarmService.key(SwarmFixtures.project): FlywheelProjection.project(
            FlywheelSnapshot(agents: [], beads: beads, reservations: nil, depEdges: nil, events: nil),
            now: SwarmFixtures.at, stallThreshold: 600, previous: nil)]
    }

    /// Each report is handled in a task of its own, which waits for br: the older one can end last.
    func testAnOlderReportThatEndsLastDoesNotReplaceTheNewerOne() async throws {
        let rig = SwarmRig()
        let swarms = ["t1", "t2"].map { task -> SwarmRecord in
            var agent = rig.agent("Agent-\(task)", state: .working, task: task)
            agent.turnSeen = true
            return rig.record(cap: 1, filter: .intake(id: UUID(), tasks: [task]), agents: [agent])
        }
        rig.store.save(swarms)
        let s = service(rig)
        await s.releaseRestored()
        await s.settle()

        func until(_ condition: () -> Bool) async {
            for _ in 0..<100_000 where !condition() { await Task.yield() }
            XCTAssertTrue(condition())
        }
        var held: CheckedContinuation<Void, Never>?, calls = 0
        rig.backend.onOpenNeeds = {
            calls += 1
            if calls == 1 { await withCheckedContinuation { held = $0 } }
        }
        s.projectionsChanged(report(["t1", "t2"]))
        await until { held != nil }
        s.projectionsChanged(report([]))                 // both closed, but br does not answer about them yet
        await until { calls == 2 && s.pendingWorkCount == 1 }
        held?.resume()
        await s.settle()
        for task in ["t1", "t2"] { rig.backend.statuses[task] = TaskStatusReading(status: "closed", assignee: "Agent-\(task)") }
        for swarm in swarms { await s.controller(id: swarm.id)?.tick() }
        await s.settle()
        XCTAssertEqual(swarms.map { s.record(id: $0.id)?.agents.first?.lastTask }, ["t1", "t2"])
    }

    func testClockTicksAreThrottled() async {
        let rig = SwarmRig()
        rig.backend.ready = [SwarmFixtures.task("fx-1", SwarmFixtures.block())]   // no lease: waits, keeps running
        let clock = WatchClock(appIsActive: { true })
        let s = service(rig, clock: clock)
        _ = s.launch(project: SwarmFixtures.project, cap: 1, poolCaps: [:], filter: .allReady)
        await s.settle()
        let afterLaunch = rig.backend.readyCalls
        clock.fire(); await s.settle()
        clock.fire(); await s.settle()
        XCTAssertEqual(rig.backend.readyCalls, afterLaunch + 1, "two beats inside five seconds tick once")
        rig.now += SwarmService.tickInterval
        clock.fire(); await s.settle()
        XCTAssertEqual(rig.backend.readyCalls, afterLaunch + 2)
    }

    func testHandoffMovesTheTaskToTheNewAgent() async throws {
        let rig = SwarmRig()
        let lease = SwarmFixtures.lease("codex-subs", "Old")
        let a = rig.agent("BlueLake", lease: lease, state: .working, task: "fx-1")
        rig.store.save([rig.record(state: .paused, agents: [a])])
        let s = service(rig)
        await s.settle()
        let new = SessionRef(id: UUID(), agentName: "GreenFox")
        XCTAssertTrue(s.recordHandoff(project: SwarmFixtures.project, from: a.session, to: new,
                                      block: SwarmFixtures.block(), lease: nil))
        let record = try XCTUnwrap(s.newestRecord(project: SwarmFixtures.project))
        XCTAssertEqual(record.agent(a.session)?.state, .handedOff)
        XCTAssertEqual(record.agent(a.session)?.handedOffTo, new.id)
        XCTAssertEqual(record.agent(new.id)?.task, "fx-1")
        XCTAssertEqual(record.agent(new.id)?.handedOffFrom, a.session)
        // Integration ruling 6: the hand-off driver releases the old lease, and only once it
        // knows the old agent was told to exit; releasing here too freed it twice.
        XCTAssertEqual(rig.allocator.released, [], "the hand-off driver owns the old lease")
    }

    func testAgentSnapshotsListWorkingAgents() async {
        let rig = SwarmRig()
        let a = rig.agent("BlueLake", state: .working, task: "fx-1")
        let b = rig.agent("GreenFox", state: .idle)
        rig.store.save([rig.record(state: .paused, agents: [a, b])])
        let s = service(rig)
        await s.settle()
        let snapshots = s.agentSnapshots(project: SwarmFixtures.project)
        XCTAssertEqual(snapshots.map(\.agentName), ["BlueLake"])
        XCTAssertEqual(snapshots.first?.task?.id, "fx-1")
    }

    func testHandoffDecisionsGoToTheSink() async {
        final class Sink: HandoffDecisionSink {
            var pendingHandoffs: Set<UUID> = []
            var confirmed: [UUID] = []
            func confirmHandoff(session: UUID) -> Bool { confirmed.append(session); return true }
            func declineHandoff(session: UUID) -> Bool { false }
        }
        let rig = SwarmRig(); let s = service(rig)
        XCTAssertFalse(s.confirmHandoff(session: UUID()), "no driver wired: nothing to confirm")
        let sink = Sink(); s.handoffDecisions = sink
        let id = UUID()
        XCTAssertTrue(s.confirmHandoff(session: id))
        XCTAssertEqual(sink.confirmed, [id])
    }

    /// `rebuildControllers` orphans the old controller, which may still have launches in flight;
    /// its late `onChange` must not overwrite the record the new controller owns.
    func testAnOrphanedControllersChangeDoesNotOverwriteTheRecord() async throws {
        let rig = SwarmRig()
        rig.store.save([rig.record(state: .paused)])
        let s = service(rig)
        await s.settle()
        let id = try XCTUnwrap(s.newestRecord(project: SwarmFixtures.project)).id
        let old = try XCTUnwrap(s.controller(id: id))
        s.dependencies = SwarmDependencies(makeRouter: { [router = rig.router] in router }, kinds: rig.kinds,
                                           allocator: rig.allocator, capacity: rig.capacity)
        let new = try XCTUnwrap(s.controller(id: id))
        XCTAssertFalse(old === new)
        var stale = old.record; stale.cap = 99
        old.onChange(stale)
        XCTAssertNotEqual(s.newestRecord(project: SwarmFixtures.project)?.cap, 99)
        var fresh = new.record; fresh.cap = 7
        new.onChange(fresh)
        XCTAssertEqual(s.newestRecord(project: SwarmFixtures.project)?.cap, 7)
    }

    /// The store owns the service; the service must not own the store back.
    func testTheServiceDoesNotRetainItsHost() {
        let rig = SwarmRig()
        let log = SwarmCallLog()
        var host: FakeSwarmHost? = FakeSwarmHost(log: log)
        weak var weakHost = host
        var s: SwarmService? = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher,
                                            spawner: nil, host: host!, registry: RoutingCapabilityRegistry([]),
                                            clock: nil)
        s?.dependencies = SwarmDependencies(makeRouter: { [router = rig.router] in router }, kinds: rig.kinds,
                                            allocator: rig.allocator, capacity: rig.capacity)
        host = nil
        XCTAssertNil(weakHost, "neither the service nor its controllers keep the host alive")
        s = nil
    }

    // MARK: final review

    /// A restored swarm resumes on the first pass even when one claim could not be read yet:
    /// the clock keeps retrying that claim, and the agent, still starting, is given no new work.
    func testARestoredSwarmRetriesAnUnreadableClaimOnTheClock() async {
        let rig = SwarmRig()
        var a = rig.agent("BlueLake", state: .starting); a.pendingClaim = "fx-1"
        rig.store.save([rig.record(state: .running, agents: [a])])
        let clock = WatchClock(appIsActive: { true })
        let s = service(rig, clock: clock)
        await s.settle()
        XCTAssertTrue(rig.backend.returned.isEmpty, "unreadable at restore: left for a retry")
        await s.releaseRestored(); await s.settle()
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
        rig.now += SwarmService.tickInterval
        clock.fire(); await s.settle()
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
        XCTAssertNotEqual(s.newestRecord(project: SwarmFixtures.project)?.state, .paused, "resumed after the reconcile")
        XCTAssertTrue(rig.backend.claims.isEmpty, "nothing is ready, and the starting agent took no new work")
    }

    /// Every throttled tick and projection change starts a task; only `settle()` (a test) used to
    /// drop them, so a long-running app held one per tick forever.
    func testFinishedWorkIsNotKept() async {
        let rig = SwarmRig()
        rig.backend.ready = [SwarmFixtures.task("fx-1", SwarmFixtures.block())]   // no lease: waits, keeps running
        let clock = WatchClock(appIsActive: { true })
        let s = service(rig, clock: clock)
        _ = s.launch(project: SwarmFixtures.project, cap: 1, poolCaps: [:], filter: .allReady)
        await s.settle()
        for _ in 0..<50 {
            rig.now += SwarmService.tickInterval
            clock.fire()
            for _ in 0..<5 { await Task.yield() }
        }
        XCTAssertLessThanOrEqual(s.pendingWorkCount, 1)
        await s.settle()
        XCTAssertEqual(s.pendingWorkCount, 0)
    }

    /// A hand-off to a session with no agent name would record an agent named "" that nothing
    /// can claim as or message.
    func testAHandoffToANamelessSessionIsRefused() async {
        let rig = SwarmRig()
        let a = rig.agent("BlueLake", state: .working, task: "fx-1")
        rig.store.save([rig.record(state: .paused, agents: [a])])
        let s = service(rig)
        await s.settle()
        XCTAssertFalse(s.recordHandoff(project: SwarmFixtures.project, from: a.session,
                                       to: SessionRef(id: UUID(), agentName: nil), block: SwarmFixtures.block(), lease: nil))
        XCTAssertEqual(s.newestRecord(project: SwarmFixtures.project)?.agent(a.session)?.state, .working)
        XCTAssertEqual(s.newestRecord(project: SwarmFixtures.project)?.agents.count, 1)
    }

    /// Integration ruling 7 (fix round 1): the hand-off driver runs on the swarm's clock ONCE
    /// per tick with every swarm's working agents together — paused swarms included, because
    /// pause stops claims, not hand-offs. The driver prunes whatever is absent from its argument,
    /// so a per-project call wiped every other project's hand-off state.
    func testOnTickPassesEveryProjectsWorkingAgentsInOneCallEvenWhilePaused() async {
        let rig = SwarmRig()
        let a = rig.agent("BlueLake", state: .working, task: "fx-1")
        let other = "/tmp/swarm-project-idle"
        var idle = rig.record(state: .running, agents: [rig.agent("GreenFox", state: .idle)])
        idle = SwarmRecord(id: idle.id, project: other, cap: 1, poolCaps: [:], filter: .allReady, state: .running,
                           agents: idle.agents, createdAt: idle.createdAt)
        rig.store.save([rig.record(state: .paused, agents: [a]), idle])
        let clock = WatchClock(appIsActive: { true })
        let s = service(rig, clock: clock)
        await s.settle()
        var ticked: [[String]] = []
        s.onTick = { ticked.append($0.map(\.agentName)) }
        rig.now += SwarmService.tickInterval
        clock.fire(); await s.settle()
        XCTAssertEqual(ticked, [["BlueLake"]], "one call; the idle agent has nothing to hand off")
        clock.fire(); await s.settle()
        XCTAssertEqual(ticked.count, 1, "throttled with the swarm's own tick")
    }
}
