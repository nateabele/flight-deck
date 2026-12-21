import Foundation
import IntakeKit

/// The swarms' branch lanes: which one a swarm gets, what the file locks and the landing ask about them,
/// and their removal.
extension SwarmService {
    /// A task that br calls ready, where it is not known yet whether the code it needs is there.
    static let codeUnread = "checking whether the code it builds on is in this checkout"

    // MARK: Starting

    /// Decided at launch and saved with the record, so that two swarms started together cannot get one lane.
    /// `previous` is the stopped swarm of the same intake.
    func chooseLane(for record: inout SwarmRecord, replacing previous: SwarmRecord?) {
        guard let laneKeeper else { return }
        let others = records(forProject: record.project).filter { $0.id != previous?.id }
        let title = record.intake.flatMap { intakeTitle($0) } ?? ""
        switch laneKeeper.choose(project: record.project, intake: record.intake, title: title, others: others, previous: previous,
                                  isOpen: { !isClosed($0, record.project) }) {
        case .main(let note): record.laneNote = note
        case .branch(let name, let worktree, let index):
            record.lane = .branch(name: name, worktree: worktree)
            record.laneIndex = index
            let last = previous?.lane == record.lane ? previous : nil, isThere = laneKeeper.hasWorktree(worktree)
            record.laneMade = last?.isLaneMade ?? false
            // Ready as it is only when that was saved: an older build drops it, also in the middle of a setup.
            if last?.laneMade != true || !isThere { record.hold = .preparing }
            // The setup of a folder that somebody deleted says nothing about the next one.
            record.setupRun = last?.laneMade == true && !isThere ? nil : last?.setupRun
        }
    }

    /// Before a swarm starts beside another one: whether the project's agents use worktrees of their own must be
    /// known by then, as `LaneKeeper.choose` does not wait for git. Costs nothing where no other swarm is live.
    func readOwnWorktrees(project: String, startingFor intake: UUID?) async {
        guard let ownWorktrees, let intake, liveRecords(forProject: project).contains(where: { $0.intake != intake }) else { return }
        await ownWorktrees.look(project)
    }

    /// An older build keeps a swarm's `lane` and drops the rest. Such a lane gets the lowest free number, and
    /// one at work is made ready again: its folder is there before its copies and its setup are.
    static func numberLanes(_ records: inout [SwarmRecord]) {
        for i in records.indices where records[i].keepsLane && records[i].laneIndex == nil {
            let taken = Set(records.filter { $0.keepsLane && $0.project == records[i].project }.compactMap(\.laneIndex))
            records[i].laneIndex = (1...).first { !taken.contains($0) }
            if records[i].state != .stopped, records[i].hold == nil { records[i].hold = .preparing }
        }
    }

    func prepareLane(_ record: SwarmRecord) async -> Result<Void, LaneKeeper.Failure> {
        guard let laneKeeper else { return .failure(.init(why: "this build cannot make worktrees")) }
        // By id: the controller may have been built again meanwhile (`rebuildControllers`).
        let result = await laneKeeper.prepare(record, started: { [weak self] in self?.controller(id: record.id)?.setupStarted($0) })
        if case .success = result { onWorktreeReady(record.project, record.checkout) }
        return result
    }

    // MARK: What others ask

    /// Holds a swarm for a landing ("landing wave 2"), or lets it go on. It goes on at once.
    func setHold(_ hold: SwarmHold?, swarm: UUID) {
        guard let controller = controller(id: swarm) else { return }
        controller.setHold(hold)
        if hold == nil { track { await controller.tick() } }
    }

    /// The project's branch lanes at work whose worktree is there. From memory: the file locks ask on every
    /// edit.
    func lanes(project: String) -> [LaneRoot] {
        let lanes = records.values.filter { $0.hasWorktree && $0.state != .stopped }
        guard !lanes.isEmpty else { return [] }
        let key = Self.key(project)
        return lanes.filter { Self.key($0.project) == key }.map { LaneRoot(lane: $0.lockLane, root: $0.checkout) }
            .sorted { $0.lane < $1.lane }
    }

    /// Whether the project has a branch lane that is at work or was never removed. Asked for each ready task
    /// on each tick, so a Mac with no lane must not pay for it.
    func keepsLane(project: String) -> Bool {
        let lanes = records.values.filter(\.keepsLane)
        guard !lanes.isEmpty else { return false }
        let key = Self.key(project)
        return lanes.contains { Self.key($0.project) == key }
    }

    func sharedStack(project: String) -> String? { keepsLane(project: project) ? laneKeeper?.sharedStack(project) : nil }

