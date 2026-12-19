import Combine
import Foundation
import IntakeKit

/// Where `br` is. `system` resolves it on PATH; the UI-test fixture backend points it at its stub.
struct FlywheelToolPaths: Equatable {
    var br: String
    static let system = FlywheelToolPaths(br: "br")
}

/// The L3-R/L3-U conformers a swarm routes and leases through. Nil until the integration branch
/// (or the Debug fixture backend) supplies them; without them nothing launches.
struct SwarmDependencies {
    /// A factory so no caller holds a stale router; each launch plan, spill and sheet open asks again.
    var makeRouter: () -> any Router
    var kinds: any KindRegistry
    var allocator: any PoolAllocator
    var capacity: any CapacityReader
    /// The pools the launch sheet's Override picker offers; L3-U's pool store replaces the stand-in.
    var pools: any PoolDirectory = DefaultPoolDirectory(agents: [.claude, .codex])
    /// The model catalogs a spill and the launch sheet route against. Integration sets this to
    /// `RoutingService.catalogs()`, so a harness disabled in Settings is never a target. Nil
    /// (fixtures, tests that stub the router) falls back to every registered harness enabled.
    var catalogs: (() async -> AdapterCatalogs)? = nil
    /// The pool each agent's account assignment bills a project to (`RoutingService.assignedPools`),
    /// so the launch sheet's Override defaults to it. Empty (fixtures, tests) leaves the directory's defaults.
    var projectPools: (String) -> [AgentID: PoolID] = { _ in [:] }
}

/// L3-U's hand-off driver answers these; L3-S only routes the phone's decision to it.
@MainActor
protocol HandoffDecisionSink: AnyObject {
    var pendingHandoffs: Set<UUID> { get }
    func confirmHandoff(session: UUID) -> Bool
    func declineHandoff(session: UUID) -> Bool
}

/// Owns every project's swarms: the records (`swarms.json`), one controller per live swarm, the
/// clock subscription, and the API every view, the wire and L3-U's hand-off driver use. Swarms are
/// keyed by id. At most one is live (not stopped) per `SwarmKey`: one per (project, intake), and one
/// with no intake per project.
@MainActor
final class SwarmService: ObservableObject {
    /// A tick reads three br commands; the clock beats twice a second. Five seconds is quick
    /// enough to feel fed and cheap enough for a background Mac.
    static let tickInterval: TimeInterval = 5

    @Published private(set) var revision = 0
    var onChange: (() -> Void)?
    weak var handoffDecisions: HandoffDecisionSink?
    /// L3-U's hand-off driver, run on this service's clock: called ONCE per (throttled) tick with
    /// every swarm's working agents together — paused swarms included, because pause stops new
    /// claims, not hand-offs. One call, not one per project: the driver forgets every agent
    /// missing from its argument, so a per-project call wiped the other projects' pending
    /// confirmations, declines and `.stopFailed`. Called with an empty list too, so agents that
    /// left are forgotten. A pass still running when the next tick lands is not overlapped.
    /// Set by `FlightControlComposition`.
    var onTick: (([SwarmAgentSnapshot]) async -> Void)?
    private var handoffPassRunning = false
    /// How the agent's lease last read it (`LeaseKeeper`); nil, and an agent with no lease, is live.
    /// Set by `FlightControlComposition`.
    var leaseHealth: ((UUID) -> HolderHealth)?
    /// The tab's agent started a turn, and a record changed: each is when a nudge that still waits to
    /// be typed must be taken back. Set by `LeaseKeeper.live`.
    var onAgentBusy: ((UUID) -> Void)?
    var onRecordsChanged: (() -> Void)?
    /// Project key → tasks a hand-off is moving between agents right now. Between the old claim
    /// going back to open and the new one landing br reads such a task as open; the controllers
    /// must neither reset its old agent for that nor claim it for anyone else.
    private var handoffTasks: [String: Set<String>] = [:]

    /// Whether a session is contested right now: wired in `init` to `contest(for:)`; a test may
    /// override it.
    var isContested: (UUID) -> Bool = { _ in false }
    /// The last guard block and BLOCKED: line per session (spec §7.4).
    private(set) var signals: [UUID: SessionSignals] = [:]
    /// The project's held file locks, which a contest is read from (wired by
    /// `SessionStore.useSwarmService`). Nil when there is nothing to read them from.
    var reservationsLookup: (String) -> [HeldReservation]? = { _ in nil }
    /// The file locks its agents hold, which end or move with their claims. Weak: the store owns them.
    /// Set by `FlightControlComposition`.
    weak var locks: (any SwarmLocks)?
    /// Types a blocked task card's reply into a tab, the way a typed prompt goes; returns why it
    /// could not, or nil once it is sent or queued. Wired by `SessionStore.useSwarmService`.
    var sendText: (_ text: String, _ session: UUID) -> String? = { _, _ in "Flight Deck can't type into that tab." }
    /// The tab's transcript, read once after a relaunch for the block its agent last declared
    /// (the watchers start at a transcript's end). Wired by `SessionStore.useSwarmService`.
    var transcriptURL: (UUID) -> URL? = { _ in nil }
    /// What the tab's transcript says about a turn since a date. Wired by `SessionStore.useSwarmService`.
    var turnEvidence: (UUID, Date) -> TurnEvidence = { _, _ in .unknown }
    /// Brings a tab forward (a blocked card's Open Tab). Wired by `SessionStore.useSwarmService`.
    var openSession: (UUID) -> Void = { _ in }
    /// Opens the settings where a project gets its separate branches, or says why it cannot. Wired by
    /// `SessionStore.useSwarmService`.
    var openLaneSettings: (_ project: String) -> String? = { _ in nil }
    /// What a person asked of the intakes' cards, and the answers.
    let laneDesk = LaneDesk()
    /// Sessions whose transcript has been read for a block, or is being read.
    private var seeded: Set<UUID> = []
    /// Bumped whenever a session's block is set or cleared, so a transcript read that finishes
    /// after a live change does not write over it.
    private var blockEpoch: [UUID: Int] = [:]

