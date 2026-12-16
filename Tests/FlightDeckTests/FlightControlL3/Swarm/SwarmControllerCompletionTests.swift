import XCTest
import IntakeKit
@testable import FlightDeck

/// Spec §4 "Completion": the watcher's in-progress set drives it; `br show` decides what a
/// disappearance means. Two Review Focus items live here.
@MainActor
final class SwarmControllerCompletionTests: XCTestCase {
    private func working(_ rig: SwarmRig) async -> (SwarmController, UUID) {
        rig.leases("codex-subs", 1)
        rig.backend.ready = [SwarmFixtures.task("fx-1", SwarmFixtures.block())]
        let c = rig.controller(rig.record(cap: 1))
        await rig.run(c)
        return (c, c.record.agents[0].session)
    }

    func testAClosedTaskFreesTheSlotAndTheAgentIsReusedForTheNext() async {
        let rig = SwarmRig()
        let (c, a) = await working(rig)
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "closed", assignee: "Agent1")
        rig.backend.ready = [SwarmFixtures.task("fx-2", SwarmFixtures.block())]
        await c.taskSetChanged(inProgress: [])
        await c.settle()
        XCTAssertEqual(c.record.agent(a)?.lastTask, "fx-1")
        XCTAssertEqual(rig.launcher.resets, [a])
        XCTAssertEqual(c.record.agent(a)?.task, "fx-2")
        XCTAssertTrue(rig.store.log(swarm: c.record.id).contains { $0.kind == .close && $0.task == "fx-1" })
    }

    func testATaskStillInProgressIsLeftAlone() async {
        let rig = SwarmRig()
        let (c, a) = await working(rig)
        await c.taskSetChanged(inProgress: ["fx-1"])
        XCTAssertEqual(c.record.agent(a)?.state, .working)
    }

    func testATaskMissingFromTheWatcherButStillOursIsLeftAlone() async {
        let rig = SwarmRig()
        let (c, a) = await working(rig)   // the fake's claim set fx-1 in_progress by Agent1
        await c.taskSetChanged(inProgress: [])
        XCTAssertEqual(c.record.agent(a)?.state, .working, "a watcher snapshot older than the claim is not a completion")
    }

    // MARK: The watcher says a change once

    /// A prompt is typed some time before `deliver` returns, so a quick agent closes its task while it
    /// still counts as starting. Nothing else writes to br after that, so the watcher does not say it again.
    func testATaskClosedWhileItsAgentStillCountsAsStartingFreesTheSlot() async {
        let rig = SwarmRig()
        rig.leases("codex-subs", 1)
        rig.backend.ready = [SwarmFixtures.task("fx-1", SwarmFixtures.block()), SwarmFixtures.task("fx-2", SwarmFixtures.block())]
        let c = rig.controller(rig.record(cap: 1))
        var states: [SwarmAgentState?] = []
        rig.launcher.duringDeliver = { session in
            guard states.isEmpty else { return }
            rig.backend.statuses["fx-1"] = TaskStatusReading(status: "closed", assignee: "Agent1")
            states.append(c.record.agent(session)?.state)
            await c.taskSetChanged(inProgress: [])
        }
        await rig.run(c)
        XCTAssertEqual(states, [.starting], "the close came before the launch was over")
        await rig.run(c)
        XCTAssertEqual(rig.backend.claims.map(\.task), ["fx-1", "fx-2"])
        XCTAssertEqual(c.record.agents.map(\.task), ["fx-2"], "the same agent has the next task")
        XCTAssertEqual(rig.launcher.resets, c.record.agents.map(\.session))
        XCTAssertEqual(rig.store.log(swarm: c.record.id).filter { $0.kind == .close }.map(\.task), ["fx-1"])
    }

    /// The same for a change that br could not be asked about when the watcher said it.
    func testACloseThatCouldNotBeReadFreesTheSlotOnceBrAnswers() async {
        let rig = SwarmRig()
        let (c, a) = await working(rig)
        rig.backend.ready = [SwarmFixtures.task("fx-2", SwarmFixtures.block())]
        rig.backend.statuses["fx-1"] = nil
        await c.taskSetChanged(inProgress: [])
        XCTAssertEqual(c.record.agent(a)?.task, "fx-1", "nothing is known yet")
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "closed", assignee: "Agent1")
        await rig.run(c)
        XCTAssertEqual(c.record.agent(a)?.task, "fx-2")
    }

    /// Nor, once br has answered, about one that a snapshot older than the claim lacks.
    func testATickAsksNothingAboutATaskKnownToBeInProgress() async {
        for (seen, asks) in [(Set(["fx-1"]), 0), ([], 1)] {
            let rig = SwarmRig()
            let (c, a) = await working(rig)
            let before = rig.backend.statusCalls
            await c.taskSetChanged(inProgress: seen)
            for _ in 0..<3 { await rig.run(c) }
            XCTAssertEqual(rig.backend.statusCalls - before, asks, "\(seen)")
            XCTAssertEqual(c.record.agent(a)?.state, .working)
        }
    }

    /// Three agents at work on t1, t2 and t3, which br has as they do.
    private func three(_ rig: SwarmRig) -> SwarmController {
        let agents = (1...3).map { n -> SwarmAgentRecord in
            var agent = rig.agent("Agent\(n)", state: .working, task: "t\(n)")
            agent.turnSeen = true
            rig.backend.statuses["t\(n)"] = TaskStatusReading(status: "in_progress", assignee: agent.agentName)
            return agent
        }
        return rig.controller(rig.record(cap: 3, agents: agents))
    }

    func testEachTaskAReportLacksIsAskedAboutOnce() async {
        let rig = SwarmRig(), c = three(rig)
        var asked: [String] = []
        rig.backend.onStatus = { asked.append($0) }
        await c.taskSetChanged(inProgress: [])
        for _ in 0..<3 { await rig.run(c) }
        XCTAssertEqual(asked, ["t1", "t2", "t3"])
    }

    /// An answer from before a report says nothing about it, also when that report lists the same tasks.
    func testAnAnswerFromBeforeAReportWithTheSameTasksIsNotHeldAgainstIt() async {
        let rig = SwarmRig()
        let (c, a) = await working(rig)
        let ours = TaskStatusReading(status: "in_progress", assignee: "Agent1")
        var asked = 0
        rig.backend.onStatus = { _ in
            asked += 1
            guard asked == 1 else { return }
            rig.backend.statuses["fx-1"] = nil            // br does not answer about the next report
            await c.taskSetChanged(inProgress: [])
            rig.backend.statuses["fx-1"] = ours
        }
        await c.taskSetChanged(inProgress: [])
        XCTAssertEqual(asked, 2)
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "closed", assignee: "Agent1")
        await rig.run(c)
        XCTAssertEqual(c.record.agent(a)?.lastTask, "fx-1")
    }

    /// Each read of a br that hangs takes a minute, and the swarm does nothing else meanwhile.
    func testAPassEndsAtTheFirstReadWithNoAnswerAndTheNextStartsWithAnotherAgent() async {
        let rig = SwarmRig(), c = three(rig)
        rig.backend.statuses = [:]
        var asked: [String] = []
        rig.backend.onStatus = { asked.append($0) }
        await c.taskSetChanged(inProgress: [])
        XCTAssertEqual(asked, ["t1"])
        for _ in 0..<3 { await rig.run(c) }
        XCTAssertEqual(asked, ["t1", "t2", "t3", "t1"])
        // One that never answers keeps no other agent.
        rig.backend.statuses["t3"] = TaskStatusReading(status: "closed", assignee: "Agent3")
        for _ in 0..<2 { await rig.run(c) }
        XCTAssertEqual(c.record.agents.map(\.lastTask), [nil, nil, "t3"])
    }

    func testATaskBackToOpenIsLoggedAndTheAgentTreatedAsIdle() async {
        let rig = SwarmRig()
        let (c, a) = await working(rig)
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "open", assignee: nil)
        // A task on another config with no lease waits, which keeps the swarm from stopping
        // itself (Task 7e) once the agent goes idle.
        rig.backend.ready = [SwarmFixtures.task("fx-9", SwarmFixtures.block("other"))]
        await c.taskSetChanged(inProgress: [])
        XCTAssertEqual(c.record.agent(a)?.state, .idle)
        XCTAssertNil(c.record.agent(a)?.task)
        XCTAssertTrue(rig.store.log(swarm: c.record.id).contains { $0.kind == .reopen && $0.task == "fx-1" })
    }

    func testHumanClosedTaskDoesNotReuseABusyAgent() async {
        let rig = SwarmRig()
        let (c, a) = await working(rig)
        rig.host.busy.insert(a)                          // its turn is still running
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "closed", assignee: "Agent1")
        rig.leases("codex-subs", 1)
        rig.backend.ready = [SwarmFixtures.task("fx-2", SwarmFixtures.block())]
        await c.taskSetChanged(inProgress: [])
        await c.settle()
        XCTAssertTrue(rig.launcher.resets.isEmpty, "no /clear into a running turn")
        XCTAssertEqual(rig.launcher.created.map(\.task), ["fx-1", "fx-2"])
    }

    func testClosedTabReturnsItsClaimAndFreesItsSlot() async {
        let rig = SwarmRig()
        let (c, a) = await working(rig)
        let lease = c.record.agent(a)?.lease?.lease
        rig.host.existing.remove(a)                      // the user closed the tab
        rig.leases("codex-subs", 1)
        rig.backend.ready = [SwarmFixtures.task("fx-2", SwarmFixtures.block())]
        await rig.run(c)
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
        XCTAssertEqual(c.record.agent(a)?.state, .done)
        XCTAssertEqual(c.record.agent(a)?.marker, "tab closed")
        XCTAssertTrue(rig.allocator.released.contains(lease!))
        XCTAssertEqual(rig.backend.claims.map(\.task), ["fx-1", "fx-2"], "the freed slot is filled in the same tick")
    }

    func testAClosedTabWhoseTaskIsAlreadyClosedReturnsNothing() async {
        let rig = SwarmRig()
        let (c, a) = await working(rig)
        rig.host.existing.remove(a)
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "closed", assignee: "Agent1")
        await rig.run(c)
        XCTAssertTrue(rig.backend.returned.isEmpty)
    }

    func testAClosedTabWhoseTaskCannotBeReadIsNotReopenedAndIsRetriedNextTick() async {
        let rig = SwarmRig()
        let (c, a) = await working(rig)
        let lease = c.record.agent(a)?.lease?.lease
        rig.host.existing.remove(a)
        rig.backend.statuses["fx-1"] = nil               // br show failed
        await rig.run(c)
        XCTAssertTrue(rig.backend.returned.isEmpty, "a task whose state was never read is not reopened")
        XCTAssertEqual(c.record.agent(a)?.state, .working, "left as-is so the next tick re-reads it")
        XCTAssertEqual(c.record.agent(a)?.task, "fx-1")
        XCTAssertFalse(rig.allocator.released.contains(lease!))

        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "in_progress", assignee: "Agent1")
        await rig.run(c)
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
        XCTAssertEqual(c.record.agent(a)?.state, .done)
        XCTAssertTrue(rig.allocator.released.contains(lease!))
    }

    func testAClosedTabWhoseTaskAnotherAgentHoldsReturnsNothing() async {
        let rig = SwarmRig()
        let (c, a) = await working(rig)
        rig.host.existing.remove(a)
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "in_progress", assignee: "Someone Else")
        await rig.run(c)
        XCTAssertTrue(rig.backend.returned.isEmpty)
        XCTAssertEqual(c.record.agent(a)?.state, .done)
    }

    // MARK: Parking

    private func intakeSwarm(_ rig: SwarmRig, agents: [SwarmAgentRecord] = []) -> SwarmController {
        rig.backend.ready = []
        return rig.controller(rig.record(filter: .intake(id: UUID(), tasks: ["t1", "t2"]), agents: agents))
    }

    private func kinds(_ rig: SwarmRig, _ c: SwarmController) -> [SwarmLogEntry.Kind] {
        rig.store.log(swarm: c.record.id).map(\.kind)
    }

    func testASwarmWhoseWorkWaitsOnAGateParksInsteadOfStopping() async {
        let rig = SwarmRig()
        let c = intakeSwarm(rig)
        rig.backend.statuses["t1"] = TaskStatusReading(status: "open", assignee: nil)
        rig.backend.statuses["t2"] = TaskStatusReading(status: "closed", assignee: nil)
        await rig.run(c)
        XCTAssertEqual(c.record.state, .idle)
        XCTAssertNil(c.record.stopCause)
        XCTAssertTrue(kinds(rig, c).contains(.park))
        XCTAssertFalse(kinds(rig, c).contains(.stop))
    }

    /// Ready work with no routable block is not a gate: parked, the swarm would never read the
    /// block again, and the reconciler would wake it only for it to park again.
    func testASwarmWithReadyWorkItCannotRouteDoesNotPark() async {
        let rig = SwarmRig()
        let c = intakeSwarm(rig)
        rig.backend.ready = [SwarmFixtures.task("t1", nil)]
        rig.backend.statuses["t1"] = TaskStatusReading(status: "open", assignee: nil)
        await rig.run(c)
        XCTAssertEqual(c.record.state, .running)
        XCTAssertEqual(c.record.unroutable.map(\.task), ["t1"])
        XCTAssertFalse(kinds(rig, c).contains(.park))
    }

    func testASwarmWhoseOnlyReadyWorkIsInAHandoffDoesNotPark() async {
        let rig = SwarmRig()
        let c = intakeSwarm(rig)
        rig.backend.ready = [SwarmFixtures.task("t1", SwarmFixtures.block())]
        rig.backend.statuses["t1"] = TaskStatusReading(status: "open", assignee: nil)
        rig.inHandoff = ["t1"]
        await rig.run(c)
        XCTAssertEqual(c.record.state, .running)
        XCTAssertFalse(kinds(rig, c).contains(.park))
    }

    /// Held running by work it cannot route, the swarm still lets its idle agents go as a park
    /// does: a lease kept for work nobody can start would starve another swarm in the pool.
    func testAHeldSwarmFreesItsIdleAgentsLeases() async {
        let rig = SwarmRig()
        let lease = SwarmFixtures.lease("codex-subs", "Acct 1")
        let idle = rig.agent("BlueLake", lease: lease, state: .idle)
        let c = intakeSwarm(rig, agents: [idle])
        rig.backend.ready = [SwarmFixtures.task("t2", nil)]
        await rig.run(c)
        XCTAssertEqual(c.record.state, .running)
        XCTAssertEqual(rig.allocator.released, [lease])
        XCTAssertEqual(c.record.agent(idle.session)?.state, .done)
        XCTAssertEqual(c.record.agent(idle.session)?.marker, "nothing it can start")
        XCTAssertFalse(kinds(rig, c).contains(.park))
        XCTAssertFalse(kinds(rig, c).contains(.wake))
        await rig.run(c)
        XCTAssertEqual(rig.allocator.released, [lease], "released once")
    }

    /// The held work is open, so the swarm cannot be finished: no `br list --all` per tick.
    func testAHeldSwarmSkipsTheStatusRead() async {
        let rig = SwarmRig()
        let c = intakeSwarm(rig)
        rig.backend.ready = [SwarmFixtures.task("t1", nil)]
        rig.backend.statusListFails = true
        for _ in 0..<3 { await rig.run(c) }
        XCTAssertEqual(c.record.state, .running)
        XCTAssertEqual(rig.backend.statusListCalls, 0)
    }

    func testParkingRetiresOnlyIdleAgents() async {
        let rig = SwarmRig()
        let lease = SwarmFixtures.lease("codex-subs", "Acct 1")
        let idle = rig.agent("BlueLake", lease: lease, state: .idle)
        let busy = rig.agent("GreenFox", state: .working, task: "t1")
        let c = intakeSwarm(rig, agents: [idle, busy])
        c.park()
        XCTAssertEqual(c.record.state, .idle)
        XCTAssertEqual(c.record.agent(idle.session)?.state, .done)
        XCTAssertEqual(c.record.agent(idle.session)?.marker, "swarm idle")
        XCTAssertEqual(rig.allocator.released, [lease])
        XCTAssertEqual(c.record.agent(busy.session)?.state, .working)
        XCTAssertEqual(c.record.agent(busy.session)?.task, "t1")
    }

    func testAParkedSwarmWakesAndClaims() async {
        let rig = SwarmRig(); rig.leases("codex-subs", 1)
        let c = rig.controller(rig.record(filter: .intake(id: UUID(), tasks: ["t1"]), state: .idle))
        rig.backend.ready = [SwarmFixtures.task("t1", SwarmFixtures.block())]
        await c.wake()
        await c.settle()
        XCTAssertEqual(rig.backend.claims.map(\.task), ["t1"])
        XCTAssertEqual(c.record.state, .running)
        XCTAssertTrue(kinds(rig, c).contains(.wake))
    }

    func testItStopsOnlyWhenEveryMemberIsClosed() async {
        let rig = SwarmRig()
        let c = intakeSwarm(rig)
        rig.backend.statuses["t1"] = TaskStatusReading(status: "closed", assignee: nil)
        rig.backend.statuses["t2"] = TaskStatusReading(status: "tombstone", assignee: nil)
        await rig.run(c)
        XCTAssertEqual(c.record.state, .stopped)
        XCTAssertEqual(c.record.stopCause, .finished)
    }

    func testAnUnreadableStatusNeitherParksNorStops() async {
        let rig = SwarmRig()
        let c = intakeSwarm(rig)
        rig.backend.statusListFails = true
        await rig.run(c)
        XCTAssertEqual(c.record.state, .running)
    }

    func testAStopFromTheMenuIsByHand() async {
        let rig = SwarmRig()
        // No lease, so the task waits and the swarm stays running until the menu stops it.
        rig.backend.ready = [SwarmFixtures.task("fx-1", SwarmFixtures.block())]
        let service = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher,
                                   spawner: FakeSwarmSpawner(), host: rig.host,
                                   registry: RoutingCapabilityRegistry([]), clock: nil, now: { [unowned rig] in rig.now })
        service.dependencies = SwarmDependencies(makeRouter: { [router = rig.router] in router }, kinds: rig.kinds,
                                                 allocator: rig.allocator, capacity: rig.capacity)
        let record = service.launch(project: SwarmFixtures.project, cap: 1, poolCaps: [:], filter: .allReady)
        await service.settle()
        XCTAssertTrue(service.stop(swarm: record!.id))
        XCTAssertEqual(service.record(id: record!.id)?.stopCause, .byHand)
    }
}
