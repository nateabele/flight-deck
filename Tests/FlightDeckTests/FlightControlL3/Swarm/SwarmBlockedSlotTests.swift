import XCTest
import IntakeKit
@testable import FlightDeck

/// An agent that said BLOCKED: waits on a person, for as long as that takes. It keeps its task and
/// its tab; its slot goes to the next ready task.
@MainActor
final class SwarmBlockedSlotTests: XCTestCase {
    private func blocked(_ rig: SwarmRig, _ agent: SwarmAgentRecord) { rig.blocked.insert(agent.session) }

    func testABlockedAgentsSlotTakesTheNextTask() async {
        let rig = SwarmRig()
        rig.leases("codex-subs", 1)
        let a = rig.agent("BlueLake", state: .working, task: "fx-1")
        rig.backend.ready = [SwarmFixtures.task("fx-2", SwarmFixtures.block())]
        let c = rig.controller(rig.record(cap: 1, agents: [a]))
        await rig.run(c)
        XCTAssertTrue(rig.backend.claims.isEmpty, "the one slot is in use")
        blocked(rig, a)
        await rig.run(c)
        XCTAssertEqual(rig.backend.claims.map(\.task), ["fx-2"])
        XCTAssertEqual(c.record.agent(a.session)?.task, "fx-1", "it keeps its task")
        XCTAssertEqual(c.record.agent(a.session)?.state, .working)
        XCTAssertTrue(rig.backend.returned.isEmpty)
    }

    func testAnAnsweredAgentTakesItsSlotBack() async {
        let rig = SwarmRig()
        rig.leases("codex-subs", 2)
        let a = rig.agent("BlueLake", state: .working, task: "fx-1")
        blocked(rig, a)
        rig.backend.ready = [SwarmFixtures.task("fx-2", SwarmFixtures.block())]
        let c = rig.controller(rig.record(cap: 1, agents: [a]))
        await rig.run(c)
        rig.blocked = []
        rig.backend.ready = [SwarmFixtures.task("fx-3", SwarmFixtures.block())]
        await rig.run(c)
        XCTAssertEqual(rig.backend.claims.map(\.task), ["fx-2"], "two are working on a cap of one: nothing new starts")
        XCTAssertEqual(c.freeSlots, 0)
    }

    func testABlockedAgentDoesNotFillItsPool() async {
        let rig = SwarmRig()
        rig.leases("codex-subs", 1)
        let a = rig.agent("BlueLake", state: .working, task: "fx-1")
        blocked(rig, a)
        rig.backend.ready = [SwarmFixtures.task("fx-2", SwarmFixtures.block())]
        let c = rig.controller(rig.record(cap: 2, poolCaps: ["codex-subs": 1], agents: [a]))
        await rig.run(c)
        XCTAssertEqual(rig.backend.claims.map(\.task), ["fx-2"])
    }

    /// Finishing would let the agent go while it waits for its answer.
    func testASwarmWhoseAgentsAllWaitOnAPersonIsNotFinished() async {
        let rig = SwarmRig()
        let a = rig.agent("BlueLake", state: .working, task: "fx-1")
        blocked(rig, a)
        let c = rig.controller(rig.record(cap: 1, agents: [a]))
        await rig.run(c)
        XCTAssertEqual(c.record.state, .running)
        XCTAssertEqual(c.record.agent(a.session)?.state, .working)
    }

    func testTheHeaderCountsOnlyAgentsThatFillASlot() async {
        let rig = SwarmRig()
        rig.leases("codex-subs", 1)
        let a = rig.agent("BlueLake", state: .working, task: "fx-1")
        blocked(rig, a)
        rig.backend.ready = [SwarmFixtures.task("fx-2", SwarmFixtures.block())]
        let c = rig.controller(rig.record(cap: 1, agents: [a]))
        await rig.run(c)
        XCTAssertEqual(SwarmAnnotations.header(c.record, contested: 0).text, "swarm 1/1 · 1 waiting on you")
    }

    /// One cause that blocks every agent must not open a tab for every ready task.
    func testBlockedAgentsFreeAtMostTheCap() async {
        let rig = SwarmRig()
        rig.leases("codex-subs", 9)
        rig.backend.ready = (1...9).map { SwarmFixtures.task("fx-\($0)", SwarmFixtures.block()) }
        let c = rig.controller(rig.record(cap: 2))
        for _ in 1...6 {
            await rig.run(c)
            rig.blocked = Set(c.record.agents.map(\.session))
        }
        XCTAssertEqual(rig.launcher.created.count, 4)
        XCTAssertEqual(SwarmAnnotations.header(c.record, contested: 0).text, "swarm 2/2 · 4 waiting on you")
    }

    // MARK: what counts as blocked

    private func service(_ rig: SwarmRig, agents: [SwarmAgentRecord]) -> SwarmService {
        rig.store.save([rig.record(cap: 1, state: .stopped, agents: agents)])
        return SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: FakeSwarmSpawner(),
                            host: rig.host, registry: RoutingCapabilityRegistry([]), clock: nil, now: { [unowned rig] in rig.now })
    }

    func testAPlainBlockedLineCountsUntilTheAgentMovesOn() async {
        let rig = SwarmRig()
        let a = rig.agent("BlueLake", state: .working, task: "fx-1")
        let s = service(rig, agents: [a])
        XCTAssertFalse(s.waitsOnPerson(a.session))
        s.recordSignals([.blocked("which retention period?")], session: a.session)
        XCTAssertTrue(s.waitsOnPerson(a.session))
        rig.host.busy.insert(a.session)
        XCTAssertFalse(s.waitsOnPerson(a.session), "mid-turn, so working")
        s.agentActivityChanged(a.session, busy: true)
        rig.host.busy.remove(a.session)
        XCTAssertFalse(s.waitsOnPerson(a.session))
    }

    /// After a relaunch nothing has been said yet; the transcript is read for it.
    func testABlockFromBeforeARelaunchIsFound() async throws {
        let rig = SwarmRig()
        let a = rig.agent("BlueLake", state: .working, task: "fx-1")
        let s = service(rig, agents: [a])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("blocked-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        try #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"BLOCKED: which one?"}]}}"#
            .write(to: url, atomically: true, encoding: .utf8)
        s.transcriptURL = { _ in url }
        _ = s.waitsOnPerson(a.session)
        await s.settle()
        XCTAssertTrue(s.waitsOnPerson(a.session))
    }
}