    /// Gives a swarm that starts beside another a branch of its own; nil (tests, fixtures): all of them work
    /// in the main checkout. Wired by `SessionStore.useSwarmService`, with the next three.
    var laneKeeper: LaneKeeper?
    /// Whether a project's agents use worktrees of their own, which decides what a new swarm gets and what its
    /// agents are told.
    var ownWorktrees: OwnWorktreesWatch?
    /// What the reconciler asks in each pass about code that a lane lacks.
    var laneCode: LaneCode?
    /// A branch is named after its intake.
    var intakeTitle: (UUID) -> String? = { _ in nil }
    /// Whether a task is closed, as the project's task graph has it; false when that is not known.
    var isClosed: (_ task: String, _ project: String) -> Bool = { _, _ in false }
    /// A lane's worktree is there (project, worktree): its agents' first edits must find it read.
    var onWorktreeReady: (String, String) -> Void = { _, _ in }
    /// Whether Flight Control is on for a project.
    var isEnabled: (String) -> Bool = { _ in true }
    /// The landing service, once it is attached; the screens ask it what lands.
    weak var landings: (any LandingSurface)?
    /// A landing began, moved on or ended: what shows swarms draws again.
    func landingChanged() {
        laneDesk.landingsMoved { id in
            // A branch whose swarm was stopped has no landing, and waits for the person all the same.
            landings?.view(id)?.needsYou ?? (records[id]?.state == .stopped)
        }
        publish()
    }
    /// Whether a lane has work that is not on main. The landing service sets it. Until then git is asked
    /// whether main has the lane's commits.
    var hasUnlandedWork: ((UUID) async -> Bool)?
    /// What the landing service hears of a lane: an agent closed a task, and, after that, the lane is about to
    /// claim again.
    var onTaskClosed: ((_ task: String, _ swarm: SwarmRecord) -> Void)?
    var beforeClaims: ((UUID) async -> Void)?
    /// Project key → what the reconciler's last pass found to be missing from its checkouts.
    var code: [String: LaneCode.Reading] = [:]
    /// Lanes that finished and are still to be removed.
    var retiring: Set<UUID> = []
    /// Stopped agent → what br last said its task depends on, kept while its report is the same
    /// (`SwarmService.dependencies(ofStopped:task:project:)`).
    var dependencyReads: [UUID: DependencyRead] = [:]

    let store: SwarmStore
    let backend: SwarmBackend
    let launcher: SwarmAgentLauncher
    let spawner: SwarmSpawner?
    /// Weak: the store owns the service, and the service must not own the store back.
    private(set) weak var host: SwarmHost?
    let registry: RoutingCapabilityRegistry
    private let now: () -> Date
    let startedAt: Date
    private(set) weak var clock: WatchClock?

    private(set) var records: [UUID: SwarmRecord] = [:]
    /// Project key → the unmet need beads that block something: need id to the ids of its open
    /// dependents, as of the last refresh. Read by the header and the intake rows, which must not
    /// read br themselves; refreshed in `applyProjections` (every projected project) and once at
    /// launch, never on a timer of its own. While the dependency lane is unavailable (and before
    /// a project's first projection) every open need maps to itself: all open needs, unfiltered.
    private var cachedNeedBlockers: [String: [String: Set<String>]] = [:]
    /// Project key → its open need beads, from the same read: the header's Needs popover lists them.
    private var cachedOpenNeeds: [String: [OpenNeed]] = [:]
    /// Project key → the number of the report both of them are from.
    private var needsReport: [String: Int] = [:]
    private var controllers: [UUID: SwarmController] = [:]
    /// Project key → the watcher's last report of its in-progress tasks. Here, not in each controller, so
    /// that one made later has it too.
    private var inProgressReports: [String: InProgressReport] = [:]
    /// Project key → the tasks its live released intakes own, as of the reconciler's last pass.
    private var intakeOwned: [String: Set<String>] = [:]
    private var needsReconcile: Set<UUID> = []
    /// Restored swarms' restart reconciles still running: none starts work before its own is done.
    private var reconciling: [UUID: Task<Void, Never>] = [:]
    /// True from init until `releaseRestored()` runs: restored swarms start no new work until the
    /// reconciler's first pass says what each intake owns.
    private(set) var awaitingFirstPass = true
    /// The swarms on disk when this service was built, the only ones that first pass is about: a
    /// service built after the reconciler's first pass is never told of one.
    private let restored: Set<UUID>
    private var lastClockTick = Date.distantPast
    lazy var waker = BlockedAgentWaker(service: self)
    /// Keyed so each task can drop itself when it finishes: one starts per throttled tick and per
    /// projection change, and a list only `settle()` pruned grew without bound in a long-running app.
    private var work: [UUID: Task<Void, Never>] = [:]

    var dependencies: SwarmDependencies? {
        didSet { rebuildControllers() }
    }

    init(store: SwarmStore, backend: SwarmBackend, launcher: SwarmAgentLauncher, spawner: SwarmSpawner?,
         host: SwarmHost, registry: RoutingCapabilityRegistry, clock: WatchClock?, now: @escaping () -> Date = Date.init) {
        self.store = store; self.backend = backend; self.launcher = launcher; self.spawner = spawner
        self.host = host; self.registry = registry; self.clock = clock; self.now = now
        startedAt = now()
        var saved = store.restore()
        Self.numberLanes(&saved)
        restored = Set(saved.map(\.id))
        for record in saved { records[record.id] = record }
        let stoppedDuplicates = stopOlderDuplicates()
        for record in records.values where record.state != .stopped { needsReconcile.insert(record.id) }
        if stoppedDuplicates { persist() }
        // The app was quit between the end of a lane and its removal, or something was in the way then.
        retiring = Set(saved.filter(Self.isRetirable).map(\.id))
        isContested = { [weak self] in self?.contest(for: $0) != nil }
        clock?.add(self) { [weak self] in self?.clockTick() }
    }

    static func key(_ path: String) -> String { FlywheelObserveService.key(path) }

    /// A record's key with its project standardized, so two spellings of one project are one key.
    static func swarmKey(_ record: SwarmRecord) -> SwarmKey { SwarmKey(project: key(record.project), intake: record.intake) }

    func record(id: UUID) -> SwarmRecord? { records[id] }
    func controller(id: UUID) -> SwarmController? { controllers[id] }

    /// Every swarm in the project, stopped ones included, oldest first.
    func records(forProject path: String) -> [SwarmRecord] {
        let key = Self.key(path)
        return allRecords.filter { Self.key($0.project) == key }
    }

    /// Whether a live released intake owns `task` (its swarm's members, or what the reconciler's
    /// last pass said the project's intakes own). A swarm with no intake leaves such a task to the
    /// intake: Run Ready Tasks runs beside intake swarms and must not do their work.
    func isOwnedByIntake(project path: String, task: String) -> Bool {
        let key = Self.key(path)
        if intakeOwned[key]?.contains(task) == true { return true }
        return liveRecords(forProject: key).contains { $0.filter.intakeTasks?.contains(task) == true }
    }

