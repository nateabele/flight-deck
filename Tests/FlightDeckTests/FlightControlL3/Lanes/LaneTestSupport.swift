import IntakeKit
import XCTest
@testable import FlightDeck

/// Real git with the test's own HOME, counted, and held on demand.
final class LaneGitRunner: CommandRunner, @unchecked Sendable {
    private let lock = NSLock()
    private let home: String
    private var asked: [[String]] = []
    private var held: @Sendable (String) -> Bool = { _ in false }
    private var failing: @Sendable ([String]) -> Bool = { _ in false }
    private var paused: @Sendable ([String]) -> Bool = { _ in false }

    init(home: String) { self.home = home }

    var calls: [[String]] { lock.withLock { asked } }
    func forget() { lock.withLock { asked = [] } }
    /// Git hangs in the folders that `which` names.
    /// Git does not answer to the calls that `which` names.
    func fail(_ which: @escaping @Sendable ([String]) -> Bool) { lock.withLock { failing = which } }
    func hold(_ which: @escaping @Sendable (String) -> Bool) { lock.withLock { held = which } }
    /// The calls that `which` names wait (here, before git starts) until it says no.
    func pause(_ which: @escaping @Sendable ([String]) -> Bool) { lock.withLock { paused = which } }

    func run(executable: String, arguments: [String], cwd: URL, environment: [String: String],
             processGroup: Bool, onSpawn: (@Sendable (Int32) -> Void)?) async throws -> CommandResult {
        lock.withLock { asked.append(arguments) }
        while lock.withLock({ held(cwd.path) || paused(arguments) }) { try await Task.sleep(nanoseconds: 5_000_000) }
        if lock.withLock({ failing(arguments) }) { throw CocoaError(.fileReadUnknown) }
        var environment = environment
        environment["HOME"] = home
        environment["XDG_CONFIG_HOME"] = nil
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        return try await SystemCommandRunner().run(executable: executable, arguments: arguments, cwd: cwd, environment: environment,
                                                   processGroup: processGroup, onSpawn: onSpawn)
    }
}

/// The setup commands a lane ran, by script.
@MainActor
final class FakeLaneSetup {
    private(set) var started: [(command: String, lane: LaneRef)] = []
    private(set) var cancelled: [UUID] = []
    private(set) var runs: [UUID] = []
    /// What a run answers; `outcome` unless it is named here.
    var states: [UUID: GateRunner.State] = [:]
    var outcome = GateRunner.State.finished(0)

    var setup: LaneKeeper.Setup {
        LaneKeeper.Setup(
            start: { [unowned self] command, lane in
                started.append((command, lane))
                let run = UUID()
                runs.append(run)
                states[run] = outcome
                return run
            },
            state: { [unowned self] in states[$0] ?? .interrupted },
            cancel: { [unowned self] in cancelled.append($0); if states[$0] == .running { states[$0] = .interrupted } },
            log: { URL(fileURLWithPath: "/runs/\($0.uuidString)/log") },
            pause: { try? await Task.sleep(nanoseconds: 2_000_000) })
    }
}

/// Swarms that may take lanes: a real repository and real worktrees, with fakes for br, the tabs and the
/// setup command, and a reconciler over a scripted task graph.
@MainActor
final class LaneRig {
    let rig = SwarmRig()
    let root: URL
    let runner: LaneGitRunner
    let setup = FakeLaneSetup()
    var project: String { root.path + "/repo" }
    var readiness = LaneReadiness.ready(LaneSettings(gate: "true"))
    private(set) var settingsAsked = 0
    var graph = GraphSnapshot()
    var intakes: [ReleasedIntakeRef] = []
    var titles: [UUID: String] = [:]
    /// Each `onWorktreeReady`.
    private(set) var ready: [String] = []
    private(set) var service: SwarmService!
    private(set) var visibility: LaneVisibility!
    private(set) var reconciler: SwarmReconciler!
    var patience: Duration = .seconds(20)
    var limit: Duration = .seconds(600)
    /// The person set up branches although the agents use worktrees of their own.
    var usesBranchesAnyway = false
    /// Without lanes at all, as before them.
    var hasLanes = true

    init() throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("lane-rig-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made.appendingPathComponent("home"), withIntermediateDirectories: true)
        // As a swarm's record spells it.
        root = URL(fileURLWithPath: SwarmService.key(made.path))
        runner = LaneGitRunner(home: root.path + "/home")
        rig.leases("codex-subs", 12)
    }

