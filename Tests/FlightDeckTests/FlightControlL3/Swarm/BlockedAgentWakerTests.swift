import XCTest
import IntakeKit
@testable import FlightDeck

/// A stopped agent is woken by what it waits for, through `SwarmService`'s own clock.
@MainActor
final class BlockedAgentWakerTests: XCTestCase {
    private final class Sent { var all: [String] = []; var refusal: String? }
    private struct Rig { let rig: SwarmRig; let service: SwarmService; let agent: SwarmAgentRecord; let clock: WatchClock; let sent: Sent }

    private func service(_ rig: SwarmRig, _ clock: WatchClock, _ sent: Sent) -> SwarmService {
        let s = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: FakeSwarmSpawner(), host: rig.host,
                             registry: RoutingCapabilityRegistry([]), clock: clock, now: { [unowned rig] in rig.now })
        s.dependencies = SwarmDependencies(makeRouter: { [router = rig.router] in router }, kinds: rig.kinds,
                                           allocator: rig.allocator, capacity: rig.capacity)
        s.sendText = { text, _ in if sent.refusal == nil { sent.all.append(text) }; return sent.refusal }
        return s
    }

    /// `fx-1` depends on `fx-0`, which was closed and is open again.
    private func rig(state: SwarmState = .running) async -> Rig {
        let rig = SwarmRig(), clock = WatchClock(appIsActive: { true }), sent = Sent()
        let agent = rig.agent("FairWalrus", state: .working, task: "fx-1")
        rig.backend.statuses = ["fx-1": .init(status: "in_progress", assignee: "FairWalrus"), "fx-0": .init(status: "in_progress", assignee: "ClearDolphin")]
        rig.backend.dependsOn = ["fx-1": ["fx-0"]]
        rig.store.save([rig.record(cap: 1, state: state, agents: [agent])])
        let s = service(rig, clock, sent)
        await s.releaseRestored(); await s.settle()
        return Rig(rig: rig, service: s, agent: agent, clock: clock, sent: sent)
    }

    private func pass(_ r: Rig, after: TimeInterval = BlockedAgentWaker.period) async {
        r.rig.now += after
        r.clock.fire()
        await r.service.settle()
    }

    private func close(_ r: Rig, _ task: String = "fx-0") { r.rig.backend.statuses[task] = .init(status: "closed", assignee: nil) }

    /// 2026-12-16: the agent was given its task in the 27 seconds its dependency was closed too early,
    /// said BLOCKED:, and sat for 8 h 46 min after the dependency closed again.
    func testABlockedAgentIsWokenWhenItsDependencyCloses() async {
        let r = await rig()
        r.service.recordSignals([.blocked("the branch does not have the merge yet")], session: r.agent.session)
        await pass(r); await pass(r)
        XCTAssertEqual(r.sent.all, [])
        close(r)
        await pass(r)
        XCTAssertEqual(r.sent.all, [WorkWait.text(.landed(["fx-0"]), task: "fx-1", isForWork: false)])
        await pass(r)
        XCTAssertEqual(r.sent.all.count, 1, "it is in the queue")
        r.service.agentActivityChanged(r.agent.session, busy: true)
        r.service.agentActivityChanged(r.agent.session, busy: false)
        r.service.recordSignals([.blocked("which key?")], session: r.agent.session)
        await pass(r, after: 86_400)
        XCTAssertEqual(r.sent.all.count, 1, "told once; now it needs a person")
        XCTAssertTrue(r.rig.store.log(swarm: r.service.allRecords[0].id).contains { $0.kind == .wakeAgent && $0.task == "fx-1" })
    }

    func testAWakeThatWasLostIsTypedAgain() async {
        let r = await rig()
        r.service.recordSignals([.waiting("fx-0: the merge")], session: r.agent.session)
        await pass(r)
        close(r)
        r.sent.refusal = "The agent's tab isn't running."
        await pass(r)
        r.sent.refusal = nil
        await pass(r)
        XCTAssertEqual(r.sent.all.count, 1, "refused, so at the next pass")
        await pass(r, after: BlockedAgentWaker.resendAfter)
        XCTAssertEqual(r.sent.all.count, 2, "no turn ever began")
    }

    func testWhatLandsWhileTheAppIsDownIsSeen() async {
        let r = await rig()
        r.service.recordSignals([.blocked("no merge yet")], session: r.agent.session)
        await pass(r)
        close(r)
        let clock = WatchClock(appIsActive: { true }), sent = Sent()
        let again = service(r.rig, clock, sent)
        XCTAssertEqual(again.allRecords.map(\.state), [.running])
        again.recordSignals([.blocked("no merge yet")], session: r.agent.session)
        r.rig.now += BlockedAgentWaker.period
        clock.fire(); await again.settle()
        XCTAssertEqual(sent.all.count, 1)
    }

    func testAWaitingAgentLooksAgainButABusyOrFrozenOneIsLeftAlone() async {
        let r = await rig()
        r.service.recordSignals([.waiting("the branch tip")], session: r.agent.session)
        r.rig.host.unreachable = [r.agent.session]
        await pass(r, after: WorkWait.recheckWaits[0])
        XCTAssertEqual(r.sent.all, [], "its tab is frozen and the display is asleep")
        r.rig.host.unreachable = []
        r.rig.host.busy = [r.agent.session]
        await pass(r)
        XCTAssertEqual(r.sent.all, [])
        r.rig.host.busy = []
        await pass(r)
        XCTAssertEqual(r.sent.all, [WorkWait.text(.lookAgain, task: "fx-1", isForWork: true)])
    }

    func testBrThatCannotBeReadForgetsNothing() async {
        let r = await rig()
        r.service.recordSignals([.blocked("no merge yet")], session: r.agent.session)
        await pass(r)
        r.rig.backend.dependencyFails = true
        close(r)
        await pass(r)
        r.rig.backend.dependencyFails = false
        await pass(r)
        XCTAssertEqual(r.sent.all.count, 1)
    }

    func testAStoppedSwarmsAgentIsNotWoken() async {
        let r = await rig(state: .stopped)
        r.service.recordSignals([.waiting("fx-0: x")], session: r.agent.session)
        close(r)
        await pass(r, after: 86_400)
        XCTAssertEqual(r.sent.all, [])
    }

    /// The person is not shown, asked or alerted about a wait that is not theirs.
    func testAWaitForWorkAsksNobody() async {
        let r = await rig()
        let project = r.service.allRecords[0].project
        r.rig.host.agentsByProject[project] = [(r.agent.session, "FairWalrus")]
        r.service.recordSignals([.waiting("fx-0: the merge")], session: r.agent.session)
        await pass(r)
        XCTAssertEqual(r.service.blockers(project: project), [:])
        XCTAssertEqual(r.service.declaredBlocked(project: project), [])
        XCTAssertFalse(r.service.waitsOnPerson(r.agent.session))
        let record = r.service.allRecords[0]
        XCTAssertEqual(record.slotsUsed, 0, "its slot is free")
        XCTAssertEqual(SwarmAnnotations.header(record, contested: 0).text, "swarm 0/1 · 1 waiting for other work")

        r.service.recordSignals([.blocked("which key?")], session: r.agent.session)
        await pass(r)
        XCTAssertEqual(Array(r.service.blockers(project: project).keys), ["fx-1"])
        XCTAssertEqual(SwarmAnnotations.header(r.service.allRecords[0], contested: 0).text, "swarm 0/1 · 1 waiting on you")
    }
}
