import Foundation
import IntakeKit

/// One swarm's keep-it-fed loop (spec §4). Ticked by `SwarmService` on the shared `WatchClock`
/// and on events. Launches run as their own tasks so a two-minute composer wait never holds the
/// tick; `settle()` lets a test wait for them.
@MainActor
final class SwarmController {
    struct Dependencies {
        var backend: SwarmBackend
        var launcher: SwarmAgentLauncher
        var host: SwarmHost
        /// A factory, never a stored router: L3-R rebuilds its router when rules or the index change, so each plan asks fresh.
        var makeRouter: () -> any Router
        var kinds: any KindRegistry
        var allocator: any PoolAllocator
        var capacity: any CapacityReader
        var catalogs: () async -> AdapterCatalogs
        /// The pools Settings defines. Only asked when a lease fails, to tell "full" from "gone";
        /// nil skips the question (tests that predate it, and any caller with no directory).
        var pools: (any PoolDirectory)? = nil
        /// Whether a hand-off is moving this task between agents right now. Such a task reads as
        /// open in br for a moment; it is not "back to open", not claimable, and its old agent's
        /// tab closing does not give it back.
        var inHandoff: (String) -> Bool = { _ in false }
        /// Whether a live released intake owns this task. A swarm with no intake never claims one.
        var ownedByIntake: (String) -> Bool = { _ in false }
        /// The agents' file locks. A closure, because the app sets them after it makes the swarm.
        var locks: () -> (any SwarmLocks)? = { nil }
        /// The watcher's last report, which the project's swarms share.
        var inProgress = InProgressReport()
        /// How long an agent that holds a claim may take to be reset before its task goes back.
        var resetPatience: TimeInterval = SwarmTiming.resetPatience
        /// Whether the agent said BLOCKED: and sits idle since.
        var waitsOnPerson: (UUID) -> Bool = { _ in false }
        /// What the agent's transcript says about a turn since `Date`.
        var turnEvidence: (UUID, Date) -> TurnEvidence = { _, _ in .unknown }
        /// Why a task that br calls ready must still wait: its code is not in this checkout, or that is not
        /// known yet. Nil when it may be claimed, and always where no swarm has a branch.
        var hidden: (String) -> TaskWhy? = { _ in nil }
        /// Whether a lane has work that main lacks. Only asked about a lane. Yes unless somebody knows better:
        /// a lane that finished is removed.
        var hasUnlandedWork: (UUID) async -> Bool = { _ in true }
        /// How the lane's worktree stands to its branch; nil when git could not say.
        var place: (SwarmRecord) async -> LandingGit.Place? = { _ in nil }
        /// Whether a tab of the lane works, or may: it can still commit.
        var isAtWork: (SwarmRecord) -> Bool = { _ in false }
        /// An agent of this swarm closed the task.
        var closed: (String, SwarmRecord) async -> Void = { _, _ in }
        /// Before a lane claims anything, after one of its tasks closed: a landing that is due now holds it.
        var beforeClaims: (UUID) async -> Void = { _ in }
        /// Makes the lane's worktree (`LaneKeeper.prepare`), and ends that when the swarm is stopped.
        var prepareLane: (SwarmRecord) async -> Result<Void, LaneKeeper.Failure> = { _ in .success(()) }
        var stopLane: (SwarmRecord) -> Void = { _ in }
        var worktreeExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
        /// The stack that all lanes share, while there is a lane.
        var stack: () -> String? = { nil }
        /// Whether the project's agents work in worktrees of their own, where Flight Deck locks and lands nothing.
        var usesOwnWorktrees: () async -> Bool = { false }
        /// A file as a task's comment may name it. br keeps comments in `.beads`, which a project may
        /// publish, so never an absolute path.
        var publicPath: (String) -> String = { ($0.hasPrefix("/") ? ($0 as NSString).lastPathComponent : $0) }
        /// Whether the agent said WAITING: and sits idle since.
        var waitsOnWork: (UUID) -> Bool = { _ in false }
        /// Whether the swarm may start work yet: not right after a launch of the app (`SwarmService`).
        var mayStart: () -> Bool = { true }
    }

    enum LaunchPlan: Equatable {
        case spawn(block: ExecutionBlock, lease: AccountLease?)
        case reuse(session: UUID)
        case waiting(String)
    }

    private(set) var record: SwarmRecord
    let deps: Dependencies
    private let store: SwarmStore
    let now: () -> Date
    /// The service persists `swarms.json` (every swarm in one file) and republishes.
    var onChange: (SwarmRecord) -> Void = { _ in }

    /// Task id → its launch. A launch owns the task from slot to prompt.
    private var launches: [String: Task<Void, Never>] = [:]
    /// Spawns whose agent record does not exist yet, per pool — they hold a slot and pool load.
    private var pendingSpawns: [PoolID: Int] = [:]
    private var isTicking = false
    /// While `adopt(from:)` runs, ticks wait: a slot filled before the adopted agents count would
    /// put the swarm over its cap.
    private var adopting = false
    /// Restored agents whose claim could not be read or reopened; every tick retries exactly these.
    private var unreconciled: Set<UUID> = []
    /// Agents a need release is filing for right now; a second call for one returns at once.
    private var releasing: Set<UUID> = []
    /// Agents whose task a reclaim, or the closed-tab sweep, is returning right now. Each leaves the
    /// other's alone, so a task goes back once.
    private var reclaiming: Set<UUID> = []
    private var sweeping: Set<UUID> = []
    /// When each agent owed a notice was last tried.
    private var noticeTriedAt: [UUID: Date] = [:]
    /// A notice that did not arrive may have all the same, or may wait in an inbox for a person to let
    /// it in, so it is not sent at every pass.
    private static let mostNoticeTries = 3, noticeRetry: TimeInterval = 300
    /// Task → the released agent still holding it: a need release whose give-back failed. Every
    /// tick retries exactly these, while br still says that agent holds the task.
    private var unreturned: [String: String] = [:]
    /// The agent whose task br last gave no answer about.
    private var unanswered: UUID?
    /// The last report whose ended tasks were looked for.
    private var handledReport = 0
    /// Tasks going on hold, which we may still write to ourselves.
    private var goingOnHold: Set<String> = []
    /// Config → the tasks whose agents never took their prompts. Whether that was the config's fault or
    /// the task's is not known until an agent on that config gets to work (`blameFailedLaunches`), or three
    /// in a row do not.
    private var failedLaunches: [String: [(task: String, session: UUID)]] = [:]
    /// Its lane's work under way, one thing at a time (`SwarmControllerLane.swift`): making the worktree,
    /// looking at it, or asking whether all is landed.
    var laneTask: Task<Void, Never>?
    /// When it last asked what is left to land.
    var unlandedAskedAt: Date?
    /// Whether to look at the lane's worktree before anything is claimed, also when the swarm starts. How
    /// often that was set tells a look from before the last close.
    var looksFirst: Bool { didSet { if looksFirst { looksAsked += 1 } } }
    var looksAsked = 0

    init(record: SwarmRecord, store: SwarmStore, deps: Dependencies, now: @escaping () -> Date = Date.init) {
        self.record = record; self.store = store; self.deps = deps; self.now = now
        looksFirst = record.laneRef != nil
    }

    var project: URL { URL(fileURLWithPath: record.project, isDirectory: true) }
    private var pendingSpawnCount: Int { pendingSpawns.values.reduce(0, +) }
    var freeSlots: Int { max(0, record.cap - record.slotsUsed - pendingSpawnCount) }
    /// How many launches may start now: every free slot, or while the swarm tries again after it
    /// paused itself, one at a time until an agent it launched starts work. An agent nothing can be
    /// told about (its process ended) is not waited for past twice the time a lost prompt takes.
    var launchesAllowed: Int {
        guard let retry = record.launchRetry else { return freeSlots }
        let since = max(retry.at, now().addingTimeInterval(-2 * SwarmTiming.lostPromptAfter))
        let unproven = record.agents.filter { $0.state == .working && $0.turnSeen != true && $0.stateSince >= since }.count
        return min(freeSlots, max(0, 1 - launches.count - unproven))
    }
    /// Whether it may start new work yet, whatever its state (`Dependencies.mayStart`).
    var mayStart: Bool { deps.mayStart() }
    var inFlightTasks: Set<String> { Set(launches.keys) }
    /// No agent is on a task and none is being started.
    var isQuiet: Bool { record.activeCount == 0 && launches.isEmpty && pendingSpawnCount == 0 }
    /// An agent is being started: not every agent that is left is one that stopped.
    var isStarting: Bool { !launches.isEmpty || pendingSpawnCount != 0 }
    /// Whether it may start work: a held swarm goes on with what it has, and takes nothing new.
    var mayClaim: Bool { record.state == .running && record.hold == nil }
    /// Tasks whose claim failed, or may have landed: br has not said yet.
    var unsettledClaims: Set<String> { Set(record.agents.filter { unreconciled.contains($0.session) }.compactMap(\.pendingClaim)) }

    func settle() async {
        while let next = launches.values.first { await next.value }
    }

