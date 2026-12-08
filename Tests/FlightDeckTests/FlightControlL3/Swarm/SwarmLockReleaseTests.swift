import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// git, for a checkout whose files are all uncommitted, so that no lock is freed as committed.
private struct StubGit: CommandRunner {
    func run(executable: String, arguments: [String], cwd: URL, environment: [String: String],
             processGroup: Bool, onSpawn: (@Sendable (Int32) -> Void)?) async throws -> CommandResult {
        var out = ""
        if arguments.contains("rev-parse") { out = (CheckoutPath.real(cwd.path) ?? "") + "\n" }
        if arguments.contains("status") { out = ["a.txt", "b.txt", "c.txt"].map { " M \($0)\0" }.joined() }
        return CommandResult(stdout: Data(out.utf8), stderr: "", exitCode: 0)
    }
}

/// Two projects, each with a swarm, over the real lock service.
///
/// Nothing here runs a process. It has no `SessionStore.useSwarmService`, which builds the planning
/// service, and that asks every agent CLI on this Mac whether it is signed in.
///
/// BlueLake's claim on fx-1 is what each test ends or moves. The bystanders hold locks no test may
/// touch: GreenElk in the same swarm, and RedFox in the other project, on a task and a file with the
/// very names BlueLake's have.
@MainActor
private final class LockedSwarms {
    static let bystanders = ["b.txt GreenElk fx-2", "other:a.txt RedFox fx-1"]
    static let blueLakes = ["a.txt BlueLake fx-1", "stack:db BlueLake fx-1"]

    let root: URL
    let project: URL, other: URL
    let fakes = SwarmRig()
    let swarm: SwarmService
    let locks: LockService
    let id = UUID(), blue = UUID(), green = UUID(), red = UUID()
    /// The tabs, by name and project, and the projects that are on.
    private final class Tabs { var open: [UUID: (name: String, project: String)] = [:]; var off: Set<String> = [] }
    private let tabs = Tabs()
    var backend: FakeSwarmBackend { fakes.backend }
    var controller: SwarmController { swarm.controller(id: id)! }
    var agent: SwarmAgentRecord? { swarm.agentRecord(blue)?.1 }

    /// BlueLake is `state` and holds `task`. With no task it holds only what it locked by hand.
    init(_ state: SwarmAgentState, task: String?) async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("swarm-locks-\(UUID().uuidString)", isDirectory: true)
        project = root.appendingPathComponent("project", isDirectory: true)
        other = root.appendingPathComponent("other", isDirectory: true)
        for folder in [project, other] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        func agent(_ session: UUID, _ name: String, _ task: String?, _ state: SwarmAgentState = .working) -> SwarmAgentRecord {
            SwarmAgentRecord(session: session, agentName: name, block: SwarmFixtures.block(), lease: nil, task: task,
                             state: state, stateSince: SwarmFixtures.at)
        }
        func record(_ id: UUID, _ project: URL, _ agents: [SwarmAgentRecord]) -> SwarmRecord {
            SwarmRecord(id: id, project: project.path, cap: 2, poolCaps: [:], filter: .allReady, state: .paused,
                        agents: agents, createdAt: SwarmFixtures.at)
        }
        fakes.host.existing = [blue, green, red]
        fakes.backend.statuses = ["fx-1": TaskStatusReading(status: "in_progress", assignee: "BlueLake"),
                                  "fx-2": TaskStatusReading(status: "in_progress", assignee: "GreenElk")]
        fakes.store.save([record(id, project, [agent(blue, "BlueLake", task, state), agent(green, "GreenElk", "fx-2")]),
                          record(UUID(), other, [agent(red, "RedFox", "fx-1")])])
        let swarm = SwarmService(store: fakes.store, backend: fakes.backend, launcher: fakes.launcher, spawner: nil,
                                 host: fakes.host, registry: RoutingCapabilityRegistry([]), clock: nil,
                                 now: { [unowned fakes] in fakes.now })
        let inputs = LockService.Inputs(
            // As `SessionStore.lockService` has it, which LockWiringTests covers.
            managed: { [weak swarm] id in
                guard let swarm else { return nil }
                if let (record, agent) = swarm.agentRecord(id), record.state != .stopped, let task = agent.task {
                    return .init(holder: LockHolder(session: id, agentName: agent.agentName, task: task, lane: "main"), project: record.project)
                }
                return swarm.returnedAgent(id)
            },
            tab: { [tabs] in tabs.open[$0] }, working: { _ in false }, isEnabled: { [tabs] in !tabs.off.contains($0) },
            taskClosed: { [unowned fakes] task, _ in fakes.backend.statuses[task].map { $0.status == "closed" } }, denied: { _, _ in })
        locks = LockService(inputs: inputs, store: LockStore(root: root.appendingPathComponent("state")),
                            git: CheckoutGit(runner: StubGit()), clock: nil, now: { [unowned fakes] in fakes.now })
        self.swarm = swarm
        swarm.locks = locks
        for (id, name, project) in [(blue, "BlueLake", project), (green, "GreenElk", project), (red, "RedFox", other)] {
            tabs.open[id] = (name, project.path)
        }
        for folder in [project, other] { locks.prepare(project: folder.path) }
        await locks.settle()

