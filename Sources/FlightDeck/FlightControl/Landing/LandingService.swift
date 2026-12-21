import FleetKit
import Foundation
import IntakeKit

/// Brings each finished wave of a branch lane to main, one landing at a time in each project.
///
/// Each project's landings are a `ProjectLandings`, which does the work; `LandingPolicy` decides. This holds
/// them together: the clock, the questions of the screens, the Integrator, and what ends when Flight Control
/// is turned off.
@MainActor
final class LandingService: LandingSurface {
    /// How often it passes.
    static let period: TimeInterval = 20

    struct Inputs {
        var settings: (_ project: String) -> LaneReadiness
        /// The last full read of the project's tasks; nil until there is one.
        var graph: (_ project: String) -> GraphSnapshot?
        /// The waves of an intake in which every task is closed, as a person counts them, each with its tasks.
        /// `also`: tasks that are closed although the last read does not say so yet. Nil when not known.
        var closedWaves: (_ intake: UUID, _ project: String, _ also: Set<String>) -> [Int: Set<String>]?
        /// Task → its intake, whatever became of that. Made from all the project's tasks, so asked once a pass.
        var owners: (_ project: String) -> [String: UUID]
        /// Whether a task of the intake that is opened now gets an agent.
        var reach: (_ intake: UUID) -> Reach
        /// Which commit closed which task, oldest first.
        var closed: (_ project: String) -> [LaneVisibility.Closed]
        /// Those of these tasks that were closed at a commit which nobody could read yet. Asks for it again first.
        var unread: (_ project: String, _ tasks: Set<String>) async -> Set<String>
        /// Tells a tab's agent something. Whether it has it.
        var message: (_ session: UUID, _ text: String) async -> Bool
        /// Tells the person. A later one with the same id takes its place.
        var alert: (_ id: UUID, _ project: String, _ title: String, _ body: String) -> Void
        /// The whole environment of the test and setup commands.
        var environment: () async -> [String: String]
        /// Whether a tab's agent may change this project's landings (Settings, "Agents in tabs may manage
        /// Flight Control"). Read-only was refused before.
        var mayManage: (_ caller: ControlCaller, _ project: String) -> Bool
        /// The folder of a project that a request names.
        var path: (_ project: UUID) -> String?
        /// The folder of the project that a tab is in.
        var home: (_ session: UUID) -> String?
        /// What a tab's agent said last, if that was `BLOCKED:`.
        var lastBlock: (_ session: UUID) async -> String?
        /// Whether a git of an app that quit still works in a folder.
        var isInUse: (_ folder: String) -> Bool = OrphanedGit.isIn
    }
    enum Reach { case planned, archived, trashed }

    let inputs: Inputs
    let git: LandingGit
    let gates: GateRunner
    let locks: LockService
    let checkout: CheckoutGit
    let worktrees: LaneWorktree
    let now: () -> Date
    private let store: LandingStore
    private(set) weak var swarms: SwarmService?
    weak var helper: (any LandingIntegrator)?

    /// Empty until this instance may write (`isReady`).
    private(set) var projects: [String: ProjectLandings] = [:]
    private var isLoaded = false
    private var lastPass: Date?
    let startedAt: Date
    /// The most that one step between two passes counts for a wait. A test that jumps hours sets more.
    var longestStep: TimeInterval = 60

    init(swarms: SwarmService, inputs: Inputs, git: LandingGit, gates: GateRunner, locks: LockService, checkout: CheckoutGit,
         worktrees: LaneWorktree, store: LandingStore, clock: WatchClock?, now: @escaping () -> Date = Date.init) {
        self.swarms = swarms; self.inputs = inputs; self.git = git; self.gates = gates; self.locks = locks; self.checkout = checkout
        self.worktrees = worktrees; self.store = store; self.now = now; startedAt = now()
        swarms.landings = self
        swarms.hasUnlandedWork = { [weak self] in await self?.hasUnlandedWork($0) ?? true }
        swarms.onTaskClosed = { [weak self] in self?.closed($0, by: $1) }
        swarms.beforeClaims = { [weak self] in await self?.beginIfDue($0) }
        clock?.add(self) { [weak self] in self?.clockTick() }
    }

    private func closed(_ task: String, by record: SwarmRecord) {
        guard record.laneRef != nil, load() else { return }
        project(SwarmService.key(record.project)).justClosed[task] = now()
    }