    func tick() async {
        guard !isTicking, !adopting else { return }
        isTicking = true
        defer { isTicking = false }
        await retryUnreconciled()
        await retryUnreturned()
        await sweepClosedTabs()
        _ = await freeEndedTasks()
        await returnLostTasks()
        noteWaits()
        retryLaunches()
        switch record.state {
        case .running: if mayStart, laneIsReady() { await fillSlots() }
        case .draining: finishDrainIfIdle()
        // A parked lane's worktree is made again too: until then nothing can say what its tasks wait for.
        case .idle: _ = laneIsReady()
        case .paused, .stopped: break
        }
        changed()
    }

    /// The Observe watcher reported this project's in-progress tasks (`Dependencies.inProgress`).
    func taskSetChanged() async {
        let freed = await freeEndedTasks()
        changed()
        if freed { await tick(); await settle() }
    }

    /// A working agent whose task the last report lacks is asked about through `br show`, because that
    /// means closed, reopened, or merely a report that predates the claim. True when an agent was freed.
    ///
    /// The pass ends at the first read with no answer: br may hang, each read then takes a minute, and
    /// the tick waits for it. The next pass begins with the agent after that one, so that a task br can
    /// never read keeps no other agent.
    ///
    /// `isAskingAll`: also about a task that the report still lists. The report can be older than a close that
    /// another part of the app already recorded, and that is what lets the next wave through.
    private func freeEndedTasks(isAskingAll: Bool = false) async -> Bool {
        let handled = deps.inProgress.number
        defer { handledReport = max(handledReport, handled) }
        var freed = false
        var agents = record.agents.filter { $0.state == .working }
        if let last = agents.firstIndex(where: { $0.session == unanswered }) {
            agents = Array(agents[(last + 1)...] + agents[...last])
        }
        for agent in agents {
            // A task being reclaimed reads as open before its agent is retired.
            guard let task = agent.task, isAskingAll || deps.inProgress.lacks(task), !deps.inHandoff(task),
                  !reclaiming.contains(agent.session) else { continue }
            let report = deps.inProgress.number
            guard let reading = await deps.backend.status(task, project: project) else {
                unanswered = agent.session
                break
            }
            // The loop walks a snapshot. A sweep (closed tab) or stop() may have retired this
            // agent during the read, releasing its lease; setting it idle again would revive it
            // with that lease, and the next sweep would release it a second time.
            guard isLive(agent.session), let current = record.agent(agent.session),
                  current.state == .working, current.task == task, !deps.inHandoff(task),
                  !reclaiming.contains(agent.session) else { continue }
            if reading.status == "closed" {
                record.update(agent.session) { $0.state = .idle; $0.lastTask = task; $0.task = nil; $0.stateSince = now() }
                record.returns[task] = nil
                launchWorked(agent)
                log(.close, task: task, session: agent.session, detail: agent.agentName)
                freeLocks(task: task, because: "task \(task) was closed")
                await noteClose(task)
                freed = true
            } else if reading.status == "in_progress", reading.assignee == agent.agentName {
                deps.inProgress.confirm(task, in: report)
            } else {
                // Spec §4: back to open (or taken over) while its agent still held it.
                record.update(agent.session) { $0.state = .idle; $0.task = nil; $0.stateSince = now() }
                let who = reading.assignee.map { " · \($0)" } ?? ""
                log(.reopen, task: task, session: agent.session, detail: "now \(reading.status)\(who) while \(agent.agentName) held it")
                // Someone else who has the task already may have locked files for it.
                if reading.status == "in_progress" { freeLocks(of: agent.session, because: "task \(task) was taken over") }
                else { freeLocks(task: task, because: "task \(task) was reopened") }
                freed = true
            }
        }
        return freed
    }

    /// A tab the user closed (Review Focus): its claim goes back to open unless the task is
    /// already closed or someone else holds it, its lease is released, and it leaves the swarm.
    private func sweepClosedTabs() async {
        for agent in record.agents where [.starting, .working, .idle].contains(agent.state)
            && !deps.host.sessionExists(agent.session) && !(agent.task.map(deps.inHandoff) ?? false)
            && !reclaiming.contains(agent.session) {
            sweeping.insert(agent.session)
            defer { sweeping.remove(agent.session) }
            let settled = await giveBackHeldTasks(of: agent, detail: "\(agent.agentName)'s tab was closed", lost: true) { reading in
                reading.status != "closed" && (reading.assignee == nil || reading.assignee == agent.agentName)
            }
            // Re-read after the awaits: stop() may have retired the agent meanwhile, and it
            // released the lease then. Its held tasks were still given back, so the record
            // drops them either way; only a live agent's lease is released here.
            if settled, let current = record.agent(agent.session), current.state != .handedOff {
                if isLive(agent.session), let lease = current.lease { deps.allocator.release(lease.lease) }
                record.update(agent.session) {
                    $0.state = .done; $0.task = nil; $0.pendingClaim = nil; $0.marker = "tab closed"; $0.stateSince = now()
                }
            }
            for task in [agent.task, agent.pendingClaim].compactMap({ $0 }) { await noteHeld(task) }
        }
    }

    /// Whether the controller may still act on this agent: it is in the swarm, not retired or
    /// handed off, and the swarm is not stopped. Every path re-checks this after an await,
    /// because stop() and the closed-tab sweep can retire the agent (and release its lease)
    /// while br answers.
    private func isLive(_ session: UUID) -> Bool {
        guard record.state != .stopped, let agent = record.agent(session) else { return false }
        return agent.state == .starting || agent.state == .working || agent.state == .idle
    }

    /// Frees an agent's file locks once its claim is over. The claim must be cleared first, and here
    /// that is made known (`changed`): locks are granted by what the service has of this record, so an
    /// edit before it would take a lock that nothing frees.
    private func freeLocks(of session: UUID, because reason: String) {
        changed()
        deps.locks()?.releaseAll(session: session, reason: reason)
    }

    /// The same for a task nobody holds any more, whoever locked files for it.
    private func freeLocks(task: String, because reason: String) {
        changed()
        deps.locks()?.releaseAll(task: task, project: record.project, reason: reason)
    }

    /// `session` lost a task it could not go on with. The second agent to lose it in this swarm puts it on
    /// hold, and the person is told. `noteHeld` must follow, once we have nothing more to write to the task:
    /// unless that is so already (`settled`).
    private func lost(_ task: String, by session: UUID, settled: Bool = false) {
        guard record.state != .stopped else { return }
        let count = (record.returns[task]?.count ?? 0) + 1
        record.returns[task] = TaskReturns(count: count)
        guard record.held.contains(task) else { return }
        if !settled { goingOnHold.insert(task) }
        record.waiting.removeAll { $0.task == task }
        record.waiting.append(WaitingTask(task: task, reason: TaskReturns.reason))
        guard count == TaskReturns.limit else { return }
        log(.error, task: task, session: session, detail: TaskReturns.reason)
        // Saved before it is said, so that it is said once.
        changed()
        deps.host.alert(session, project: record.project, title: "Task \(task) is on hold",
                        body: "Two agents lost it. Change the task, or pause and resume the swarm, to try again.")
    }

    /// Each task on hold gets its tries afresh.
    func liftHolds() {
        let held = record.held
        guard !held.isEmpty else { return }
        record.returns = record.returns.filter { !held.contains($0.key) }
        record.waiting.removeAll { held.contains($0.task) && $0.reason == TaskReturns.reason }
        changed()
    }

    /// Notes a task on hold as br now has it. From here, a change is someone else's.
    private func noteHeld(_ task: String) async {
        guard goingOnHold.contains(task) else { return }
        let reading = await deps.backend.status(task, project: project)
        goingOnHold.remove(task)
        guard record.held.contains(task) else { return }
        record.returns[task]?.revision = reading?.revision
        changed()
    }

