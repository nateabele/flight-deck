import XCTest
import IntakeKit
@testable import FlightDeck

/// The stall fixes as the app wires them: through `SwarmService`, not a controller on its own.
@MainActor
final class SwarmStallWiringTests: XCTestCase {
    private func service(_ rig: SwarmRig) -> SwarmService {
        let service = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: FakeSwarmSpawner(),
                                   host: rig.host, registry: RoutingCapabilityRegistry([]), clock: nil,
                                   now: { [unowned rig] in rig.now })
        service.dependencies = SwarmDependencies(makeRouter: { [router = rig.router] in router }, kinds: rig.kinds,
                                                 allocator: rig.allocator, capacity: rig.capacity)
        return service
    }

    private func launch(_ rig: SwarmRig, _ s: SwarmService, cap: Int) async throws -> SwarmController {
        let record = try XCTUnwrap(s.launch(project: SwarmFixtures.project, cap: cap, poolCaps: [:], filter: .allReady))
        await s.settle()
        return try XCTUnwrap(s.controller(id: record.id))
    }

    private func ready(_ rig: SwarmRig, _ ids: String...) { rig.backend.ready = ids.map { SwarmFixtures.task($0, SwarmFixtures.block()) } }

    /// The first pass never comes for a service built after it, so only a restored swarm waits for one.
    func testASwarmLaunchedInThisRunRetriesWithoutAFirstPass() async throws {
        let rig = SwarmRig(); rig.leases("codex-subs", 6)
        rig.launcher.createResults = Array(repeating: .failure(.launchFailed("x")), count: 3)
        ready(rig, "fx-1", "fx-2", "fx-3")
        let s = service(rig)
        let c = try await launch(rig, s, cap: 3)
        XCTAssertEqual(c.record.state, .paused)
        XCTAssertTrue(s.awaitingFirstPass)
        rig.now += SwarmTiming.launchRetryWaits[0]
        await rig.run(c)
        XCTAssertEqual(c.record.state, .running)
    }

    func testARestoredSwarmRetriesOnlyAfterTheFirstPass() async throws {
        let rig = SwarmRig(); rig.leases("codex-subs", 1)
        var record = rig.record(cap: 1, state: .paused)
        record.banner = "Paused: 3 launches in a row failed for k — no login"
        rig.store.save([record])
        ready(rig, "fx-1")
        let s = service(rig)
        let c = try XCTUnwrap(s.controller(id: record.id))
        await rig.run(c)
        XCTAssertEqual(c.record.state, .paused)
        await s.releaseRestored()
        await rig.run(c)
        XCTAssertEqual(c.record.state, .running)
    }

    func testABusyTabIsATurnStarted() async throws {
        let rig = SwarmRig(); rig.leases("codex-subs", 1)
        ready(rig, "fx-1")
        let s = service(rig)
        let c = try await launch(rig, s, cap: 1)
        let session = c.record.agents[0].session
        XCTAssertNil(c.record.agent(session)?.turnSeen)
        s.agentActivityChanged(session, busy: false)
        XCTAssertNil(c.record.agent(session)?.turnSeen)
        s.agentActivityChanged(session, busy: true)
        XCTAssertEqual(c.record.agent(session)?.turnSeen, true)
        XCTAssertEqual(rig.store.load().first?.agents.first?.turnSeen, true, "kept across a restart")
    }

    func testALostPromptsTaskGoesBack() async throws {
        let rig = SwarmRig(); rig.leases("codex-subs", 1)
        ready(rig, "fx-1")
        let s = service(rig)
        s.turnEvidence = { _, _ in .notStarted }
        let c = try await launch(rig, s, cap: 1)
        rig.now += SwarmTiming.lostPromptAfter
        await rig.run(c)
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
    }

    func testABlockedAgentsSlotIsFilledAndAnAnswerKeepsItsTask() async throws {
        let rig = SwarmRig(); rig.leases("codex-subs", 2)
        ready(rig, "fx-1", "fx-2")
        let s = service(rig)
        let c = try await launch(rig, s, cap: 1)
        let session = c.record.agents[0].session
        s.agentActivityChanged(session, busy: true)
        s.recordSignals([.blocked("which one?")], session: session)
        s.agentActivityChanged(session, busy: false)
        await rig.run(c)
        XCTAssertEqual(rig.backend.claims.map(\.task), ["fx-1", "fx-2"])
        s.agentActivityChanged(session, busy: true)
        await rig.run(c)
        XCTAssertEqual(c.record.agent(session)?.task, "fx-1")
        XCTAssertEqual(c.record.slotsUsed, 2)
    }
}
