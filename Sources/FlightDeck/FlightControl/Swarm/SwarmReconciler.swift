import Foundation
import IntakeKit
import OSLog

/// How often the reconciler passes on its own, and how close together events may make it pass.
enum ReconcilerTiming {
    static let period: TimeInterval = 20
    static let coalesce: TimeInterval = 1
}

/// When each condition the attention rules time began, kept across restarts. Cleared as soon as the
/// condition ends, so a value is always "since", never "last seen".
struct ReconcilerTimers: Codable, Equatable {
    /// Intake → when its admitted ready work first had no agent and no stated reason.
    var unstaffedSince: [UUID: Date] = [:]
    /// Intake → when nothing of it could start because a gate or prerequisite held it.
    var waitingSince: [UUID: Date] = [:]
    /// Intake → when its swarm paused itself (a pause with a banner).
    var systemPausedSince: [UUID: Date] = [:]
    /// `"<project>|<task>"` → when an in-progress task was first seen with no swarm holding it.
    var orphanSince: [String: Date] = [:]
}

/// `reconciler.json` (`{"v":1,…}`) beside `swarms.json`. Dictionaries are written with string keys
/// (a `UUID`-keyed dictionary would encode as an array). A missing, unreadable or newer file
/// loads as no timers: the worst case is an attention line that starts its clock again.
final class ReconcilerStateStore {
    static let fileVersion = 1
    private static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "swarm")

    private struct File: Codable {
        var v: Int
        var unstaffedSince: [String: Date] = [:]
        var waitingSince: [String: Date] = [:]
        var systemPausedSince: [String: Date] = [:]
        var orphanSince: [String: Date] = [:]
    }

    let root: URL
    var fileURL: URL { root.appendingPathComponent("reconciler.json") }

    init(root: URL) { self.root = root }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.sortedKeys]; return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d
    }()

    func load() -> ReconcilerTimers {
        guard let data = try? Data(contentsOf: fileURL),
              let file = try? Self.decoder.decode(File.self, from: data), file.v == Self.fileVersion else { return ReconcilerTimers() }
        // `UUID(uuidString:)` ignores case, so two spellings of one id are one key: the earlier
        // date wins, as a value is always "since".
        func byUUID(_ raw: [String: Date]) -> [UUID: Date] {
            Dictionary(raw.compactMap { key, date in UUID(uuidString: key).map { ($0, date) } }, uniquingKeysWith: min)
        }
        return ReconcilerTimers(unstaffedSince: byUUID(file.unstaffedSince), waitingSince: byUUID(file.waitingSince),
                                systemPausedSince: byUUID(file.systemPausedSince), orphanSince: file.orphanSince)
    }

    func save(_ timers: ReconcilerTimers) {
        func byString(_ raw: [UUID: Date]) -> [String: Date] {
            Dictionary(uniqueKeysWithValues: raw.map { ($0.key.uuidString, $0.value) })
        }
        let file = File(v: Self.fileVersion, unstaffedSince: byString(timers.unstaffedSince),
                        waitingSince: byString(timers.waitingSince), systemPausedSince: byString(timers.systemPausedSince),
                        orphanSince: timers.orphanSince)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Self.encoder.encode(file).write(to: fileURL, options: .atomic)
        } catch {
            Self.logger.error("could not save reconciler.json: \(String(describing: error), privacy: .public)")
        }
    }
}

