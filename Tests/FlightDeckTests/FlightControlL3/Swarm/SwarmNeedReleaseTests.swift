import XCTest
import IntakeKit
@testable import FlightDeck

/// Spec §6: a swarm agent whose turn ends on a need files it (or links an open one), makes its
/// task depend on it, gives the task back and leaves the swarm, so its slot claims the next
/// ready task. A plain `BLOCKED:` question keeps the blocker-card path and the slot.
@MainActor
final class SwarmNeedReleaseTests: XCTestCase {
    private let project = FlywheelObserveService.key(SwarmFixtures.project)
    private let key = NeedSignal(kind: .credential, what: "OpenAI test API key", probe: .env("OPENAI_API_KEY"))

    /// A running one-slot swarm whose agent works `fx-1`, with `fx-9` ready behind it.
    private func running(_ rig: SwarmRig) async -> (SwarmService, SwarmAgentRecord) {
        rig.leases("codex-subs", 2)
        let agent = rig.agent("BlueLake", lease: SwarmFixtures.lease("codex-subs", "Held"), state: .working, task: "fx-1")
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
        rig.backend.ready = [SwarmFixtures.task("fx-9", SwarmFixtures.block())]
        rig.store.save([rig.record(cap: 1, state: .running, agents: [agent])])
        let s = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: FakeSwarmSpawner(),
                             host: rig.host, registry: RoutingCapabilityRegistry([]), clock: nil, now: { [unowned rig] in rig.now })
        s.dependencies = SwarmDependencies(makeRouter: { [router = rig.router] in router }, kinds: rig.kinds,
                                           allocator: rig.allocator, capacity: rig.capacity)
        await s.resumeRestored()   // the reconciler's first pass lifts the restart pause
        await s.settle()
        XCTAssertEqual(rig.backend.claims, [], "the slot is full before the need")
        return (s, agent)
    }

    private func turnEnds(_ s: SwarmService, _ agent: SwarmAgentRecord, saying signals: [AgentOutputSignal]) async {
        s.recordSignals(signals, session: agent.session)
        s.agentActivityChanged(agent.session, busy: false)
        await s.settle()
    }

    private func agent(_ s: SwarmService, _ session: UUID) -> SwarmAgentRecord? {
        s.newestRecord(project: project)?.agent(session)
    }

    func testNeedAtTurnEndFreesSlotAndClaimsNext() async throws {
        let rig = SwarmRig()
        let (s, a) = await running(rig)
        rig.backend.dirty = (1...22).map { "Sources/F\($0).swift" }
        rig.host.agentsByProject[project] = [(a.session, "BlueLake")]
        var stateAtReturn: SwarmAgentState?
        rig.backend.onReturnToOpen = { [unowned s] _ in stateAtReturn = s.newestRecord(project: self.project)?.agent(a.session)?.state }
        s.recordSignals([.blocked("need credential: OpenAI test API key"), .need(key)], session: a.session)
        XCTAssertEqual(s.declaredBlocked(project: project), ["BlueLake"])
        s.agentActivityChanged(a.session, busy: false)
        await s.settle()

        let created = try XCTUnwrap(rig.backend.createdNeeds.first)
        XCTAssertEqual(rig.backend.createdNeeds.count, 1)
        XCTAssertEqual(created.title, "OpenAI test API key")
        XCTAssertEqual(created.description, "Filed by swarm agent BlueLake on task fx-1.")
        XCTAssertEqual(created.need, Need(kind: .credential, source: .blocked, evidence: "need credential: OpenAI test API key",
                                          probe: .env("OPENAI_API_KEY")))
        XCTAssertEqual(rig.backend.deps, [.init(dependent: "fx-1", dependency: created.id)])
        XCTAssertEqual(rig.backend.returned, ["fx-1"])

        let comment = try XCTUnwrap(rig.backend.comments.first)
        XCTAssertEqual(comment.id, "fx-1")
        XCTAssertTrue(comment.text.hasPrefix("Blocked on \(created.id): need credential: OpenAI test API key"))
        XCTAssertTrue(comment.text.contains("not necessarily this agent's"))
        XCTAssertTrue(comment.text.contains("Sources/F20.swift"))
        XCTAssertFalse(comment.text.contains("Sources/F21.swift"), "capped at 20")
        XCTAssertTrue(comment.text.contains("+2 more"))

        let order = ["dep fx-1 \(created.id)", "comment fx-1", "open fx-1"].map { rig.log.index(of: $0) ?? -1 }
        XCTAssertEqual(order, order.sorted(), "linked, then noted, then given back")
        XCTAssertFalse(order.contains(-1))
        XCTAssertEqual(stateAtReturn, .done, "retired before the give-back awaits, so nothing re-prompts it")

        let released = try XCTUnwrap(agent(s, a.session))
        XCTAssertEqual(released.state, .done)
        XCTAssertNil(released.task)
        XCTAssertEqual(released.lastTask, "fx-1")
        XCTAssertEqual(released.marker, "blocked on \(created.id)")
        XCTAssertEqual(rig.allocator.released.map(\.account.label), ["Held"], "the lease goes back")
        XCTAssertEqual(rig.backend.claims.map(\.task), ["fx-9"], "the freed slot claims the next ready task")
        XCTAssertNil(s.signals[a.session]?.need, "filed once")
        XCTAssertEqual(rig.store.log(swarm: try XCTUnwrap(s.newestRecord(project: project)).id).filter { $0.kind == .need }.count, 1)
        XCTAssertEqual(s.blockers(project: project), [:], "no card: the agent holds no task")
        XCTAssertEqual(s.declaredBlocked(project: project), [], "the release ends the block: no notification either")
        XCTAssertNil(s.signals[a.session]?.blocked)
        XCTAssertEqual(s.annotation(for: a.session)?.marker, "released: blocked on \(created.id)")
    }

    /// The comment is best-effort context, not part of the gate.
    func testCommentFailureStillReleases() async throws {
        let rig = SwarmRig()
        let (s, a) = await running(rig)
        rig.backend.commentFails = true
        await turnEnds(s, a, saying: [.blocked("need credential: OpenAI test API key"), .need(key)])
        XCTAssertEqual(rig.backend.deps.map(\.dependent), ["fx-1"])
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
        XCTAssertEqual(agent(s, a.session)?.state, .done)
        let log = rig.store.log(swarm: try XCTUnwrap(s.newestRecord(project: project)).id)
        XCTAssertEqual(log.filter { $0.kind == .error }.count, 1)
        XCTAssertEqual(log.filter { $0.kind == .need }.count, 1)
    }

    /// A second release for the same agent while the first is mid-flight returns at once.
    func testAReentrantReleaseReturnsAtOnce() async throws {
        let rig = SwarmRig()
        let (s, a) = await running(rig)
        let controller = try XCTUnwrap(s.newestRecord(project: SwarmFixtures.project).flatMap { s.controller(id: $0.id) })
        var second: Bool?
        rig.backend.onCreateNeed = { [unowned controller] in
            rig.backend.onCreateNeed = nil
            second = await controller.releaseForNeed(session: a.session, signal: self.key, summary: "again")
        }
        let first = await controller.releaseForNeed(session: a.session, signal: key, summary: "need credential: OpenAI test API key")
        XCTAssertTrue(first)
        XCTAssertEqual(second, false)
        XCTAssertEqual(rig.backend.createdNeeds.count, 1)
        XCTAssertEqual(rig.backend.deps.count, 1)
        await s.settle()
    }

    func testTwoIdleEdgesFileOnce() async {
        let rig = SwarmRig()
        let (s, a) = await running(rig)
        s.recordSignals([.blocked("need credential: OpenAI test API key"), .need(key)], session: a.session)
        s.agentActivityChanged(a.session, busy: false)
        s.agentActivityChanged(a.session, busy: false)
        await s.settle()
        XCTAssertEqual(rig.backend.createdNeeds.count, 1)
    }

    /// stop() retired the agent mid-release: the need is still linked and the task given back,
    /// but this call retired nobody, so it logs no `.need` and the service keeps the block.
    func testAStopMidReleaseLogsNoNeed() async throws {
        let rig = SwarmRig()
        let (s, a) = await running(rig)
        let controller = try XCTUnwrap(s.newestRecord(project: SwarmFixtures.project).flatMap { s.controller(id: $0.id) })
        rig.backend.onCreateNeed = { [unowned controller] in controller.stop(reason: "test") }
        await turnEnds(s, a, saying: [.blocked("need credential: OpenAI test API key"), .need(key)])
        XCTAssertEqual(rig.backend.deps.map(\.dependent), ["fx-1"])
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
        XCTAssertEqual(agent(s, a.session)?.marker, nil, "stop's retirement, not a need release")
        let log = rig.store.log(swarm: try XCTUnwrap(s.newestRecord(project: project)).id)
        XCTAssertEqual(log.filter { $0.kind == .need }.count, 0)
        XCTAssertNotNil(s.signals[a.session]?.blocked)
    }

    /// Review Focus 2: words after the need, before the turn ends, mean the agent went on.
    func testSpokeBeforeTurnEndFilesNothing() async {
        let rig = SwarmRig()
        let (s, a) = await running(rig)
        await turnEnds(s, a, saying: [.blocked("need credential: OpenAI test API key"), .need(key), .spoke])
        XCTAssertEqual(rig.backend.createdNeeds, [])
        XCTAssertEqual(rig.backend.deps, [])
        XCTAssertEqual(agent(s, a.session)?.state, .working)
        XCTAssertEqual(agent(s, a.session)?.task, "fx-1")
    }

    /// Review Focus 3: a second agent blocked on the same need links to it.
    func testSecondAgentLinksExistingNeed() async {
        let rig = SwarmRig()
        let (s, a) = await running(rig)
        rig.backend.needs = [OpenNeed(id: "fx-n1", title: "The OpenAI key",
                                      need: Need(kind: .credential, source: .blocked, evidence: "first agent", probe: .env("OPENAI_API_KEY")))]
        await turnEnds(s, a, saying: [.blocked("need credential: OpenAI test API key"), .need(key)])
        XCTAssertEqual(rig.backend.createdNeeds, [])
        XCTAssertEqual(rig.backend.deps, [.init(dependent: "fx-1", dependency: "fx-n1")])
        XCTAssertEqual(agent(s, a.session)?.marker, "blocked on fx-n1")
    }

    func testTheSameTitleLinksToo() async {
        let rig = SwarmRig()
        let (s, a) = await running(rig)
        rig.backend.needs = [OpenNeed(id: "fx-n2", title: "  openai TEST api key ",
                                      need: Need(kind: .credential, source: .declared))]
        await turnEnds(s, a, saying: [.blocked("need credential: OpenAI test API key"),
                                      .need(NeedSignal(kind: .credential, what: "OpenAI test API key"))])
        XCTAssertEqual(rig.backend.createdNeeds, [])
        XCTAssertEqual(rig.backend.deps, [.init(dependent: "fx-1", dependency: "fx-n2")])
    }

    func testPlainBlockedKeepsSlot() async {
        let rig = SwarmRig()
        let (s, a) = await running(rig)
        await turnEnds(s, a, saying: [.blocked("should retention be 1 year or 7?")])
        XCTAssertEqual(rig.backend.createdNeeds, [])
        XCTAssertEqual(rig.backend.returned, [])
        XCTAssertEqual(agent(s, a.session)?.state, .working)
        XCTAssertEqual(rig.backend.claims, [])
        XCTAssertEqual(s.blockers(project: project)["fx-1"]?.summary, "should retention be 1 year or 7?")
    }

    func testCreateFailureLeavesAgent() async throws {
        let rig = SwarmRig()
        let (s, a) = await running(rig)
        rig.backend.createNeedFails = true
        rig.host.agentsByProject[project] = [(a.session, "BlueLake")]
        defer { XCTAssertEqual(s.declaredBlocked(project: project), ["BlueLake"], "the block stays") }
        await turnEnds(s, a, saying: [.blocked("need credential: OpenAI test API key"), .need(key)])
        XCTAssertEqual(rig.backend.deps, [])
        XCTAssertEqual(rig.backend.comments.count, 0)
        XCTAssertEqual(rig.backend.returned, [])
        XCTAssertEqual(agent(s, a.session)?.state, .working)
        XCTAssertEqual(agent(s, a.session)?.task, "fx-1")
        XCTAssertEqual(rig.allocator.released, [], "the lease stays")
        XCTAssertEqual(rig.backend.claims, [])
        XCTAssertEqual(s.blockers(project: project)["fx-1"]?.summary, "need credential: OpenAI test API key",
                       "the blocker card still shows")
        let errors = rig.store.log(swarm: try XCTUnwrap(s.newestRecord(project: project)).id).filter { $0.kind == .error }
        XCTAssertEqual(errors.count, 1)
    }

    func testDepFailureLeavesAgent() async {
        let rig = SwarmRig()
        let (s, a) = await running(rig)
        rig.backend.depFails = true
        await turnEnds(s, a, saying: [.blocked("need credential: OpenAI test API key"), .need(key)])
        XCTAssertEqual(rig.backend.returned, [])
        XCTAssertEqual(agent(s, a.session)?.state, .working)
        XCTAssertNotNil(s.blockers(project: project)["fx-1"])
    }

    /// The task stays claimed by an agent that has left the swarm; the log says so.
    func testReturnFailureStillRetiresTheAgent() async throws {
        let rig = SwarmRig()
        let (s, a) = await running(rig)
        rig.backend.returnToOpenFails = ["fx-1"]
        await turnEnds(s, a, saying: [.blocked("need credential: OpenAI test API key"), .need(key)])
        XCTAssertEqual(agent(s, a.session)?.state, .done)
        let errors = rig.store.log(swarm: try XCTUnwrap(s.newestRecord(project: project)).id).filter { $0.kind == .error }
        XCTAssertTrue(errors.contains { $0.detail.contains("still claimed") }, "\(errors.map(\.detail))")
    }

    /// Final review M8: a give-back that failed is retried on the next tick, so the task does not
    /// stay in_progress under an agent that has left the swarm.
    func testAFailedGiveBackIsRetriedOnTheNextTick() async throws {
        let rig = SwarmRig()
        let (s, a) = await running(rig)
        rig.backend.returnToOpenFails = ["fx-1"]
        await turnEnds(s, a, saying: [.blocked("need credential: OpenAI test API key"), .need(key)])
        XCTAssertEqual(rig.backend.returned, [])
        rig.backend.returnToOpenFails = []
        let controller = try XCTUnwrap(s.newestRecord(project: SwarmFixtures.project).flatMap { s.controller(id: $0.id) })
        await controller.tick()
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
        await controller.tick()
        XCTAssertEqual(rig.backend.returned, ["fx-1"], "retried until it lands, then dropped")
    }

    /// A retry never takes back a task someone else has claimed (or closed) since.
    func testARetriedGiveBackLeavesATaskSomeoneElseHolds() async throws {
        let rig = SwarmRig()
        let (s, a) = await running(rig)
        rig.backend.returnToOpenFails = ["fx-1"]
        await turnEnds(s, a, saying: [.blocked("need credential: OpenAI test API key"), .need(key)])
        rig.backend.returnToOpenFails = []
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "in_progress", assignee: "GreenHill")
        let controller = try XCTUnwrap(s.newestRecord(project: SwarmFixtures.project).flatMap { s.controller(id: $0.id) })
        await controller.tick()
        XCTAssertEqual(rig.backend.returned, [])
    }

    /// Final review F4: a released agent's Agent Mail reservations go back with its task, or
    /// they block every other agent's commit on those files.
    func testReleaseGivesBackReservations() async throws {
        let rig = SwarmRig()
        let (s, a) = await running(rig)
        await turnEnds(s, a, saying: [.blocked("need credential: OpenAI test API key"), .need(key)])
        XCTAssertEqual(rig.backend.released, ["BlueLake"])
        let order = ["release BlueLake", "open fx-1"].map { rig.log.index(of: $0) ?? -1 }
        XCTAssertEqual(order, order.sorted())
        XCTAssertFalse(order.contains(-1))
        XCTAssertEqual(agent(s, a.session)?.state, .done)
    }

    func testAFailedReservationReleaseIsLoggedAndStillReleases() async throws {
        let rig = SwarmRig()
        let (s, a) = await running(rig)
        rig.backend.releaseFails = true
        await turnEnds(s, a, saying: [.blocked("need credential: OpenAI test API key"), .need(key)])
        XCTAssertEqual(agent(s, a.session)?.state, .done)
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
        let errors = rig.store.log(swarm: try XCTUnwrap(s.newestRecord(project: project)).id).filter { $0.kind == .error }
        XCTAssertTrue(errors.contains { $0.detail.contains("reservations") }, "\(errors.map(\.detail))")
    }

    /// stop() during the reservation release: the agent is retired once, by stop, not as a need.
    func testAStopDuringTheReservationReleaseRetiresOnce() async throws {
        let rig = SwarmRig()
        let (s, a) = await running(rig)
        let controller = try XCTUnwrap(s.newestRecord(project: SwarmFixtures.project).flatMap { s.controller(id: $0.id) })
        rig.backend.onReleaseReservations = { [unowned controller] in controller.stop(reason: "test") }
        await turnEnds(s, a, saying: [.blocked("need credential: OpenAI test API key"), .need(key)])
        XCTAssertEqual(rig.allocator.released.map(\.account.label), ["Held"], "released once")
        XCTAssertNil(agent(s, a.session)?.marker)
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
    }

    /// Final review F1: the need signal can land after the idle transition (the scan trails the
    /// activity monitor). The need is still filed and the slot freed.
    func testNeedArrivingAfterIdleStillFreesTheSlot() async throws {
        let rig = SwarmRig()
        let (s, a) = await running(rig)
        s.agentActivityChanged(a.session, busy: false)
        s.recordSignals([.blocked("need credential: OpenAI test API key"), .need(key)], session: a.session)
        await s.settle()
        XCTAssertEqual(rig.backend.createdNeeds.count, 1)
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
        XCTAssertEqual(agent(s, a.session)?.state, .done)
        XCTAssertEqual(rig.backend.claims.map(\.task), ["fx-9"], "the freed slot claims the next ready task")
        s.agentActivityChanged(a.session, busy: false)
        await s.settle()
        XCTAssertEqual(rig.backend.createdNeeds.count, 1, "a later idle edge files nothing more")
    }

    /// A busy agent's need waits for the turn to end: words may still follow it.
    func testNeedWhileBusyWaitsForTheTurnEnd() async {
        let rig = SwarmRig()
        let (s, a) = await running(rig)
        rig.host.busy.insert(a.session)
        s.recordSignals([.blocked("need credential: OpenAI test API key"), .need(key)], session: a.session)
        await s.settle()
        XCTAssertEqual(rig.backend.createdNeeds, [])
    }

    /// Task 9 review gap: the service stores the need with its block, and words past it clear both.
    func testRecordSignalsStoresTheNeedAndSpokeClearsIt() async {
        let rig = SwarmRig()
        let (s, a) = await running(rig)
        rig.host.busy.insert(a.session)
        s.recordSignals([.blocked("need credential: OpenAI test API key"), .need(key)], session: a.session)
        XCTAssertEqual(s.signals[a.session]?.need, key)
        s.recordSignals([.spoke], session: a.session)
        XCTAssertNil(s.signals[a.session]?.need)
        XCTAssertNil(s.signals[a.session]?.blocked)
        await s.settle()
    }
}
