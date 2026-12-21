import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// The Integrator as a script: it takes each question, and answers only when the test does.
@MainActor
final class FakeIntegrator: LandingIntegrator {
    var tab = UUID()
    var project = ""
    var asked: [(ask: LandingAsk, run: LandingRun)] = []
    var takesQuestions = true
    var why: String?
    var stopped: [LandingAgent.Stopped] = []
    var retired: [String] = []
    var heardTexts: [String] = []
    var waiting: [UUID] = []
    /// The name of its tab while its agent works there, with a question open or not.
    var working: String?
    /// The tab that had a turn there since a time, between two passes.
    var turned: (name: String, at: Date)?
    func wasAtWork(project: String, since: Date) -> LandingAgent.Worker? {
        atWork(project: project) ?? turned.flatMap { $0.at >= since ? .init(session: tab, name: $0.name) : nil }
    }
    /// Integrators of other projects.
    var others: [UUID: String] = [:]
    /// While set, a question stays on its way.
    var duringAsk: (() async -> Void)?

    func ask(_ ask: LandingAsk, run: LandingRun) async -> Bool {
        await duringAsk?()
        asked.append((ask, run))
        return takesQuestions
    }
    func retire(project: String) { retired.append(project) }
    func isIntegrator(_ session: UUID, project: String) -> Bool { session == tab && project == self.project || others[session] == project }
    func load() { loads += 1 }
    private(set) var loads = 0
    var answered: [String] = []
    func answered(project: String) { answered.append(project) }
    func atWork(project: String) -> LandingAgent.Worker? {
        project == self.project ? working.map { .init(session: tab, name: $0) } : nil
    }
    func refusal(project: String) -> String? { why }
    func pass() -> [LandingAgent.Stopped] { defer { stopped = [] }; return stopped }
    func heard(_ signals: [AgentOutputSignal], from session: UUID) {
        for case .blocked(let text) in signals { heardTexts.append(text) }
    }
}

/// `LaneRig` with landings: real git in a temporary repository, real test runs, real locks and files, and
/// fakes for br, the tabs and the Integrator.
@MainActor
final class LandingServiceRig {
    let lane: LaneRig
    let integrator = FakeIntegrator()
    private(set) var landing: LandingService!
    private(set) var locks: LockService!
    private(set) var gates: GateRunner!
    /// Intake → its waves, each with its tasks.
    var waves: [UUID: [Int: Set<String>]] = [:]
    var messages: [(session: UUID, text: String)] = []
    var alerts: [(id: UUID, title: String, body: String)] = []
    var takesMessages = true
    var mayManage = true
    var isOn = true
    var lastBlock: String?
    var settings = LaneSettings()

    var root: String { lane.root.path }
    var project: String { lane.project }
    var folder: String { project + ".fc/_landing" }
    var gateLimit: TimeInterval = 10_800
    var reach: [UUID: LandingService.Reach] = [:]
    var hasNoGraph = false
    /// Closed tasks whose closing commit nobody could read yet.
    var unread: Set<String> = []
    private(set) var ownersAsked = 0
    /// As if a git of the app before still worked in the landing folder.
    var isInUse = false
    /// Looks at the gits that really run, in place of `isInUse`.
    var usesRealProcesses = false
    var stateRoot: URL { lane.rig.store.root }

    init() throws { lane = try LaneRig() }

    func start() async throws {
        try await lane.start()
        integrator.project = SwarmService.key(project)
        settings = LaneSettings(gate: "sh '\(root)/gate.sh'", failurePattern: "^failed: (.+)$")
        lane.readiness = .ready(settings)
        try gate("exit 0")
        lane.rig.backend.onOpened = { [unowned self] task in
            let known = lane.graph.beads[task] != nil
            lane.open(task)
            guard !known, let made = lane.rig.backend.createdTasks.first(where: { $0.id == task }) else { return }
            lane.graph.beads[task]?.externalRef = IntakeStamp(intake: made.intake, tempId: made.key).externalRef
        }
        relaunch(swarms: false)
    }