    private func beginIfDue(_ swarm: UUID) async {
        guard let record = swarms?.record(id: swarm), record.keepsLane, load() else { return }
        let landings = project(SwarmService.key(record.project))
        guard isOn(record.project) else { return }
        // Its `conclude` takes the merge, which an answer of the Integrator may take as well.
        await landings.alone { await landings.launched() }
        guard isOn(record.project), let record = swarms?.record(id: swarm) else { return }
        await landings.beginIfDue(record)
        if landings.run(for: record) != nil { landings.kick() }
    }

    // MARK: The clock

    func clockTick() {
        if let lastPass, abs(now().timeIntervalSince(lastPass)) < Self.period { return }
        lastPass = now()
        startPass()
    }

    /// One pass over every project, and waits for it. The projects pass at the same time, so that a git, a
    /// test or a hook of one holds up no other.
    func pass() async {
        startPass()
        for project in projects.values { await project.settlePass() }
    }

    private func startPass() {
        guard load(), let swarms else { return }
        var wanted = Set(projects.keys)
        for record in swarms.allRecords where record.keepsLane { wanted.insert(SwarmService.key(record.project)) }
        for key in wanted { _ = project(key) }
        for stopped in helper?.pass() ?? [] {
            projects.values.first { $0.run(stopped.run) != nil }?.noAnswer(stopped)
        }
        for project in projects.values { project.kick() }
    }

    /// Reads what was saved, once this instance is the one that writes: in an app swap the old one goes on
    /// with its landings until it is gone. A project with no branch lane costs no git call and no file.
    private func load() -> Bool {
        if isLoaded { return true }
        guard store.isThere || swarms?.allRecords.contains(where: \.keepsLane) == true, locks.isReady else { return false }
        isLoaded = true
        helper?.load()
        for (key, book) in store.load() where !book.isEmpty { projects[key] = ProjectLandings(project: key, book: book, service: self) }
        // A hold on files that no landing has any more would stop agents for ever.
        for key in locks.landingProjects() ?? [] { _ = project(key) }
        let waiting = helper?.waiting ?? []
        if !waiting.isEmpty { Task { for tab in waiting { await hearAgain(tab) } } }
        return true
    }

    /// The watchers start at a transcript's end, so what the Integrator said while no app ran is not heard.
    private func hearAgain(_ tab: UUID) async {
        guard let text = await inputs.lastBlock(tab) else { return }
        helper?.heard([.blocked(text)], from: tab)
    }

    private func project(_ key: String) -> ProjectLandings {
        if let known = projects[key] { return known }
        let made = ProjectLandings(project: key, book: LandingBook(), service: self)
        projects[key] = made
        return made
    }

    func save(_ book: LandingBook, project: String) { store.save(book, project: project) }

    /// Old test runs. All projects share the runner's folder, so what each of them still needs is kept.
    func sweep() { gates.sweep(keeping: projects.values.reduce(into: []) { $0.formUnion($1.book.keptRuns) }) }

    /// The intake, and its project, that a notification was about. Nil for any other.
    func intake(ofAlert id: UUID) -> (intake: UUID, project: String)? {
        if let run = run(id) { return (run.intake, run.project) }
        if let record = swarms?.record(id: id), let intake = record.intake, record.keepsLane { return (intake, record.project) }
        return projects.values.lazy.compactMap { project in
            project.book.redMain.flatMap { $0.run == id || $0.intake == id ? ($0.intake, project.project) : nil }
        }.first
    }

    /// Waits for everything that is under way, tests excepted.
    func settle() async {
        repeat { for project in projects.values { await project.settle() } } while projects.values.contains(where: \.isBusy)
    }

    // MARK: What others ask

    func isOn(_ project: String) -> Bool { swarms?.isEnabled(project) ?? false }

    private func landings(of swarm: UUID) -> (project: ProjectLandings, record: SwarmRecord)? {
        guard let record = swarms?.record(id: swarm), let project = projects[SwarmService.key(record.project)] else { return nil }
        return (project, record)
    }

    func view(_ swarm: UUID) -> WireLanding? {
        guard let (project, record) = landings(of: swarm) else { return nil }
        return project.run(for: record).map(project.wire) ?? record.laneRef.flatMap { project.resting[$0.branch] }
    }

