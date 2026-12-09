import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// `swarm.start` / `swarm.options` on the Mac: the launch sheet driven without a window. Every
/// swarm here runs on the fakes (`SwarmRig`), never a real agent.
@MainActor
final class SwarmWireStartTests: XCTestCase {
    private let project = "/tmp/launch-project"
    private var launched: [(UUID, SwarmRecord)] = []
    private var intakes: [UUID: Intake] = [:]
    /// The widest wave of each intake's task set, as `IntakeService.launchPlan` reads it; none known by default.
    private var waveWidths: [UUID: Int] = [:]

    private struct Rig {
        let rig: SwarmRig
        let service: SwarmService
        let starter: SwarmWireStarter
        let sheet: () -> LaunchSheetModel
    }

    private func rig(withDependencies: Bool = true) throws -> Rig {
        let rig = SwarmRig()
        rig.backend.ready = try L3Fixtures.brRows().map { row in
            ReadyTask(id: row["id"] as! String, title: row["title"] as! String, priority: 2, rank: nil,
                      agentContext: row["agent_context"] as? String)
        }
        rig.kinds.byProject[URL(fileURLWithPath: project, isDirectory: true)] = try L3Fixtures.kinds().kinds
        let routed = ExecutionBlock(kind: "snapshot-tests", agent: .codex, model: "gpt-6-terra", pool: "codex-subs",
                                    source: AssignmentSource(by: .index, reason: "index", at: rig.now))
        rig.router.assignments["snapshot-tests"] = Assignment(block: routed)
        let codex = FakeRoutingCapabilities(); codex.agent = .codex
        let claude = FakeRoutingCapabilities(); claude.agent = .claude
        let registry = RoutingCapabilityRegistry([codex, claude])
        let pools = FakePoolDirectory()
        pools.summaries = [PoolSummary(id: "codex-subs", agent: .codex, label: "Codex subs"),
                           PoolSummary(id: "claude-max", agent: .claude, label: "Claude Max")]
        // The routed pool has one slot with no account: the sheet defaults a local pool's cap to its slot count.
        rig.capacity.byPool["codex-subs"] = [AccountHeadroom(account: AccountRef(agent: .codex, id: nil, label: "local"),
                                                             worstUtilization: nil, state: .unknown, resetsAt: nil)]
        let service = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: nil,
                                   host: rig.host, registry: registry, clock: nil, now: { [rig] in rig.now })
        if withDependencies {
            service.dependencies = SwarmDependencies(makeRouter: { [router = rig.router] in router }, kinds: rig.kinds,
                                                     allocator: rig.allocator, capacity: rig.capacity, pools: pools)
        }
        let starter = SwarmWireStarter(service: service, intake: { [unowned self] in self.intakes[$0] },
                                       onLaunched: { [unowned self] in self.launched.append(($0, $1)) },
                                       waveWidth: { [unowned self] id, _ in self.waveWidths[id] })
        let sheet = { LaunchSheetModel(request: SwarmLaunchRequest(project: self.project, filter: .allReady, title: "p"),
                                       backend: rig.backend, service: service, registry: registry, now: { rig.now }) }
        return Rig(rig: rig, service: service, starter: starter, sheet: sheet)
    }

    // MARK: The sheet checks its own intake

    func testTheSheetForIntakeBIsNotBlockedByIntakeAsSwarm() async throws {
        let r = try rig()
        let a = UUID(), b = UUID()
        let running = try XCTUnwrap(r.service.launch(project: project, cap: 1, poolCaps: [:], filter: .intake(id: a, tasks: ["fx-1"])))
        let sheet = { (id: UUID) in
            LaunchSheetModel(request: SwarmLaunchRequest(project: self.project, filter: .intake(id: id, tasks: ["fx-1"]), title: "p"),
                             backend: r.rig.backend, service: r.service, registry: RoutingCapabilityRegistry([]), now: { r.rig.now })
        }
        XCTAssertNil(sheet(b).existing)
        XCTAssertEqual(sheet(a).existing?.id, running.id)
        await r.service.settle()
    }

    // MARK: Defaults match the sheet

    func testADefaultedStartLaunchesWhatTheSheetWouldHaveOpenedWith() async throws {
        let r = try rig()
        let sheet = r.sheet()
        await sheet.load()
        let refusal = await r.starter.start(project: project, token: UUID(), intake: nil, cap: nil, poolCaps: nil)
        XCTAssertNil(refusal)
        let record = try XCTUnwrap(r.service.newestRecord(project: project))
        XCTAssertEqual(record.cap, 2, "auto: the two routable ready tasks the sheet lists")
        XCTAssertTrue(record.autoCap)
        XCTAssertEqual(record.cap, sheet.cap)
        XCTAssertEqual(record.poolCaps, sheet.poolCaps, "the sheet's own pool caps")
        XCTAssertEqual(record.poolCaps, ["codex-subs": 1], "a local pool defaults to its slot count")
        XCTAssertEqual(record.filter, .allReady)
        XCTAssertEqual(record.state, .running)
        XCTAssertTrue(launched.isEmpty, "no intake, nothing to remember")
    }

    func testTheOptionsAreTheSheetsDefaultsAndRows() async throws {
        let r = try rig()
        let sheet = r.sheet()
        await sheet.load()
        let options = await r.starter.options(project: project, intake: nil)
        XCTAssertEqual(options.defaultCap, sheet.cap)
        XCTAssertEqual(options.defaultCap, 2, "what auto resolves to")
        XCTAssertTrue(options.autoCap)
        XCTAssertEqual(options.minCap, LaunchSheetModel.capRange.lowerBound)
        XCTAssertEqual(options.maxCap, LaunchSheetModel.capRange.upperBound)
        XCTAssertEqual(options.poolCaps, sheet.poolCaps)
        XCTAssertEqual(options.agents.map(\.agent), sheet.agents.map(\.rawValue))
        XCTAssertEqual(options.pools.map(\.id), ["codex-subs", "claude-max"])
        XCTAssertEqual(options.tasks.map(\.id), sheet.rows.map(\.id))
        XCTAssertEqual(options.tasks.first { $0.id == "fx-valid" }?.routing, sheet.rows.first { $0.id == "fx-valid" }?.summary)
        XCTAssertEqual(options.tasks.first { $0.id == "fx-none" }?.unroutable, "no execution block")
        XCTAssertNil(options.existing)
        XCTAssertNil(options.error)
        XCTAssertNil(r.service.newestRecord(project: project), "reading the options starts nothing")
    }

    func testGivenOptionsReplaceTheDefaults() async throws {
        let r = try rig()
        let refusal = await r.starter.start(project: project, token: UUID(), intake: nil, cap: 7, poolCaps: ["codex-subs": 2])
        XCTAssertNil(refusal)
        let record = try XCTUnwrap(r.service.newestRecord(project: project))
        XCTAssertEqual(record.cap, 7)
        XCTAssertFalse(record.autoCap, "a number given is a number kept")
        XCTAssertEqual(record.poolCaps, ["codex-subs": 2])
    }

    func testLaunchWritesBackTheRoutingTheSheetWould() async throws {
        let r = try rig()
        let sheet = r.sheet()
        await sheet.load()
        let changed = Set(sheet.rows.filter { $0.changed && $0.unroutable == nil }.map(\.id))
        XCTAssertFalse(changed.isEmpty)
        _ = await r.starter.start(project: project, token: UUID(), intake: nil, cap: nil, poolCaps: nil)
        XCTAssertEqual(Set(r.rig.backend.written.map(\.task)), changed)
    }

    // MARK: Refusals

    func testACapOutsideTheSheetsRangeIsBadOption() async throws {
        let r = try rig()
        for cap in [0, -1, 17] {
            let refusal = await r.starter.start(project: project, token: UUID(), intake: nil, cap: cap, poolCaps: nil)
            XCTAssertEqual(refusal, "bad_option", "cap \(cap)")
        }
        for caps in [["codex-subs": 0], ["codex-subs": 17], ["not-a-pool": 2]] {
            let refusal = await r.starter.start(project: project, token: UUID(), intake: nil, cap: nil, poolCaps: caps)
            XCTAssertEqual(refusal, "bad_option", "\(caps)")
        }
        XCTAssertNil(r.service.newestRecord(project: project))
        let edge = await r.starter.start(project: project, token: UUID(), intake: nil, cap: 16, poolCaps: nil)
        XCTAssertNil(edge, "16 is the sheet's top stepper position")
    }

    func testASecondStartIsAlreadyRunningUntilTheSwarmStops() async throws {
        let r = try rig()
        let first = await r.starter.start(project: project, token: UUID(), intake: nil, cap: nil, poolCaps: nil)
        XCTAssertNil(first)
        let second = await r.starter.start(project: project, token: UUID(), intake: nil, cap: nil, poolCaps: nil)
        XCTAssertEqual(second, "already_running")
        r.service.pause(project: project)
        let paused = await r.starter.start(project: project, token: UUID(), intake: nil, cap: nil, poolCaps: nil)
        XCTAssertEqual(paused, "already_running", "a paused swarm still counts")
        let options = await r.starter.options(project: project, intake: nil)
        XCTAssertEqual(options.existing, "paused")
        r.service.stop(project: project)
        let again = await r.starter.start(project: project, token: UUID(), intake: nil, cap: nil, poolCaps: nil)
        XCTAssertNil(again, "a stopped swarm is replaced, as the sheet replaces it")
    }

    func testNoRoutableTaskIsNoTasks() async throws {
        let r = try rig()
        r.rig.backend.ready = []
        let refusal = await r.starter.start(project: project, token: UUID(), intake: nil, cap: nil, poolCaps: nil)
        XCTAssertEqual(refusal, "no_tasks")
        XCTAssertNil(r.service.newestRecord(project: project))
    }

    func testUnreadableTasksAreNamed() async throws {
        let r = try rig()
        r.rig.backend.readyFails = true
        let refusal = await r.starter.start(project: project, token: UUID(), intake: nil, cap: nil, poolCaps: nil)
        XCTAssertEqual(refusal, "tasks_unreadable")
        let options = await r.starter.options(project: project, intake: nil)
        XCTAssertNotNil(options.error)
        XCTAssertTrue(options.tasks.isEmpty)
    }

    func testRoutingNotConnectedIsNotReady() async throws {
        let r = try rig(withDependencies: false)
        let refusal = await r.starter.start(project: project, token: UUID(), intake: nil, cap: nil, poolCaps: nil)
        XCTAssertEqual(refusal, "not_ready")
        let options = await r.starter.options(project: project, intake: nil)
        XCTAssertNotNil(options.error)
    }

    func testAnIntakeMustExistBelongToTheProjectAndBeReleased() async throws {
        let r = try rig()
        let missing = await r.starter.start(project: project, token: UUID(), intake: UUID(), cap: nil, poolCaps: nil)
        XCTAssertEqual(missing, "unknown_intake")

        var elsewhere = Intake(projectPath: "/tmp/other", intent: "x")
        elsewhere.release = ReleaseRecord(releasedAt: r.rig.now, appliedSteps: 1, idMap: ["a": "fx-valid"])
        intakes[elsewhere.id] = elsewhere
        let wrongProject = await r.starter.start(project: project, token: UUID(), intake: elsewhere.id, cap: nil, poolCaps: nil)
        XCTAssertEqual(wrongProject, "unknown_intake")

        let unreleased = Intake(projectPath: project, intent: "x")
        intakes[unreleased.id] = unreleased
        let notYet = await r.starter.start(project: project, token: UUID(), intake: unreleased.id, cap: nil, poolCaps: nil)
        XCTAssertEqual(notYet, "not_released")
        XCTAssertNil(r.service.newestRecord(project: project))
    }

    // MARK: Intake swarms

    func testAnIntakeStartRunsItsReleasedTasksAndIsRemembered() async throws {
        let r = try rig()
        var intake = Intake(projectPath: project, intent: "x")
        intake.release = ReleaseRecord(releasedAt: r.rig.now, appliedSteps: 2, idMap: ["b": "fx-valid", "a": "fx-pinned"])
        intakes[intake.id] = intake
        let refusal = await r.starter.start(project: project, token: UUID(), intake: intake.id, cap: nil, poolCaps: nil)
        XCTAssertNil(refusal)
        let record = try XCTUnwrap(r.service.newestRecord(project: project))
        XCTAssertEqual(record.filter, .intake(id: intake.id, tasks: ["fx-pinned", "fx-valid"]))
        XCTAssertEqual(launched.map(\.0), [intake.id])
        XCTAssertEqual(launched.map(\.1.id), [record.id])
        let options = await r.starter.options(project: project, intake: intake.id)
        XCTAssertEqual(Set(options.tasks.map(\.id)), ["fx-pinned", "fx-valid"], "the intake's tasks, as its sheet lists them")
    }

    func testAnIntakeStartsAtItsBiggestWave() async throws {
        let r = try rig()
        var intake = Intake(projectPath: project, intent: "x")
        intake.release = ReleaseRecord(releasedAt: r.rig.now, appliedSteps: 2, idMap: ["b": "fx-valid", "a": "fx-pinned"])
        intakes[intake.id] = intake
        waveWidths[intake.id] = 9
        let options = await r.starter.options(project: project, intake: intake.id)
        XCTAssertEqual(options.defaultCap, 9)
        XCTAssertTrue(options.autoCap)
        let refusal = await r.starter.start(project: project, token: UUID(), intake: intake.id, cap: nil, poolCaps: nil)
        XCTAssertNil(refusal)
        let record = try XCTUnwrap(r.service.newestRecord(project: project))
        XCTAssertEqual(record.cap, 9, "more than the two rows listed: later waves are wider")
        XCTAssertTrue(record.autoCap)
    }

    func testAnIntakeWithNoWaveGraphFallsBackToTheRowsItLists() async throws {
        let r = try rig()
        var intake = Intake(projectPath: project, intent: "x")
        intake.release = ReleaseRecord(releasedAt: r.rig.now, appliedSteps: 2, idMap: ["b": "fx-valid", "a": "fx-pinned"])
        intakes[intake.id] = intake
        _ = await r.starter.start(project: project, token: UUID(), intake: intake.id, cap: nil, poolCaps: nil)
        XCTAssertEqual(r.service.newestRecord(project: project)?.cap, 2)
    }

    func testAWidthPastTheSteppersTopIsClamped() async throws {
        let r = try rig()
        var intake = Intake(projectPath: project, intent: "x")
        intake.release = ReleaseRecord(releasedAt: r.rig.now, appliedSteps: 1, idMap: ["a": "fx-pinned"])
        intakes[intake.id] = intake
        waveWidths[intake.id] = 40
        _ = await r.starter.start(project: project, token: UUID(), intake: intake.id, cap: nil, poolCaps: nil)
        XCTAssertEqual(r.service.newestRecord(project: project)?.cap, 16)
    }

    func testACapGivenForAnIntakeIsManual() async throws {
        let r = try rig()
        var intake = Intake(projectPath: project, intent: "x")
        intake.release = ReleaseRecord(releasedAt: r.rig.now, appliedSteps: 1, idMap: ["a": "fx-pinned"])
        intakes[intake.id] = intake
        waveWidths[intake.id] = 9
        _ = await r.starter.start(project: project, token: UUID(), intake: intake.id, cap: 4, poolCaps: nil)
        let record = try XCTUnwrap(r.service.newestRecord(project: project))
        XCTAssertEqual(record.cap, 4)
        XCTAssertFalse(record.autoCap)
    }

    /// The reconciler's launch: the members it resolved (the intake's own tasks and the
    /// prerequisites it owns) replace the release's id map, and nothing need be ready yet.
    func testMembersGivenReplaceTheReleasedTasks() async throws {
        let r = try rig()
        r.rig.backend.ready = []
        var intake = Intake(projectPath: project, intent: "x")
        intake.release = ReleaseRecord(releasedAt: r.rig.now, appliedSteps: 1, idMap: ["a": "fx-valid"])
        intakes[intake.id] = intake
        let refusal = await r.starter.start(project: project, token: UUID(), intake: intake.id, cap: nil, poolCaps: nil,
                                            requireReady: false, members: ["prereq-1", "fx-valid"])
        XCTAssertNil(refusal)
        let record = try XCTUnwrap(r.service.newestRecord(project: project))
        XCTAssertEqual(record.filter, .intake(id: intake.id, tasks: ["fx-valid", "prereq-1"]))
        XCTAssertEqual(launched.map(\.0), [intake.id])
    }

    // MARK: Idempotency

    func testAResentTokenStartsOneSwarm() async throws {
        let r = try rig()
        let token = UUID()
        let first = await r.starter.start(project: project, token: token, intake: nil, cap: 2, poolCaps: nil)
        XCTAssertNil(first)
        let id = try XCTUnwrap(r.service.newestRecord(project: project)).id
        let resent = await r.starter.start(project: project, token: token, intake: nil, cap: 2, poolCaps: nil)
        XCTAssertNil(resent, "acked, not refused as already running")
        XCTAssertEqual(r.service.newestRecord(project: project)?.id, id)
        // Even once the first has stopped: the resend is the same start, not a new one.
        r.service.stop(project: project)
        let late = await r.starter.start(project: project, token: token, intake: nil, cap: 2, poolCaps: nil)
        XCTAssertNil(late)
        XCTAssertEqual(r.service.newestRecord(project: project)?.state, .stopped)
    }

    /// A retry that arrives while the first start is still loading gets that start's answer, not `already_running`.
    func testARetryWhileTheFirstStartIsLoadingGetsTheFirstsAnswer() async throws {
        let r = try rig()
        let token = UUID()
        async let first = r.starter.start(project: project, token: token, intake: nil, cap: 2, poolCaps: nil)
        async let retry = r.starter.start(project: project, token: token, intake: nil, cap: 2, poolCaps: nil)
        let (a, b) = await (first, retry)
        XCTAssertNil(a)
        XCTAssertNil(b, "acked with the first one's answer")
    }

    /// A token belongs to one project: the same token for another project is another start.
    func testATokenIsOneProjectsOnly() async throws {
        let r = try rig()
        let token = UUID()
        let first = await r.starter.start(project: project, token: token, intake: nil, cap: 2, poolCaps: nil)
        XCTAssertNil(first)
        let other = await r.starter.start(project: project + "-other", token: token, intake: nil, cap: 2, poolCaps: nil)
        XCTAssertNil(other)
        XCTAssertNotNil(r.service.newestRecord(project: project + "-other"), "a start of its own, not an ack of the first project's")
    }

    func testARefusalDoesNotBurnItsToken() async throws {
        let r = try rig()
        let token = UUID()
        let bad = await r.starter.start(project: project, token: token, intake: nil, cap: 99, poolCaps: nil)
        XCTAssertEqual(bad, "bad_option")
        let corrected = await r.starter.start(project: project, token: token, intake: nil, cap: 4, poolCaps: nil)
        XCTAssertNil(corrected)
        XCTAssertEqual(r.service.newestRecord(project: project)?.cap, 4)
    }

    // MARK: Scope

    func testOnlyAFullOrHumanCallerMayStartOrStop() {
        let me = UUID()
        let start = FleetCommand.swarmStart(project: UUID(), token: UUID(), intake: nil, cap: nil, poolCaps: nil)
        let stop = FleetCommand.swarmStop(project: UUID())
        for command in [start, stop] {
            XCTAssertTrue(ControlScope.permits(command, level: .full, caller: .human))
            XCTAssertTrue(ControlScope.permits(command, level: .ownSession, caller: .human))
            XCTAssertTrue(ControlScope.permits(command, level: .full, caller: .session(me)))
            XCTAssertFalse(ControlScope.permits(command, level: .ownSession, caller: .session(me)))
            XCTAssertFalse(ControlScope.permits(command, level: .readOnly, caller: .session(me)))
            XCTAssertFalse(ControlScope.permits(command, level: .full, caller: .intakeRunner(UUID())), "a runner starts nothing")
        }
        let options = FleetRequest.swarmOptions(project: UUID(), intake: nil)
        XCTAssertTrue(ControlScope.permits(options, level: .readOnly, caller: .session(me)), "a read")
        XCTAssertFalse(ControlScope.permits(options, level: .full, caller: .intakeRunner(UUID())))
    }
}