    func start() async throws {
        try Data("[user]\n\tname = t\n\temail = t@t\n".utf8).write(to: root.appendingPathComponent("home/.gitconfig"))
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        try await git("init", "-q", "-b", "main", in: project)
        try await commit("first", in: project)
        relaunch()
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    /// A new app over what the last one saved.
    func relaunch() {
        service = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: nil, host: rig.host,
                               registry: RoutingCapabilityRegistry([]), clock: nil, now: { [rig] in rig.now })
        let environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        let git = LandingGit(runner: runner, environment: { environment })
        visibility = LaneVisibility(root: rig.store.root, git: git, now: { [rig] in rig.now },
                                    branchGit: BranchGit(runner: runner, environment: { environment }))
        let trash = root.appendingPathComponent("trash")
        if hasLanes { service.laneKeeper = LaneKeeper(
            worktrees: LaneWorktree(runner: runner, loginPath: { nil }, trash: { url in
                try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)"))
            }),
            git: git,
            settings: { [unowned self] _ in settingsAsked += 1; return readiness },
            setup: setup.setup,
            laneStarted: { [visibility = visibility!] in visibility.laneStarted(project: $0) },
            hasOwnWorktrees: { [unowned self] in service.ownWorktrees?.holdsBack($0, ProjectSettings(lanesBesideWorktrees: usesBranchesAnyway)) == true },
            limit: limit) }
        if hasLanes {
            let look = OwnWorktreesLook(runner: runner, environment: { environment })
            service.ownWorktrees = OwnWorktreesWatch(look: { await look.run($0) }, find: { await look.folders(of: $0, in: $1) }, now: { [rig] in rig.now })
        }
        if hasLanes { service.laneCode = LaneCode(visibility: visibility, swarms: { [weak service = service!] in service?.records(forProject: $0) ?? [] },
                                    patience: patience) }
        service.isClosed = { [unowned self] task, _ in graph.beads[task]?.status == "closed" }
        service.intakeTitle = { [unowned self] in titles[$0] }
        service.onWorktreeReady = { [unowned self] in ready.append($1) }
        service.dependencies = SwarmDependencies(makeRouter: { [router = rig.router] in router }, kinds: rig.kinds,
                                                 allocator: rig.allocator, capacity: rig.capacity)
        reconciler = SwarmReconciler(
            inputs: .init(
                intakes: { [unowned self] in intakes },
                graph: { [unowned self] key in key == SwarmService.key(project) ? graph : otherGraphs[key] },
                service: { [unowned self] in service },
                launch: { [unowned self] intake, members in
                    launches.append(intake.id)
                    await service.readOwnWorktrees(project: intake.project, startingFor: intake.id)
                    return service.launch(project: intake.project, cap: 2, poolCaps: [:], filter: .intake(id: intake.id, tasks: members)) == nil
                        ? "launch_failed" : nil
                },
                waveWidth: { _, _ in nil }, backfill: { _, _ in }),
            store: ReconcilerStateStore(root: rig.store.root), clock: nil, now: { [rig] in rig.now })
        service.laneCode?.onLate = { [weak reconciler = reconciler!] in reconciler?.trigger() }
    }

    /// The other projects' graphs, by key.
    var otherGraphs: [String: GraphSnapshot] = [:]
    private(set) var launches: [UUID] = []

    // MARK: Steps

    /// A pass, and all that follows from it.
    func pass() async {
        rig.now += 21
        await reconciler.pass()
        await settle()
    }

    /// Whether `body` ends within `seconds`. It goes on after that.
    func ends(within seconds: Double, _ body: @escaping @MainActor () async -> Void) async -> Bool {
        let (ends, end) = AsyncStream.makeStream(of: Bool.self)
        Task { await body(); end.yield(true) }
        let timer = Task { try? await Task.sleep(for: .seconds(seconds)); end.yield(false) }
        defer { timer.cancel() }
        for await ended in ends { return ended }
        return false
    }

    /// The app was quit right after the swarm ended, before its lane was removed.
    func quitAfterTheEnd(of swarm: SwarmRecord) {
        var saved = rig.store.load()
        for i in saved.indices where saved[i].id == swarm.id {
            saved[i].state = .stopped; saved[i].stopCause = .finished; saved[i].hold = nil; saved[i].banner = nil
            for j in saved[i].agents.indices { saved[i].agents[j].state = .done; saved[i].agents[j].task = nil }
        }
        rig.store.save(saved)
        relaunch()
    }

    /// As a build from before lanes writes the file: it keeps `lane` and drops the rest.
    func saveAsAnOlderBuild() {
        var saved = rig.store.load()
        for i in saved.indices {
            saved[i].laneIndex = nil; saved[i].laneNote = nil; saved[i].laneMade = nil; saved[i].setupRun = nil; saved[i].hold = nil
        }
        rig.store.save(saved)
        relaunch()
    }

    /// The service's clock beat, and all that follows.
    func tick() async {
        for record in service.allRecords { await service.controller(id: record.id)?.tick() }
        await settle()
    }

    /// What never ends must fail its test, and not hold up all the others.
    func settle(file: StaticString = #filePath, line: UInt = #line) async {
        let (ends, end) = AsyncStream.makeStream(of: Bool.self)
        let work = Task {
            await reconciler.settle()
            await service.settle()
            await service.laneCode?.settle()
            end.yield(true)
        }
        let timer = Task { try? await Task.sleep(for: .seconds(60)); end.yield(false) }
        defer { work.cancel(); timer.cancel() }
        for await ended in ends {
            if !ended { XCTFail("something is still running after a minute", file: file, line: line) }
            return
        }
    }

    /// An intake with these tasks, open and ready unless the graph says otherwise.
    @discardableResult
    func release(_ tasks: [String], title: String) -> ReleasedIntakeRef {
        for task in tasks { open(task) }
        let ref = ReleasedIntakeRef(id: UUID(), project: SwarmService.key(project), releasedAt: rig.now.addingTimeInterval(Double(intakes.count)),
                                    idMap: Dictionary(uniqueKeysWithValues: tasks.map { ("n-\($0)", $0) }))
        titles[ref.id] = title
        intakes.append(ref)
        return ref
    }

    /// In the graph, and in what br calls ready when nothing open holds it.
    func open(_ task: String, after prerequisites: [String] = []) {
        graph.beads[task] = BeadSnapshot(id: task, title: "Task \(task)", status: "open")
        for prerequisite in prerequisites { graph.edges.insert(DepEdge(dependent: task, dependency: prerequisite)) }
        rig.backend.statuses[task] = TaskStatusReading(status: "open", assignee: nil)
        let holding = graph.edges.filter { $0.dependent == task }.contains { graph.beads[$0.dependency]?.status != "closed" }
        rig.backend.ready.removeAll { $0.id == task }
        if !holding { brReady(task) }
    }

    func brReady(_ task: String) { rig.backend.ready.append(SwarmFixtures.task(task, SwarmFixtures.block(pinned: true))) }

    /// br and the graph say closed. No agent or watcher has told the swarm.
    func close(_ task: String) {
        rig.backend.statuses[task] = TaskStatusReading(status: "closed", assignee: rig.backend.statuses[task]?.assignee)
        graph.beads[task, default: BeadSnapshot(id: task, title: "Task \(task)", status: "closed")].status = "closed"
        rig.backend.ready.removeAll { $0.id == task }
    }

    /// Observe sees that the closed tasks are no longer in progress.
    func observe() async {
        let working = rig.backend.statuses.filter { $0.value.status == "in_progress" }.map(\.key)
        for record in service.allRecords { await service.controller(id: record.id)?.taskSetChanged(inProgress: Set(working)) }
        await settle()
    }

    /// The project's agents gave each of these tasks a worktree of its own, last used `days` ago.
    func giveWorktrees(_ tasks: [String], days: Double = 0) async throws {
        for task in tasks {
            let folder = project + "/.worktrees/\(task)"
            try await git("worktree", "add", "-q", folder, "-b", "task/\(task)", in: project)
            let date = "\(Int(Date().timeIntervalSince1970 - days * 86_400)) +0000"
            let out = try await SystemCommandRunner().run(
                executable: "git", arguments: ["commit", "-q", "--allow-empty", "-m", task], cwd: URL(fileURLWithPath: folder),
                environment: ["PATH": "/usr/bin:/bin", "HOME": root.path + "/home", "GIT_CONFIG_NOSYSTEM": "1", "GIT_COMMITTER_DATE": date],
                processGroup: false, onSpawn: nil)
            XCTAssertEqual(out.exitCode, 0, out.stderr)
        }
        try writeStore(tasks)
    }

    /// The file that br keeps beside its database.
    func writeStore(_ tasks: [String]) throws {
        try FileManager.default.createDirectory(atPath: project + "/.beads", withIntermediateDirectories: true)
        try Data(tasks.map { "{\"id\":\"\($0)\",\"status\":\"open\"}\n" }.joined().utf8).write(to: URL(fileURLWithPath: project + "/.beads/issues.jsonl"))
    }

    func swarm(_ intake: ReleasedIntakeRef) throws -> SwarmRecord { try XCTUnwrap(service.record(project: project, intake: intake.id)) }
    var claimed: [String] { rig.backend.claims.map(\.task) }
    func why(_ task: String) -> String { reconciler.why(task: task, project: project).line }
    func log(_ swarm: SwarmRecord) -> [String] { rig.store.log(swarm: swarm.id).map(\.detail) }
    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    /// Two intakes: A takes the main checkout with `a`, then B starts beside it with `b`.
    func two(_ a: [String] = ["a1"], _ b: [String] = ["b1"]) async throws -> (a: ReleasedIntakeRef, b: ReleasedIntakeRef) {
        let first = release(a, title: "Search")
        await pass()
        let second = release(b, title: "Über History!")
        await pass()
        await pass()
        return (first, second)
    }

    @discardableResult
    func git(_ arguments: String..., in folder: String) async throws -> String {
        let out = try await LaneGitRunner(home: root.path + "/home").run(
            executable: "git", arguments: arguments, cwd: URL(fileURLWithPath: folder),
            environment: ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }, processGroup: false, onSpawn: nil)
        guard out.exitCode == 0 else {
            throw NSError(domain: "git", code: Int(out.exitCode), userInfo: [NSLocalizedDescriptionKey: "\(arguments): \(out.stderr)"])
        }
        return String(decoding: out.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    func commit(_ name: String, in folder: String) async throws -> String {
        try Data(name.utf8).write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).swift"))
        try await git("add", "-A", in: folder)
        try await git("commit", "-q", "-m", name, in: folder)
        return try await git("rev-parse", "HEAD", in: folder)
    }
}