    func isIntegrator(_ session: UUID) -> Bool {
        guard let helper, let project = inputs.home(session) else { return false }
        return helper.isIntegrator(session, project: SwarmService.key(project))
    }

    func log(_ swarm: UUID) -> URL? {
        guard let (project, record) = landings(of: swarm), let intake = record.intake else { return nil }
        return project.log(intake)
    }

    func retry(_ swarm: UUID) async -> String? {
        guard let record = swarms?.record(id: swarm), record.keepsLane else { return LandingText.noBranch }
        guard load() else { return LandingText.notReady }
        return await project(SwarmService.key(record.project)).retry(record)
    }

    /// Whether the lane has anything left to land. Yes while a landing of it is open: a lane that finished
    /// is removed.
    func hasUnlandedWork(_ swarm: UUID) async -> Bool {
        guard let swarms, let record = swarms.record(id: swarm), let keeper = swarms.laneKeeper else { return true }
        if projects[SwarmService.key(record.project)]?.isLanding(record) == true { return true }
        return await keeper.hasUnlandedWork(record)
    }

    /// The run of the Integrator's question, as `LandingAgent` asks for it.
    func run(_ id: UUID) -> LandingRun? { projects.values.lazy.compactMap { $0.run(id) }.first }

    /// The files that a landing left half written in the project's main checkout, until they are as main has them
    /// (`LockService.Inputs.halfLanding`).
    func halfLanding(_ project: String) -> [String] {
        // Before the first pass has read the saved list, and while git has not been looked at: all of the update's files.
        _ = load()
        guard let moving = projects[SwarmService.key(project)]?.book.moving else { return [] }
        return moving.left?.files ?? moving.files
    }

    /// Whether `holder` is a landing that still uses the stack it locked (`LockService.Inputs.isLanding`).
    func usesStack(_ holder: UUID) -> Bool { projects.values.contains { $0.book.holder == holder && $0.needsStack } }

    /// Flight Control was turned off. The branches stay as they are.
    func turnedOff(_ path: String) { projects[SwarmService.key(path)]?.kick() }

    // MARK: Requests

    /// `caller` comes from `FleetService.lockCaller`: an answer must never count as another tab's.
    func handle(_ request: WireLandingRequest, caller: ControlCaller) async -> WireLandingReply {
        typealias Op = WireLandingRequest.Op
        switch request.op {
        case Op.status: return status(request, caller)
        case Op.log, Op.retry:
            let intake = request.intake.flatMap(UUID.init(uuidString:))
            guard let intake, let record = lane(of: intake) else {
                if request.op == Op.log, let intake, let reply = await mainLog(intake) { return reply }
                return WireLandingReply(status: "none", text: LandingText.noBranch)
            }
            return request.op == Op.log ? log(record, intake) : await retry(record, caller)
        case Op.resolved, Op.blame, Op.file, Op.notOurs: return await answer(request, caller)
        default: return Self.refused("Flight Deck does not know landing \(LockText.shown(request.op)).")
        }
    }

    static func refused(_ text: String) -> WireLandingReply { WireLandingReply(status: "refused", text: text) }

    /// The newest swarm of an intake that has a lane.
    private func lane(of intake: UUID) -> SwarmRecord? { swarms?.allRecords.last { $0.intake == intake && $0.keepsLane } }

    /// Every lane that was not removed, at work or not. The swarms' logs, which say why one was kept, are
    /// shown nowhere else.
    private func status(_ request: WireLandingRequest, _ caller: ControlCaller) -> WireLandingReply {
        _ = load()
        var only: String?
        if let named = request.project {
            guard let path = UUID(uuidString: named).flatMap(inputs.path) else { return WireLandingReply(status: "none", text: LandingText.noBranches) }
            only = SwarmService.key(path)
        } else if case .session(let tab) = caller {
            only = inputs.home(tab).map(SwarmService.key)
        }
        let lanes = (swarms?.allRecords ?? []).filter { $0.keepsLane && (only == nil || SwarmService.key($0.project) == only) }
        guard !lanes.isEmpty else { return WireLandingReply(status: "none", text: LandingText.noBranches) }
        return WireLandingReply(status: "ok", landings: lanes.compactMap { row($0) })
    }

    private func row(_ record: SwarmRecord, log: URL? = nil) -> WireLandingRow? {
        guard let lane = record.laneRef, let intake = record.intake else { return nil }
        return WireLandingRow(intake: intake, title: swarms?.intakeTitle(intake) ?? lane.branch, branch: lane.branch, worktree: lane.worktree,
                              landing: view(record.id) ?? standing(record), log: log?.path)
    }