    private func fillSlots() async {
        // With a task on hold it is read anyway, to see whether someone changed that task.
        guard launchesAllowed > 0 || !record.held.isEmpty || record.hold == .lastWave else { return }
        let returns = record.returns, unsettled = goingOnHold
        let ready: [ReadyTask]
        switch await deps.backend.readyTasks(project: project) {
        case .success(let tasks): ready = tasks
        case .failure(let error): log(.error, detail: error.message); return
        }
        let ranking = ready.map(\.id)
        if record.ranking != ranking {
            record.ranking = ranking
            changed()
        }
        // A task that changed, or was not ready for a while, may be claimable now. One that is no longer
        // this swarm's to run holds it up no more.
        let mine = ready.filter { record.filter.admits($0.id) && (record.filter.intakeID != nil || !deps.ownedByIntake($0.id)) }
        let revisions = Dictionary(mine.map { ($0.id, $0.revision) }, uniquingKeysWith: { first, _ in first })
        record.claimFailures = record.claimFailures.filter { revisions[$0.key] == .some($0.value.revision) }
        // Someone changed a task on hold. A list that is older than what we last did to the task shows that
        // as a change too.
        for task in record.held where returns[task] == record.returns[task] && !unsettled.contains(task) {
            guard let revision = revisions[task] ?? nil else { continue }
            if record.returns[task]?.revision == nil { record.returns[task]?.revision = revision }
            else if record.returns[task]?.revision != revision { record.returns[task] = nil }
        }
        let taken = Set(record.agents.compactMap(\.task))
            .union(record.agents.compactMap(\.pendingClaim))
            .union(inFlightTasks)
        let candidates = SwarmPlanner.candidates(ready, filter: record.filter, excluding: taken)
            .filter { !deps.inHandoff($0.id) && (record.filter.intakeID != nil || !deps.ownedByIntake($0.id)) }
        // There is work again: a task was reopened, or the intake got more.
        if record.hold == .lastWave, !candidates.isEmpty { setHold(nil) }
        var waiting: [WaitingTask] = []
        var unroutable: [WaitingTask] = []
        for task in candidates {
            guard mayClaim else { break }
            let block: ExecutionBlock
            switch task.block {
            case .success(let decoded?): block = decoded
            case .success(nil):
                unroutable.append(WaitingTask(task: task.id, reason: "no execution block")); continue
            case .failure(let error):
                unroutable.append(WaitingTask(task: task.id, reason: error.message)); continue
            }
            if record.held.contains(task.id) {
                waiting.append(WaitingTask(task: task.id, reason: TaskReturns.reason))
                continue
            }
            let failure = record.claimFailures[task.id]
            if let failure {
                waiting.append(WaitingTask(task: task.id, reason: failure.reason))
                // The second test is for a clock that was set back.
                let left = failure.until.timeIntervalSince(now())
                if left > 0, left <= failure.wait { continue }
            }
            if let why = deps.hidden(task.id) {
                waiting.append(WaitingTask(task: task.id, reason: Self.reason(why)))
                continue
            }
            // Out of slots: keep classifying (a block-less task must still be listed as
            // unroutable) but stop starting launches, and never lease for one we cannot start.
            guard launchesAllowed > 0 else { continue }
            let plan = await plan(task, block: block)
            if case .waiting(let reason) = plan {
                if failure == nil { waiting.append(WaitingTask(task: task.id, reason: reason)) }
                continue
            }
            start(plan, for: task)
        }
        // A launch runs beside this loop, and may have claimed one by now.
        let claimed = Set(record.agents.compactMap(\.task))
        record.waiting = waiting.filter { !claimed.contains($0.task) }
        record.unroutable = unroutable
        let claimable = candidates.count - unroutable.count
        // A landing that holds it may still send it work.
        guard record.hold == nil || record.hold == .lastWave else { return }
        if record.state == .running, SwarmPlanner.isFinished(claimable: claimable, waiting: waiting.count,
                                                              active: record.activeCount,
                                                              launching: launches.count + pendingSpawnCount) {
            let members = record.filter.intakeTasks
            // Ready work an intake swarm cannot start right now (no routable block, or moving
            // between agents in a hand-off) is not a gate to wait behind: a parked swarm never
            // reads its blocks again, and the reconciler, seeing the work ready, would wake it
            // only for it to park again. It keeps running and tries that work each tick, but its
            // idle agents leave as a park lets them, so their leases go back to the pool. That
            // work is open, so the swarm is not finished either: no status read is needed.
            if members != nil,
               !unroutable.isEmpty || ready.contains(where: { record.filter.admits($0.id) && deps.inHandoff($0.id) }) {
                retireIdleAgents(marker: "nothing it can start")
                return
            }
            let statuses = members == nil ? nil : await deps.backend.taskStatuses(project: project)
            // stop() or a pause may have landed during the read.
            guard record.state == .running else { return }
            switch SwarmPlanner.ending(members: members, statuses: statuses) {
            case .finish:
                // Git has to be asked, and nobody who waits for this tick may wait for that.
                if record.laneRef != nil { return finishLane() }
                stop(reason: members == nil ? "nothing left to do" : "every task is closed", cause: .finished)
            case .park:
                if record.hold == .lastWave { setHold(nil) }
                park()
            case .keepGoing: break
            }
        }
    }

    /// Admitted work waits on a gate: nothing to start, but the swarm is not done. Idle agents
    /// leave (their leases go back); tabs stay. It wakes on demand (`wake`).
    func park() {
        guard record.state == .running else { return }
        record.state = .idle
        retireIdleAgents(marker: "swarm idle")
        log(.park)
        changed()
    }

    /// Idle agents leave the swarm: their leases go back and they are done; their tabs stay.
    private func retireIdleAgents(marker: String) {
        for agent in record.agents where agent.state == .idle {
            if let lease = agent.lease { deps.allocator.release(lease.lease) }
            record.update(agent.session) { $0.state = .done; $0.marker = marker; $0.stateSince = now() }
        }
    }

    /// A parked swarm has work again.
    func wake() async {
        guard record.state == .idle else { return }
        record.state = .running
        log(.wake)
        changed()
        await tick()
    }

    /// No new claims or spawns; running agents continue (spec §4). A swarm that paused itself and
    /// would try again stays paused.
    func pause() {
        guard record.state == .running || record.state == .draining || record.state == .idle
                || (record.state == .paused && record.launchRetry != nil) else { return }
        record.state = .paused
        // Both, always: a banner left from a pause of its own would have it try again.
        record.banner = nil
        record.launchRetry = nil
        log(.pause)
        changed()
    }

    func resume() async {
        guard record.state == .paused || record.state == .draining else { return }
        record.state = .running
        record.banner = nil
        record.spawnFailures = [:]
        failedLaunches = [:]
        record.launchRetry = nil
        looksFirst = record.laneRef != nil
        unlandedAskedAt = nil
        log(.resume)
        changed()
        await tick()
    }

    /// Replaces an intake swarm's task list and what it waits on; the intake id stays. False when
    /// the swarm runs no intake, or nothing changed. An auto swarm's cap rises to `autoCap` (the
    /// widest wave of its work), so wider work is not squeezed through narrower slots; a cap set
    /// by hand stays.
    @discardableResult
    func setMembers(_ tasks: [String], waitingOn: [String], autoCap: Int?) -> Bool {
        guard case .intake(let id, let current) = record.filter else { return false }
        let raised = autoCap.map { record.raiseAutoCap(to: $0) } ?? false
        guard current != tasks || record.waitingOn != waitingOn || raised else { return false }
        if current != tasks {
            record.filter = .intake(id: id, tasks: tasks)
            log(.launch, detail: "now runs \(tasks.count) task\(tasks.count == 1 ? "" : "s")")
        }
        record.waitingOn = waitingOn
        if raised { log(.launch, detail: "cap \(record.cap) (auto)") }
        changed()
        return true
    }

    /// Like pause, and the swarm becomes stopped when the last working agent goes idle.
    func drain() {
        guard record.state == .running || record.state == .paused else { return }
        record.state = .draining
        record.banner = nil
        record.launchRetry = nil
        log(.drain)
        finishDrainIfIdle()
        changed()
    }

    /// The swarm keeps nothing running: leases are released and agents leave it. Their tabs stay
    /// open, and their claims stay with them — turning Flight Control off is what returns claims.
    /// An agent already `.done` (its tab was closed) had its lease released then; the record keeps
    /// the lease for history, so releasing it again here would double-free the account.
    /// `cause` is recorded as the record's `stopCause`; a call that names none is by hand.
    func stop(reason: String, cause: SwarmStopCause = .byHand) {
        guard record.state != .stopped else { return }
        let held = record
        record.state = .stopped
        record.stopCause = cause
        record.hold = nil
        for agent in record.agents where agent.state != .done && agent.state != .handedOff {
            retire(agent)
        }
        for agent in record.agents { record.update(agent.session) { $0.dropNotice() } }
        log(.stop, detail: reason)
        laneStopped(held, cause: cause)
        changed()
    }

    /// L3-U's hand-off (spec §4): the old agent is marked handed off and the new agent carries
    /// the same task forward. The old lease is NOT released here: the hand-off driver owns it
    /// (it releases only once the old agent's exit command went out, and keeps it when that
    /// failed), and releasing here too freed it twice. A handed-off agent is skipped by `stop()`
    /// and the closed-tab sweep, so nothing else releases it either.
    @discardableResult
    func recordHandoff(from old: UUID, to new: SessionRef, block: ExecutionBlock, lease: AccountLease?) -> Bool {
        guard let previous = record.agent(old), previous.state == .working || previous.state == .idle else { return false }
        // An agent named "" can neither claim nor be messaged, and would be recorded as working
        // the task with no way to find it: refuse rather than record it.
        guard let newName = new.agentName, !newName.isEmpty else { return false }
        record.update(old) {
            $0.state = .handedOff; $0.handedOffTo = new.id; $0.lastTask = $0.task; $0.task = nil; $0.stateSince = now()
        }
        var next = SwarmAgentRecord(session: new.id, agentName: newName, block: block, lease: lease,
                                    task: previous.task, state: .working, stateSince: now())
        next.handedOffFrom = old
        next.turnSeen = true
        record.agents.append(next)
        noteConversation(new.id)
        log(.handoff, task: previous.task, session: new.id, detail: "\(previous.agentName) → \(newName)")
        changed()
        return true
    }