    /// The reconciler's pass: project key → every task its live released intakes own
    /// (`SwarmMembership`). Replaces the last pass's; a project not named owns nothing.
    func setIntakeOwned(_ owned: [String: Set<String>]) {
        intakeOwned = owned.filter { !$0.value.isEmpty }
    }

    func liveRecords(forProject path: String) -> [SwarmRecord] { records(forProject: path).filter { $0.state != .stopped } }

    /// The newest swarm for that key; `intake` nil is the project's swarm with no intake.
    func record(project path: String, intake: UUID?) -> SwarmRecord? {
        records(forProject: path).last { $0.intake == intake }
    }

    /// The key's swarm unless it is stopped: the one that makes a second launch for it refuse.
    func liveRecord(project path: String, intake: UUID?) -> SwarmRecord? {
        liveRecords(forProject: path).last { $0.intake == intake }
    }

    /// The swarm one of whose agents holds `task`. First the newest live swarm whose agent on it is
    /// still in the swarm (starting, working or idle): a retired agent keeps `task` after it gave
    /// the task back, and another swarm may have claimed it since. Only when none has one, the
    /// newest live swarm with any agent on it, else the newest stopped one (a stopped swarm's
    /// agents keep their claims).
    func record(holdingTask task: String, project path: String) -> SwarmRecord? {
        let all = records(forProject: path).reversed()
        let active: Set<SwarmAgentState> = [.starting, .working, .idle]
        let holdsActively = { (record: SwarmRecord) in record.agents.contains { $0.task == task && active.contains($0.state) } }
        let holds = { (record: SwarmRecord) in record.agents.contains { $0.task == task } }
        return all.first { $0.state != .stopped && holdsActively($0) }
            ?? all.first { $0.state != .stopped && holds($0) }
            ?? all.first(where: holds)
    }

    var currentTime: Date { now() }
    var allRecords: [SwarmRecord] {
        records.values.sorted { $0.createdAt != $1.createdAt ? $0.createdAt < $1.createdAt : $0.id.uuidString < $1.id.uuidString }
    }

    /// At most one live swarm per key (spec §2): a stopped one is replaced, a live one refuses.
    @discardableResult
    func launch(project: String, cap: Int, poolCaps: [String: Int], filter: SwarmFilter, autoCap: Bool = false) -> SwarmRecord? {
        guard dependencies != nil else { return nil }
        let key = Self.key(project)
        guard liveRecord(project: key, intake: filter.intakeID) == nil else { return nil }
        let replaced = allRecords.filter { Self.swarmKey($0) == SwarmKey(project: key, intake: filter.intakeID) }
        var record = SwarmRecord(id: UUID(), project: key, cap: max(1, cap), poolCaps: poolCaps, filter: filter,
                                 state: .running, agents: [], createdAt: now(), autoCap: autoCap)
        chooseLane(for: &record, replacing: replaced.last)
        guard let controller = makeController(record) else { return nil }
        // Kept in hand: their agents still holding claims are adopted before the first tick.
        for stopped in replaced {
            records[stopped.id] = nil
            controllers[stopped.id] = nil
            retiring.remove(stopped.id)
        }
        records[record.id] = record
        controllers[record.id] = controller
        store.append(SwarmLogEntry(at: now(), kind: .launch, detail: "cap \(record.cap)" + (autoCap ? " (auto)" : "")), swarm: record.id)
        persist(); publish()
        track { [weak self] in
            // Adopted on the controller the service owns when the adoption runs: a `dependencies`
            // re-set rebuilds every controller, and claims adopted on a discarded one never reach
            // the record. A rebuild during the adoption's reads adopts again on the new one.
            var adoptedOn: SwarmController?
            while let current = self?.controllers[record.id], current !== adoptedOn {
                for previous in replaced { _ = await current.adopt(from: previous) }
                adoptedOn = current
            }
            if self?.cachedNeedBlockers[key] == nil { await self?.refreshNeedBlockers(project: key, edges: nil, inProgress: [], report: 0) }
            await self?.controllers[record.id]?.tick()
        }
        return record
    }

    /// Every swarm in the project as the planner reads it, oldest first (`ReconcilePlanner.plan`
    /// takes the last stopped one as the newest). Every task an agent of the swarm holds counts as
    /// the swarm's own: a working (or adopted, or idle) agent's task in `working`, a starting
    /// agent's task, a pending claim and an in-flight launch in `starting`. An agent that left the
    /// swarm (done, handed off) holds nothing here.
    func reconcileSnapshots(forProject path: String) -> [ReconcileSwarm] {
        records(forProject: path).map { record in
            var working: [String: String] = [:]
            var starting = controllers[record.id]?.inFlightTasks ?? []
            for agent in record.agents where [.starting, .working, .idle].contains(agent.state) {
                if let task = agent.task {
                    if agent.state == .starting { starting.insert(task) } else { working[task] = agent.agentName }
                }
                if let pending = agent.pendingClaim { starting.insert(pending) }
            }
            // Another try at a claim that failed is not a start yet.
            starting.subtract(record.claimFailures.keys)
            starting.formUnion(controllers[record.id]?.unsettledClaims ?? [])
            // Asked here, not noted by the controller, which reads nothing while every slot is in use.
            let isFull = (controllers[record.id]?.freeSlots ?? record.cap - record.slotsUsed) <= 0
            let isTrying = record.state == .running && (controllers[record.id]?.launchesAllowed ?? 1) <= 0
            let full = isFull ? "the swarm is at its cap of \(record.cap) agent\(record.cap == 1 ? "" : "s")"
                : isTrying ? "launches failed, so the swarm tries one at a time" : nil
            var waiting = Dictionary(record.waiting.map { ($0.task, $0.reason) }) { first, _ in first }
            for task in record.held { waiting[task] = TaskReturns.reason }
            return ReconcileSwarm(
                id: record.id, intake: record.intake, state: record.state, stopCause: record.stopCause,
                banner: record.banner, members: record.filter.intakeTasks ?? [], waitingOn: record.waitingOn,
                working: working, starting: starting,
                waiting: waiting,
                unroutable: Dictionary(record.unroutable.map { ($0.task, $0.reason) }) { first, _ in first },
                full: full, hold: record.hold?.reason, keepsLane: record.keepsLane)
        }
    }

    /// Need bead id to the ids of its open dependents, for the project's unmet needs that block
    /// something (empty until the first refresh). The intake rows intersect it with their tasks.
    func needBlockers(forProject path: String) -> [String: Set<String>] { cachedNeedBlockers[Self.key(path)] ?? [:] }