/// The app-owned supervisor of every released intake's swarm (spec §3). Each pass plans every
/// project with `ReconcilePlanner` over the last full task-graph read and acts on the plan: a
/// launch for an intake with ready work and no swarm, the member list of a live swarm kept to
/// what its intake owns now, a wake for a parked swarm whose work came back. It passes once at
/// start, every `ReconcilerTiming.period` seconds, and on events (a release, a swarm change, a
/// task-store change), coalesced to one per `ReconcilerTiming.coalesce` seconds.
///
/// A swarm stopped by hand is left stopped: the planner launches nothing for it. Restored swarms
/// start nothing until the first pass that planned every project with released intakes over a
/// graph read (`SwarmService.releaseRestored`), so a relaunch never claims work before the
/// reconciler has said which intake owns it. A graph that has not landed one period after the
/// first pass no longer holds them: on a Mac whose reads fail the swarms still go on.
@MainActor
final class SwarmReconciler {
    struct Inputs {
        /// Released, not archived, Flight Control on.
        var intakes: () -> [ReleasedIntakeRef]
        /// Project key → the last full graph read; nil until one has landed.
        var graph: (String) -> GraphSnapshot?
        /// Built lazily; asked only when an intake has members.
        var service: () -> SwarmService?
        /// The refusal code, nil when launched.
        var launch: (ReleasedIntakeRef, [String]) async -> String?
        /// The widest wave of an intake's members, which an auto swarm's cap rises to.
        var waveWidth: (UUID, Set<String>) -> Int?
        /// Stamps the project's released tasks; once per project per app run.
        var backfill: (String, GraphSnapshot) async -> Void
        /// The service only if it is already built, for the reads and the first pass's resume
        /// when no intake has members. Nil asks `service`. Restored swarms exist only once the
        /// service is built (the store builds it at launch when `swarms.json` exists), so a Mac
        /// that never ran a swarm is not made to build one.
        var serviceIfBuilt: (() -> SwarmService?)? = nil
    }

    private let inputs: Inputs
    private let store: ReconcilerStateStore
    private let now: () -> Date
    private weak var clock: WatchClock?

    private(set) var passCount = 0
    /// The first full pass is done (every project with released intakes had a graph, or a period
    /// went by) and restored swarms were resumed.
    private(set) var firstPassDone = false
    /// When the first pass ran, for the one-period fallback.
    private var firstPassAt: Date?
    /// Project key → the last pass's plan.
    private(set) var plans: [String: ReconcilePlan] = [:]
    private(set) var timers: ReconcilerTimers
    /// Intake → what its swarm is doing, built in each pass that planned its project over a graph.
    private(set) var views: [UUID: IntakeSwarmView] = [:]
    var onChange: (() -> Void)?

    /// Intake → the code its last launch was refused with; cleared by a launch that lands.
    private(set) var refusals: [UUID: String] = [:]
    private var backfilled: Set<String> = []
    private var lastPass: Date?
    private var isPassing = false
    /// A trigger landed during a pass: one more pass follows it.
    private var dirty = false
    /// A trigger is waiting out the coalescing window.
    private var eventPending = false
    /// The pass a trigger or the clock started, queued or running; cleared when it ends. While it is
    /// set, events wait for it (`dirty`) rather than starting another.
    private var inFlight: Task<Void, Never>?
    private var isBusy: Bool { isPassing || inFlight != nil }

    init(inputs: Inputs, store: ReconcilerStateStore, clock: WatchClock?, now: @escaping () -> Date = Date.init) {
        self.inputs = inputs; self.store = store; self.clock = clock; self.now = now
        timers = store.load()
        clock?.add(self) { [weak self] in self?.clockTick() }
    }

    /// One pass over every project. Never re-entered: a call during a pass marks one more pass
    /// to follow it and returns.
    func pass() async {
        if isPassing { dirty = true; return }
        isPassing = true
        defer { isPassing = false }
        repeat {
            dirty = false
            eventPending = false
            lastPass = now()
            await passOnce()
        } while dirty
    }

    /// An event: passes now unless a pass ran within the coalescing window, else once it is up.
    func trigger() {
        if isBusy { dirty = true; return }
        guard let lastPass, now().timeIntervalSince(lastPass) < ReconcilerTiming.coalesce else { start(); return }
        eventPending = true
    }

    /// The clock's beat: a pass every `period`, and a waiting event once its window is up.
    func clockTick() {
        guard !isBusy else { return }
        let since = lastPass.map { now().timeIntervalSince($0) } ?? .infinity
        if since >= ReconcilerTiming.period || (eventPending && since >= ReconcilerTiming.coalesce) { start() }
    }

