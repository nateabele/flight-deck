import FleetKit
import Foundation
import IntakeKit

/// Flight Control on a server: the app's own swarm, lanes, locks and landings, with jobs in a mailbox in place of
/// tabs, and this loop in place of the app around them.
///
/// The app gives a branch lane to a whole intake, and its agents share it. Here the work of one plan has to run in
/// parallel and land piece by piece, so each worker gets a lane of its own: a swarm of one, whose task list this
/// class fills. A task counts as a wave, so the landing service merges it, tests it and brings it to main as soon
/// as its worker is done, and the lane takes nothing new until then.
@MainActor
final class Factory {
    struct Options {
        var project: String
        var state: URL
        var cap = 3
        var br = "br"
        /// Given on the command line, they are approved by that. Otherwise `.flightdeck/lanes.json` has them.
        var settings: LaneSettings?
        /// Approves the commands that are in that file now.
        var approves = false
        var agent: AgentID = .claude
        var model = "default"
        /// Only these, and what is filed for them; nil: every open task.
        var tasks: Set<String>?
        /// False: nothing new is started, and what is closed is landed.
        var startsWork = true
        /// Returns when only a person can go on. Otherwise it waits for them.
        var endsWhenStuck = false
        /// Goes on when all is done, for the tasks that somebody will file.
        var staysOpen = false
        var staleAfter: TimeInterval = 45 * 60
    }

    enum Outcome: Int32 { case finished = 0, stuck = 3, stopped = 130 }
    struct Failure: Error, LocalizedError { let text: String; init(_ text: String) { self.text = text }; var errorDescription: String? { text } }

    /// In a lane's task list while there may be more for it. No task has this id, and one that br does not list
    /// is not closed, so the lane waits (`SwarmPlanner.ending`) in place of ending and being removed.
    private static let more = "fd-factory-more"
    /// After this many failed attempts a person has to look.
    private static let mostFailures = 3
    private static let anchor = UUID(uuidString: "FD000000-0000-0000-0000-000000000000")!

    let options: Options
    let project: String
    private let url: URL
    private(set) var state: FactoryState
    private let mailbox: Mailbox
    private let host: FactoryHost
    private let clock = WatchClock()
    private let backend: BrSwarmBackend
    private let runner = SystemFlywheelProcessRunner()
    private let service: SwarmService
    private let locks: LockService
    private let visibility: LaneVisibility
    private let landings: LandingService
    private let integrator: FactoryIntegrator
    private let reader: GraphReader
    private(set) var graph: GraphSnapshot?
    private var graphAt = Date.distantPast
    private var graphStamp = ""
    private var landing: Task<Void, Never>?
    private var started: Set<String> = []
    private var said: [String: String] = [:]
    private var landedBefore: Set<String> = []
    private var stuckSince: Date?
    private let lock: Int32