    /// The header's count: unmet needs with at least one open dependent.
    func needsWaiting(forProject path: String) -> Int { needBlockers(forProject: path).count }

    /// The needs behind that count, titled, for the header's Needs popover: a need an `.allReady`
    /// swarm filed on a task no intake owns has nowhere else to be settled.
    func needItems(forProject path: String) -> [NeedItem] {
        NeedQueue.projectItems(open: cachedOpenNeeds[Self.key(path)] ?? [], blockers: needBlockers(forProject: path))
    }

    /// A need the popover closed leaves the list and the count now, not at the next refresh.
    func needSettled(_ id: String, project path: String) {
        let key = Self.key(path)
        guard cachedNeedBlockers[key]?[id] != nil || cachedOpenNeeds[key]?.contains(where: { $0.id == id }) == true else { return }
        cachedNeedBlockers[key]?[id] = nil
        cachedOpenNeeds[key]?.removeAll { $0.id == id }
        publish()
    }

    /// Reads the project's open need beads once and publishes if what blocks on them changed.
    /// `edges` are the projection's dependency edges (`from` the dependent task, `to` the need it
    /// waits on), or nil when that lane is unavailable. A dependent counts as open unless br says
    /// closed; those in `inProgress` are known open. At most two br reads: the open needs, then one
    /// status list, and only when some open need has a dependent not known open.
    /// `report` is the number of the report it is for, 0 for none: one that ends after a newer one did
    /// changes nothing.
    private func refreshNeedBlockers(project key: String, edges: [FlywheelProjection.DepEdge]?, inProgress: Set<String>, report: Int) async {
        let url = URL(fileURLWithPath: key, isDirectory: true)
        let needs = await backend.openNeeds(project: url)
        var blockers: [String: Set<String>] = [:]
        if let edges {
            let needIDs = Set(needs.map(\.id))
            var dependents: [String: Set<String>] = [:]
            for edge in edges where edge.kind == .dependency && needIDs.contains(edge.to) { dependents[edge.to, default: []].insert(edge.from) }
            // One read of every status, and only when a dependent is not already known open.
            let unknown = dependents.values.contains { !$0.isSubset(of: inProgress) }
            let statuses = unknown ? await backend.taskStatuses(project: url) ?? [:] : [:]
            for (need, from) in dependents {
                let open = from.filter { inProgress.contains($0) || statuses[$0] != "closed" }
                if !open.isEmpty { blockers[need] = open }
            }
        } else {
            blockers = Dictionary(uniqueKeysWithValues: needs.map { ($0.id, [$0.id]) })
        }
        guard report >= needsReport[key] ?? 0 else { return }
        needsReport[key] = report
        guard cachedNeedBlockers[key] != blockers || cachedOpenNeeds[key] != needs else { return }
        cachedNeedBlockers[key] = blockers
        cachedOpenNeeds[key] = needs
        publish()
    }

    @discardableResult func pause(swarm: UUID) -> Bool {
        guard let c = controllers[swarm] else { return false }
        c.pause(); return true
    }
    /// A person's Resume, which also has another try at the tasks on hold.
    @discardableResult func resume(swarm: UUID) -> Bool {
        guard let c = controllers[swarm] else { return false }
        if c.record.state == .paused || c.record.state == .draining { c.liftHolds() }
        track { await c.resume() }; return true
    }
    @discardableResult func wake(swarm: UUID) -> Bool {
        guard let c = controllers[swarm] else { return false }
        track { await c.wake() }; return true
    }
    @discardableResult func drain(swarm: UUID) -> Bool {
        guard let c = controllers[swarm] else { return false }
        c.drain(); return true
    }
    @discardableResult func stop(swarm: UUID) -> Bool {
        guard let c = controllers[swarm] else { return false }
        c.stop(reason: "stopped from the menu", cause: .byHand); return true
    }

    /// The "all swarms" forms: every live swarm in the project. True when any had a controller.
    @discardableResult func pause(project: String) -> Bool { liveIDs(project).map { pause(swarm: $0) }.contains(true) }
    @discardableResult func resume(project: String) -> Bool { liveIDs(project).map { resume(swarm: $0) }.contains(true) }
    @discardableResult func drain(project: String) -> Bool { liveIDs(project).map { drain(swarm: $0) }.contains(true) }
    @discardableResult func stop(project: String) -> Bool { liveIDs(project).map { stop(swarm: $0) }.contains(true) }

    private func liveIDs(_ project: String) -> [UUID] { liveRecords(forProject: project).map(\.id) }

    /// Sends what agents whose task was taken back have not been told yet, where that may be done now.
    func tellOwed() {
        for controller in controllers.values where controller.record.agents.contains(where: { $0.owedNotice != nil }) {
            track { await controller.tellOwed() }
        }
    }

    /// Replaces the intake swarm's task list and what it waits on, and ticks it so free slots take
    /// new tasks at once. False when it has no controller, runs no intake, or nothing changed.
    /// `autoCap`: the widest wave of its work, which an auto swarm's cap rises to
    /// (`SwarmRecord.raiseAutoCap`).
    @discardableResult func setMembers(swarm: UUID, tasks: [String], waitingOn: [String], autoCap: Int?) -> Bool {
        guard let c = controllers[swarm], c.setMembers(tasks, waitingOn: waitingOn, autoCap: autoCap) else { return false }
        track { await c.tick() }; return true
    }

    /// The Observe watcher's projections. Only in-progress ids matter: a claimed task leaving
    /// that set is what `SwarmController.taskSetChanged` investigates.
    func projectionsChanged(_ projections: [String: FlywheelProjection]) {
        let reports = note(projections)
        track { await self.handle(projections, reports) }
    }

    /// The same, and waits until it is handled.
    func applyProjections(_ projections: [String: FlywheelProjection]) async {
        await handle(projections, note(projections))
    }

    /// Before anything is waited for: handling an older report can end after a newer one is handled.
    /// Returns each project's report number.
    private func note(_ projections: [String: FlywheelProjection]) -> [String: Int] {
        for (key, projection) in projections { inProgressReport(key).take(Self.inProgress(projection)) }
        return projections.keys.reduce(into: [:]) { $0[$1] = inProgressReport($1).number }
    }

    private func inProgressReport(_ key: String) -> InProgressReport {
        if let report = inProgressReports[key] { return report }
        let report = InProgressReport()
        inProgressReports[key] = report
        return report
    }