    /// Each run notes the commit it tested before `body`.
    func gate(_ body: String) throws {
        try Data("git rev-parse HEAD >> '\(root)/ran'\n\(body)\n".utf8).write(to: URL(fileURLWithPath: root + "/gate.sh"))
    }
    /// The commits that were tested.
    var ran: [String] { ((try? String(contentsOfFile: root + "/ran", encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }

    /// A new app over what the last one saved. The tests go on.
    func relaunch(swarms: Bool = true) {
        landing = nil; locks = nil
        if swarms { lane.relaunch() }
        let environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        let service = lane.service!, rig = lane.rig, runner = lane.runner
        service.isEnabled = { [unowned self] _ in isOn }
        let checkout = CheckoutGit(runner: runner, loginPath: { nil })
        locks = LockService(inputs: .init(
            managed: { [weak service] id in
                guard let (record, agent) = service?.agentRecord(id), let task = agent.task, record.state != .stopped else { return nil }
                return .init(holder: LockHolder(session: id, agentName: agent.agentName, task: task, lane: record.lockLane), project: record.project, root: record.checkout)
            },
            tab: { [weak service] id in service?.agentRecord(id).map { ($1.agentName, $0.project) } },
            working: { _ in true }, isEnabled: { [unowned self] _ in isOn },
            lanes: { [weak service] in service?.lanes(project: $0) ?? [] }, taskClosed: { _, _ in false }, denied: { _, _ in },
            isLanding: { [unowned self] in landing?.usesStack($0) ?? false },
            halfLanding: { [unowned self] in landing?.halfLanding($0) ?? [] }),
            store: LockStore(root: rig.store.root), git: checkout, clock: nil, now: { rig.now })
        gates = GateRunner(root: rig.store.root.appendingPathComponent("gates"), shell: "/bin/sh", limit: gateLimit, killGrace: 1)
        let base = ["PATH": environment["PATH"] ?? "/usr/bin:/bin", "HOME": root + "/home", "GIT_CONFIG_NOSYSTEM": "1"]
        landing = LandingService(
            swarms: service,
            inputs: .init(
                settings: { [unowned self] _ in lane.readiness },
                graph: { [unowned self] key in key == SwarmService.key(project) && !hasNoGraph ? lane.graph : nil },
                closedWaves: { [unowned self] intake, _, also in
                    (waves[intake] ?? [:]).filter { $0.value.allSatisfy { also.contains($0) || lane.graph.beads[$0]?.status == "closed" } }
                },
                owners: { [unowned self] _ in
                    ownersAsked += 1
                    return SwarmMembership.everyOwner(lane.intakes, graph: lane.graph)
                },
                reach: { [unowned self] in reach[$0] ?? .planned },
                closed: { [unowned self] in lane.visibility.closed(project: $0).filter { !self.unread.contains($0.task) } },
                unread: { [unowned self] in await lane.visibility.unread($1, project: $0).union($1.intersection(unread)) },
                message: { [unowned self] in messages.append(($0, $1)); return takesMessages },
                alert: { [unowned self] id, _, title, body in alerts.append((id, title, body)) },
                environment: { base },
                mayManage: { [unowned self] _, _ in mayManage }, path: { _ in nil }, home: { [unowned self] _ in project },
                lastBlock: { [unowned self] _ in lastBlock }, isInUse: { [unowned self] in usesRealProcesses ? OrphanedGit.isIn($0) : isInUse }),
            git: LandingGit(runner: runner, environment: { environment }), gates: gates, locks: locks, checkout: checkout,
            worktrees: LaneWorktree(runner: runner, loginPath: { nil }), store: LandingStore(root: rig.store.root), clock: nil, now: { rig.now })
        landing.longestStep = .infinity
        landing.helper = integrator
    }

    /// A pass that a swarm asked for at the last moment goes on after the test, and still asks its rig, which
    /// the inputs above have unowned.
    private static var removed: [LandingServiceRig] = []

    func remove() async {
        Self.removed.append(self)
        await settle()
        for id in gates.unfinished(in: folder) { gates.cancel(id) }
        landing = nil; locks = nil
        lane.remove()
    }

    // MARK: Steps

    func settle() async {
        await landing.settle()
        await lane.settle()
        await locks.settle()
        await landing.settle()
    }

    /// The reconciler's pass, then the landings'. `seconds` go by before.
    func pass(after seconds: TimeInterval = 21) async {
        lane.rig.now += seconds - 21
        await lane.pass()
        await landing.pass()
        await settle()
    }

    private struct Late: Error {}

    /// Passes with no time going by, until `done`. The tests are real processes.
    func passes(until what: String, file: StaticString = #filePath, line: UInt = #line, _ done: () throws -> Bool) async throws {
        let end = Date() + 60
        while try !done() {
            guard Date() < end else {
                XCTFail("never: \(what). Now: \(lines)", file: file, line: line)
                throw Late()
            }
            await lane.reconciler.pass()
            await landing.pass()
            await settle()
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// Two intakes: A at work in main with a1, B in its lane with two waves.
    func two(b: [String] = ["b1", "b2"], waves: [Int: Set<String>]? = nil) async throws -> (a: ReleasedIntakeRef, b: ReleasedIntakeRef) {
        let first = lane.release(["a1"], title: "Search")
        await pass()
        for (earlier, later) in zip(b, b.dropFirst()) { lane.open(earlier); lane.open(later, after: [earlier]) }
        let second = lane.release([], title: "History")
        lane.intakes[lane.intakes.count - 1].idMap = Dictionary(uniqueKeysWithValues: b.map { ("n-\($0)", $0) })
        if b.count == 1 { lane.open(b[0]) }
        self.waves[second.id] = waves ?? Dictionary(uniqueKeysWithValues: b.enumerated().map { ($0.offset + 1, [$0.element]) })
        await pass()
        await pass()
        return (first, lane.intakes.last!)
    }

    /// A task ends as its agent ends it: a commit, the close, and what waited for it is ready.
    func finish(_ task: String, in intake: ReleasedIntakeRef, file name: String? = nil, text: String? = nil) async throws {
        let swarm = try lane.swarm(intake)
        try write(text ?? task, to: (name ?? task) + ".swift", in: swarm.checkout)
        try await lane.git("add", "-A", in: swarm.checkout)
        try await lane.git("commit", "-q", "-m", task, in: swarm.checkout)
        await close(task)
    }

    func close(_ task: String) async {
        lane.close(task)
        for (id, bead) in lane.graph.beads where bead.status == "open" && !lane.rig.backend.ready.contains(where: { $0.id == id })
            && lane.graph.edges.contains(DepEdge(dependent: id, dependency: task)) { lane.open(id, after: []) }
        await lane.observe()
    }

    func write(_ text: String, to path: String, in folder: String? = nil) throws {
        let url = URL(fileURLWithPath: folder ?? project).appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    func read(_ path: String, in folder: String? = nil) -> String? { try? String(contentsOfFile: (folder ?? project) + "/" + path, encoding: .utf8) }

    func view(_ intake: ReleasedIntakeRef) throws -> WireLanding? { landing.view(try lane.swarm(intake).id) }
    func line(_ intake: ReleasedIntakeRef) throws -> String? { try view(intake)?.line }
    func stage(_ intake: ReleasedIntakeRef) throws -> String? { try view(intake)?.stage }
    private var lines: [String] { lane.service.allRecords.map { "\($0.state) \($0.hold?.reason ?? "-"): \(landing.view($0.id)?.line ?? "no landing")" } }

    func tip(_ ref: String = "main") async throws -> String { try await lane.git("rev-parse", ref, in: project) }
    /// How many merges of `branch` main has.
    func merges() async throws -> Int { Int(try await lane.git("rev-list", "--count", "--merges", "main", in: project)) ?? -1 }

    func request(_ op: String, _ intake: ReleasedIntakeRef? = nil, tasks: [String]? = nil, title: String? = nil, text: String? = nil,
                 about: String? = nil, as caller: ControlCaller = .human) async -> WireLandingReply {
        let reply = await landing.handle(WireLandingRequest(op: op, intake: intake?.id.uuidString, tasks: tasks, title: title, text: text, about: about), caller: caller)
        await settle()
        return reply
    }

    /// `name` is on main as it was in `folder`, and the landing is over.
    func landed(_ intake: ReleasedIntakeRef, _ name: String, line: UInt = #line) async throws {
        try await passes(until: "\(name) is on main", line: line) { try read(name) != nil && view(intake)?.stage == nil }
    }

    func commitOnMain(_ path: String, _ text: String) async throws {
        try write(text, to: path)
        try await lane.git("add", path, in: project)
        try await lane.git("commit", "-q", "-m", "main " + path, "--", path, in: project)
    }

    /// An agent of main edits a file, with its lock.
    func edit(_ path: String, by intake: ReleasedIntakeRef) async throws -> UUID {
        let agent = try XCTUnwrap(try lane.swarm(intake).agents.first { $0.task != nil }).session
        locks.prepare(project: project)
        await locks.settle()
        let reply = await locks.handle(WireLockRequest(op: WireLockRequest.Op.edit, paths: [project + "/" + path]), caller: .session(agent))
        XCTAssertEqual(reply.status, "ok", reply.text ?? "")
        try write("edited by an agent", to: path)
        return agent
    }
}