        if task != nil { await edit("a.txt", as: blue) }
        await ask(WireLockRequest.Op.add, ["stack:db"], as: blue)
        await edit("b.txt", as: green)
        await edit("a.txt", as: red, in: other)
        let held = await held()
        XCTAssertEqual(held, (Self.bystanders + (task == nil ? ["stack:db BlueLake -"] : Self.blueLakes)).sorted(), "precondition")
    }

    /// Gives the swarms their controllers, as the app does once routing is known.
    func start() async {
        swarm.dependencies = SwarmDependencies(makeRouter: { [router = fakes.router] in router }, kinds: fakes.kinds,
                                               allocator: fakes.allocator, capacity: fakes.capacity)
        await swarm.settle()
    }

    func remove() async {
        await swarm.settle()
        await locks.settle()
        try? FileManager.default.removeItem(at: root)
    }

    func openTab(_ name: String) -> UUID {
        let id = UUID()
        tabs.open[id] = (name, project.path)
        fakes.host.existing.insert(id)
        return id
    }

    func closeTab(_ id: UUID) {
        tabs.open[id] = nil
        fakes.host.existing.remove(id)
    }

    func turnOff() async -> FlightControlOff.Report {
        await FlightControlOff(swarm: swarm, releaseLocks: { [locks] in locks.releaseAll(project: $0) }, stopObserving: { _ in },
                               setEnabled: { [tabs] in if $1 { tabs.off.remove($0) } else { tabs.off.insert($0) } }).run(project: project.path)
    }

    @discardableResult
    func ask(_ op: String, _ paths: [String], as session: UUID) async -> WireLockReply {
        await locks.handle(WireLockRequest(op: op, paths: paths), caller: .session(session))
    }

    @discardableResult
    func edit(_ path: String, as session: UUID, in folder: URL? = nil) async -> String {
        await ask(WireLockRequest.Op.edit, [(folder ?? project).path + "/" + path], as: session).status
    }

    /// Every lock there is: "[other:]<path> <agent> <task>".
    func held() async -> [String] {
        let list = await locks.handle(WireLockRequest(op: WireLockRequest.Op.list, all: true), caller: .human)
        return list.locks.map { lock in
            let prefix = lock.project == SwarmService.key(other.path) ? "other:" : ""
            return "\(prefix)\(lock.path) \(lock.agent) \(lock.task ?? "-")"
        }.sorted()
    }

    /// A hand-off of BlueLake's task, through the real driver and host.
    func handOff(_ result: Result<SessionRef, SpawnError>, records: Bool = true) async {
        let host = StoreHandoffHost(store: SessionStore(provider: nil, persistence: nil), commands: BrHandoffCommands(runner: UsageRecordingRunner()),
                                    logURL: root.appendingPathComponent("handoffs.jsonl"))
        host.locks = { [swarm] in swarm.locks }
        host.onHandedOff = { [swarm] done in
            guard records else { return }
            swarm.recordHandoff(project: done.task.project.path, from: done.old.id, to: done.new, block: done.block, lease: done.lease)
        }
        let old = AccountLease(pool: "codex-subs", account: UsageRefs.work)
        let planner = FakeHandoffPlanner(), spawner = FakeSwarmSpawner()
        let task = TaskRef(id: "fx-1", project: project), session = SessionRef(id: blue, agentName: "BlueLake")
        planner.requests[blue] = HandoffRequest(task: task, block: SwarmFixtures.block(), oldAgent: "BlueLake", oldSession: session,
                                                transcript: nil, reservedFiles: [], fromAccount: UsageRefs.work)
        fakes.leases("codex-subs", 1)
        spawner.results = [result]
        let driver = HandoffDriver(planner: planner, allocator: fakes.allocator, router: nil, spawner: spawner, host: host,
                                   settings: { HandoffSettings(confirm: false, deadline: 600) }, now: { [unowned self] in fakes.now })
        await driver.evaluate([SwarmAgentSnapshot(session: session, agentName: "BlueLake", block: SwarmFixtures.block(),
                                                  lease: old, task: task)])
        XCTAssertEqual(spawner.calls.count, 1)
        XCTAssertTrue(spawner.calls.first?.firstPrompt.contains("uncommitted work: a.txt.") == true, "its files, and not a token")
    }
}