    /// The lane an earlier conversation belongs to, for one that is opened again: that of the agent that had
    /// it, or the one its folder is in. An agent that last worked in the main checkout has that as its
    /// folder, so the records go first. A stopped lane counts while its worktree is there.
    func lane(conversation: UUID, folder: String) -> LaneRef? {
        let newest = allRecords.reversed()
        func usable(_ record: SwarmRecord) -> LaneRef? {
            guard record.keepsLane, record.state != .stopped || laneKeeper?.hasWorktree(record.checkout) == true else { return nil }
            return record.laneRef
        }
        for record in newest where record.agents.contains(where: { $0.session == conversation || $0.conversations?.contains(conversation) == true }) {
            return usable(record)
        }
        guard newest.contains(where: \.keepsLane), let real = CheckoutPath.real(folder) else { return nil }
        for record in newest where record.keepsLane {
            guard let top = CheckoutPath.real(record.checkout), real == top || CheckoutPath.isBelow(top, real: real) else { continue }
            if let lane = usable(record) { return lane }
        }
        return nil
    }

    /// `path`, as `SwarmLocks.paths(heldBy:)` names it, without this Mac's folders: "<path> (on main)" or
    /// "<path> (on <branch>)" for a file of another checkout.
    func publicPath(_ path: String, project: String) -> String {
        guard path.hasPrefix("/") else { return path }
        let full = CheckoutPath.real(path) ?? path
        var places = [(root: project, lane: LockHolder.mainLane)]
        places += records(forProject: project).compactMap { record in record.laneRef.map { ($0.worktree, $0.branch) } }
        let inside = places.compactMap { place -> (path: String, lane: String)? in
            let root = CheckoutPath.real(place.root) ?? place.root
            guard CheckoutPath.isBelow(root, real: full) else { return nil }
            return (String(full.dropFirst(root.count + 1)), place.lane)
        }
        // The longest root around it: one checkout may be inside another.
        guard let place = inside.min(by: { $0.path.utf8.count < $1.path.utf8.count }) else {
            return (path as NSString).lastPathComponent + " (in another folder)"
        }
        return "\(place.path) (on \(place.lane))"
    }

    // MARK: Code that has not arrived

    /// The reconciler's last pass: `reading` is nil for a project with no lane. Free slots take what may be
    /// claimed now.
    func setCode(_ reading: LaneCode.Reading?, project key: String) {
        let before = code[key]
        code[key] = reading
        guard let reading, reading.hidden != before?.hidden || reading.checkouts != before?.checkouts
                || reading.graph != before?.graph else { return }
        for record in liveRecords(forProject: key) where record.state == .running && record.hold == nil {
            track { [weak self] in await self?.controller(id: record.id)?.tick() }
        }
    }

    /// Why `task`, which br calls ready, must not be claimed yet (`SwarmController.Dependencies.hidden`).
    /// br can be ahead of the graph: it lists a task the moment its last prerequisite is closed, and where
    /// that one's code is has then not been looked up.
    func waitsForCode(_ task: String, swarm id: UUID) -> TaskWhy? {
        guard let record = record(id: id), keepsLane(project: record.project) else { return nil }
        let key = Self.key(record.project)
        guard let reading = code[key], reading.checkouts[id] == LaneCode.checkout(of: record),
              ReconcilePlanner.isReady(task, in: reading.graph) else { return .waiting(Self.codeUnread) }
        guard let missing = reading.hidden[id]?[task] else { return nil }
        let title = reading.graph.beads[missing.prerequisite]?.title ?? missing.prerequisite
        return missing.unsure ? .codeUnknown(id: missing.prerequisite, title: title)
            : .waitingForCode(id: missing.prerequisite, title: title)
    }

    /// Of the closed `tasks`, those that have not reached the swarm's checkout: closed on another branch, and
    /// not merged here. A stopped agent is not woken for them (`BlockedAgentWaker`). Nothing, and no git call,
    /// in a project with no lane.
    func codeNotThere(_ tasks: Set<String>, swarm: SwarmRecord) async -> Set<String> {
        guard !tasks.isEmpty, keepsLane(project: swarm.project), let laneCode else { return [] }
        return await laneCode.absent(tasks, in: swarm)
    }