    /// Spec §6: the agent's turn ended on a need. The task depends on that need (an open one with
    /// the same probe or title, else a new one) and goes back to open, which leaves it not ready;
    /// the agent leaves the swarm with its tab kept, and its slot claims the next ready task.
    /// Until the edge is in, nothing changes: a failed create or link leaves the agent holding its
    /// task, and its blocker card still shows. True when this call retired the agent.
    @discardableResult
    func releaseForNeed(session: UUID, signal: NeedSignal, summary: String) async -> Bool {
        guard !releasing.contains(session), !reclaiming.contains(session), isLive(session), let agent = record.agent(session), let task = agent.task else { return false }
        releasing.insert(session)
        defer { releasing.remove(session) }
        let needID: String
        if let open = await deps.backend.openNeeds(project: project).first(where: { $0.matches(signal) }) {
            needID = open.id
        } else {
            let need = Need(kind: signal.kind, source: .blocked, evidence: summary, probe: signal.probe)
            guard let id = await deps.backend.createNeed(title: signal.what,
                                                         description: "Filed by swarm agent \(agent.agentName) on task \(task).",
                                                         need: need, project: project) else {
                log(.error, task: task, session: session, detail: "could not file a need of \(signal.what.count) characters; \(agent.agentName) keeps \(task)")
                return false
            }
            needID = id
        }
        guard await deps.backend.addDependency(task, on: needID, project: project) else {
            log(.error, task: task, session: session, detail: "could not make \(task) depend on \(needID); \(agent.agentName) keeps \(task)")
            return false
        }
        // Best-effort context for the next agent, not part of the gate: the edge is in, so a
        // comment that fails is logged and the release goes on.
        let note = Self.needComment(need: needID, summary: summary, dirty: await deps.backend.dirtyPaths(project: checkout),
                                    branch: record.laneRef?.branch)
        if !(await deps.backend.comment(task, note, project: project)) {
            log(.error, task: task, session: session, detail: "could not comment on \(task)")
        }
        // Retired BEFORE the give-back awaits, so no tick can re-prompt it in between. stop() or
        // the closed-tab sweep may already have retired it (releasing its lease then); it is
        // retired once, and only this call's retirement is logged as the need.
        var retired = false
        if isLive(session), let current = record.agent(session), current.task == task {
            if let lease = current.lease { deps.allocator.release(lease.lease) }
            record.update(session) {
                $0.state = .done; $0.lastTask = task; $0.task = nil; $0.pendingClaim = nil
                $0.marker = "blocked on \(needID)"; $0.stateSince = now()
            }
            retired = true
            log(.need, task: task, session: session, detail: "\(agent.agentName) blocked on \(needID): \(signal.what)")
            freeLocks(of: session, because: "its agent is blocked on \(needID)")
        }
        if await deps.backend.returnToOpen(task, project: project) {
            // Retired by stop(), which frees nothing: but its task went back all the same. Not by task,
            // which another agent may have by now, and not if this one has another.
            if !retired, record.agent(session)?.task ?? task == task { freeLocks(of: session, because: "task \(task) was returned") }
        } else {
            log(.error, task: task, session: session,
                detail: "could not give \(task) back; it is still claimed by \(agent.agentName), which has left the swarm; retrying each tick")
            unreturned[task] = agent.agentName
        }
        await tick()
        await settle()
        return retired
    }

    /// The bead comment a released task carries: the agent's reason, then what the swarm's checkout
    /// holds uncommitted. Listed, never stashed or reset: the files may be another agent's.
    static func needComment(need: String, summary: String, dirty: [String], branch: String? = nil) -> String {
        let text = "Blocked on \(need): \(summary)"
        guard !dirty.isEmpty else { return text }
        let place = branch.map { "in the worktree of \($0)" } ?? "in the shared checkout"
        return text + "\n\nUncommitted \(place) (not necessarily this agent's):\n" + bullets(dirty)
    }

    private static func bullets(_ paths: [String]) -> String {
        let cap = 20
        let list = paths.prefix(cap).map { "- \($0)" }.joined(separator: "\n")
        return paths.count > cap ? list + "\n+\(paths.count - cap) more" : list
    }

    /// The agent's lease ran out: its task goes back to open, if br still shows it in progress under
    /// this agent. The agent is told, leaves the swarm and is never reused; its tab is kept. The task's
    /// comment lists the files it had locked, which it may not have committed. True when the task
    /// went back.
    ///
    /// Anything in doubt leaves the agent its task: br that cannot be read or written, a hand-off, a
    /// need being filed, or `stillDue`, asked after br answers, saying the agent is working again. A
    /// closed tab's task is the sweep's to return.
    @discardableResult
    func reclaim(session: UUID, reason: String, stillDue: () -> Bool = { true }) async -> Bool {
        guard !reclaiming.contains(session), let agent = reclaimable(session), let task = agent.task else { return false }
        reclaiming.insert(session)
        defer { reclaiming.remove(session) }
        guard let reading = await deps.backend.status(task, project: project),
              reading.status == "in_progress", reading.assignee == agent.agentName,
              reclaimable(session)?.task == task, stillDue() else { return false }
        // Returned before the agent is retired, so a return that fails changes nothing.
        guard await deps.backend.returnToOpen(task, project: project) else {
            // Not logged against the task: its agent still works on it.
            log(.error, session: session, detail: "could not return \(task); \(agent.agentName) keeps it")
            return false
        }
        // As late as it can be: the agent may have edited a file while br answered.
        let held = deps.locks()?.paths(heldBy: session) ?? [], left = held.map(LockText.shown)
        // stop() may have retired the agent during the write, releasing its lease then.
        if isLive(session), let lease = record.agent(session)?.lease { deps.allocator.release(lease.lease) }
        // Nobody is there to read it, or the swarm is over.
        let untold = deps.host.agentProcessEnded(session) || record.state == .stopped
        let notice = untold ? nil : Self.reclaimNotice(task: task, reason: reason, left: left)
        let conversation = deps.host.conversation(session)
        if record.agent(session)?.state != .handedOff {
            record.update(session) {
                $0.state = .done; $0.task = nil; $0.pendingClaim = nil; $0.excludedFromReuse = true
                $0.owedNotice = notice; $0.noticeConversation = conversation
                $0.marker = SwarmAgentRecord.returnedMarker; $0.stateSince = now()
            }
            freeLocks(of: session, because: "task \(task) was returned")
        }
        lost(task, by: session)
        log(.reclaim, task: task, session: session, detail: "\(agent.agentName): \(reason)")
        changed()
        let note = Self.reclaimComment(agent: agent.agentName, reason: reason, tabOpen: deps.host.sessionExists(session),
                                       left: held.map { LockText.shown(deps.publicPath($0)) })
        if !(await deps.backend.comment(task, note, project: project)) {
            log(.error, task: task, session: session, detail: "could not comment on \(task)")
        }
        await noteHeld(task)
        await tell(session)
        return true
    }

    /// Tells each agent whose task was taken back what it has not been told yet, if its tab may be told
    /// now. A tab that was closed, or is in another conversation, is owed nothing.
    func tellOwed() async {
        for agent in record.agents where agent.owedNotice != nil {
            let isSame = agent.noticeConversation == nil || agent.noticeConversation == deps.host.conversation(agent.session)
            if deps.host.sessionExists(agent.session), isSame { await tell(agent.session) } else { dropNotice(agent.session) }
        }
    }

    private func tell(_ session: UUID) async {
        // Looked at again after the wait: another pass can come meanwhile.
        guard dueNotice(session) != nil, await deps.host.canTell(session), let notice = dueNotice(session) else { return }
        noticeTriedAt[session] = now()
        record.update(session) { $0.noticeTries = ($0.noticeTries ?? 0) + 1 }
        changed()
        if await deps.host.tellAgent(session, notice) { dropNotice(session) }
    }

    private func dueNotice(_ session: UUID) -> String? {
        guard let agent = record.agent(session), agent.noticeTries ?? 0 < Self.mostNoticeTries else { return nil }
        if let last = noticeTriedAt[session], abs(now().timeIntervalSince(last)) < Self.noticeRetry { return nil }
        return agent.owedNotice
    }

    private func dropNotice(_ session: UUID) {
        record.update(session) { $0.dropNotice() }
        changed()
    }

    /// The agent, if its task may be taken from it at all.
    private func reclaimable(_ session: UUID) -> SwarmAgentRecord? {
        guard isLive(session), let agent = record.agent(session), agent.state == .working, let task = agent.task,
              deps.host.sessionExists(session), !deps.inHandoff(task),
              !releasing.contains(session), !sweeping.contains(session) else { return nil }
        return agent
    }

    /// A lease's reason is either how the agent was ("silent for 60 minutes") or what happened to it
    /// ("its process ended"). `left` as `Dependencies.publicPath` names them.
    static func reclaimComment(agent: String, reason: String, tabOpen: Bool, left: [String]) -> String {
        var text = "Returned by Flight Deck: \(agent) " + (reason.hasPrefix("its ") ? "stopped (\(reason))." : "was \(reason).")
        if tabOpen { text += " Its tab is still open." }
        if !left.isEmpty { text += "\n\nThese files may hold its uncommitted work:\n" + bullets(left) }
        return text
    }