    private static func inProgress(_ projection: FlywheelProjection) -> Set<String> {
        Set(projection.beadsByID.values.filter { $0.status == "in_progress" }.map(\.id))
    }

    private func handle(_ projections: [String: FlywheelProjection], _ reports: [String: Int]) async {
        for (key, projection) in projections {
            // Every projected project, swarm or not: an intake row counts its needs before any swarm launches.
            await refreshNeedBlockers(project: key, edges: projection.lanesUnavailable.contains("depEdges") ? nil : projection.depEdges,
                                      inProgress: Self.inProgress(projection), report: reports[key] ?? 0)
            for controller in controllers.values where Self.key(controller.record.project) == key {
                await controller.taskSetChanged()
            }
        }
    }

    /// Test seam: tasks this service started that have not finished.
    var pendingWorkCount: Int { work.count }

    /// Waits for every task this service started and every launch its controllers started.
    func settle() async {
        repeat {
            while let next = work.values.first { await next.value }
            for controller in controllers.values {
                await controller.settle()
                // Not in the controller's own `settle`, which is also waited for while the app runs: a
                // setup command may take an hour.
                while let task = controller.laneTask { await task.value; await controller.settle() }
            }
        } while !work.isEmpty || controllers.values.contains { $0.laneTask != nil }
    }

    // MARK: Hand-off (consumed by L3-U's HandoffDriver)

    /// Every swarm in the project's working agents.
    func agentSnapshots(project: String) -> [SwarmAgentSnapshot] { records(forProject: project).flatMap(Self.snapshots) }

    /// Every swarm's working agents, each once.
    func allAgentSnapshots() -> [SwarmAgentSnapshot] { allRecords.flatMap(Self.snapshots) }

    private static func snapshots(_ record: SwarmRecord) -> [SwarmAgentSnapshot] {
        let url = URL(fileURLWithPath: record.project, isDirectory: true)
        let lane = record.laneRef
        return record.agents.filter { $0.state == .working }.map { agent in
            SwarmAgentSnapshot(session: SessionRef(id: agent.session, agentName: agent.agentName), agentName: agent.agentName,
                               block: agent.block.block, lease: agent.lease?.lease,
                               task: agent.task.map { TaskRef(id: $0, project: url, lane: lane) })
        }
    }

    /// Recorded by the swarm in the project whose agent `old` is.
    @discardableResult
    func recordHandoff(project: String, from old: UUID, to new: SessionRef, block: ExecutionBlock, lease: AccountLease?) -> Bool {
        guard let holder = records(forProject: project).last(where: { $0.agent(old) != nil }),
              let controller = controllers[holder.id] else { return false }
        return controller.recordHandoff(from: old, to: new, block: block, lease: lease)
    }

    /// A hand-off driver returns the old agent's claim before `spawner.spawn` claims for the new one.
    func returnClaimToOpen(project: String, task: String) async -> Bool {
        await backend.returnToOpen(task, project: URL(fileURLWithPath: Self.key(project), isDirectory: true))
    }

    /// Marks `task` as moving between agents until `endHandoff` (see `handoffTasks`).
    func beginHandoff(project: String, task: String) { handoffTasks[Self.key(project), default: []].insert(task) }
    func endHandoff(project: String, task: String) {
        let key = Self.key(project)
        handoffTasks[key]?.remove(task)
        if handoffTasks[key]?.isEmpty == true { handoffTasks[key] = nil }
    }
    /// After a driver pass every hand-off it began has ended one way or another. A safety net:
    /// the success and `.stopFailed` paths end their mark through `onHandedOff`, a failed spawn
    /// ends its own, but a mark left by any path that returns early must not outlive the pass.
    func endAllHandoffs() { handoffTasks = [:] }
    func isHandingOff(project: String, task: String) -> Bool { handoffTasks[Self.key(project)]?.contains(task) ?? false }

    func confirmHandoff(session: UUID) -> Bool { handoffDecisions?.confirmHandoff(session: session) ?? false }
    func declineHandoff(session: UUID) -> Bool { handoffDecisions?.declineHandoff(session: session) ?? false }

    // MARK: Internals

    /// Paused swarms tick too: `tick()` fills no slots while paused, but its restored-claim retry
    /// and closed-tab sweep must still run.
    private func clockTick() {
        guard now().timeIntervalSince(lastClockTick) >= Self.tickInterval else { return }
        lastClockTick = now()
        for controller in controllers.values where controller.record.state != .stopped {
            track { await controller.tick() }
        }
        retireFinishedLanes()
        track { [weak self] in await self?.waker.passIfDue() }
        guard let onTick, !handoffPassRunning else { return }
        let agents = allAgentSnapshots()
        handoffPassRunning = true
        track { [weak self] in
            await onTick(agents)
            self?.handoffPassRunning = false
        }
    }

    /// Lets the swarms restored at launch start new work. Called by the reconciler after its first
    /// pass. Each waits for its restart reconcile first. A swarm saved paused stays paused.
    func releaseRestored() async {
        awaitingFirstPass = false
        for task in Array(reconciling.values) { await task.value }
        for record in allRecords where record.state == .running && restored.contains(record.id) {
            await controllers[record.id]?.tick()
        }
    }

    /// Controllers are rebuilt from the records whenever the dependencies change — the records,
    /// not the controllers, are the source of truth. A restored swarm is reconciled once and starts
    /// nothing until the reconciler's first pass (`releaseRestored`); one built after that pass
    /// starts as soon as its reconcile is done.
    private func rebuildControllers() {
        controllers = [:]
        guard dependencies != nil else { return }
        for (id, record) in records where record.state != .stopped {
            guard let controller = makeController(record) else { continue }
            controllers[id] = controller
            if needsReconcile.remove(id) != nil {
                let reconcile = Task { [weak self] in
                    await controller.reconcileAfterRestart()
                    self?.reconciling[id] = nil
                    if self?.awaitingFirstPass == false { await controller.tick() }
                }
                reconciling[id] = reconcile
                track { await reconcile.value }
            }
        }
    }

