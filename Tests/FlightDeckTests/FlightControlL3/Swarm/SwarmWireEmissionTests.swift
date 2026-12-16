import XCTest
import FleetKit
import IntakeKit
@testable import FlightDeck

/// The swarm projection is fleet state, so it goes through the replicator's drift check like
/// every other field — and it is the only place an account's display name reaches the wire.
@MainActor
final class SwarmWireEmissionTests: XCTestCase {
    private func setUp(_ rig: SwarmRig) -> (SessionStore, SwarmService, UUID) {
        let store = SessionStore(provider: nil, persistence: nil)
        let session = store.newSession(in: URL(fileURLWithPath: SwarmFixtures.project, isDirectory: true))
        let repo = store.repos.first { $0.sessions.contains { $0.id == session.id } }!.id
        let service = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: nil,
                                   host: rig.host, registry: RoutingCapabilityRegistry([]), clock: nil, now: { rig.now })
        service.dependencies = SwarmDependencies(makeRouter: { [router = rig.router] in router }, kinds: rig.kinds, allocator: rig.allocator, capacity: rig.capacity)
        store.useSwarmService(service)
        return (store, service, repo)
    }

    func testLaunchingASwarmIsAnEventAndLeavesNoDrift() async {
        let rig = SwarmRig(); rig.leases("codex-subs", 1)
        rig.backend.ready = [SwarmFixtures.task("fx-1", SwarmFixtures.block()), SwarmFixtures.task("fx-2", SwarmFixtures.block("other"))]
        let (store, service, repo) = setUp(rig)
        let replicator = attachedReplicator(to: store)
        store.startSwarmSummaries()
        _ = service.launch(project: SwarmFixtures.project, cap: 2, poolCaps: [:], filter: .allReady)
        await service.settle()
        store.refreshSwarmSummaries()
        XCTAssertTrue(replicator.recorded.contains {
            if case .projectSwarm(repo, let swarm?) = $0 { return swarm.agents.count == 1 && swarm.waiting == 1 }
            return false
        })
        XCTAssertEqual(replicator.snapshot().fleet, FleetProjection.snapshot(of: store))
    }

    /// An intake swarm's record, saved before the service is built, and the ETA snapshot its intake has.
    private func intakeSwarm(_ rig: SwarmRig) -> (SwarmRecord, UUID) {
        let intake = UUID()
        let record = rig.record(filter: .intake(id: intake, tasks: []))
        rig.store.save([record])
        return (record, intake)
    }

    func testAnEtaChangeEmitsOneProjectSwarm() {
        let rig = SwarmRig()
        let (record, intake) = intakeSwarm(rig)
        let (_, service, repo) = setUp(rig)
        let before = TaskGaugeTests.snapshot(paused: false)
        let after = before.with(reestimating: true, reestimatedAfterWave: 1)
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let old = SwarmWireProjection.wire(record, service: service, now: now, eta: { $0 == intake ? before : nil })
        XCTAssertEqual(old?.etaMinutes, Int(before.result.makespan.rounded()))
        XCTAssertEqual(old?.etaAt, before.etaAt)
        XCTAssertEqual(old?.currentWave, 2, "the planned wave, 1-based")
        XCTAssertEqual(old?.waveCount, 4)
        XCTAssertEqual(old?.reestimating, false)
        XCTAssertEqual(old?.waitingOutside, 0)

        let next = SwarmWireProjection.wire(record, service: service, now: now, eta: { $0 == intake ? after : nil })
        XCTAssertEqual(next?.reestimating, true)
        XCTAssertEqual(next?.reestimatedAfterWave, 1)
        let events = SwarmWireProjection.changes(from: [repo: old.map { [$0] } ?? []], to: [repo: next.map { [$0] } ?? []],
                                                 legacy: [repo: next])
        XCTAssertEqual(events, [.projectSwarms(project: repo, swarms: next.map { [$0] } ?? []), .projectSwarm(project: repo, swarm: next)])
    }

    func testALandingTravelsWithItsSwarmAndOnlyWhenItMoves() {
        let rig = SwarmRig()
        let (record, _) = intakeSwarm(rig)
        let (_, service, repo) = setUp(rig)
        let landings = FakeLandings()
        service.landings = landings
        func wire(at: Double) -> WireSwarm? { SwarmWireProjection.wire(record, service: service, now: Date(timeIntervalSince1970: at)) }
        let before = wire(at: 1_800_000_000)
        XCTAssertNotNil(before)
        XCTAssertNil(before?.landing)
        let landing = WireLanding(stage: "testing", line: "Landing wave 2 · running tests", wave: 2, since: rig.now, needsYou: false)
        landings.views[record.id] = landing
        let after = wire(at: 1_800_000_000)
        XCTAssertEqual(after?.landing, landing)
        func events(_ old: WireSwarm?, _ new: WireSwarm?) -> [FleetEvent] {
            SwarmWireProjection.changes(from: [repo: old.map { [$0] } ?? []], to: [repo: new.map { [$0] } ?? []], legacy: [repo: new])
        }
        XCTAssertEqual(events(before, after).count, 2)
        XCTAssertEqual(events(after, wire(at: 1_800_000_600)), [])
    }

    func testAClockTickAloneEmitsNothing() {
        let rig = SwarmRig()
        let (record, intake) = intakeSwarm(rig)
        let (_, service, repo) = setUp(rig)
        let snapshot = TaskGaugeTests.snapshot(paused: false)
        let eta: (UUID) -> ETASnapshot? = { $0 == intake ? snapshot : nil }
        let old = SwarmWireProjection.wire(record, service: service, now: Date(timeIntervalSince1970: 1_800_000_000), eta: eta)
        let later = SwarmWireProjection.wire(record, service: service, now: Date(timeIntervalSince1970: 1_800_000_600), eta: eta)
        XCTAssertNotNil(old?.etaMinutes)
        XCTAssertTrue(SwarmWireProjection.changes(from: [repo: old.map { [$0] } ?? []], to: [repo: later.map { [$0] } ?? []],
                                                  legacy: [repo: later]).isEmpty)
    }

    func testAnotherSwarmCarriesNoEta() {
        let rig = SwarmRig()
        let record = rig.record()
        rig.store.save([record])
        let (_, service, _) = setUp(rig)
        let snapshot = TaskGaugeTests.snapshot(paused: false)
        let wire = SwarmWireProjection.wire(record, service: service, eta: { _ in snapshot })
        XCTAssertNotNil(wire)
        XCTAssertNil(wire?.etaMinutes, "only an intake swarm has an ETA")
    }

    func testTheAccountNameTravelsButNeverItsID() async throws {
        let rig = SwarmRig()
        let accountID = UUID()
        let lease = AccountLease(pool: "codex-subs", account: AccountRef(agent: .codex, id: accountID, label: "Work Account"))
        let agent = rig.agent("BlueLake", lease: lease, state: .working, task: "fx-1")
        rig.store.save([rig.record(state: .paused, agents: [agent])])
        let (store, _, _) = setUp(rig)
        store.startSwarmSummaries()
        let encoded = String(decoding: try JSONEncoder().encode(FleetProjection.snapshot(of: store)), as: UTF8.self)
        XCTAssertTrue(encoded.contains("Work Account"))
        XCTAssertFalse(encoded.contains(accountID.uuidString), "an account id resolves to a home and may not travel")
    }

    func testPauseResumeAndHandoffOverTheLocalSocket() async throws {
        let rig = SwarmRig(); rig.backend.ready = [SwarmFixtures.task("fx-1", SwarmFixtures.block())]
        let (store, service, repo) = setUp(rig)
        _ = service.launch(project: SwarmFixtures.project, cap: 1, poolCaps: [:], filter: .allReady)
        await service.settle()
        let harness = FleetTestHarness(store: store)
        let path = "/tmp/fdsw-\(UUID().uuidString.prefix(8)).sock"
        try await harness.service.startLocal(at: URL(fileURLWithPath: path))
        defer { harness.service.stop() }
        let client = FleetClient(localCaller: nil)
        defer { client.disconnect() }
        var replies: [Int: ServerFrame] = [:]
        let ready = expectation(description: "snapshot")
        let three = expectation(description: "three replies"); three.expectedFulfillmentCount = 3
        client.onFrame = { frame in
            if case .snapshot = frame { ready.fulfill() }
            if let cid = frame.correlationID { replies[cid] = frame; three.fulfill() }
        }
        client.connect(toLocal: path, lastSeq: 0)
        await fulfillment(of: [ready], timeout: 5)
        let pause = client.send(FleetCommand.swarmPause(project: repo))
        let unknown = client.send(FleetCommand.swarmResume(project: UUID()))
        let handoff = client.send(FleetCommand.handoffConfirm(id: UUID()))
        await fulfillment(of: [three], timeout: 5)
        XCTAssertEqual(replies[pause], .ack(cid: pause))
        XCTAssertEqual(service.newestRecord(project: SwarmFixtures.project)?.state, .paused)
        XCTAssertEqual(replies[unknown], .err(cid: unknown, code: "unknown_project"))
        XCTAssertEqual(replies[handoff], .err(cid: handoff, code: "no_handoff"))
    }

    func testTwoSwarmsEmitProjectSwarmsAndALegacySummary() throws {
        let rig = SwarmRig()
        let first = rig.record(cap: 2, filter: .intake(id: UUID(), tasks: []),
                               agents: [rig.agent("BlueLake", state: .working, task: "fx-1"),
                                        rig.agent("RedPond", state: .starting)])
        let second = rig.record(cap: 3, filter: .intake(id: UUID(), tasks: []),
                                agents: [rig.agent("GreenHill", state: .working, task: "fx-2")])
        let summary = SwarmAnnotations.projectSummary([first, second].map { ($0, SwarmAnnotations.header($0, contested: 0)) })
        XCTAssertEqual(summary, "2 swarms · 3/5 agents")
        let one = SwarmAnnotations.header(first, contested: 0)
        XCTAssertEqual(SwarmAnnotations.projectSummary([(first, one)]), one.text, "one swarm is its own header")

        let agent = {
            WireSwarmAgent(session: UUID(), task: nil, kind: "code", model: "opus", accountName: nil, state: "working",
                           marker: nil, contested: false, handoffPending: false)
        }
        let meter = WireSwarmMeter(pool: "codex-subs", accountName: "Acct 1", utilization: 0.4, state: "ok")
        let a = WireSwarm(state: "paused", summary: "swarm paused · 2/2", banner: nil, agents: [agent()], meters: [meter],
                          waiting: 1, etaMinutes: 12, id: first.id, intake: first.intake, lane: "main")
        let b = WireSwarm(state: "running", summary: "swarm 1/3", banner: "Paused: a pool is full", agents: [agent()],
                          meters: [meter], waiting: 2, id: second.id, intake: second.intake, lane: "main")
        let legacy = try XCTUnwrap(SwarmWireProjection.legacy([a, b], summary: summary))
        XCTAssertEqual(legacy.summary, "2 swarms · 3/5 agents")
        XCTAssertEqual(legacy.agents.count, 2)
        XCTAssertEqual(legacy.state, "running", "running outranks paused")
        XCTAssertEqual(legacy.banner, "Paused: a pool is full")
        XCTAssertEqual(legacy.meters, [meter], "one row per pool and account")
        XCTAssertEqual(legacy.waiting, 3)
        XCTAssertNil(legacy.etaMinutes)
        XCTAssertNil(legacy.id)
        XCTAssertNil(SwarmWireProjection.legacy([], summary: ""))
        XCTAssertEqual(SwarmWireProjection.legacy([a], summary: "ignored"), a)

        let repo = UUID()
        let events = SwarmWireProjection.changes(from: [:], to: [repo: [a, b]], legacy: [repo: legacy])
        XCTAssertEqual(events, [.projectSwarms(project: repo, swarms: [a, b]), .projectSwarm(project: repo, swarm: legacy)])
        XCTAssertTrue(SwarmWireProjection.changes(from: [repo: [a, b]], to: [repo: [a, b]], legacy: [repo: legacy]).isEmpty)
    }

    func testAnOldPeerGetsOnlyProjectSwarm() {
        let repo = UUID()
        let list = FleetEvent.projectSwarms(project: repo, swarms: [])
        let legacy = FleetEvent.projectSwarm(project: repo, swarm: nil)
        XCTAssertEqual(FleetService.requiredCapability(for: list), "swarms")
        XCTAssertEqual(FleetService.requiredCapability(for: legacy), "swarm")
        let frames: [ServerFrame] = [.event(seq: 1, list), .event(seq: 2, legacy)]
        XCTAssertEqual(FleetService.deliverable(frames, caps: ["swarm"]), [.event(seq: 2, legacy)])
        XCTAssertEqual(FleetService.deliverable(frames, caps: ["swarm", "swarms"]), frames)
    }

    /// Two live swarms in one project reach the snapshot as a list and a summed legacy view, with no drift.
    func testTwoLiveSwarmsProjectAsAListAndALegacyView() {
        let rig = SwarmRig()
        let first = rig.record(cap: 2, filter: .intake(id: UUID(), tasks: []), state: .idle)
        var second = rig.record(cap: 3, filter: .intake(id: UUID(), tasks: []), state: .idle)
        second.createdAt = first.createdAt.addingTimeInterval(1)
        rig.store.save([first, second])
        let (store, _, repo) = setUp(rig)
        let replicator = attachedReplicator(to: store)
        store.startSwarmSummaries()
        let list = store.swarmSummaries[repo] ?? []
        XCTAssertEqual(list.map(\.id), [first.id, second.id], "live swarms, oldest first")
        XCTAssertEqual(list.map(\.intake), [first.intake, second.intake])
        XCTAssertEqual(list.map(\.lane), ["main", "main"])
        let project = FleetProjection.snapshot(of: store).projects.first { $0.id == repo }
        XCTAssertEqual(project?.swarms, list)
        XCTAssertEqual(project?.swarm?.summary, "2 swarms · 0/5 agents")
        XCTAssertTrue(replicator.recorded.contains(.projectSwarms(project: repo, swarms: list)))
        XCTAssertEqual(replicator.snapshot().fleet, FleetProjection.snapshot(of: store))
    }

    /// Only the refusals: a start that got past them would launch, and no test here starts a real swarm.
    func testStartStopAndOptionsRefuseOverTheLocalSocket() async throws {
        let rig = SwarmRig()
        let (store, _, repo) = setUp(rig)
        let harness = FleetTestHarness(store: store)
        let path = "/tmp/fdsw-\(UUID().uuidString.prefix(8)).sock"
        try await harness.service.startLocal(at: URL(fileURLWithPath: path))
        defer { harness.service.stop() }
        let client = FleetClient(localCaller: nil)
        defer { client.disconnect() }
        var replies: [Int: ServerFrame] = [:]
        let ready = expectation(description: "snapshot")
        let five = expectation(description: "five replies"); five.expectedFulfillmentCount = 5
        client.onFrame = { frame in
            if case .snapshot = frame { ready.fulfill() }
            if let cid = frame.correlationID { replies[cid] = frame; five.fulfill() }
        }
        client.connect(toLocal: path, lastSeq: 0)
        await fulfillment(of: [ready], timeout: 5)
        let unknownStart = client.send(FleetCommand.swarmStart(project: UUID(), token: UUID(), intake: nil, cap: nil, poolCaps: nil))
        let unknownStop = client.send(FleetCommand.swarmStop(project: UUID()))
        let unknownOptions = client.send(FleetRequest.swarmOptions(project: UUID(), intake: nil))
        // The project is known; Flight Control is off for it (the default), so nothing is read or started.
        let off = client.send(FleetCommand.swarmStart(project: repo, token: UUID(), intake: nil, cap: nil, poolCaps: nil))
        let noSwarm = client.send(FleetCommand.swarmStop(project: repo))
        await fulfillment(of: [five], timeout: 5)
        XCTAssertEqual(replies[unknownStart], .err(cid: unknownStart, code: "unknown_project"))
        XCTAssertEqual(replies[unknownStop], .err(cid: unknownStop, code: "unknown_project"))
        XCTAssertEqual(replies[unknownOptions], .err(cid: unknownOptions, code: "unknown_project"))
        XCTAssertEqual(replies[off], .err(cid: off, code: "no_flight_control"))
        XCTAssertEqual(replies[noSwarm], .err(cid: noSwarm, code: "no_swarm"))
        XCTAssertEqual(rig.backend.readyCalls, 0, "a refused start reads no tasks")
    }

    /// `swarm.why` over the socket: the same refusals as `swarm.options`, then the reconciler's
    /// one line. No reconciler runs in a test store, so the line is the no-plan answer.
    func testWhyRefusesThenAnswersOverTheLocalSocket() async throws {
        let preferences = PreferencesStore(persistence: nil)
        let store = SessionStore(provider: nil, persistence: nil, preferences: preferences,
                                 flywheelObserveReads: FlywheelReadCommands(runner: MultiRunner()))
        let session = store.newSession(in: URL(fileURLWithPath: SwarmFixtures.project, isDirectory: true))
        let repo = try XCTUnwrap(store.repos.first { $0.sessions.contains { $0.id == session.id } }?.id)
        let path = try XCTUnwrap(store.projectPath(repo))
        let harness = FleetTestHarness(store: store)
        let socket = "/tmp/fdsw-\(UUID().uuidString.prefix(8)).sock"
        try await harness.service.startLocal(at: URL(fileURLWithPath: socket))
        defer { harness.service.stop() }
        let client = FleetClient(localCaller: nil)
        defer { client.disconnect() }
        var replies: [Int: ServerFrame] = [:]
        var waiting: (cid: Int, done: XCTestExpectation)?
        let ready = expectation(description: "snapshot")
        client.onFrame = { frame in
            if case .snapshot = frame { ready.fulfill() }
            if let cid = frame.correlationID {
                replies[cid] = frame
                if waiting?.cid == cid { waiting?.done.fulfill() }
            }
        }
        client.connect(toLocal: socket, lastSeq: 0)
        await fulfillment(of: [ready], timeout: 5)
        func ask(_ project: UUID) async -> ServerFrame? {
            let done = expectation(description: "reply")
            let cid = client.send(FleetRequest.swarmWhy(project: project, task: "fx-1"))
            waiting = (cid, done)
            if replies[cid] != nil { done.fulfill() }
            await fulfillment(of: [done], timeout: 5)
            return replies[cid]
        }

        guard case .err(_, "unknown_project", _)? = await ask(UUID()) else { return XCTFail("\(replies)") }
        guard case .err(_, "no_flight_control", _)? = await ask(repo) else { return XCTFail("\(replies)") }
        var settings = preferences.projectSettings(path); settings.flywheelEnabled = true
        preferences.setProjectSettings(path, settings)
        guard case .swarmWhy(_, let why)? = await ask(repo) else { return XCTFail("\(replies)") }
        XCTAssertEqual(why, WireSwarmWhy(task: "fx-1", reason: TaskWhy.notAdmitted.line, intake: nil, swarm: nil))
    }
}