/// How a claim ends, moves or stays, and exactly which file locks there are afterwards.
@MainActor
final class SwarmLockReleaseTests: XCTestCase {
    private func swarms(_ state: SwarmAgentState = .working, task: String? = "fx-1") async throws -> LockedSwarms {
        try await LockedSwarms(state, task: task)
    }

    private struct Case {
        var name: String
        /// BlueLake at the start.
        var state: SwarmAgentState = .working
        var task: String? = "fx-1"
        /// Its locks at the end: all of them, or none, unless it says otherwise.
        var left: [String] = []
        /// What its next edit is told, and the task it takes that lock for; nil: it takes none.
        var next = "unmanaged"
        var takesFor: String?
        var end: (LockedSwarms) async throws -> Void
    }

    private func run(_ cases: [Case], file: StaticString = #filePath, line: UInt = #line) async throws {
        for test in cases {
            let rig = try await swarms(test.state, task: test.task)
            try await test.end(rig)
            await rig.swarm.settle()
            let after = await rig.held()
            XCTAssertEqual(after, (test.left + LockedSwarms.bystanders).sorted(), test.name, file: file, line: line)
            let reply = await rig.edit("late.txt", as: rig.blue)
            XCTAssertEqual(reply, test.next, test.name, file: file, line: line)
            let late = await rig.held()
            let taken = test.takesFor.map { ["late.txt BlueLake \($0)"] } ?? []
            XCTAssertEqual(late, (test.left + taken + LockedSwarms.bystanders).sorted(), "\(test.name): its next edit", file: file, line: line)
            await rig.remove()
        }
    }

    private static let need = NeedSignal(kind: .credential, what: "a key", probe: nil)
    private static let kept = LockedSwarms.blueLakes

    /// The watcher no longer lists fx-1, and br says this about it.
    private static func watcherSees(_ status: String, _ assignee: String?) -> (LockedSwarms) async -> Void {
        { rig in
            await rig.start()
            rig.backend.statuses["fx-1"] = TaskStatusReading(status: status, assignee: assignee)
            await rig.controller.taskSetChanged(inProgress: ["fx-2"])
        }
    }

    /// BlueLake, idle, is given fx-9.
    private static func resume(_ rig: LockedSwarms) async {
        await rig.start()
        rig.backend.ready = [SwarmFixtures.task("fx-9", SwarmFixtures.block())]
        await rig.controller.resume()
        await rig.controller.settle()
    }