    /// What the agent itself is told.
    static func reclaimNotice(task: String, reason: String, left: [String]) -> String {
        let text = "Flight Deck returned task \(task) because you were \(reason). Do not go on with it: another agent may have it now."
        guard !left.isEmpty else { return text }
        return text + "\n\nThese files may hold your uncommitted work. Leave them as they are:\n" + bullets(left)
    }

    private func retire(_ agent: SwarmAgentRecord) {
        if let lease = agent.lease { deps.allocator.release(lease.lease) }
        record.update(agent.session) { $0.state = .done; $0.stateSince = now() }
    }

    private func finishDrainIfIdle() {
        guard record.state == .draining, record.activeCount == 0, launches.isEmpty, pendingSpawnCount == 0 else { return }
        stop(reason: "drained")
    }

    /// Reuse is checked before leasing (deviation 3): an idle agent already holds a lease on an
    /// account under soft, and leasing first would hold two for one agent. Then: a lease in the
    /// block's pool if the pool is under its own cap; else, unless the block is pinned, L3-R's
    /// spill for this one spawn; else the task waits, with why.
    func plan(_ task: ReadyTask, block: ExecutionBlock, allowReuse: Bool = true) async -> LaunchPlan {
        if allowReuse, let agent = neverPrompted(ConfigKey(block)) ?? reusable(ConfigKey(block), in: record.agents) {
            return .reuse(session: agent.session)
        }
        if let lease = leaseIfRoom(block.pool) { return .spawn(block: block, lease: lease) }
        // A pool deleted in Settings is not "full": saying so sends the user looking at usage,
        // and spilling would quietly route around a block that names a pool nobody has. The
        // task waits until its block is re-routed or the pool comes back. Asked only after the
        // lease failed, so a pool the allocator can still lease from is never called gone.
        if let directory = deps.pools, !directory.pools().contains(where: { $0.id == block.pool }) {
            return .waiting("pool \(block.pool) no longer exists")
        }
        // A pinned block is a human's decision; L3-0 says it never spills.
        if block.pinned { return .waiting("pinned to \(block.pool), which has no account under its soft limit") }
        guard let kind = resolveKind(block.kind) else {
            return .waiting("\(block.pool) is full and kind \(block.kind) is unknown")
        }
        let catalogs = await deps.catalogs()
        // The swarm may have been paused or stopped during that await; no lease for a spawn that
        // will not start.
        guard mayClaim else { return .waiting("the swarm is no longer running") }
        let spill = deps.makeRouter().spill(block, kind: kind, project: project, exhausted: [block.pool],
                                      catalogs: catalogs, now: now())
        // An unroutable spill has pool "": leasing it would hand out nothing and name no pool.
        guard let spill, !spill.isUnroutable else {
            return .waiting("\(block.pool) is full and \(spill?.unroutableReason ?? "nothing else fits")")
        }
        let spilled = spill.block
        // One an earlier try at this opened here, whose claim failed: its config is not the block's.
        if allowReuse, let agent = neverPrompted(ConfigKey(spilled)) { return .reuse(session: agent.session) }
        guard let lease = leaseIfRoom(spilled.pool) else {
            return .waiting("\(block.pool) is full and \(spilled.pool) is full too")
        }
        log(.spill, task: task.id, detail: "\(block.pool) → \(spilled.pool) (\(spilled.model))")
        return .spawn(block: spilled, lease: lease)
    }

    /// An idle agent with a clean context, to claim with as it is.
    private func neverPrompted(_ key: ConfigKey) -> SwarmAgentRecord? {
        reusable(key, in: record.agents.filter { $0.neverPrompted == true })
    }

    /// Reuse waits for idle, because a `/clear` typed into a running turn queues behind it. An agent
    /// never prompted gets no `/clear`, and its tab may show no status yet: waiting for one would open
    /// another tab meanwhile. If it is working, someone else prompted it.
    private func reusable(_ key: ConfigKey, in agents: [SwarmAgentRecord]) -> SwarmAgentRecord? {
        SwarmPlanner.reuseCandidate(
            for: key, in: agents,
            isAvailable: { id in
                guard deps.host.sessionExists(id) else { return false }
                return record.agent(id)?.neverPrompted == true ? !deps.host.isAgentWorking(id) : deps.host.isAgentIdle(id)
            },
            headroom: { headroom(of: $0) })
    }

    /// A pool at its own cap is full without asking the allocator: the cap is about concurrency
    /// (a local model serves one agent at a time), which no account's headroom can answer.
    private func leaseIfRoom(_ pool: PoolID) -> AccountLease? {
        if let cap = record.poolCap(pool), record.load(of: pool) + (pendingSpawns[pool] ?? 0) >= cap { return nil }
        return deps.allocator.lease(pool: pool)
    }

    private func resolveKind(_ id: KindID) -> TaskKind? {
        guard let kinds = try? deps.kinds.kinds(project: project) else { return nil }
        return KindResolution.resolve(id, in: kinds)
    }

    private func start(_ plan: LaunchPlan, for task: ReadyTask) {
        switch plan {
        case .waiting: return
        case .reuse(let session):
            record.update(session) { $0.state = .starting; $0.stateSince = now(); $0.marker = nil }
        case .spawn(let block, _):
            pendingSpawns[block.pool, default: 0] += 1
        }
        let id = task.id
        launches[id] = Task { [weak self] in
            guard let self else { return }
            await self.run(plan, for: task)
            self.launches[id] = nil
            self.finishDrainIfIdle()
            self.changed()
        }
    }

    private func run(_ plan: LaunchPlan, for task: ReadyTask) async {
        switch plan {
        case .waiting: return
        case .reuse(let session): await reuse(session, for: task)
        case .spawn(let block, let lease): await spawn(block, lease: lease, for: task)
        }
    }

    private func spawn(_ block: ExecutionBlock, lease: AccountLease?, for task: ReadyTask) async {
        let key = ConfigKey(block)
        // A launch runs as its own task, after the tick that planned it: a pause or stop that
        // landed in between must not open a tab. The lease it was planned with goes back.
        guard mayClaim else {
            pendingSpawns[block.pool] = max(0, (pendingSpawns[block.pool] ?? 1) - 1)
            if let lease { deps.allocator.release(lease) }
            return
        }
        let created = await deps.launcher.createAgent(task: TaskRef(id: task.id, project: project, lane: record.laneRef), block: block, lease: lease)
        pendingSpawns[block.pool] = max(0, (pendingSpawns[block.pool] ?? 1) - 1)
        // An agent with no name cannot claim (br would record an empty actor), so a launch that
        // returns none is a failed launch; its tab is left alone, as with any failed spawn.
        let outcome: Result<(ref: SessionRef, name: String), SpawnError> = created.flatMap { ref in
            guard let name = ref.agentName, !name.isEmpty else {
                return .failure(.launchFailed("the launcher returned no agent name"))
            }
            return .success((ref, name))
        }
        switch outcome {
        case .failure(let error):
            if let lease { deps.allocator.release(lease) }
            noteSpawnFailure(key, because: Self.describe(error))
        case .success(let (ref, name)):
            // The failure count is NOT reset here: a tab that opens but never shows a composer
            // is a failed launch too (spec §10), and resetting on the tab alone let a stuck
            // config open a fresh tab every two minutes forever. The prompt landing resets it.
            var agent = SwarmAgentRecord(session: ref.id, agentName: name, block: block,
                                         lease: lease, task: nil, state: .starting, stateSince: now())
            agent.neverPrompted = true
            agent.freshSince = now()
            record.agents.append(agent)
            log(.spawn, task: task.id, session: ref.id, detail: "\(name) on \(key)")
            await claimAndPrompt(task, session: ref.id)
        }
    }

    private func reuse(_ session: UUID, for task: ReadyTask) async {
        guard let agent = record.agent(session) else { return }
        // Even one that was never prompted: a person may have used its tab since it opened.
        record.update(session) { $0.freshSince = nil }
        // Not for each try at a claim that keeps failing.
        if record.claimFailures[task.id] == nil { log(.reuse, task: task.id, session: session, detail: agent.agentName) }
        // A launch runs after the tick that planned it, and stop() may have retired this agent (lease
        // released) in between: never wake, reset or type into it. A pause or drain means no new work
        // either — waking the tab and typing `/clear` is the start of new work — so the agent goes
        // back to idle, reusable on resume.
        guard isLive(session) else { return }
        guard mayClaim else { becomeIdle(session); return }
        // Whatever it still holds is from its last task, and would block every other agent.
        freeLocks(of: session, because: "its agent has a new task")
        // Its last claim failed, so it has nothing to forget. Not woken either: this claim may fail too,
        // and typing its prompt wakes it.
        if agent.neverPrompted == true { return await claimAndPrompt(task, session: session) }
        // This claim has failed before, and is tried again for hours. Waking a frozen tab lights the
        // display, and a reset ends whatever a person is doing in it: neither until the claim is good.
        if record.claimFailures[task.id] != nil { return await claimAndPrompt(task, session: session, resetting: true) }
        // Nor for a reset that cannot be done at all.
        var reset = ResetOutcome.unsupported
        if deps.launcher.canReset(session) {
            deps.host.wakeIfAsleep(session)
            reset = await deps.launcher.resetContext(session)
        }
        guard reset == .done else {
            // ...or while the reset ran: a retired agent stays retired.
            if isLive(session) { exclude(session, marker: reset.marker) }
            return await replace(agent, for: task)
        }
        await claimAndPrompt(task, session: session)
    }