    private func makeController(_ record: SwarmRecord) -> SwarmController? {
        guard let deps = dependencies else { return nil }
        let registry = self.registry
        let key = Self.key(record.project)
        let controller = SwarmController(
            record: record, store: store,
            deps: .init(backend: backend, launcher: launcher, host: WeakSwarmHost(host), makeRouter: deps.makeRouter, kinds: deps.kinds,
                        allocator: deps.allocator, capacity: deps.capacity,
                        catalogs: deps.catalogs ?? { await registry.catalogs(enabled: Set(registry.agents)) }, pools: deps.pools,
                        inHandoff: { [weak self] task in self?.handoffTasks[key]?.contains(task) ?? false },
                        ownedByIntake: { [weak self] task in self?.isOwnedByIntake(project: key, task: task) ?? false },
                        locks: { [weak self] in self?.locks },
                        inProgress: inProgressReport(key),
                        waitsOnPerson: { [weak self] in self?.waitsOnPerson($0) ?? false },
                        turnEvidence: { [weak self] in self?.turnEvidence($0, $1) ?? .unknown },
                        hidden: { [weak self, id = record.id] in self?.waitsForCode($0, swarm: id) },
                        hasUnlandedWork: { [weak self] in await self?.isUnlanded($0) ?? true },
                        place: { [weak self] in await self?.laneKeeper?.place($0) },
                        isAtWork: { [weak self] in self?.isAtWork($0) ?? true },
                        closed: { [weak self] in
                            self?.onTaskClosed?($0, $1)
                            await self?.laneCode?.noteClose($0, by: $1)
                        },
                        beforeClaims: { [weak self] in await self?.beforeClaims?($0) },
                        prepareLane: { [weak self] in await self?.prepareLane($0) ?? .failure(.init(why: "the app is shutting down")) },
                        stopLane: { [weak self] in self?.laneKeeper?.stop($0) },
                        stack: { [weak self] in self?.sharedStack(project: key) },
                        usesOwnWorktrees: { [weak self] in await self?.ownWorktrees?.look(key) ?? false },
                        publicPath: { [weak self] in self?.publicPath($0, project: key) ?? ($0 as NSString).lastPathComponent },
                        waitsOnWork: { [weak self] in self?.waitsOnWork($0) ?? false },
                        mayStart: { [weak self, id = record.id] in
                            guard let self, self.reconciling[id] == nil else { return false }
                            return !(self.awaitingFirstPass && self.restored.contains(id))
                        }),
            now: now)
        // A rebuild orphans the old controller, which may still have launches in flight; only
        // the controller the service currently owns may write the record.
        controller.onChange = { [weak self, weak controller] updated in
            guard let self, let controller, self.controllers[updated.id] === controller else { return }
            let before = self.records[updated.id]
            self.records[updated.id] = updated
            if before?.state != .stopped, Self.isRetirable(updated) {
                self.retiring.insert(updated.id)
                self.retireFinishedLanes()
            }
            self.persist()
            self.publish()
        }
        return controller
    }

    /// The task cannot finish before it is filed: both run on the main actor, and this function
    /// does not suspend between creating it and storing it.
    func track(_ body: @escaping @MainActor () async -> Void) {
        let id = UUID()
        work[id] = Task { [weak self] in
            await body()
            self?.work[id] = nil
        }
    }

    /// Two live records with one key cannot normally happen (launch refuses the second). If a
    /// restored file has them anyway, every one but the newest is stopped, with its agents let go
    /// as `turnOff` lets them go without a controller. True when any was stopped.
    private func stopOlderDuplicates() -> Bool {
        var newest: [SwarmKey: SwarmRecord] = [:]
        var older: [SwarmRecord] = []
        for record in allRecords.reversed() where record.state != .stopped {
            if newest[Self.swarmKey(record)] == nil { newest[Self.swarmKey(record)] = record } else { older.append(record) }
        }
        for record in older {
            var stopped = record
            stopped.state = .stopped
            for agent in stopped.agents where agent.state != .done && agent.state != .handedOff {
                stopped.update(agent.session) { $0.state = .done; $0.stateSince = now() }
            }
            records[record.id] = stopped
            store.append(SwarmLogEntry(at: now(), kind: .stop, detail: "a newer swarm runs this intake"), swarm: record.id)
        }
        return !older.isEmpty
    }

    /// The lane is gone, so its intake's next swarm chooses again.
    func laneRemoved(_ id: UUID) {
        guard records[id] != nil else { return }
        records[id]?.laneMade = false
        records[id]?.keptBecause = nil
        records[id]?.setupRun = nil
        // It has nothing more to do, and has the record as it was.
        controllers[id] = nil
        persist(); publish()
    }

    /// The lane has landed and something in it may still be wanted.
    func laneKept(_ id: UUID, because why: String) {
        guard records[id] != nil, records[id]?.keptBecause != why else { return }
        records[id]?.keptBecause = why
        persist(); publish()
    }

    private func persist() { store.save(allRecords) }

    private func publish() {
        revision += 1
        onRecordsChanged?()
        onChange?()
    }
}

/// What controllers hold instead of the host itself: a controller is owned by the service, which
/// the store owns, so a strong reference back to the store would be a retain cycle. A host that
/// is gone answers as a store with no tabs.
@MainActor
private final class WeakSwarmHost: SwarmHost {
    private weak var host: SwarmHost?
    init(_ host: SwarmHost?) { self.host = host }
    func sessionExists(_ id: UUID) -> Bool { host?.sessionExists(id) ?? false }
    func isAgentIdle(_ id: UUID) -> Bool { host?.isAgentIdle(id) ?? false }
    func isAgentWorking(_ id: UUID) -> Bool { host?.isAgentWorking(id) ?? false }
    func agentProcessEnded(_ id: UUID) -> Bool { host?.agentProcessEnded(id) ?? false }
    func waitsForFolderTrust(_ id: UUID) -> Bool { host?.waitsForFolderTrust(id) ?? false }
    func tabs(inLane worktree: String) -> [UUID] { host?.tabs(inLane: worktree) ?? [] }
    func knowsActivity(_ id: UUID) -> Bool { host?.knowsActivity(id) ?? false }
    func canReach(_ id: UUID) -> Bool { host?.canReach(id) ?? false }
    func wakeIfAsleep(_ id: UUID) { host?.wakeIfAsleep(id) }
    func canTell(_ id: UUID) async -> Bool { await host?.canTell(id) ?? false }
    func conversation(_ id: UUID) -> UUID? { host?.conversation(id) }
    func tellAgent(_ id: UUID, _ text: String) async -> Bool { await host?.tellAgent(id, text) ?? false }
    func alert(_ id: UUID, project: String, title: String, body: String) { host?.alert(id, project: project, title: title, body: body) }
    func lastActiveAt(for id: UUID) -> Date? { host?.lastActiveAt(for: id) }
    func flywheelAgents(inProject project: String) -> [(session: UUID, agentName: String)] {
        host?.flywheelAgents(inProject: project) ?? []
    }
}