    /// What a lane with no landing does, in words.
    private func standing(_ record: SwarmRecord) -> WireLanding {
        func wire(_ stage: String, _ line: String, needsYou: Bool = false) -> WireLanding {
            WireLanding(stage: stage, line: line, since: record.createdAt, needsYou: needsYou)
        }
        switch record.state {
        case .stopped:
            guard record.stopCause == .finished, let lane = record.laneRef else { return wire("stopped", LandingText.kept) }
            let start = "\(lane.branch) is kept in \(lane.worktree): "
            let why = swarms?.store.log(swarm: record.id).last { $0.kind == .lane && $0.detail.hasPrefix(start) }?.detail.dropFirst(start.count)
            return why.map { wire("kept", LandingText.kept(because: LandingText.plain(String($0), places: [lane.worktree: "its folder"])), needsYou: true) }
                ?? wire("stopped", LandingText.kept)
        case .paused:
            let isOwn = record.banner != nil && record.banner != SwarmStore.restartBanner
            return wire("paused", LandingText.paused(isOwn ? record.banner : nil), needsYou: isOwn)
        case .running, .idle, .draining:
            return record.hold?.kind == .preparing ? wire("preparing", LandingText.preparing) : wire("working", LandingText.working)
        }
    }

    private func log(_ record: SwarmRecord, _ intake: UUID) -> WireLandingReply {
        guard load(), let row = row(record, log: log(record.id)) else { return WireLandingReply(status: "none", text: LandingText.noLog) }
        guard let run = projects[SwarmService.key(record.project)]?.book.logs[intake.uuidString] else {
            return WireLandingReply(status: "ok", text: LandingText.noLog, landings: [row])
        }
        return WireLandingReply(status: "ok", text: gates.tail(run, lines: 40), landings: [row])
    }

    /// The tests of main that an intake on main was given to repair: its task names this command.
    private func mainLog(_ intake: UUID) async -> WireLandingReply? {
        guard load(), let project = projects.values.first(where: { $0.book.logs[intake.uuidString] != nil }), let run = project.book.logs[intake.uuidString],
              let log = project.log(intake) else { return nil }
        var branch = "main"
        if case .branch(let name)? = await swarms?.laneKeeper?.mainBranch(of: project.project) { branch = name }
        let row = WireLandingRow(intake: intake, title: swarms?.intakeTitle(intake) ?? branch, branch: branch, worktree: project.project, log: log.path)
        return WireLandingReply(status: "ok", text: gates.tail(run, lines: 40), landings: [row])
    }

    private func retry(_ record: SwarmRecord, _ caller: ControlCaller) async -> WireLandingReply {
        guard inputs.mayManage(caller, record.project) else {
            return Self.refused("Agents in tabs may manage Flight Control only for their own project (Settings).")
        }
        if let why = await retry(record.id) { return Self.refused(why) }
        let now = lane(of: record.intake ?? UUID()) ?? record
        return WireLandingReply(status: "ok", text: view(now.id).map { $0.line + "." }, landings: row(now).map { [$0] } ?? [])
    }

    /// An answer to the open question: from the Integrator of that project, or from a person, who may name
    /// the intake. Nobody else's counts.
    private func answer(_ request: WireLandingRequest, _ caller: ControlCaller) async -> WireLandingReply {
        guard load() else { return Self.refused(LandingText.notReady) }
        switch caller {
        case .session(let tab):
            guard let helper, let project = projects.values.first(where: { helper.isIntegrator(tab, project: $0.project) }) else {
                return Self.refused(LandingText.notYours)
            }
            return await project.answer(request, fromPerson: false)
        case .human:
            let intake = request.intake.flatMap(UUID.init(uuidString:))
            let asking = projects.values.filter { project in project.open(intake) != nil }
            guard request.intake == nil || intake != nil else { return Self.refused(LandingText.noSuchIntake) }
            guard asking.count < 2 else { return Self.refused("More than one project has an open question. Name the intake with --intake.") }
            guard let project = asking.first else { return Self.refused(LandingText.questionIsOver) }
            return await project.answer(request, fromPerson: true)
        case .invalid, .intakeRunner: return Self.refused(LandingText.notYours)
        }
    }
}