    /// Spec §10: a new agent instead of one that could not be reset. The task is unclaimed.
    private func replace(_ agent: SwarmAgentRecord, for task: ReadyTask) async {
        log(.resetFailed, task: task.id, session: agent.session, detail: "spawning a fresh agent instead")
        if mayClaim,
           case .spawn(let block, let lease) = await plan(task, block: agent.block.block, allowReuse: false) {
            pendingSpawns[block.pool, default: 0] += 1
            await spawn(block, lease: lease, for: task)
        }
    }

    /// `resetContext` for an agent that holds a claim, which a reset that never ends would keep.
    private func resetInTime(_ session: UUID) async -> ResetOutcome {
        let (answers, answer) = AsyncStream.makeStream(of: ResetOutcome.self)
        let reset = Task { [launcher = deps.launcher] in answer.yield(await launcher.resetContext(session)) }
        let timer = Task { [seconds = deps.resetPatience] in
            guard (try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))) != nil else { return }
            answer.yield(.failed)
        }
        defer { reset.cancel(); timer.cancel() }
        for await first in answers { return first }
        return .failed
    }

    /// An agent that claimed `task` and then could not be reset. The task goes back before the record
    /// lets go of it, so an app that quits meanwhile gives it back at the next launch.
    private func notReset(_ agent: SwarmAgentRecord, holding task: ReadyTask, marker: String) async {
        let session = agent.session
        let returned = await deps.backend.returnToOpen(task.id, project: project)
        guard isLive(session) else {
            // stop() or the sweep retired it meanwhile.
            guard returned else { return }
            record.update(session) { if $0.task == task.id { $0.task = nil } }
            freeLocks(of: session, because: "task \(task.id) was returned")
            return
        }
        guard returned else {
            // It stays as one that a restart cut off: each tick tries again, and so does the next launch.
            log(.error, task: task.id, session: session, detail: "could not return \(task.id); retrying each tick")
            if let lease = record.agent(session)?.lease { deps.allocator.release(lease.lease) }
            record.update(session) { $0.excludedFromReuse = true; $0.marker = marker; $0.lease = nil }
            unreconciled.insert(session)
            changed()
            return
        }
        log(.released, task: task.id, session: session, detail: "\(agent.agentName) could not be reset")
        exclude(session, marker: marker)
        freeLocks(of: session, because: "task \(task.id) was returned")
        await replace(agent, for: task)
    }

    func headroom(of agent: SwarmAgentRecord) -> HeadroomState {
        guard let lease = agent.lease?.lease else { return .unknown }
        return deps.capacity.headroom(for: lease)?.state ?? .unknown
    }

    /// Spec §4 steps 5–7. The claim comes after the spawn because it names the agent the spawn
    /// started; a claim that fails leaves an idle agent the next tick can reuse. `resetting`: the agent
    /// is woken and reset between the claim and the prompt.
    private func claimAndPrompt(_ task: ReadyTask, session: UUID, resetting: Bool = false) async {
        guard let agent = record.agent(session), agent.state != .done else { return }
        // A wave can end while br lists the next one's tasks, or while the agent starts. Its landing is asked
        // before any of those is claimed (`look`), so nothing may be waited for between this and the claim.
        if record.laneRef != nil {
            _ = await freeEndedTasks(isAskingAll: true)
            guard isLive(session) else { return }
        }
        // The swarm may have been paused, drained or stopped while the spawn or reset ran (R4).
        switch record.state {
        case .running where record.hold == nil && record.laneRef != nil && looksFirst:
            becomeIdle(session)
            await tick()
            return
        case .running where record.hold == nil: break
        case .running: becomeIdle(session); return
        case .stopped: retire(agent); return
        case .paused, .idle, .draining: becomeIdle(session); return
        }
        // Saved BEFORE the claim runs (Review Focus: a crash mid-claim).
        record.update(session) { $0.pendingClaim = task.id }
        changed()
        let outcome = await deps.backend.claim(task.id, actor: agent.agentName, project: project)
        // stop() (the menu, or Turn Off) or the closed-tab sweep may have retired the agent while
        // the claim ran, releasing its lease. A claim that landed anyway is given back — Turn Off
        // has already read the claims it returns, so this one would otherwise stay in progress
        // under an agent nobody prompts — and nothing is typed or revived.
        guard isLive(session) else {
            if outcome == .claimed, await deps.backend.returnToOpen(task.id, project: project) {
                log(.released, task: task.id, session: session, detail: "claimed after \(agent.agentName) left the swarm")
            }
            record.update(session) { $0.pendingClaim = nil }
            if outcome == .claimed { freeLocks(of: session, because: "task \(task.id) was returned") }
            return
        }
        switch outcome {
        case .claimed: claimed(task, session: session, detail: agent.agentName)
        case .conflict:
            becomeIdle(session)
            claimFailed(task, as: .conflict, session: session, because: await whyRefused(task.id))
            return
        case .failed(let why):
            // br may have made the claim before it failed to say so (it hung, or was killed).
            let reading = await deps.backend.status(task.id, project: project)
            let landed = reading?.status == "in_progress" && reading?.assignee == agent.agentName
            // As above: a claim that landed for an agent that has left is given back.
            guard isLive(session) else {
                if landed, await deps.backend.returnToOpen(task.id, project: project) {
                    log(.released, task: task.id, session: session, detail: "claimed after \(agent.agentName) left the swarm")
                }
                record.update(session) { $0.pendingClaim = nil }
                if landed { freeLocks(of: session, because: "task \(task.id) was returned") }
                return
            }
            guard landed else {
                // With no reading nothing is known: `pendingClaim` stays, and each tick asks again until
                // br answers.
                if reading == nil { unreconciled.insert(session) } else { becomeIdle(session) }
                claimFailed(task, as: .error, session: session, because: "its claim failed: \(why)")
                return
            }
            claimed(task, session: session, detail: "\(agent.agentName), though the claim said: \(why)")
        }
        if resetting {
            var reset = ResetOutcome.unsupported
            if deps.launcher.canReset(session) {
                deps.host.wakeIfAsleep(session)
                reset = await resetInTime(session)
            }
            // One that was retired meanwhile gives the task back below.
            if reset != .done, isLive(session) { return await notReset(agent, holding: task, marker: reset.marker) }
        }
        // Asked before the last look at whether the agent is still there, as it may wait for git.
        let ownWorktrees = record.laneRef == nil ? await deps.usesOwnWorktrees() : false
        let detail = await deps.backend.taskDetail(task.id, project: project)
            ?? TaskDetail(id: task.id, title: task.title, description: "", acceptance: "",
                          status: "in_progress", assignee: agent.agentName)
        // The same race across the detail read: never type into a retired agent. stop() leaves
        // it holding a claim it was never told about, so that claim goes back; a sweep has
        // already given it back and cleared `task`, so there is nothing left to do then.
        guard isLive(session) else {
            if record.agent(session)?.task == task.id, record.agent(session)?.state == .done,
               await deps.backend.returnToOpen(task.id, project: project) {
                log(.released, task: task.id, session: session, detail: "claimed after \(agent.agentName) left the swarm")
                record.update(session) { $0.task = nil }
                freeLocks(of: session, because: "task \(task.id) was returned")
            }
            return
        }
        // Saved before it is typed: an app that dies meanwhile must not take the context for clean.
        // From here a turn it starts is this task's.
        record.update(session) { $0.neverPrompted = nil; $0.turnSeen = nil; $0.waitsOnPerson = nil; $0.waitsOnWork = nil; $0.workWait = nil }
        changed()
        switch await deps.launcher.deliver(TaskPrompt.text(for: detail, lane: record.laneRef, stack: deps.stack(), ownWorktrees: ownWorktrees), to: session) {
        case .success:
            // The failure count is not reset yet: a prompt that was typed may still be lost.
            // `turnStarted` resets it.
            // A prompt typed into an agent stop() retired meanwhile has been sent; the agent
            // keeps its claim (stop never returns claims) but stays retired.
            guard isLive(session) else { return }
            record.update(session) { $0.state = .working; $0.stateSince = now() }
            noteConversation(session)
            log(.prompt, task: task.id, session: session)
        case .failure(let error):
            await deliveryFailed(session, config: agent.config, task: task.id, error: error)
        }
    }

    private func claimed(_ task: ReadyTask, session: UUID, detail: String) {
        record.update(session) { $0.pendingClaim = nil; $0.task = task.id }
        record.claimFailures[task.id] = nil
        record.waiting.removeAll { $0.task == task.id }
        log(.claim, task: task.id, session: session, detail: detail)
        // Now, not when the launch ends: the agent's first edit must find its claim, or it is not locked.
        changed()
    }

    /// The task is left alone for a while, longer each time, so that it does not keep the swarm from
    /// the next one. Said once, not at each try.
    private func claimFailed(_ task: ReadyTask, as kind: SwarmLogEntry.Kind, session: UUID, because reason: String) {
        guard record.state != .stopped else { return }
        let last = record.claimFailures[task.id]
        let wait = last.map { min($0.wait * 2, ClaimFailure.longestWait) } ?? ClaimFailure.firstWait
        record.claimFailures[task.id] = ClaimFailure(reason: reason, revision: task.revision, wait: wait, until: now() + wait)
        record.waiting.removeAll { $0.task == task.id }
        record.waiting.append(WaitingTask(task: task.id, reason: reason))
        if last?.reason != reason { log(kind, task: task.id, session: session, detail: reason) }
    }

    /// Why br refused a claim, as it has the task now. `br update --status open` leaves the assignee, and
    /// br then lists the task as ready but lets no one else claim it.
    private func whyRefused(_ task: String) async -> String {
        guard let reading = await deps.backend.status(task, project: project), let assignee = reading.assignee else {
            return "its claim was refused"
        }
        return reading.status == "in_progress" ? "\(assignee) claimed it first"
            : "it is \(reading.status) but assigned to \(assignee), so no agent can claim it"
    }

    private func deliveryFailed(_ session: UUID, config: ConfigKey, task: String, error: SpawnError) async {
        // Read before anything else: the tab may be closed below.
        let why = error == .composerTimeout && deps.host.waitsForFolderTrust(session) ? Self.untrusted : Self.describe(error)
        // Spec §10: the claim goes back to open and the agent is left alone (not killed), but a
        // tab that never showed a composer is never typed into again.
        let returned = await deps.backend.returnToOpen(task, project: project)
        // stop() may have retired the agent while the deliver or this give-back awaited; a retired
        // agent keeps its done state and its marker (its lease is already released).
        guard isLive(session) else {
            freeLocks(of: session, because: "task \(task) was returned")
            return
        }
        exclude(session, marker: error == .composerTimeout ? "stuck at start" : "prompt failed")
        freeLocks(of: session, because: "task \(task) was returned")
        log(error == .composerTimeout ? .stuck : .error, task: task, session: session, detail: why)
        if returned { failedLaunches[config.rawValue, default: []].append((task, session)) }
        closeTrialTab(session)
        // A tab that never took its prompt is a failed launch (spec §10). Counted, so a config
        // that is stuck every time pauses the swarm after three instead of opening a fresh tab
        // per slot every two minutes forever.
        noteSpawnFailure(config, because: why)
    }

    /// Idle and never reused again (spec §10). Such an agent never takes work, so its lease goes
    /// back now rather than sitting held, uncounted against the cap, until the swarm stops;
    /// `lease` is cleared so stop() does not release it a second time.
    private func exclude(_ session: UUID, marker: String) {
        if let lease = record.agent(session)?.lease { deps.allocator.release(lease.lease) }
        becomeIdle(session)
        record.update(session) { $0.excludedFromReuse = true; $0.marker = marker; $0.lease = nil }
    }

    private func noteSpawnFailure(_ key: ConfigKey, because why: String) {
        let count = (record.spawnFailures[key.rawValue] ?? 0) + 1
        record.spawnFailures[key.rawValue] = count
        log(.spawnFailed, detail: "\(key): \(why)")
        // Spec §10: three in a row on one config pause the swarm, so a broken login does not chew
        // through every ready task. Only a running swarm pauses: a launch that fails after stop()
        // must not resurrect the swarm as paused.
        guard count >= SwarmTiming.spawnFailureLimit, record.state == .running else { return }
        let pauses = (record.launchRetry?.pauses ?? 0) + 1
        let waits = SwarmTiming.launchRetryWaits
        let at = now().addingTimeInterval(waits[min(pauses, waits.count) - 1])
        // The config's fault, then. Holding the tasks as well would leave the retry nothing to try.
        failedLaunches[key.rawValue] = nil
        record.state = .paused
        record.launchRetry = LaunchRetry(config: key.rawValue, pauses: pauses, at: at)
        record.banner = "Paused: \(count)\(Self.launchPauseMark)\(key) — \(why)"
            + " · Tries again at \(at.formatted(date: .omitted, time: .shortened))"
        log(.pause, detail: record.banner ?? "")
    }

    /// In the banner of every pause over failing launches, and in no other.
    private static let launchPauseMark = " launches in a row failed for "

    /// A swarm that paused itself starts again once its wait is up, one launch at a time
    /// (`launchesAllowed`). Its failure counts stay, so one more failure pauses it again, for
    /// longer. A pause saved before swarms retried has waited long enough.
    private func retryLaunches() {
        guard record.state == .paused, record.banner?.contains(Self.launchPauseMark) == true, deps.mayStart() else { return }
        let failing = record.spawnFailures.max { $0.value < $1.value }?.key ?? ""
        var retry = record.launchRetry ?? LaunchRetry(config: failing, pauses: 1, at: now())
        guard now() >= retry.at else { return }
        retry.at = now()
        record.launchRetry = retry
        record.state = .running
        record.banner = nil
        log(.resume, detail: "trying again after failed launches")
    }

    /// The agent started a turn: if it holds a task, its prompt arrived.
    func turnStarted(_ session: UUID) {
        guard isLive(session), let agent = record.agent(session), agent.task != nil, agent.turnSeen != true else { return }
        record.update(session) { $0.turnSeen = true }
        noteConversation(session)
        launchWorked(agent)
        changed()
    }

    /// The agent works, so its config launches. While launches have been failing, only an agent the
    /// current trial launched says so: one from before it, or a reused one, opened no new tab.
    private func launchWorked(_ agent: SwarmAgentRecord) {
        let config = agent.config.rawValue
        // On whichever config it was tried before.
        failedLaunches = failedLaunches.mapValues { $0.filter { $0.task != agent.task } }
        guard let retry = record.launchRetry else {
            record.spawnFailures[config] = nil
            blameFailedLaunches(config)
            return
        }
        guard isTrialLaunch(agent) else { return }
        record.spawnFailures[config] = nil
        if retry.config.isEmpty || retry.config == config { record.launchRetry = nil }
    }

    /// Agents on the config get to work, so a task whose agent on it never took its prompt lost that agent
    /// itself. That may be wrong (agents at work for long, while no new one starts), but failures then never
    /// come three in a row, and nothing else ends the tabs. A task that is not ready any more is let be.
    private func blameFailedLaunches(_ config: String) {
        for failed in failedLaunches.removeValue(forKey: config) ?? [] where record.ranking.contains(failed.task) {
            let isTaken = inFlightTasks.contains(failed.task)
                || record.agents.contains { $0.task == failed.task || $0.pendingClaim == failed.task }
            // Another agent is trying it: not before that is over.
            if isTaken { failedLaunches[config, default: []].append(failed) }
            else { lost(failed.task, by: failed.session, settled: true) }
        }
    }

    private func isTrialLaunch(_ agent: SwarmAgentRecord) -> Bool {
        guard record.state == .running, let retry = record.launchRetry, let fresh = agent.freshSince else { return false }
        return fresh >= retry.at
    }

    /// Closes the tab of a trial launch that never took its prompt. The tabs that made the swarm
    /// pause stay open to show why; one more from every trial would bury the sidebar. Never a tab
    /// that has worked, or that someone has started something in.
    private func closeTrialTab(_ session: UUID) {
        guard let agent = record.agent(session), agent.turnSeen != true, isTrialLaunch(agent),
              !deps.host.isAgentWorking(session) else { return }
        deps.launcher.close(session)
    }

    /// Agents that wait on a person or on other work fill no slot, until they work again.
    private func noteWaits() {
        for agent in record.agents where agent.state == .working {
            let waits = deps.waitsOnPerson(agent.session)
            if waits != (agent.waitsOnPerson ?? false) { record.update(agent.session) { $0.waitsOnPerson = waits } }
            let forWork = deps.waitsOnWork(agent.session)
            if forWork != (agent.waitsOnWork ?? false) { record.update(agent.session) { $0.waitsOnWork = forWork } }
        }
    }

    func setWorkWait(_ wait: WorkWait, for session: UUID) {
        guard let agent = record.agent(session), agent.workWait != wait else { return }
        record.update(session) { $0.workWait = wait }
        changed()
    }

    func logWake(_ session: UUID, task: String, _ wake: WorkWait.Wake) {
        let name = record.agent(session)?.agentName ?? ""
        switch wake {
        case .landed(let tasks): log(.wakeAgent, task: task, session: session, detail: "\(name): \(tasks.joined(separator: ", ")) closed")
        case .lookAgain: log(.wakeAgent, task: task, session: session, detail: "\(name): look again")
        }
    }

    /// A prompt that was typed may never have arrived (a screen that was not ready for it), and
    /// then nothing else ever happens: the agent sits idle holding a task it was never told about.
    /// Such a task goes back to open, and the agent is never used again.
    ///
    /// Only on proof that no turn began: the agent is idle, no turn of it was ever seen, and its
    /// transcript shows none. An agent that may have started keeps its task.
    private func returnLostTasks() async {
        for agent in record.agents where agent.state == .working && agent.turnSeen != true {
            if deps.host.isAgentWorking(agent.session) { turnStarted(agent.session); continue }
            guard let task = agent.task, now().timeIntervalSince(agent.stateSince) >= SwarmTiming.lostPromptAfter,
                  isLost(agent), !reclaiming.contains(agent.session), reclaimable(agent.session) != nil else { continue }
            // Kept from the lease, the sweep and a need release meanwhile, so the task goes back once.
            reclaiming.insert(agent.session)
            defer { reclaiming.remove(agent.session) }
            guard let reading = await deps.backend.status(task, project: project), reading.status == "in_progress",
                  reading.assignee == agent.agentName else { continue }
            // Every wait may have been long enough for it to start, or to leave the swarm.
            guard isLive(agent.session), let current = record.agent(agent.session), isLost(current), current.task == task,
                  await deps.backend.returnToOpen(task, project: project) else { continue }
            guard isLive(agent.session), record.agent(agent.session)?.task == task else { continue }
            // It started after all, while the task was being given back: the task is its own again.
            if record.agent(agent.session)?.turnSeen == true || deps.host.isAgentWorking(agent.session),
               await deps.backend.claim(task, actor: agent.agentName, project: project) == .claimed {
                turnStarted(agent.session)
                continue
            }
            guard isLive(agent.session), record.agent(agent.session)?.task == task else { continue }
            exclude(agent.session, marker: "never started")
            freeLocks(of: agent.session, because: "task \(task) was returned")
            failedLaunches[agent.config.rawValue, default: []].append((task, agent.session))
            log(.stuck, task: task, session: agent.session, detail: "\(agent.agentName) never started; the task is open again")
            closeTrialTab(agent.session)
            noteSpawnFailure(agent.config, because: "the agent never started on its prompt")
        }
    }

    private func isLost(_ agent: SwarmAgentRecord) -> Bool {
        guard agent.state == .working, agent.turnSeen != true, let task = agent.task, !deps.inHandoff(task),
              deps.host.sessionExists(agent.session), deps.host.isAgentIdle(agent.session) else { return false }
        switch deps.turnEvidence(agent.session, agent.stateSince) {
        case .notStarted: return true
        case .started: turnStarted(agent.session); return false
        case .unknown: return false
        }
    }

    /// Agents of `previous` (the stopped record this launch replaces) still holding a claim become
    /// this swarm's working agents (marker "adopted", a lease from the allocator when one is free,
    /// else excludedFromReuse). Returns adopted task ids.
    ///
    /// Stop keeps claims with their agents, and the launch drops the stopped record, so without
    /// this a stop → relaunch left every such claim held by an agent no swarm tracks. Only a claim
    /// br still shows under that agent's name is adopted; a closed task, or one someone else holds
    /// now, is not. A status that cannot be read adopts: `taskSetChanged` frees the agent once br
    /// answers otherwise. A tab that is gone is left to the next sweep, which gives the claim back.
    func adopt(from previous: SwarmRecord) async -> [String] {
        adopting = true
        defer { adopting = false }
        var adopted: [String] = []
        for agent in previous.agents where agent.state == .done && agent.marker != "tab closed" {
            guard let task = agent.task, record.agent(agent.session) == nil,
                  !record.agents.contains(where: { $0.task == task }) else { continue }
            if let reading = await deps.backend.status(task, project: project),
               reading.status != "in_progress" || reading.assignee != agent.agentName { continue }
            // Re-checked after the read: a stop() meanwhile still records the claim (as a stopped
            // swarm's agent keeps it), so it is never dropped from every record.
            guard record.agent(agent.session) == nil, !record.agents.contains(where: { $0.task == task }) else { continue }
            let live = record.state != .stopped
            let lease = live ? leaseIfRoom(agent.block.block.pool) : nil
            var next = SwarmAgentRecord(session: agent.session, agentName: agent.agentName, block: agent.block.block,
                                        lease: lease, task: task, state: live ? .working : .done, stateSince: now())
            next.marker = "adopted"
            next.conversations = agent.conversations
            next.turnSeen = true
            next.excludedFromReuse = lease == nil
            record.agents.append(next)
            adopted.append(task)
            log(.adopt, task: task, session: agent.session, detail: "\(agent.agentName) kept \(task) from the stopped swarm")
        }
        if !adopted.isEmpty { changed() }
        return adopted
    }

    /// Run once for a swarm restored from disk (`SwarmService` calls it). A `starting` agent or one
    /// with a `pendingClaim` was cut off before its prompt landed: any claim it holds goes back
    /// to open, because the agent never heard about the task, and the agent becomes idle.
    /// An agent whose claim cannot be read or reopened is left untouched and retried each tick.
    func reconcileAfterRestart() async {
        for agent in record.agents where agent.state == .starting || agent.pendingClaim != nil {
            await reconcileRestored(agent)
        }
        changed()
    }

    private func retryUnreconciled() async {
        for session in unreconciled {
            guard let agent = record.agent(session), agent.state == .starting || agent.pendingClaim != nil else {
                unreconciled.remove(session); continue
            }
            await reconcileRestored(agent)
        }
    }

    /// A status that cannot be read keeps the task listed; one now closed or held by someone
    /// else is dropped, never taken back.
    private func retryUnreturned() async {
        for (task, agentName) in unreturned.sorted(by: { $0.key < $1.key }) {
            guard let reading = await deps.backend.status(task, project: project) else { continue }
            guard reading.status == "in_progress", reading.assignee == agentName else {
                unreturned[task] = nil; continue
            }
            if await deps.backend.returnToOpen(task, project: project) {
                unreturned[task] = nil
                log(.released, task: task, detail: "given back after \(agentName) left the swarm on a need")
            }
        }
    }

    private func reconcileRestored(_ agent: SwarmAgentRecord) async {
        let settled = await giveBackHeldTasks(of: agent, detail: "claimed but never prompted") {
            $0.status == "in_progress" && $0.assignee == agent.agentName
        }
        guard settled else { unreconciled.insert(agent.session); return }
        unreconciled.remove(agent.session)
        // Turn Off's stop() or a sweep may have retired the agent during the reads (its lease is
        // released then): the claims it held are given back either way, but only a live agent
        // becomes idle — becoming idle would revive a retired one with a released lease.
        if isLive(agent.session) { becomeIdle(agent.session) }
        else { record.update(agent.session) { $0.pendingClaim = nil; $0.task = nil } }
        freeLocks(of: agent.session, because: "its task was returned")
    }

    /// Returns every task the agent holds (`task`, `pendingClaim`) that `shouldReopen` accepts to
    /// open. False means nothing may be concluded yet and the agent must stay untouched: a status
    /// that could not be read is never treated as "open and ours", and a reopen that failed leaves
    /// the task in_progress under that name, so clearing the record would orphan it.
    /// `lost`: the agent could not go on with them.
    private func giveBackHeldTasks(of agent: SwarmAgentRecord, detail: String, lost: Bool = false,
                                   shouldReopen: (TaskStatusReading) -> Bool) async -> Bool {
        var readings: [(task: String, reading: TaskStatusReading)] = []
        for task in Set([agent.task, agent.pendingClaim].compactMap { $0 }).sorted() {
            guard let reading = await deps.backend.status(task, project: project) else { return false }
            readings.append((task, reading))
        }
        // By this agent, that is: one it was only about to claim may have been closed elsewhere.
        for (task, reading) in readings where reading.status == "closed" && reading.assignee == agent.agentName {
            await noteClose(task)
        }
        var allReopened = true
        for (task, reading) in readings where shouldReopen(reading) {
            if await deps.backend.returnToOpen(task, project: project) {
                log(.released, task: task, session: agent.session, detail: detail)
                if lost, reading.status == "in_progress" { self.lost(task, by: agent.session) }
            } else { allReopened = false }
        }
        return allReopened
    }

    /// agy asks this of every new worktree, and only a person can answer.
    static let untrusted = "its tab waited for you to trust the folder, and nobody answered within two minutes"

    private func becomeIdle(_ session: UUID) {
        record.update(session) { $0.pendingClaim = nil; $0.task = nil; $0.state = .idle; $0.stateSince = now() }
    }

    static func describe(_ error: SpawnError) -> String {
        switch error {
        case .launchFailed(let why): why
        case .composerTimeout: "no composer within two minutes"
        case .unsupportedAgent(let agent): "no adapter named \(agent)"
        case .claimConflict(let task): "\(task) was claimed elsewhere"
        }
    }

    func log(_ kind: SwarmLogEntry.Kind, task: String? = nil, session: UUID? = nil, detail: String = "") {
        store.append(SwarmLogEntry(at: now(), kind: kind, task: task, session: session, detail: detail), swarm: record.id)
    }

    func changed() { onChange(record) }

    /// For the lane's half of the controller, which is in a file of its own.
    func change(_ body: (inout SwarmRecord) -> Void) {
        body(&record)
        changed()
    }
}

/// What an agent's transcript says about whether it has started a turn since it was prompted.
enum TurnEvidence: Equatable { case started, notStarted, unknown }

extension CapacityReader {
    /// The headroom row for the account a lease holds, or nil when the reader does not list it.
    func headroom(for lease: AccountLease) -> AccountHeadroom? {
        headroom(pool: lease.pool).first { $0.account == lease.account }
    }
}