extension SwarmService {
    func recordSignals(_ new: [AgentOutputSignal], session: UUID) {
        guard !new.isEmpty else { return }
        var current = signals[session] ?? SessionSignals()
        for signal in new {
            switch signal {
            case .guardBlock(let block): current.guardBlock = block; current.guardBlockAt = now()
            case .blocked(let text):
                current.blocked = text; current.blockedAt = now(); current.blockerForm = nil; current.need = nil
                current.isForWork = false
                blockEpoch[session, default: 0] += 1
            case .waiting(let text):
                current.blocked = text; current.blockedAt = now(); current.blockerForm = nil; current.need = nil
                current.isForWork = true
                blockEpoch[session, default: 0] += 1
            case .blockerForm(let form): current.blockerForm = form
            case .need(let need): current.need = need
            case .spoke:
                guard current.blocked != nil else { continue }
                current.blocked = nil; current.blockedAt = nil; current.blockerForm = nil; current.need = nil; current.isForWork = false
                blockEpoch[session, default: 0] += 1
            }
        }
        var before = signals[session]
        signals[session] = current
        // The same refusal again only renews it: an agent tries every few seconds. Where it must be drawn
        // again, Observe does that (`SessionStore.noteObserveWaits`).
        before?.guardBlockAt = current.guardBlockAt
        guard before != current else { return }
        // The scan can trail the activity monitor: a need that lands after the idle edge is the
        // turn's end already, so it is released now. The release clears the need as it starts, so
        // a later idle edge files nothing more.
        if current.need != nil, current.blocked != nil, host?.isAgentIdle(session) == true { releaseForNeed(session) }
        publish()
    }

    /// The tab's agent changed activity. A move to busy is a new turn: whatever it said it was
    /// blocked on, it is working again, and an old block the relaunch read has not found yet is
    /// past too. Any other move matters only to a blocked agent, whose card shows once it is idle.
    /// A turn that ended on a need (spec §6) is handed to the swarm's controller, once: the need
    /// is cleared as it goes, and the block stays, so a release that fails leaves the card.
    func agentActivityChanged(_ session: UUID, busy: Bool) {
        if busy {
            onAgentBusy?(session)
            for controller in controllers.values { controller.turnStarted(session) }
            blockEpoch[session, default: 0] += 1
            seeded.insert(session)
            if signals[session]?.blocked != nil { clearBlock(session) }
            waker.turnStarted(session)
        } else if signals[session]?.blocked != nil {
            releaseForNeed(session)
            publish()
        }
    }

    /// The scan only emits a need for the message's last `BLOCKED:` line, and a later block
    /// clears it, so a stored need always names the stored block. A released agent's block ends
    /// with the release (no card, no notification: the need is the Needs inspector's now); one
    /// whose create or link failed keeps it, so its card still shows.
    private func releaseForNeed(_ session: UUID) {
        guard let need = signals[session]?.need, let summary = signals[session]?.blocked,
              let (record, _) = agentRecord(session), let controller = controllers[record.id] else { return }
        signals[session]?.need = nil
        track { [weak self] in
            guard await controller.releaseForNeed(session: session, signal: need, summary: summary),
                  let self, self.signals[session]?.blocked != nil else { return }
            self.clearBlock(session)
        }
    }

    private func clearBlock(_ session: UUID) {
        signals[session]?.blocked = nil
        signals[session]?.blockedAt = nil
        signals[session]?.blockerForm = nil
        signals[session]?.need = nil
        signals[session]?.isForWork = false
        blockEpoch[session, default: 0] += 1
        publish()
    }

    /// Task id → its blocked agent, for every task in the project's swarms whose agent said
    /// BLOCKED: and sits idle in an open tab since. Starts the one-time transcript read for any
    /// agent not read yet; its result lands as a publish. A newer swarm's agent wins a task.
    func blockers(project: String) -> [String: TaskBlocker] {
        var out: [String: TaskBlocker] = [:]
        for agent in records(forProject: project).flatMap(\.agents) {
            guard let task = agent.task, host?.sessionExists(agent.session) == true else { continue }
            // A busy agent is working: the transcript's last block, if any, is behind it.
            if host?.isAgentIdle(agent.session) == true { seedBlock(agent.session) }
            guard let signal = signals[agent.session], let summary = signal.blocked, !signal.isForWork,
                  host?.isAgentIdle(agent.session) == true else { continue }
            out[task] = TaskBlocker(task: task, session: agent.session, agentName: agent.agentName, summary: summary,
                                    form: signal.blockerForm, since: signal.blockedAt)
        }
        return out
    }

    /// The agent said BLOCKED: and sits idle since, so it waits on a person. Starts the one-time
    /// transcript read (`seedBlock`) for an agent not read yet.
    func waitsOnPerson(_ session: UUID) -> Bool { isStopped(session) && signals[session]?.isForWork != true }
    /// The agent said WAITING: and sits idle since, so it waits for other work and needs no person.
    func waitsOnWork(_ session: UUID) -> Bool { isStopped(session) && signals[session]?.isForWork == true }
    /// Either of the two.
    func isStopped(_ session: UUID) -> Bool {
        guard host?.isAgentIdle(session) == true else { return false }
        seedBlock(session)
        return signals[session]?.blocked != nil
    }

    /// Sends a card's reply to the blocked agent; the block clears once it is on its way.
    /// Returns why it could not be sent.
    func sendBlockerReply(_ text: String, to session: UUID) -> String? {
        if let error = sendText(text, session) { return error }
        if signals[session]?.blocked != nil { clearBlock(session) }
        return nil
    }

    /// `sendBlockerReply` on a swarm that may not exist, answering `missing` when it does not.
    /// Not `swarm?.sendBlockerReply(…) ?? missing`: a sent reply is nil too, so that reads every
    /// reply that got through as a missing swarm.
    static func sendBlockerReply(_ text: String, to session: UUID, via swarm: SwarmService?, missing: String) -> String? {
        guard let swarm else { return missing }
        return swarm.sendBlockerReply(text, to: session)
    }