    // MARK: The claim ends

    func testEveryWayATaskEndsFreesItsLocks() async throws {
        try await run([
            Case(name: "closed", end: Self.watcherSees("closed", "BlueLake")),
            Case(name: "reopened", end: Self.watcherSees("open", nil)),
            Case(name: "taken over", end: Self.watcherSees("in_progress", "Someone")),
            Case(name: "need release") { rig in
                await rig.start()
                let released = await rig.controller.releaseForNeed(session: rig.blue, signal: Self.need, summary: "no key")
                XCTAssertTrue(released)
            },
            Case(name: "need release whose give-back fails") { rig in
                await rig.start()
                rig.backend.returnToOpenFails = ["fx-1"]
                await rig.controller.releaseForNeed(session: rig.blue, signal: Self.need, summary: "no key")
            },
            Case(name: "need release, the swarm stopped meanwhile") { rig in
                await rig.start()
                rig.backend.during = { [unowned rig] in if $0 == "comment fx-1" { rig.controller.stop(reason: "test") } }
                await rig.controller.releaseForNeed(session: rig.blue, signal: Self.need, summary: "no key")
                XCTAssertEqual(rig.backend.returned, ["fx-1"])
            },
            Case(name: "prompt failed", state: .idle, task: nil) { rig in
                rig.fakes.launcher.deliverFailures[rig.blue] = .composerTimeout
                rig.fakes.launcher.duringDeliver = { [unowned rig] _ in await rig.edit("a.txt", as: rig.blue) }
                await Self.resume(rig)
                XCTAssertEqual(rig.backend.returned, ["fx-9"])
            },
            Case(name: "prompt failed, the swarm stopped meanwhile", state: .idle, task: nil) { rig in
                rig.fakes.launcher.deliverFailures[rig.blue] = .composerTimeout
                rig.fakes.launcher.duringDeliver = { [unowned rig] _ in
                    await rig.edit("a.txt", as: rig.blue)
                    rig.controller.stop(reason: "test")
                }
                await Self.resume(rig)
                XCTAssertEqual(rig.backend.returned, ["fx-9"])
            },
            Case(name: "late claim", state: .idle, task: nil) { rig in
                rig.backend.during = { [unowned rig] call in
                    guard call == "claim fx-9" else { return }
                    await rig.ask(WireLockRequest.Op.add, ["stack:late"], as: rig.blue)
                    rig.controller.stop(reason: "test")
                }
                await Self.resume(rig)
                XCTAssertEqual(rig.backend.returned, ["fx-9"])
            },
            Case(name: "late claim, before its prompt", state: .idle, task: nil) { rig in
                rig.backend.during = { [unowned rig] call in
                    guard call == "detail fx-9" else { return }
                    await rig.edit("a.txt", as: rig.blue)
                    rig.controller.stop(reason: "test")
                }
                await Self.resume(rig)
                XCTAssertEqual(rig.backend.returned, ["fx-9"])
            },
            Case(name: "restart give-back", state: .starting) { rig in
                await rig.start()
                XCTAssertEqual(rig.backend.returned, ["fx-1"])
            },
            Case(name: "restart give-back on a later tick", state: .starting) { rig in
                rig.backend.statuses["fx-1"] = nil
                await rig.start()
                let unread = await rig.held()
                XCTAssertEqual(unread, (Self.kept + LockedSwarms.bystanders).sorted(), "not known to be over yet")
                rig.backend.statuses["fx-1"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
                await rig.controller.tick()
                XCTAssertEqual(rig.backend.returned, ["fx-1"])
            },
            Case(name: "reuse", state: .idle, task: nil, next: "ok", takesFor: "fx-9") { rig in
                await Self.resume(rig)
                XCTAssertEqual(rig.backend.claims.map(\.actor), ["BlueLake"])
            },
            // Its next edit is answered, so that it can be refused, and takes nothing.
            Case(name: "reclaim", next: "ok") { rig in
                await rig.start()
                let done = await rig.controller.reclaim(session: rig.blue, reason: "silent for 60 minutes")
                XCTAssertTrue(done)
            },
            Case(name: "reclaim, the swarm stopped meanwhile") { rig in
                await rig.start()
                rig.backend.onReturnToOpen = { [unowned rig] _ in rig.controller.stop(reason: "test") }
                let done = await rig.controller.reclaim(session: rig.blue, reason: "silent for 60 minutes")
                XCTAssertTrue(done)
            },
        ])
    }

    func testTurnOffFreesTheProjectsLocksAndNoOtherProjects() async throws {
        let rig = try await swarms()
        await rig.start()
        let report = await rig.turnOff()
        XCTAssertEqual(report.locksFreed, 3)
        XCTAssertEqual(Set(report.reopened), ["fx-1", "fx-2"])
        let after = await rig.held()
        XCTAssertEqual(after, ["other:a.txt RedFox fx-1"])
        await rig.remove()
    }

    /// The release takes the task back from its holder in br, and the swarm learns of it from the
    /// watcher. An edit in between still has a claim, and its lock goes when the claim does.
    func testADeliveryReclaimFreesTheTasksLocks() async throws {
        let rig = try await swarms()
        await rig.start()
        let br = MultiRunner()
        br.responses["br show fx-1"] = (#"[{"id":"fx-1","status":"in_progress","assignee":"BlueLake"}]"#, 0)
        br.responses["br update fx-1"] = ("", 0)
        let delivery = IntakeDelivery(runner: br, inject: { _, _, _ in true }, notice: { _, _ in true }, releaseLocks: { [rig] in
            rig.locks.releaseAll(task: $0, project: rig.project.path, reason: "task \($0) was taken back")
        })
        _ = await delivery.reclaim([.reclaim(bead: "fx-1", agent: "BlueLake", reason: "changed")], project: rig.project.path, intakeID: UUID())
        let freed = await rig.held()
        XCTAssertEqual(freed, LockedSwarms.bystanders)
        await rig.edit("late.txt", as: rig.blue)
        let retaken = await rig.held()
        XCTAssertEqual(retaken, (["late.txt BlueLake fx-1"] + LockedSwarms.bystanders).sorted())
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "open", assignee: nil)
        await rig.controller.taskSetChanged(inProgress: ["fx-2"])
        let after = await rig.held()
        XCTAssertEqual(after, LockedSwarms.bystanders)
        await rig.remove()
    }

    /// The task is another swarm's agent's now, and it is already at work.
    func testATakenOverTasksNewHolderKeepsItsLocks() async throws {
        let rig = try await swarms()
        let owl = rig.openTab("GreyOwl")
        await rig.start()
        let second = try XCTUnwrap(rig.swarm.launch(project: rig.project.path, cap: 1, poolCaps: [:],
                                                    filter: .intake(id: UUID(), tasks: ["fx-1"])))
        await rig.swarm.settle()
        rig.fakes.leases("codex-subs", 1)
        rig.fakes.launcher.createResults = [.success(SessionRef(id: owl, agentName: "GreyOwl"))]
        rig.backend.ready = [SwarmFixtures.task("fx-1", SwarmFixtures.block())]
        let controller = try XCTUnwrap(rig.swarm.controller(id: second.id))
        await controller.wake()
        await controller.tick()
        await controller.settle()
        XCTAssertEqual(rig.backend.statuses["fx-1"]?.assignee, "GreyOwl", "precondition")
        await rig.edit("c.txt", as: owl)

        await rig.controller.taskSetChanged(inProgress: ["fx-2"])
        let after = await rig.held()
        XCTAssertEqual(after, (["c.txt GreyOwl fx-1"] + LockedSwarms.bystanders).sorted())
        await rig.remove()
    }

    // MARK: The claim stays

    func testALiveClaimKeepsItsLocks() async throws {
        try await run([
            Case(name: "still in progress", left: Self.kept, next: "ok", takesFor: "fx-1", end: Self.watcherSees("in_progress", "BlueLake")),
            Case(name: "unreadable", left: Self.kept, next: "ok", takesFor: "fx-1") { rig in
                await rig.start()
                rig.backend.statuses["fx-1"] = nil
                await rig.controller.taskSetChanged(inProgress: ["fx-2"])
            },
            Case(name: "a tick", left: Self.kept, next: "ok", takesFor: "fx-1") { rig in
                await rig.start()
                await rig.controller.tick()
            },
            Case(name: "drain", left: Self.kept, next: "ok", takesFor: "fx-1") { rig in
                await rig.start()
                rig.controller.drain()
            },
            Case(name: "a need that could not be filed", left: Self.kept, next: "ok", takesFor: "fx-1") { rig in
                await rig.start()
                rig.backend.createNeedFails = true
                await rig.controller.releaseForNeed(session: rig.blue, signal: Self.need, summary: "no key")
            },
            Case(name: "a reclaim that is no longer due", left: Self.kept, next: "ok", takesFor: "fx-1") { rig in
                await rig.start()
                _ = await rig.controller.reclaim(session: rig.blue, reason: "silent for 60 minutes", stillDue: { false })
            },
            Case(name: "a reclaim br refused", left: Self.kept, next: "ok", takesFor: "fx-1") { rig in
                await rig.start()
                rig.backend.returnToOpenFails = ["fx-1"]
                _ = await rig.controller.reclaim(session: rig.blue, reason: "silent for 60 minutes")
            },
            Case(name: "a hand-off that failed", left: Self.kept, next: "ok", takesFor: "fx-1") { rig in
                await rig.start()
                await rig.handOff(.failure(.composerTimeout))
            },
            // Its agents keep their claims, and their uncommitted files, but nothing more is locked.
            Case(name: "stop", left: Self.kept) { rig in
                await rig.start()
                rig.controller.stop(reason: "test")
            },
            Case(name: "a claim that conflicts", state: .idle, task: nil) { rig in
                rig.backend.claimResults["fx-9"] = .conflict
                await Self.resume(rig)
            },
        ])
    }

    /// The relaunch adopts the agent, with its claim and its locks.
    func testAStopThenRelaunchKeepsTheLocks() async throws {
        try await run([Case(name: "relaunch", left: Self.kept, next: "ok", takesFor: "fx-1") { rig in
            await rig.start()
            rig.controller.stop(reason: "test")
            rig.fakes.now += 1
            let launched = try XCTUnwrap(rig.swarm.launch(project: rig.project.path, cap: 2, poolCaps: [:], filter: .allReady))
            await rig.swarm.settle()
            XCTAssertEqual(rig.swarm.agentRecord(rig.blue)?.0.id, launched.id)
            XCTAssertEqual(rig.agent?.marker, "adopted")
        }])
    }

    /// The claim goes back at once. The locks wait two minutes, in case the tab is opened again.
    func testAClosedTabsLocksGoAfterTwoMinutes() async throws {
        let rig = try await swarms()
        await rig.start()
        rig.closeTab(rig.blue)
        await rig.controller.tick()
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
        func sweep(_ seconds: Int) async { for _ in 0..<(seconds / 20) { rig.fakes.now += 20; await rig.locks.sweep() } }
        await sweep(120)
        let early = await rig.held()
        XCTAssertEqual(early, (Self.kept + LockedSwarms.bystanders).sorted())
        await sweep(20)
        let after = await rig.held()
        XCTAssertEqual(after, LockedSwarms.bystanders)
        await rig.remove()
    }

    // MARK: The claim moves, and begins

    func testAHandOffMovesTheLocks() async throws {
        for (name, records) in [("recorded", true), ("the swarm refused to record it", false)] {
            let rig = try await swarms()
            await rig.start()
            let owl = rig.openTab("GreyOwl")
            await rig.handOff(.success(SessionRef(id: owl, agentName: "GreyOwl")), records: records)
            let after = await rig.held()
            XCTAssertEqual(after, (["a.txt GreyOwl fx-1", "stack:db GreyOwl fx-1"] + LockedSwarms.bystanders).sorted(), name)
            guard records else { await rig.remove(); continue }
            let old = await rig.edit("late.txt", as: rig.blue)
            XCTAssertEqual(old, "unmanaged")
            let new = await rig.edit("a.txt", as: owl)
            XCTAssertEqual(new, "ok")
            let still = await rig.held()
            XCTAssertEqual(still, after)
            await rig.remove()
        }
    }

    /// Its first edit can come before its launch has finished.
    func testTheLocksBeginWithTheClaim() async throws {
        let rig = try await swarms(.idle, task: nil)
        var answers: [String] = []
        rig.fakes.launcher.duringDeliver = { [unowned rig] _ in answers.append(await rig.edit("a.txt", as: rig.blue)) }
        await Self.resume(rig)
        XCTAssertEqual(answers, ["ok"])
        let after = await rig.held()
        XCTAssertEqual(after, (["a.txt BlueLake fx-9"] + LockedSwarms.bystanders).sorted())
        await rig.remove()
    }

    // MARK: The claim goes before its locks do

    /// br is still being asked about the next agent's task.
    func testAnEditWhileTheNextAgentsTaskIsReadTakesNoLock() async throws {
        let rig = try await swarms()
        await rig.start()
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "closed", assignee: "BlueLake")
        var answers: [String] = []
        rig.backend.onStatus = { [unowned rig] in if $0 == "fx-2" { answers.append(await rig.edit("late.txt", as: rig.blue)) } }
        await rig.controller.taskSetChanged(inProgress: [])
        XCTAssertEqual(answers, ["unmanaged"])
        let after = await rig.held()
        XCTAssertEqual(after, LockedSwarms.bystanders)
        await rig.remove()
    }