    /// Waits for the pass a trigger or the clock started.
    func settle() async {
        while let running = inFlight { await running.value }
    }

    /// Why `task` is not being worked on, or what works on it; `.notAdmitted` when no plan names it.
    func why(task: String, project: String) -> TaskWhy {
        let why = plans[SwarmService.key(project)]?.why[task] ?? .notAdmitted
        guard case .running = why, let service = builtService,
              let agent = service.record(holdingTask: task, project: project)?.agents.last(where: { $0.task == task && $0.state == .working }),
              service.isStopped(agent.session), let signals = service.signals[agent.session], let said = signals.blocked else { return why }
        return .stopped(agent: agent.agentName, isForWork: signals.isForWork, said: said)
    }

    /// What the intake's own swarm is doing, as the last pass saw it; nil before the first pass that
    /// planned its project over a graph read.
    func view(intake: UUID) -> IntakeSwarmView? { views[intake] }

    private func start() {
        inFlight = Task { [weak self] in
            await self?.pass()
            self?.inFlight = nil
        }
    }

    private var builtService: SwarmService? { inputs.serviceIfBuilt.map { $0() } ?? inputs.service() }

    private func passOnce() async {
        passCount += 1
        let all = inputs.intakes()
        var byProject = Dictionary(grouping: all) { SwarmService.key($0.project) }
        // Run Ready Tasks needs to know what waits for a lane's code, also when no intake is left there.
        for project in builtService?.laneProjects ?? [] where byProject[project] == nil { byProject[project] = [] }
        var nextPlans: [String: ReconcilePlan] = [:]
        var nextViews: [UUID: IntakeSwarmView] = [:]
        var next = timers
        let at = now()
        var unread = false
        let projects = byProject.sorted { $0.key < $1.key }
        // Before any project is planned: which tasks wait for code, for those with a branch lane.
        let graphs = projects.compactMap { project, intakes in
            inputs.graph(project).map { LaneCode.Question(project: project, graph: $0, intakes: intakes) }
        }
        let answers = await builtService?.laneCode?.answers(to: graphs) ?? [:]
        for (project, intakes) in projects {
            // Again: the projects before this one may have taken a while.
            var graph = inputs.graph(project)
            var hidden: [UUID: [String: HiddenCode]] = [:]
            // Git is slow to say which code is where. Nothing is claimed there meanwhile (`waitsForCode`), so the
            // restored swarms need not wait for it.
            var isLate = false
            switch answers[project] {
            case .reading(let reading)?:
                graph = reading.graph
                hidden = reading.hidden
                builtService?.setCode(reading, project: project)
            case .late?: isLate = true
            case .noLane?, nil: builtService?.setCode(nil, project: project)
            }
            builtService?.forgetGoneLanes(project: project)
            guard let graph, !isLate else {
                if !isLate, !intakes.isEmpty { unread = true }
                // No read yet: keep what the last plan said rather than forgetting it.
                if let previous = plans[project] { nextPlans[project] = previous }
                for intake in intakes { nextViews[intake.id] = views[intake.id] }
                continue
            }
            if !intakes.isEmpty, backfilled.insert(project).inserted { await inputs.backfill(project, graph) }
            let hasMembers = SwarmMembership.resolve(intakes, graph: graph).values.contains { !$0.isEmpty }
            let service = hasMembers ? inputs.service() : builtService
            let swarms = service?.reconcileSnapshots(forProject: project) ?? []
            let plan = ReconcilePlanner.plan(intakes: intakes, graph: graph, swarms: swarms, refusals: refusals, hidden: hidden)
            await run(plan.actions, intakes: intakes, swarms: swarms, service: service)
            nextPlans[project] = plan

            for intake in intakes {
                Self.track(&next.unstaffedSince, intake.id, on: !(plan.unstaffed[intake.id] ?? []).isEmpty, at: at)
                Self.track(&next.waitingSince, intake.id, on: !(plan.waitingOn[intake.id] ?? []).isEmpty, at: at)
                let live = swarms.last { $0.intake == intake.id && $0.state != .stopped }
                Self.track(&next.systemPausedSince, intake.id, on: live?.state == .paused && live?.banner != nil, at: at)
            }
            let holders = Self.holders(plan: plan, graph: graph, swarms: swarms, host: service?.host, project: project)
            Self.trackOrphans(&next.orphanSince, project: project, orphans: holders.orphans, at: at)
            for intake in intakes {
                nextViews[intake.id] = Self.view(intake: intake.id, project: project, plan: plan, graph: graph, holders: holders,
                                                 service: service, timers: next, at: at)
            }
        }
        // An intake no longer handed in (archived, Flight Control turned off) times nothing.
        let ids = Set(all.map(\.id))
        next.unstaffedSince = next.unstaffedSince.filter { ids.contains($0.key) }
        next.waitingSince = next.waitingSince.filter { ids.contains($0.key) }
        next.systemPausedSince = next.systemPausedSince.filter { ids.contains($0.key) }
        next.orphanSince = next.orphanSince.filter { byProject[String($0.key.prefix { $0 != "|" })] != nil }
        refusals = refusals.filter { ids.contains($0.key) }

        // What Run Ready Tasks must leave alone; a project not read this pass keeps its last plan's.
        builtService?.setIntakeOwned(nextPlans.mapValues { $0.members.values.reduce(into: Set<String>()) { $0.formUnion($1) } })

        let changed = nextPlans != plans || next != timers || nextViews != views
        plans = nextPlans
        views = nextViews
        if next != timers {
            timers = next
            store.save(timers)
        }
        if !firstPassDone {
            let first = firstPassAt ?? at
            firstPassAt = first
            if !unread || at.timeIntervalSince(first) >= ReconcilerTiming.period {
                await builtService?.releaseRestored()
                firstPassDone = true
            }
        }
        if changed { onChange?() }
        builtService?.tellOwed()
    }