    /// The stopped agents of the swarm that wait for code that main has and the swarm lacks, each with those tasks:
    /// the closed `tasks` that its stop line names or that its own task depends on, as `BlockedAgentWaker` reads
    /// them. A stop for a person alone names none.
    func stoppedAgentsWaiting(for tasks: Set<String>, swarm: SwarmRecord) async -> [UUID: Set<String>] {
        guard !tasks.isEmpty else { return [:] }
        var waiting: [UUID: Set<String>] = [:]
        for agent in await stoppedWants(in: swarm, among: tasks) {
            // Unreadable is not "nothing to wait for": the next pass asks again.
            guard let wanted = agent.wanted else { continue }
            let missing = await codeNotThere(wanted, swarm: swarm)
            if !missing.isEmpty { waiting[agent.session] = missing }
        }
        return waiting
    }

    /// An agent that stopped with `WAITING:` or `BLOCKED:`, and what it waits for.
    struct StoppedAgent: Equatable {
        let session: UUID
        let name: String
        /// Of the tasks that were asked about, those its stop line names or its own task depends on, not its own.
        /// Nil while br could not say.
        let wanted: Set<String>?
    }

    /// What br said of one stopped agent's task, and the report it was read for.
    struct DependencyRead {
        var task: String
        var report: String?
        var reportedAt: Date?
        var readAt: Date
        /// Nil: br did not answer, which is kept as "not known" and never as "no dependencies".
        var tasks: [String]?
    }

    /// How long a stopped agent's dependencies are believed: the waker asks again once a minute too.
    static let dependenciesKeptFor: TimeInterval = 60

    /// What the task of a stopped agent depends on. Asked of br once a minute at most for each agent, and again as
    /// soon as the agent reports anew: a landing pass asks about every stopped agent each 20 s, and a `br` that
    /// hangs must not hold it up for each of them. Nil when br could not say, and that is kept for the minute as well:
    /// asked again at each call, a `br` that hangs would hold the pass up for its whole time limit each time.
    private func dependencies(ofStopped session: UUID, task: String, project: URL) async -> [String]? {
        let report = signals[session]
        if let kept = dependencyReads[session], kept.task == task, kept.report == report?.blocked, kept.reportedAt == report?.blockedAt,
           (0..<Self.dependenciesKeptFor).contains(currentTime.timeIntervalSince(kept.readAt)) { return kept.tasks }
        let tasks = await backend.dependencies(of: task, project: project)
        dependencyReads[session] = DependencyRead(task: task, report: report?.blocked, reportedAt: report?.blockedAt, readAt: currentTime, tasks: tasks)
        return tasks
    }

    /// Each stopped agent of the swarm and what it waits for among `known`. Nothing in a project with no lane.
    func stoppedWants(in swarm: SwarmRecord, among known: Set<String>) async -> [StoppedAgent] {
        guard !known.isEmpty, keepsLane(project: swarm.project) else { return [] }
        let project = URL(fileURLWithPath: swarm.project, isDirectory: true)
        var stopped: [StoppedAgent] = []
        for agent in swarm.agents where agent.state == .working {
            guard let task = agent.task, isStopped(agent.session), let said = signals[agent.session] else { continue }
            guard let dependencies = await dependencies(ofStopped: agent.session, task: task, project: project) else {
                stopped.append(StoppedAgent(session: agent.session, name: agent.agentName, wanted: nil))
                continue
            }
            let wanted = WorkWait.tasks(in: said.blocked ?? "", known: known).union(dependencies).intersection(known).subtracting([task])
            stopped.append(StoppedAgent(session: agent.session, name: agent.agentName, wanted: wanted))
        }
        return stopped
    }

    /// The agents of the swarm, when every one that is left has stopped to wait and none is being started: nothing in
    /// the lane works. Nil when one works, or when no agent is left, or when an agent is not read yet.
    /// `ignoringStarts`: an agent that is being started does not count, so the others are what is asked about: a
    /// landing must not begin under the launch that its own step back freed.
    func stoppedAgents(of swarm: SwarmRecord, among known: Set<String>, ignoringStarts: Bool = false) async -> [StoppedAgent]? {
        guard let controller = controller(id: swarm.id), ignoringStarts || !controller.isStarting else { return nil }
        let active = swarm.agents.filter { ignoringStarts ? $0.state == .working : $0.state == .starting || $0.state == .working }
        guard !active.isEmpty, active.allSatisfy({ $0.state == .working && isStopped($0.session) }) else { return nil }
        let stopped = await stoppedWants(in: swarm, among: known)
        guard stopped.count == active.count, stopped.allSatisfy({ $0.wanted != nil }) else { return nil }
        return stopped
    }

    // MARK: Ending

    func isUnlanded(_ swarm: UUID) async -> Bool {
        if let hasUnlandedWork { return await hasUnlandedWork(swarm) }
        guard let record = record(id: swarm), let laneKeeper else { return true }
        return await laneKeeper.hasUnlandedWork(record)
    }