    /// The agent still holds its task while br takes it back, so the file it edits then is freed, and
    /// listed, with the rest. One it edits while the comment is written takes no lock.
    func testEditsDuringAReclaim() async throws {
        let rig = try await swarms()
        await rig.start()
        var answers: [String] = []
        rig.backend.during = { [unowned rig] call in
            if call == "open fx-1" { answers.append(await rig.edit("during.txt", as: rig.blue)) }
            if call == "comment fx-1" { answers.append(await rig.edit("after.txt", as: rig.blue)) }
        }
        _ = await rig.controller.reclaim(session: rig.blue, reason: "silent for 60 minutes")
        XCTAssertEqual(answers, ["ok", "ok"])
        let after = await rig.held()
        XCTAssertEqual(after, LockedSwarms.bystanders)
        XCTAssertEqual(rig.backend.comments.map(\.text), [
            "Returned by Flight Deck: BlueLake was silent for 60 minutes. Its tab is still open."
                + "\n\nThese files may hold its uncommitted work:\n- a.txt\n- during.txt",
        ])
        await rig.remove()
    }

    // MARK: An agent whose task was returned

    /// It may wake and go on. It must not edit, or commit, what another agent has.
    func testAReturnedAgentIsRefusedWhatOthersHold() async throws {
        let rig = try await swarms()
        await rig.start()
        _ = await rig.controller.reclaim(session: rig.blue, reason: "silent for 60 minutes")
        func answers() async -> [String] {
            let edit = await rig.edit("b.txt", as: rig.blue)
            let commit = await rig.ask(WireLockRequest.Op.check, ["b.txt"], as: rig.blue).status
            return [edit, commit]
        }
        for state in [SwarmState.paused, .draining] {
            if state == .draining { rig.controller.drain() }
            XCTAssertEqual(rig.swarm.record(id: rig.id)?.state, state)
            let refused = await answers()
            XCTAssertEqual(refused, ["held", "held"], "\(state)")
        }
        rig.controller.stop(reason: "test")
        let stopped = await answers()
        XCTAssertEqual(stopped, ["unmanaged", "ok"])
        let after = await rig.held()
        XCTAssertEqual(after, LockedSwarms.bystanders)
        await rig.remove()
    }
}