    /// Reads the end of the tab's transcript once, off the main actor.
    private func seedBlock(_ session: UUID) {
        // Marked read only once there is a file: an identity or a rollout path that lands
        // after launch is tried again on the next look.
        guard !seeded.contains(session), let url = transcriptURL(session) else { return }
        seeded.insert(session)
        let epoch = blockEpoch[session, default: 0]
        track { [weak self] in
            let found = await Task.detached(priority: .utility) { Self.lastBlock(in: url) }.value
            guard let self, let found, self.blockEpoch[session, default: 0] == epoch,
                  self.signals[session]?.blocked == nil else { return }
            var current = self.signals[session] ?? SessionSignals()
            current.blocked = found.text; current.blockedAt = found.at; current.blockerForm = found.form
            current.isForWork = found.isForWork
            self.signals[session] = current
            self.blockEpoch[session, default: 0] += 1
            self.publish()
        }
    }

    /// How much of a transcript's end the seed reads: a blocked agent's last message is near it.
    nonisolated static let seedTailBytes = 512 * 1024

    nonisolated static func lastBlock(in url: URL) -> (text: String, form: BlockerForm?, isForWork: Bool, at: Date?)? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > UInt64(seedTailBytes) ? size - UInt64(seedTailBytes) : 0
        guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.readToEnd() else { return nil }
        var lines = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
        if start > 0, !lines.isEmpty { lines.removeFirst() }  // cut mid-line
        guard let found = AgentOutputScan.lastBlock(inLines: lines) else { return nil }
        let at = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        return (found.text, found.form, found.isForWork, at)
    }

    func contest(for session: UUID) -> Contest? {
        guard let signals = signals[session], let (record, agent) = agentRecord(session) else { return nil }
        return ContestedRelation.contest(agent: agent.agentName, signals: signals,
                                         reservations: reservationsLookup(Self.key(record.project)) ?? [], now: currentTime)
    }

    /// Agent name to contest, for every flywheel tab in the project: the Observe enrichment's input.
    func contests(project: String) -> [String: Contest] {
        let key = Self.key(project)
        var out: [String: Contest] = [:]
        var held: [HeldReservation]?
        for (session, name) in host?.flywheelAgents(inProject: key) ?? [] {
            guard let s = signals[session] else { continue }
            let locks = held ?? reservationsLookup(key) ?? []
            held = locks
            out[name] = ContestedRelation.contest(agent: name, signals: s, reservations: locks, now: currentTime)
        }
        return out
    }

    /// Agents that said BLOCKED: and have not started working since: the notifier's block trigger.
    func declaredBlocked(project: String) -> Set<String> {
        Set((host?.flywheelAgents(inProject: Self.key(project)) ?? []).compactMap { session, name in
            guard signals[session]?.blocked != nil, signals[session]?.isForWork != true, host?.isAgentIdle(session) == true else { return nil }
            return name
        })
    }
}

extension SwarmService {
    /// Flight Control was turned on again for the project: its swarms that Turn Off stopped no
    /// longer hold the reconciler back (`ReconcilePlanner` relaunches nothing while an intake's
    /// newest swarm says `.turnedOff`). The log keeps the stop; the cause is cleared.
    func flightControlTurnedOn(project: String) {
        let held = records(forProject: project).filter { $0.state == .stopped && $0.stopCause == .turnedOff }
        guard !held.isEmpty else { return }
        for record in held {
            records[record.id]?.stopCause = nil
            // It still has the cause, and would write it back at its next change.
            controllers[record.id] = nil
        }
        persist(); publish()
        // The reconciler starts a swarm for ready work only. A lane may have nothing but commits to land.
        for record in held where record.isLaneMade { startAgain(record.id) }
    }

    /// Spec §9 steps 1–2: stop every swarm in the project with cause `.turnedOff`, then return to
    /// open every task they claimed that br still shows in progress under the agent that claimed
    /// it. Returns those ids. Agents keep running in their tabs.
    ///
    /// The stop is direct, not a drain first: a drain with no agent working stops the swarm itself
    /// ("drained"), and the Turn Off cause would then never be recorded.
    ///
    /// A stopped swarm's agents keep the tasks they last held, possibly long ago: a task someone
    /// else holds now, or that is no longer in progress, is never reopened. A status that cannot
    /// be read is left alone too, as is a task whose return-to-open failed (it is not reported as
    /// reopened), so a br hiccup never reopens work that finished and never claims a reopen that
    /// did not happen.
    ///
    /// The claims are read from the records, not the controllers: after a relaunch with no routing
    /// dependencies there is no controller, and Turn Off must still give back what the swarms
    /// took. Without one, a record is stopped directly so a later launch does not restore it;
    /// its leases belong to an allocator this run never had.
    func turnOff(project: String) async -> [String] {
        let key = Self.key(project)
        let swarms = records(forProject: key)
        guard !swarms.isEmpty else { return [] }
        let url = URL(fileURLWithPath: key, isDirectory: true)
        var heldBy: [UUID: Set<String>] = [:]
        /// Task → the names of the agents that held it, in any swarm here.
        var holders: [String: Set<String>] = [:]
        for record in swarms {
            heldBy[record.id] = Set(record.agents.flatMap { [$0.task, $0.pendingClaim].compactMap { $0 } })
            for agent in record.agents {
                for task in [agent.task, agent.pendingClaim].compactMap({ $0 }) { holders[task, default: []].insert(agent.agentName) }
            }
            if let controller = controllers[record.id] {
                controller.stop(reason: "Flight Control turned off", cause: .turnedOff)
            } else if record.state != .stopped {
                var stopped = record
                stopped.state = .stopped
                stopped.stopCause = .turnedOff
                for agent in stopped.agents where agent.state != .done && agent.state != .handedOff {
                    stopped.update(agent.session) { $0.state = .done; $0.stateSince = now() }
                }
                stopped.hold = nil
                records[record.id] = stopped
                laneKeeper?.stop(record)
                store.append(SwarmLogEntry(at: now(), kind: .stop, detail: "Flight Control turned off"), swarm: record.id)
                if let lane = record.laneRef, record.isLaneMade {
                    store.append(SwarmLogEntry(at: now(), kind: .lane, detail: SwarmController.stays(lane)), swarm: record.id)
                }
                persist(); publish()
            }
        }
        var reopened: [String] = []
        for (task, names) in holders.sorted(by: { $0.key < $1.key }) {
            guard let reading = await backend.status(task, project: url), reading.status == "in_progress",
                  let assignee = reading.assignee, names.contains(assignee) else { continue }
            if await backend.returnToOpen(task, project: url) { reopened.append(task) }
        }
        for record in swarms {
            let mine = reopened.filter { heldBy[record.id]?.contains($0) == true }
            store.append(SwarmLogEntry(at: now(), kind: .released, detail: "returned to open: \(mine.joined(separator: ", "))"),
                         swarm: record.id)
        }
        return reopened
    }
}