    static func isRetirable(_ record: SwarmRecord) -> Bool {
        record.state == .stopped && record.stopCause == .finished && record.isLaneMade
    }

    /// How long after the app started a tab that has said nothing yet may still turn out to work.
    static let tabsKnownAfter: TimeInterval = 120

    /// Whether a tab of the lane works, or may: any open tab that works there, also one that an earlier swarm
    /// of the intake opened and no record names any more.
    func isAtWork(_ swarm: SwarmRecord) -> Bool {
        guard let lane = swarm.laneRef, let host else { return false }
        let tabs = Set(swarm.agents.map(\.session)).union(host.tabs(inLane: lane.worktree)).filter(host.sessionExists)
        let isNew = currentTime.timeIntervalSince(startedAt) < Self.tabsKnownAfter
        return tabs.contains { host.isAgentWorking($0) || (isNew && !host.knowsActivity($0)) }
    }

    /// Removes the lanes that finished, each once nothing works in it.
    func retireFinishedLanes() {
        guard let laneKeeper else { return }
        for id in retiring {
            guard let record = record(id: id), Self.isRetirable(record) else { retiring.remove(id); continue }
            guard !isAtWork(record) else { continue }
            retiring.remove(id)
            track { [weak self] in await self?.retire(record, with: laneKeeper) }
        }
    }

    private func retire(_ record: SwarmRecord, with keeper: LaneKeeper) async {
        guard let lane = record.laneRef else { return }
        // Asked again: an agent may have gone on after it closed its last task.
        let place = keeper.hasWorktree(lane.worktree) ? await keeper.place(record) : .clean
        let isUnlanded = place == .clean ? await isUnlanded(record.id) : true
        let main = isUnlanded ? nil : await keeper.mainBranch(of: record.project)
        // Its intake may have started again meanwhile, in the same lane.
        guard let now = self.record(id: record.id), Self.isRetirable(now) else { return }
        guard !isAtWork(record) else { retiring.insert(record.id); return }
        guard case .branch(let main)? = main else { return landAgain(record) }
        let text: String
        switch await keeper.retire(record, main: main) {
        case .removed:
            text = "\(lane.branch) is on \(main), so its worktree is in the Trash and its branch is gone"
            laneRemoved(record.id)
        case .kept(let why):
            laneKept(record.id, because: why)
            text = "\(lane.branch) is kept in \(lane.worktree): \(why)"
        }
        // One that is kept is tried at each start of the app, and said once.
        if store.log(swarm: record.id).last(where: { $0.kind == .lane })?.detail != text {
            store.append(SwarmLogEntry(at: currentTime, kind: .lane, detail: text), swarm: record.id)
        }
    }

    /// A finished swarm has work that is not on main after all. It goes on waiting for its landing, or pauses
    /// over what is not committed, as if it had not finished.
    private func landAgain(_ record: SwarmRecord) {
        guard let swarm = startAgain(record.id) else { return }
        setHold(.lastWave, swarm: swarm.id)
    }

    /// Starts the swarm of a stopped record again as it was, in its lane. Nil where Flight Control is off, or
    /// another swarm runs its intake.
    @discardableResult
    func startAgain(_ id: UUID) -> SwarmRecord? {
        guard let record = record(id: id), record.state == .stopped, isEnabled(record.project) else { return nil }
        return launch(project: record.project, cap: record.cap, poolCaps: record.poolCaps, filter: record.filter, autoCap: record.autoCap)
    }

    /// Notices lanes that a person removed by hand, or an app that was quit in the middle of it. Git is asked
    /// only about a stopped lane whose folder is gone.
    func forgetGoneLanes(project key: String) {
        guard let laneKeeper else { return }
        for record in records.values where record.state == .stopped && record.isLaneMade && Self.key(record.project) == key {
            guard !retiring.contains(record.id), !laneKeeper.hasWorktree(record.checkout) else { continue }
            track { [weak self] in
                guard await laneKeeper.hasNoBranch(record), let self, self.record(id: record.id)?.state == .stopped else { return }
                laneRemoved(record.id)
            }
        }
    }

    /// The projects that keep a lane and have a live swarm, whose task graph is therefore needed, whether or
    /// not an intake of theirs is listed.
    var laneProjects: [String] {
        let keeping = Set(records.values.filter(\.keepsLane).map { Self.key($0.project) })
        guard !keeping.isEmpty else { return [] }
        return keeping.intersection(records.values.filter { $0.state != .stopped }.map { Self.key($0.project) }).sorted()
    }

}