    init(_ options: Options) throws {
        var options = options
        options.project = SwarmService.key(options.project)
        self.options = options
        project = options.project
        url = URL(fileURLWithPath: project, isDirectory: true)
        let root = options.state
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Two of them would claim, land and write the same files.
        lock = open(root.appendingPathComponent("lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw Failure("another fd-factory runs this project (\(root.path))") }
        state = try FactoryState.load(root)
        mailbox = try Mailbox(state: root)
        host = FactoryHost(mailbox: mailbox)
        backend = BrSwarmBackend(runner: runner, brPath: options.br)
        reader = GraphReader(runner: SystemCommandRunner(), brPath: options.br, environment: ProcessInfo.processInfo.environment)
        let git = LandingGit()
        visibility = LaneVisibility(root: root, git: git)
        service = SwarmService(store: SwarmStore(root: root), backend: backend, launcher: host, spawner: nil, host: host,
                               registry: RoutingCapabilityRegistry(), clock: clock)

        weak var weakSelf: Factory?
        let readiness: (String) -> LaneReadiness = { _ in weakSelf?.readiness() ?? .notSetUp }
        locks = LockService(
            inputs: .init(managed: { _ in nil }, tab: { _ in nil }, working: { [host] in host.isAgentWorking($0) }, isEnabled: { _ in true },
                          lanes: { [weak service] in service?.lanes(project: $0) ?? [] },
                          taskClosed: { [backend] task, project in
                              await backend.status(task, project: URL(fileURLWithPath: project, isDirectory: true)).map { $0.status == "closed" }
                          },
                          denied: { _, _ in },
                          isLanding: { weakSelf?.landings.usesStack($0) ?? false },
                          halfLanding: { weakSelf?.landings.halfLanding($0) ?? [] }),
            store: LockStore(root: root), git: CheckoutGit(), clock: clock)
        service.locks = locks
        // The lane's worktree is clean and its branch is on main by then. A server has no Trash to look into.
        let worktrees = LaneWorktree(trash: { try FileManager.default.removeItem(at: $0) })
        let environment: () async -> [String: String] = { GateRunner.environment(base: await LandingGit.loginEnvironment(), shims: nil) }
        service.laneKeeper = LaneKeeper(
            worktrees: worktrees, git: git, settings: readiness,
            setup: .live(gates: GateRunner(root: root.appendingPathComponent("lane-setup", isDirectory: true), limit: 3_600), environment: environment),
            laneStarted: { [visibility] in visibility.laneStarted(project: $0) })
        service.laneCode = LaneCode(visibility: visibility, swarms: { [weak service] in service?.records(forProject: $0) ?? [] })
        service.reservationsLookup = { [weak locks] in locks?.held(project: $0) }
        service.sendText = { [host] text, session in host.mailbox.note(text, session: session) ? nil : "its job is over" }
        service.turnEvidence = { [host] session, _ in host.working[session] == nil ? .notStarted : .started }
        service.intakeTitle = { id in weakSelf?.state.lanes.first { $0.id == id }.map { "lane \($0.number)" } }
        service.isClosed = { task, _ in weakSelf?.graph?.beads[task].map { IntakeDisplayStatus.isClosed($0.status) } ?? false }
        service.onWorktreeReady = { [weak locks] in locks?.prepare(project: $0, root: $1) }

        landings = LandingService(
            swarms: service,
            inputs: .init(
                settings: readiness,
                graph: { _ in weakSelf?.graph },
                closedWaves: { lane, _, also in weakSelf?.closedWaves(lane, also: also) },
                owners: { _ in weakSelf?.state.tasks.mapValues(\.lane) ?? [:] },
                reach: { _ in .planned },
                closed: { [visibility] in visibility.closed(project: $0) },
                unread: { [visibility] in await visibility.unread($1, project: $0) },
                message: { [host] in host.mailbox.note($1, session: $0) },
                alert: { _, _, title, body in weakSelf?.say("\(title): \(body)") },
                environment: environment,
                mayManage: { _, _ in true },
                path: { _ in weakSelf?.project },
                home: { _ in weakSelf?.project },
                lastBlock: { _ in nil }),
            git: git, gates: GateRunner(root: root.appendingPathComponent("landing-tests", isDirectory: true)), locks: locks, checkout: CheckoutGit(),
            worktrees: worktrees, store: LandingStore(root: root), clock: nil)
        integrator = FactoryIntegrator(mailbox: mailbox)
        integrator.landings = landings
        landings.helper = integrator
        weakSelf = self
        wire()
    }

    private func wire() {
        host.gate = { [weak self] in self?.settings()?.gate }
        host.agents = { [weak self] in self?.state.agents ?? [] }
        host.tell = { [weak self] in self?.say("\($0): \($1)") }
        host.newAgent = { [weak self] worktree in
            guard let self else { return .init(id: UUID(), name: "agent", worktree: worktree) }
            state.agentCount += 1
            let agent = FactoryState.Agent(id: UUID(), name: "agent-\(state.agentCount)", worktree: worktree)
            state.agents.append(agent)
            save()
            return agent
        }
        host.prompt = { [weak self] in await self?.job(for: $0, session: $1) }
        integrator.sentBack = { [weak self] in self?.state.sentBack[$0] ?? 0 }
        integrator.tasks = { [weak self] run in
            guard let self else { return [] }
            return state.tasks.filter { $0.value.lane == run.intake && run.waves.contains($0.value.order) }.map(\.key).sorted()
        }
        integrator.note = { [weak self] tasks, failures in
            guard let self else { return }
            for task in tasks { state.sentBack[task, default: 0] += 1 }
            save()
            graphAt = .distantPast
            say("sent back: \(tasks.joined(separator: ", ")) (\(failures.isEmpty ? "the tests fail" : "\(failures.count) failed: " + failures.prefix(5).joined(separator: ", ")))")
        }
    }

    // MARK: Settings

    private func settings() -> LaneSettings? {
        switch readiness() { case .ready(let s), .needsApproval(let s): s; case .notSetUp, .invalid: nil }
    }

    private func readiness() -> LaneReadiness {
        if let settings = options.settings { return LaneReadiness.of(.loaded(settings), approved: settings.commandDigest) }
        return LaneReadiness.of(LaneSettingsStore().load(project: url), approved: state.approved)
    }

    // MARK: Tasks and lanes

    private func isClosed(_ task: String) -> Bool { graph?.beads[task].map { IntakeDisplayStatus.isClosed($0.status) } ?? false }

    /// Every task that is this run's: not a gate that waits for a person, and not one that was given up on.
    private func isMine(_ bead: BeadSnapshot) -> Bool {
        !TaskGate.isGate(bead) && (options.tasks?.contains(bead.id) ?? true || state.tasks[bead.id] != nil || bead.labels.contains("landing-fix"))
    }

    private func closedWaves(_ lane: UUID, also: Set<String>) -> [Int: Set<String>]? {
        guard graph != nil else { return nil }
        guard lane != Self.anchor else { return [:] }
        return state.tasks.reduce(into: [:]) { waves, task in
            if task.value.lane == lane, also.contains(task.key) || isClosed(task.key) { waves[task.value.order] = [task.key] }
        }
    }

    private func record(_ lane: UUID) -> SwarmRecord? { service.allRecords.last { $0.intake == lane } }

    /// Gives each lane that has nothing to do one task. Only one: what a lane holds no other can take, and
    /// nobody knows which will be free first.
    private func assign() {
        guard let graph else { return }
        while state.lanes.count < options.cap { state.lanes.append(.init(id: UUID(), number: state.lanes.count + 1)) }
        let mine = graph.beads.values.filter(isMine)
        let open = mine.filter { !IntakeDisplayStatus.isClosed($0.status) && state.blocked[$0.id] == nil }
        var ready = options.startsWork ? open.filter { state.tasks[$0.id] == nil && ReconcilePlanner.isReady($0.id, in: graph) }.sorted { $0.id < $1.id } : []
        // Work that is not ready may become so. What is given up on, or waits for that, never does by itself.
        let mayComeMore = options.staysOpen || options.startsWork && open.contains { state.tasks[$0.id] == nil && !waitsForever($0.id, graph) }

        func holds(_ lane: FactoryState.Lane) -> [String] {
            state.tasks.filter { $0.value.lane == lane.id }.sorted { $0.value.order < $1.value.order }.map(\.key)
        }
        func isAtWork(_ held: [String]) -> Bool { held.contains { !isClosed($0) && state.blocked[$0] == nil } }
        var atWork = state.lanes.filter { isAtWork(holds($0)) }.count, isOneFree = false
        for lane in state.lanes {
            let now = record(lane.id)
            var held = holds(lane)
            let isBusy = isAtWork(held)
            // From the close on, not from when its landing begins: what is sent back needs the lane, and the slot
            // that a next task would have.
            let isLanding = now.flatMap { landings.view($0.id) } != nil
                || now.map { $0.state != .stopped } == true && held.contains { isClosed($0) && !state.landed.contains($0) && state.blocked[$0] == nil }
            if !isBusy, !isLanding, atWork < options.cap, let i = ready.firstIndex(where: { mayTake($0.id, now, graph) }) {
                let task = ready.remove(at: i).id
                state.tasks[task] = .init(lane: lane.id, order: (state.tasks.values.filter { $0.lane == lane.id }.map(\.order).max() ?? 0) + 1)
                save()
                held.append(task)
                atWork += 1
            } else if !isBusy, !isLanding { isOneFree = true }
            var members = held.filter { state.blocked[$0] == nil }
            if mayComeMore || held.contains(where: { state.blocked[$0] != nil }) { members.append(Self.more) }
            let hasOpenTask = held.contains { !isClosed($0) && state.blocked[$0] == nil }
            guard let now, now.state != .stopped else {
                if hasOpenTask, service.launch(project: project, cap: 1, poolCaps: [:], filter: .intake(id: lane.id, tasks: members)) == nil {
                    sayOnce("launch \(lane.number)", "lane \(lane.number) could not be started")
                }
                continue
            }
            service.setMembers(swarm: now.id, tasks: members, waitingOn: [], autoCap: nil)
            // A parked lane ends or works only once it is awake.
            if now.state == .idle, hasOpenTask || !members.contains(Self.more) { service.wake(swarm: now.id) }
        }
        // Landings go one after another, so a lane may wait long for its own. Its worker does not: it gets a lane
        // more, up to twice as many as there are workers.
        if !isOneFree, atWork < options.cap, state.lanes.count < 2 * options.cap, ready.contains(where: { mayTake($0.id, nil, graph) }) {
            state.lanes.append(.init(id: UUID(), number: state.lanes.count + 1))
            save()
        }
    }

    /// The code of everything it builds on is in the lane's folder, or will be: a new lane is cut from main.
    private func mayTake(_ task: String, _ record: SwarmRecord?, _ graph: GraphSnapshot) -> Bool {
        let needs = graph.edges.filter { $0.dependent == task }.map(\.dependency)
        guard let record, record.state != .stopped else {
            return needs.allSatisfy { need in state.tasks[need] == nil || state.landed.contains(need) }
        }
        return needs.isEmpty || record.hasWorktree && service.waitsForCode(task, swarm: record.id) == nil
    }

    private func waitsForever(_ task: String, _ graph: GraphSnapshot, _ seen: Set<String> = []) -> Bool {
        guard !seen.contains(task) else { return true }
        return graph.edges.contains { edge in
            guard edge.dependent == task, let need = graph.beads[edge.dependency], !IntakeDisplayStatus.isClosed(need.status) else { return false }
            return state.blocked[need.id] != nil || TaskGate.isGate(need) || waitsForever(need.id, graph, seen.union([task]))
        }
    }

    // MARK: Prompts

    private func job(for task: String, session: UUID) async -> Mailbox.Job? {
        guard let detail = await backend.taskDetail(task, project: url), let agent = state.agents.first(where: { $0.id == session }) else { return nil }
        let block = await backend.block(of: task, project: url)
        let branch = service.allRecords.last { $0.checkout == agent.worktree }?.laneRef?.branch
        let comments = await comments(on: task)
        return .init(id: "\(task)-\(agent.name)", kind: .task, task: task, title: detail.title, project: project, worktree: agent.worktree, branch: branch,
                     prompt: FactoryPrompt.text(detail, worktree: agent.worktree, branch: branch, gate: settings()?.gate, comments: comments,
                                                sentBack: state.sentBack[task] ?? 0),
                     agent: block?.agent.rawValue, model: block?.model, knobs: block?.knobs, createdAt: Date(), session: session, agentName: agent.name,
                     before: mailbox.lastWorker(on: task))
    }

    private func comments(on task: String) async -> [String] {
        struct Comment: Decodable { var text: String? }
        guard let out = try? await runner.run(options.br, ["comments", "list", task, "--json"], cwd: project), out.exitCode == 0,
              let all = try? JSONDecoder().decode([Comment].self, from: Data(out.stdout.utf8)) else { return [] }
        return all.compactMap(\.text)
    }

    // MARK: The loop

    /// Works until every task is closed and on main.
    func run() async throws -> Outcome {
        try await prepare()
        service.dependencies = SwarmDependencies(makeRouter: { [block = defaultBlock] in FactoryRouter(block: block) }, kinds: KindRegistryStore(),
                                                 allocator: FactoryCapacity(), capacity: FactoryCapacity(), pools: FactoryCapacity())
        await service.releaseRestored()
        landedBefore = landedTasks
        // The first live swarm of a project works in its main checkout. This one takes that place, and does
        // nothing, so that every lane gets a branch.
        if service.liveRecord(project: project, intake: Self.anchor) == nil,
           let anchor = service.launch(project: project, cap: 1, poolCaps: [:], filter: .intake(id: Self.anchor, tasks: [Self.more])) {
            service.pause(swarm: anchor.id)
        }
        say("\(options.startsWork ? "working on" : "landing") \(project), \(options.cap) at once, state in \(options.state.path)")
        while true {
            if FactorySignals.isStopping { return await stop() }
            await step()
            if isDone {
                // A pass runs nearly always. This one is the last word on whether something still lands.
                await landing?.value
                if isDone { return await end() }
            }
            if options.endsWhenStuck, isStuck() { report(); return .stuck }
            try? await Task.sleep(for: .milliseconds(1_000))
        }
    }

    private func step() async {
        await requests()
        host.refresh()
        await takeFinished()
        for (session, job) in host.working where job.takenAt != nil && started.insert(job.id + (job.worker ?? "")).inserted {
            service.agentActivityChanged(session, busy: true)
            say("\(job.worker ?? "a worker") took \(job.task) \(job.title)")
        }
        for job in mailbox.jobs(.taken) where job.kind != .seat {
            guard let sign = mailbox.lastSign(job), Date().timeIntervalSince(sign) > options.staleAfter else { continue }
            say("\(job.worker ?? "a worker") went silent on \(job.task): the next worker gets it")
            mailbox.putBack(job)
        }
        await readGraph()
        assign()
        if let graph {
            switch await service.laneCode?.answers(to: [.init(project: project, graph: graph, intakes: [])])[project] {
            case .reading(let reading)?: service.setCode(reading, project: project)
            case .noLane?: service.setCode(nil, project: project)
            case .late?, nil: break
            }
        }
        clock.beat()
        // A pass takes a branch that is still being made for one that somebody deleted.
        let isMaking = laneRecords.contains { $0.state != .stopped && $0.hold != nil && !$0.isLaneMade }
        if landing == nil, !isMaking {
            landing = Task { [weak self, landings] in
                await landings.pass()
                self?.landing = nil
            }
        }
        announce()
        report()
    }

    /// Closes the tasks that workers finished. Their commits are in the lane, so the landing may begin.
    private func takeFinished() async {
        for job in mailbox.jobs(.finished) where job.kind != .seat {
            guard let report = job.report else { mailbox.archive(job); continue }
            if job.kind == .integrate {
                if let why = await integrator.finished(job) { say("\(job.title): \(why)") }
                note(job, report, swarm: nil)
                mailbox.archive(job)
                continue
            }
            let name = job.agentName ?? "flight-deck", swarm = service.record(holdingTask: job.task, project: project)?.id
            if report.ok {
                var arguments = ["close", job.task, "--actor", name, "--json"]
                if let text = report.text, !text.isEmpty { arguments += ["--reason", text] }
                let out = try? await runner.runCapturingStderr(options.br, arguments, cwd: project)
                // Closed already is as good: a worker may have run `br close` itself.
                if out?.exitCode != 0, await backend.status(job.task, project: url)?.status != "closed" {
                    // It stays in `finished`, and the next pass tries again.
                    sayOnce("close \(job.id)", "br would not close \(job.task): \((out?.stderr ?? "no answer").prefix(200))")
                    continue
                }
                say("\(job.worker ?? name) finished \(job.task)")
            } else {
                let why = report.text ?? "no reason given"
                state.failures[job.task, default: 0] += 1
                _ = await backend.comment(job.task, "\(job.worker ?? name) could not finish this: \(why)", project: url)
                guard await backend.returnToOpen(job.task, project: url) else { continue }
                if state.failures[job.task, default: 0] >= Self.mostFailures { state.blocked[job.task] = why }
                save()
                say("\(job.worker ?? name) gave up on \(job.task): \(why)")
            }
            note(job, report, swarm: swarm)
            mailbox.archive(job)
            graphAt = .distantPast
            if let session = job.session {
                host.refresh()
                service.agentActivityChanged(session, busy: false)
            }
        }
    }

    private func note(_ job: Mailbox.Job, _ report: Mailbox.Report, swarm: UUID?) {
        let cost = TaskCost(seconds: report.seconds, tokens: report.tokens, dollars: report.dollars)
        guard !cost.isEmpty else { return }
        service.store.append(SwarmLogEntry(at: Date(), kind: .cost, task: job.task, session: job.session, detail: job.worker ?? "", cost: cost),
                             swarm: swarm ?? Self.anchor)
    }

    private var haveBlocks: Set<String> = []
    /// When br's files changed, and every 15 s: a read starts two processes.
    private func readGraph() async {
        let folder = url.appendingPathComponent(".beads")
        let stamp = ["beads.db", "beads.db-wal", "issues.jsonl"].map { name in
            let at = try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(name).path)
            return "\((at?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)/\(at?[.size] as? Int ?? 0)"
        }.joined(separator: " ")
        guard stamp != graphStamp || Date().timeIntervalSince(graphAt) > 15 else { return }
        guard var read = try? await reader.read(project: project), await addClosedNeeds(to: &read) else { return sayOnce("graph", "br could not read the tasks") }
        said["graph"] = nil
        await giveBlocks(to: read)
        graphStamp = stamp
        graphAt = Date()
        graph = read
        for (task, _) in state.blocked where isClosed(task) { state.blocked[task] = nil }
        let inProgress = read.beads.values.filter { $0.status == "in_progress" }
        let snapshot = FlywheelSnapshot(agents: nil, beads: inProgress.map { .init(id: $0.id, title: $0.title, status: $0.status, assignee: $0.assignee) },
                                        reservations: nil, depEdges: read.edges.map { .init(from: $0.dependent, to: $0.dependency) }, events: nil)
        await service.applyProjections([project: .project(snapshot, now: Date(), stallThreshold: 3_600, previous: nil)])
    }

    /// No swarm starts a task without an execution block. At every read, not only at the start: a task that
    /// somebody files with `br create` while the factory runs has none, and it kept a lane that did nothing.
    private func giveBlocks(to graph: GraphSnapshot) async {
        let new = graph.beads.values.filter { isMine($0) && $0.status == "open" && !haveBlocks.contains($0.id) }.map(\.id).sorted()
        guard !new.isEmpty else { return }
        struct Shown: Decodable { var id: String, agent_context: String? }
        // An answer that cannot be read is no answer: the task may have a block that says more than the default.
        guard let out = try? await runner.run(options.br, ["show"] + new + ["--json"], cwd: project), out.exitCode == 0,
              let shown = try? JSONDecoder().decode([Shown].self, from: Data(out.stdout.utf8)) else { return }
        for task in shown {
            if case .success(.some) = ExecutionBlockCodec.decode(agentContext: task.agent_context) { haveBlocks.insert(task.id); continue }
            if await backend.writeBlock(defaultBlock(KindID("implement"), Date()), task: task.id, existingContext: task.agent_context, project: url) {
                haveBlocks.insert(task.id)
            } else { sayOnce("block \(task.id)", "\(task.id) cannot be started: br did not take its agent and model") }
        }
    }

    /// `br graph --all` leaves out closed tasks, and with them what an open task needed of them. But only that
    /// says which lanes have the code to build it on.
    private func addClosedNeeds(to graph: inout GraphSnapshot) async -> Bool {
        let open = graph.beads.values.filter { !IntakeDisplayStatus.isClosed($0.status) }.map(\.id).sorted()
        guard !open.isEmpty, graph.beads.count > open.count else { return true }
        struct Shown: Decodable {
            struct Need: Decodable { var id: String, dependency_type: String? }
            var id: String, dependencies: [Need]?
        }
        guard let out = try? await runner.run(options.br, ["show"] + open + ["--json"], cwd: project), out.exitCode == 0,
              let shown = try? JSONDecoder().decode([Shown].self, from: Data(out.stdout.utf8)) else { return false }
        for task in shown { for need in task.dependencies ?? [] where need.dependency_type == "blocks" { graph.edges.insert(DepEdge(dependent: task.id, dependency: need.id)) } }
        return true
    }

    /// `fd-factory retry` leaves a file, because only this process may change the landings.
    private func requests() async {
        let folder = options.state.appendingPathComponent("requests", isDirectory: true)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
            let file = folder.appendingPathComponent(name)
            let what = (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            try? FileManager.default.removeItem(at: file)
            state.blocked[what] = nil
            state.failures[what] = nil
            state.sentBack[what] = nil
            save()
            for lane in state.lanes where what.isEmpty || what == "\(lane.number)" || state.tasks[what]?.lane == lane.id {
                guard let record = record(lane.id) else { continue }
                if record.state == .paused { service.resume(swarm: record.id) }
                if landings.view(record.id)?.needsYou == true, let why = await landings.retry(record.id) { say("lane \(lane.number): \(why)") }
            }
        }
    }

    // MARK: Starting and ending

    private func prepare() async throws {
        try await FactoryGit.prepare(project)
        guard FileManager.default.fileExists(atPath: url.appendingPathComponent(".beads").path) else { throw Failure("\(project) has no tasks: plan and release first, or run `br init` and `br create`") }
        if options.settings == nil, case .loaded(let file) = LaneSettingsStore().load(project: url), options.approves { state.approved = file.commandDigest; save() }
        switch readiness() {
        case .ready: break
        case .notSetUp: throw Failure("no test command: pass --gate '<command>', or write .flightdeck/lanes.json and pass --approve")
        case .needsApproval(let s): throw Failure("the commands in .flightdeck/lanes.json are new or changed. Read them, then pass --approve.\n  setup: \(s.setup ?? "-")\n  gate: \(s.gate)")
        case .invalid(let why): throw Failure("the lane settings cannot be used: \(why)")
        }
        await readGraph()
        guard graph != nil else { throw Failure("br could not read the tasks of \(project)") }
    }

    private var defaultBlock: @Sendable (KindID, Date) -> ExecutionBlock {
        let agent = options.agent, model = options.model
        return { kind, now in
            ExecutionBlock(kind: kind, agent: agent, model: model, knobs: [:], pool: PoolID("\(agent.rawValue)-default"),
                           source: AssignmentSource(by: .default, ruleId: nil, reason: "fd-factory's default", at: now), pinned: false)
        }
    }

    private var laneRecords: [SwarmRecord] { state.lanes.compactMap { record($0.id) } }

    private var isDone: Bool {
        guard let graph, !options.staysOpen else { return false }
        let mine = graph.beads.values.filter(isMine)
        let areClosed = mine.allSatisfy { IntakeDisplayStatus.isClosed($0.status) } || !options.startsWork
        return areClosed && laneRecords.allSatisfy { $0.state == .stopped && $0.stopCause == .finished } && service.retiring.isEmpty && service.pendingWorkCount == 0
            && landings.projects.values.allSatisfy { $0.book.runs.isEmpty && $0.book.moving == nil }
    }

    /// Nothing works, nothing lands, and nothing is left that could start, for a minute.
    private func isStuck() -> Bool {
        let isMoving = !host.working.isEmpty || !mailbox.jobs(.open).isEmpty || !mailbox.jobs(.taken).isEmpty
            || laneRecords.contains { record in
                guard record.state != .stopped else { return false }
                if let view = landings.view(record.id) { return !view.needsYou }
                return record.state == .running && record.hold != nil
            } || needsYou.isEmpty
        guard !isMoving else { stuckSince = nil; return false }
        let since = stuckSince ?? Date()
        stuckSince = since
        return Date().timeIntervalSince(since) > 60
    }

    private func end() async -> Outcome {
        announce()
        for record in service.liveRecords(forProject: project) { service.stop(swarm: record.id) }
        await service.settle()
        report(isFinished: true)
        say("done: every task is closed and on main")
        return .finished
    }

    /// Everything is saved as it goes, and jobs stay with their workers: the next start goes on from here.
    private func stop() async -> Outcome {
        await landing?.value
        locks.saveNow()
        report()
        say("stopped. Start it again to go on")
        return .stopped
    }

    private func save() { do { try state.save(options.state) } catch { say("the state cannot be saved: \(error)") } }

    // MARK: Telling

    private func say(_ text: String) {
        let line = "\(Date().formatted(.iso8601)) \(text)\n"
        FileHandle.standardError.write(Data(line.utf8))
        let log = options.state.appendingPathComponent("factory.log")
        if let handle = FileHandle(forWritingAtPath: log.path) { handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close() }
        else { try? Data(line.utf8).write(to: log) }
    }

    /// While it stays the same it is said once.
    private func sayOnce(_ key: String, _ text: String) {
        guard said[key] != text else { return }
        said[key] = text
        say(text)
    }

    /// Kept, because a finished lane takes its place in the landing book with it.
    private var landedTasks: Set<String> { Set(state.landed) }

    private func readLanded() {
        guard let book = landings.projects[project]?.book else { return }
        let landed = Set(state.landed).union(state.tasks.filter { book.landed($0.value.lane).contains($0.value.order) }.map(\.key)).filter(isClosed)
        guard landed.sorted() != state.landed else { return }
        state.landed = landed.sorted()
        save()
    }

    private func announce() {
        readLanded()
        let landed = landedTasks
        for task in landed.subtracting(landedBefore).sorted() { say("landed \(task) \(graph?.beads[task]?.title ?? "")") }
        landedBefore = landed
        for lane in state.lanes {
            guard let record = record(lane.id) else { continue }
            let view = landings.view(record.id)
            sayOnce("lane \(lane.number)", "lane \(lane.number): " + [view?.line, view == nil ? record.hold?.reason : nil, record.banner].compactMap { $0 }.joined(separator: " · ")
                .ifEmpty(record.state == .stopped ? "finished" : record.agents.last { $0.state == .working }?.task ?? "free"))
        }
    }

    private var needsYou: [String] {
        state.blocked.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" } + state.lanes.compactMap { lane in
            guard let record = record(lane.id) else { return nil }
            if let view = landings.view(record.id), view.needsYou { return "lane \(lane.number): \(view.line)" }
            if record.state == .paused { return "lane \(lane.number): \(record.banner ?? "paused")" }
            return record.held.isEmpty ? nil : "lane \(lane.number): two agents lost \(record.held.sorted().joined(separator: ", "))"
        }
    }

