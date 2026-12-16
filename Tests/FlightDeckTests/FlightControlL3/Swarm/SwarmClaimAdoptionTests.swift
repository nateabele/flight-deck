import XCTest
import IntakeKit
@testable import FlightDeck

/// A stopped swarm's agents keep their claims. A relaunch of the same intake adopts every agent
/// that br still shows holding its task, so stop → relaunch orphans no claim; it never takes a
/// task that is closed or that someone else holds now.
@MainActor
final class SwarmClaimAdoptionTests: XCTestCase {
    private func service(_ rig: SwarmRig) -> SwarmService {
        let service = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher,
                                   spawner: FakeSwarmSpawner(), host: rig.host,
                                   registry: RoutingCapabilityRegistry([]), clock: nil,
                                   now: { [unowned rig] in rig.now })
        service.dependencies = SwarmDependencies(makeRouter: { [router = rig.router] in router }, kinds: rig.kinds,
                                                 allocator: rig.allocator, capacity: rig.capacity)
        return service
    }

    /// A stopped swarm for intake `intake` whose BlueLake holds `t1`, saved before the service starts.
    private func stoppedSwarm(_ rig: SwarmRig, intake: UUID) -> SwarmAgentRecord {
        let blueLake = rig.agent("BlueLake", state: .done, task: "t1")
        let stopped = SwarmRecord(id: UUID(), project: SwarmFixtures.project, cap: 1, poolCaps: [:],
                                  filter: .intake(id: intake, tasks: ["t1"]), state: .stopped,
                                  agents: [blueLake], createdAt: SwarmFixtures.at)
        rig.store.save([stopped])
        return blueLake
    }

    private func relaunch(_ s: SwarmService, intake: UUID) throws -> SwarmRecord {
        try XCTUnwrap(s.launch(project: SwarmFixtures.project, cap: 1, poolCaps: [:],
                               filter: .intake(id: intake, tasks: ["t1"])))
    }

    func testARelaunchAdoptsClaimsTheStoppedSwarmLeft() async throws {
        let rig = SwarmRig()
        let a = UUID()
        let blueLake = stoppedSwarm(rig, intake: a)
        rig.backend.statuses["t1"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
        let s = service(rig)
        let launched = try relaunch(s, intake: a)
        await s.settle()
        let adopted = try XCTUnwrap(s.record(id: launched.id)?.agent(blueLake.session))
        XCTAssertEqual(adopted.state, .working)
        XCTAssertEqual(adopted.task, "t1")
        XCTAssertEqual(adopted.marker, "adopted")
        XCTAssertTrue(adopted.excludedFromReuse, "no lease was free")
        XCTAssertFalse(rig.backend.claims.map(\.task).contains("t1"))
        XCTAssertTrue(rig.store.log(swarm: launched.id).contains { $0.kind == .adopt && $0.task == "t1" })
        XCTAssertTrue(rig.backend.returned.isEmpty)
    }

    func testAnAdoptedAgentTakesAFreeLease() async throws {
        let rig = SwarmRig()
        let lease = try XCTUnwrap(rig.leases("codex-subs", 1).first)
        let a = UUID()
        let blueLake = stoppedSwarm(rig, intake: a)
        rig.backend.statuses["t1"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
        let s = service(rig)
        let launched = try relaunch(s, intake: a)
        await s.settle()
        let adopted = try XCTUnwrap(s.record(id: launched.id)?.agent(blueLake.session))
        XCTAssertEqual(adopted.lease?.lease, lease)
        XCTAssertFalse(adopted.excludedFromReuse)
    }

    func testAnAdoptedAgentWhoseTabIsGoneGivesTheClaimBack() async throws {
        let rig = SwarmRig()
        let a = UUID()
        let blueLake = stoppedSwarm(rig, intake: a)
        rig.host.existing.remove(blueLake.session)
        rig.backend.statuses["t1"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
        let s = service(rig)
        _ = try relaunch(s, intake: a)
        await s.settle()
        XCTAssertEqual(rig.backend.returned, ["t1"])
    }

    func testAClaimNowHeldBySomeoneElseIsNotAdopted() async throws {
        let rig = SwarmRig()
        let a = UUID()
        let blueLake = stoppedSwarm(rig, intake: a)
        rig.backend.statuses["t1"] = TaskStatusReading(status: "in_progress", assignee: "GreenFox")
        let s = service(rig)
        let launched = try relaunch(s, intake: a)
        await s.settle()
        XCTAssertNil(s.record(id: launched.id)?.agent(blueLake.session))
        XCTAssertTrue(rig.backend.returned.isEmpty)
        XCTAssertFalse(rig.store.log(swarm: launched.id).contains { $0.kind == .adopt })
    }

    func testAClosedTaskIsNotAdopted() async throws {
        let rig = SwarmRig()
        let a = UUID()
        let blueLake = stoppedSwarm(rig, intake: a)
        rig.backend.statuses["t1"] = TaskStatusReading(status: "closed", assignee: "BlueLake")
        let s = service(rig)
        let launched = try relaunch(s, intake: a)
        await s.settle()
        XCTAssertNil(s.record(id: launched.id)?.agent(blueLake.session))
        XCTAssertTrue(rig.backend.returned.isEmpty)
    }

    /// Routing re-set while the adoption reads br rebuilds every controller: the adopted claims
    /// land on the controller the service owns, not on the one the launch started with.
    func testAdoptionSurvivesADependenciesResetMidway() async throws {
        let rig = SwarmRig()
        let a = UUID()
        let blueLake = stoppedSwarm(rig, intake: a)
        rig.backend.statuses["t1"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
        let s = service(rig)
        var reset = false
        rig.backend.onStatus = { [weak s] _ in
            guard !reset, let s else { return }
            reset = true
            s.dependencies = s.dependencies
        }
        let launched = try relaunch(s, intake: a)
        await s.settle()
        XCTAssertTrue(reset)
        let adopted = try XCTUnwrap(s.record(id: launched.id)?.agent(blueLake.session))
        XCTAssertEqual(adopted.task, "t1")
        XCTAssertEqual(adopted.state, .working)
    }

    /// An unreadable status adopts: `taskSetChanged` corrects it once br answers.
    func testAnUnreadableStatusStillAdopts() async throws {
        let rig = SwarmRig()
        let a = UUID()
        let blueLake = stoppedSwarm(rig, intake: a)
        let s = service(rig)
        let launched = try relaunch(s, intake: a)
        await s.settle()
        XCTAssertEqual(s.record(id: launched.id)?.agent(blueLake.session)?.task, "t1")
        XCTAssertEqual(s.record(id: launched.id)?.agent(blueLake.session)?.state, .working)
    }

    /// The watcher reported the close before this swarm was launched, and reports nothing more.
    func testAnAdoptedAgentWhoseTaskHadEndedIsFreedAtOnce() async throws {
        let rig = SwarmRig()
        let a = UUID()
        let blueLake = stoppedSwarm(rig, intake: a)
        let s = service(rig)
        s.projectionsChanged([SwarmService.key(SwarmFixtures.project): FlywheelProjection.project(
            FlywheelSnapshot(agents: [], beads: [], reservations: nil, depEdges: nil, events: nil),
            now: rig.now, stallThreshold: 600, previous: nil)])
        await s.settle()
        var asked = 0
        rig.backend.onStatus = { _ in
            asked += 1        // the first is the adoption's, which br does not answer
            if asked == 2 { rig.backend.statuses["t1"] = TaskStatusReading(status: "closed", assignee: "BlueLake") }
        }
        let launched = try relaunch(s, intake: a)
        await s.settle()
        XCTAssertTrue(rig.store.log(swarm: launched.id).contains { $0.kind == .adopt && $0.task == "t1" })
        XCTAssertEqual(s.record(id: launched.id)?.agent(blueLake.session)?.lastTask, "t1")
    }

    func testAStopThenRelaunchLeavesNoClaimUntracked() async throws {
        let rig = SwarmRig(); rig.leases("codex-subs", 2)
        rig.backend.ready = ["t1", "t2"].map { SwarmFixtures.task($0, SwarmFixtures.block()) }
        let a = UUID()
        let filter = SwarmFilter.intake(id: a, tasks: ["t1", "t2"])
        let s = service(rig)
        let first = try XCTUnwrap(s.launch(project: SwarmFixtures.project, cap: 2, poolCaps: [:], filter: filter))
        await s.settle()
        XCTAssertEqual(Set(rig.backend.claims.map(\.task)), ["t1", "t2"])
        XCTAssertTrue(s.stop(swarm: first.id))
        rig.now += 1
        let second = try XCTUnwrap(s.launch(project: SwarmFixtures.project, cap: 2, poolCaps: [:], filter: filter))
        await s.settle()
        let live = try XCTUnwrap(s.liveRecord(project: SwarmFixtures.project, intake: a))
        XCTAssertEqual(live.id, second.id)
        let held = rig.backend.statuses.filter { $0.value.status == "in_progress" }
        XCTAssertEqual(Set(held.keys), ["t1", "t2"])
        for (task, reading) in held {
            XCTAssertTrue(live.agents.contains { $0.task == task && $0.agentName == reading.assignee && $0.state == .working },
                          "\(task) has a live agent")
        }
        XCTAssertEqual(rig.backend.claims.count, 2, "nothing was claimed twice")
        XCTAssertTrue(rig.backend.returned.isEmpty)
    }
}