    private func run(_ actions: [ReconcileAction], intakes: [ReleasedIntakeRef], swarms: [ReconcileSwarm],
                     service: SwarmService?) async {
        for action in actions {
            switch action {
            case .launch(let id, let members):
                guard let intake = intakes.first(where: { $0.id == id }) else { continue }
                refusals[id] = await inputs.launch(intake, members)
            case .setMembers(let swarm, let members, let waitingOn):
                let autoCap = swarms.first { $0.id == swarm }?.intake.flatMap { inputs.waveWidth($0, Set(members)) }
                service?.setMembers(swarm: swarm, tasks: members, waitingOn: waitingOn, autoCap: autoCap)
            case .wake(let swarm):
                service?.wake(swarm: swarm)
            }
        }
    }

    /// The project's in-progress member tasks no swarm agent holds: `claimed` by a live tab in the
    /// project (its assignee), or `orphans` whose assignee has no live tab.
    private struct Holders {
        var claimed: Set<String> = []
        var orphans: Set<String> = []
    }

    private static func holders(plan: ReconcilePlan, graph: GraphSnapshot, swarms: [ReconcileSwarm],
                                host: SwarmHost?, project: String) -> Holders {
        var holders = Holders()
        let held = swarms.reduce(into: Set<String>()) { $0.formUnion($1.working.keys); $0.formUnion($1.starting) }
        // Without a host nothing is known about the tabs, so no claim is called live or orphaned.
        guard let host else { return holders }
        let liveTabs = Set(host.flywheelAgents(inProject: project).map(\.agentName))
        for task in plan.members.values.reduce(into: Set<String>(), { $0.formUnion($1) })
        where !held.contains(task) && graph.beads[task]?.status == "in_progress" {
            if let assignee = graph.beads[task]?.assignee, liveTabs.contains(assignee) {
                holders.claimed.insert(task)
            } else {
                holders.orphans.insert(task)
            }
        }
        return holders
    }