    private func report(isFinished: Bool = false) {
        guard let graph else { return }
        let mine = graph.beads.values.filter(isMine), landed = landedTasks
        let actuals = TaskActuals.build((service.allRecords.map(\.id) + [Self.anchor]).map(service.store.log(swarm:)))
        let taken = mailbox.jobs(.taken), open = mailbox.jobs(.open)
        let status = FactoryStatus(
            project: project, pid: getpid(), at: Date(), isFinished: isFinished,
            total: mine.count, closed: mine.filter { IntakeDisplayStatus.isClosed($0.status) }.count, landed: landed.count,
            sentBack: state.sentBack.values.reduce(0, +), cost: costs().reduce(TaskCost()) { $0 + $1.value },
            lanes: state.lanes.map { lane in
                let record = record(lane.id), view = record.flatMap { landings.view($0.id) }
                return .init(number: lane.number, branch: record?.laneRef?.branch, worktree: record?.laneRef?.worktree, state: record?.state.rawValue ?? "none",
                             task: record?.agents.last { $0.state == .working }?.task, hold: record?.hold?.reason, landing: view?.line, needsYou: view?.needsYou ?? false)
            },
            jobs: (taken + open).map { .init(id: $0.id, kind: $0.kind.rawValue, task: $0.task, worker: $0.worker, since: $0.takenAt ?? $0.createdAt) },
            tasks: mine.sorted { $0.id < $1.id }.map { bead in
                .init(id: bead.id, title: bead.title, status: bead.status, lane: state.tasks[bead.id].flatMap { given in state.lanes.first { $0.id == given.lane }?.number },
                      isLanded: landed.contains(bead.id), sentBack: state.sentBack[bead.id] ?? 0,
                      minutesHeld: actuals.elapsed(bead.id, now: Date()).map { ($0 * 10).rounded() / 10 }, cost: costs()[bead.id])
            },
            needsYou: needsYou)
        try? Mailbox.json(status).write(to: FactoryStatus.url(options.state), options: .atomic)
    }

    /// From the archive: a lane that was started again has a new log.
    private func costs() -> [String: TaskCost] {
        (mailbox.jobs(.archive) + mailbox.jobs(.finished)).reduce(into: [:]) { costs, job in
            guard let report = job.report, job.kind != .seat else { return }
            costs[job.task] = (costs[job.task] ?? TaskCost()) + TaskCost(seconds: report.seconds, tokens: report.tokens, dollars: report.dollars)
        }
    }
}

private extension String { func ifEmpty(_ other: String) -> String { isEmpty ? other : self } }

struct FactoryStatus: Codable {
    struct Lane: Codable { var number: Int, branch: String?, worktree: String?, state: String, task: String?, hold: String?, landing: String?, needsYou: Bool }
    struct Job: Codable { var id: String, kind: String, task: String, worker: String?, since: Date }
    struct Task: Codable { var id: String, title: String, status: String, lane: Int?, isLanded: Bool, sentBack: Int, minutesHeld: Double?, cost: TaskCost? }
    var project: String
    var pid: Int32
    var at: Date
    var isRunning: Bool?
    var isFinished: Bool
    var total: Int, closed: Int, landed: Int, sentBack: Int
    var cost: TaskCost
    var lanes: [Lane]
    var jobs: [Job]
    var tasks: [Task]
    var needsYou: [String]