    /// `"<project>|<task>"` → when an orphan claim was first seen; the project's other keys are cleared.
    private static func trackOrphans(_ since: inout [String: Date], project: String, orphans: Set<String>, at: Date) {
        let prefix = project + "|"
        since = since.filter { !$0.key.hasPrefix(prefix) || orphans.contains(String($0.key.dropFirst(prefix.count))) }
        for task in orphans where since[prefix + task] == nil { since[prefix + task] = at }
    }

    /// The intake's swarm as its status reads it (`IntakeDisplayStatus.derive`).
    private static func view(intake: UUID, project: String, plan: ReconcilePlan, graph: GraphSnapshot, holders: Holders,
                             service: SwarmService?, timers: ReconcilerTimers, at: Date) -> IntakeSwarmView {
        let members = plan.members[intake] ?? []
        let live = service?.liveRecord(project: project, intake: intake)
        let pause: IntakeSwarmView.Pause
        if live?.state == .paused {
            pause = live?.banner.map { .system(banner: $0, since: timers.systemPausedSince[intake] ?? at) } ?? .byHand
        } else if live == nil, let newest = service?.record(project: project, intake: intake),
                  newest.state == .stopped, newest.stopCause == .byHand {
            pause = .byHand
        } else {
            pause = .none
        }
        let handingOff = { (task: String) in service?.isHandingOff(project: project, task: task) ?? false }
        var active = Set<String>(), stalled = Set<String>(), quiet = Set<String>()
        for agent in live?.agents ?? [] where agent.state == .working {
            guard let task = agent.task else { continue }
            switch service?.leaseHealth?(agent.session) ?? .live {
            case .live: active.insert(task)
            case .stalled(_, let alerts) where !handingOff(task):
                stalled.insert(task)
                if !alerts { quiet.insert(task) }
            case .stalled: break
            }
        }
        active.formUnion(holders.claimed.intersection(members))
        // A member another swarm's agent works on (a Run Ready Tasks swarm that claimed it before
        // the intake was released) is being worked on too.
        active.formUnion(members.filter { if case .running = plan.why[$0] { true } else { false } })
        for task in holders.orphans.intersection(members) where !handingOff(task) {
            if let since = timers.orphanSince[project + "|" + task],
               at.timeIntervalSince(since) >= HonestStateTiming.idleHolderAfter { stalled.insert(task) }
        }
        let starting = Set(members.filter { plan.why[$0] == .starting })
        // A ready task on hold waits for a person, whatever else goes on. br must list it too (`stalledOn`):
        // the graph does not say that a task was deferred to a date.
        if let live {
            stalled.formUnion(live.held.intersection(live.stalledOn).intersection(members).filter {
                ReconcilePlanner.isReady($0, in: graph) && plan.why[$0] == .waiting(TaskReturns.reason)
            })
        }
        // All there is to do is work it cannot claim. One failure may be a race that it lost, so the
        // person is told only once it has failed again.
        if let live, live.state == .running, active.isEmpty, starting.isEmpty {
            for (task, failure) in live.claimFailures where members.contains(task) {
                stalled.insert(task)
                if failure.wait <= ClaimFailure.firstWait { quiet.insert(task) }
            }
        }
        // The planner says ready or not; whether it is only the code that is missing is in the reason.
        let code = members.reduce(into: [String: String]()) { code, task in
            switch plan.why[task] {
            case .waitingForCode(_, let title), .codeUnknown(_, let title): code[task] = title
            default: break
            }
        }
        return IntakeSwarmView(pause: pause, active: active.subtracting(stalled), starting: starting, stalled: stalled, quiet: quiet,
                               runnable: plan.waitingOn[intake] == nil, unstaffedSince: timers.unstaffedSince[intake],
                               waitingSince: timers.waitingSince[intake], hasLanePaused: live?.laneRef != nil && live?.state == .paused,
                               waitingForCode: code)
    }

    /// Sets `since[key]` when the condition starts, keeps it while it holds, clears it when it ends.
    private static func track<Key: Hashable>(_ since: inout [Key: Date], _ key: Key, on: Bool, at: Date) {
        if on { if since[key] == nil { since[key] = at } } else { since[key] = nil }
    }
}