    static func url(_ state: URL) -> URL { state.appendingPathComponent("status.json") }
}

enum FactoryGit {
    /// What the swarm and the planning rounds need of a repository.
    static func prepare(_ project: String) async throws {
        func git(_ arguments: [String]) async -> (text: String, ok: Bool) {
            let out = try? await SystemFlywheelProcessRunner().run("git", arguments, cwd: project)
            return (out?.stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? "", out?.exitCode == 0)
        }
        let common = await git(["rev-parse", "--path-format=absolute", "--git-common-dir"])
        guard common.ok else { throw Factory.Failure("\(project) is not a git repository") }
        guard await git(["rev-parse", "--verify", "HEAD"]).ok else { throw Factory.Failure("\(project) has no commit yet") }
        // br's files change at every claim. They are no lane's work, and must not stand in the way of a landing.
        let exclude = URL(fileURLWithPath: common.text).appendingPathComponent("info/exclude")
        let known = (try? String(contentsOf: exclude, encoding: .utf8)) ?? ""
        if !known.split(separator: "\n").contains(".beads/") {
            try? FileManager.default.createDirectory(at: exclude.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? (known + (known.hasSuffix("\n") || known.isEmpty ? "" : "\n") + ".beads/\n").write(to: exclude, atomically: true, encoding: .utf8)
        }
        // A server may have no name for git, and a commit needs one. In the repository, because the landing, the plan's
        // export and the workers in their worktrees all commit, each with its own environment.
        for (key, value) in [("user.name", "fd-factory"), ("user.email", "fd-factory@localhost")] where await git(["config", key]).text.isEmpty {
            guard await git(["config", "--local", key, value]).ok else { throw Factory.Failure("git has no \(key), and it could not be set in \(project)") }
        }
    }
}

enum FactorySignals {
    nonisolated(unsafe) private static var stopping: sig_atomic_t = 0
    static var isStopping: Bool { stopping != 0 }
    static func watch() {
        signal(SIGPIPE, SIG_IGN)
        for number in [SIGINT, SIGTERM] { signal(number) { _ in FactorySignals.stopping = 1 } }
    }
}

enum FactoryPrompt {
    /// The prompt of `TaskPrompt` tells an agent in a tab about file locks, other tabs and `flightdeck`. A worker
    /// here is alone in its folder and has none of those.
    static func text(_ task: TaskDetail, worktree: String, branch: String?, gate: String?, comments: [String], sentBack: Int) -> String {
        var parts = ["Your task is \(task.id): \(task.title).",
                     "Work in \(worktree)\(branch.map { ", a git worktree on the branch \($0)" } ?? ""). Commit there; never switch branches, and never edit files in another checkout of this project."]
        if sentBack > 0 {
            parts.append("This was done before and SENT BACK: its tests failed when it was merged with main. The work is still in this branch. Fix it; the last comment below has the end of the log.")
        }
        if !task.description.isEmpty { parts.append(task.description) }
        if !task.acceptance.isEmpty { parts.append("Acceptance criteria:\n" + task.acceptance) }
        if !comments.isEmpty { parts.append("Comments on this task, oldest first:\n" + comments.suffix(6).map { "---\n" + $0 }.joined(separator: "\n")) }
        if let gate { parts.append("Your work lands only if the project's tests pass with it, merged with main:\n  \(gate)\nRun them before you finish.") }
        parts.append("""
            Commit small and often. When the acceptance criteria hold and your work is committed, run:
              fd-factory worker done \(task.id) --summary "<one line>" [--tokens N] [--dollars N]
            If you cannot go on:
              fd-factory worker fail \(task.id) --reason "<what is missing>"
            During long work run `fd-factory worker heartbeat \(task.id)` now and then: a silent task goes to another worker. Do not run `br close`.
            """)
        return parts.joined(separator: "\n\n")
    }
}
