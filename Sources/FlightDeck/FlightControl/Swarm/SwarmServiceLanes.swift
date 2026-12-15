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
        switch laneKeeper.choose(project: record.project, intake: record.intake, title: title, others: others, previous: previous) {
        case .main(let note): record.laneNote = note
        case .branch(let name, let worktree, let index):
            record.lane = .branch(name: name, worktree: worktree)
            record.laneIndex = index
            record.laneMade = false
            if let previous, previous.lane == record.lane {
                record.laneMade = previous.isLaneMade
                record.setupRun = previous.setupRun
            }
            // One that was made already, and is still there, is ready.
            if !record.isLaneMade || !laneKeeper.hasWorktree(worktree) {
                record.hold = .preparing
                if record.isLaneMade { record.setupRun = nil }
            }
        }
    }

    /// Gives each saved lane that has no number the lowest free one: an older build keeps the lane only.
    static func numberLanes(_ records: inout [SwarmRecord]) {
        for i in records.indices where records[i].keepsLane && records[i].laneIndex == nil {
            let taken = Set(records.filter { $0.keepsLane && $0.project == records[i].project }.compactMap(\.laneIndex))
            records[i].laneIndex = (1...).first { !taken.contains($0) }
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

    /// Whether the project has a branch lane that is at work or was never removed.
    func keepsLane(project: String) -> Bool { records(forProject: project).contains(where: \.keepsLane) }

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
        // With no intake listed nobody reads the project's tasks, and there would be no end to the wait.
        if let reconciled, !reconciled.contains(key) { return nil }
        guard let reading = code[key], reading.checkouts[id] == LaneCode.checkout(of: record),
              ReconcilePlanner.isReady(task, in: reading.graph) else { return .waiting(Self.codeUnread) }
        guard let missing = reading.hidden[id]?[task] else { return nil }
        let title = reading.graph.beads[missing.prerequisite]?.title ?? missing.prerequisite
        return missing.unsure ? .codeUnknown(id: missing.prerequisite, title: title)
            : .waitingForCode(id: missing.prerequisite, title: title)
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

    /// Removes the lanes that finished, each once no agent works in it. One that is kept is tried again when
    /// the app starts.
    func retireFinishedLanes() {
        guard let laneKeeper else { return }
        for id in retiring {
            guard let record = record(id: id), Self.isRetirable(record) else { retiring.remove(id); continue }
            guard !record.agents.contains(where: { host?.isAgentWorking($0.session) == true }) else { continue }
            retiring.remove(id)
            track { [weak self] in await self?.retire(record, with: laneKeeper) }
        }
    }

    private func retire(_ record: SwarmRecord, with keeper: LaneKeeper) async {
        guard let lane = record.laneRef else { return }
        let removal: LaneWorktree.Removal
        if await isUnlanded(record.id) {
            removal = .kept("it may have work that is not on main")
        } else {
            let main: String?
            if let mainBranch { main = await mainBranch(record.project) } else { main = await keeper.mainBranch(of: record.project) }
            // Its intake may have started again meanwhile, in the same lane.
            guard self.record(id: record.id) != nil else { return }
            if let main { removal = await keeper.retire(record, main: main) } else { removal = .kept("the main checkout is on no branch") }
        }
        let text: String
        switch removal {
        case .removed:
            text = "\(lane.branch) is on main, so its worktree is in the Trash and its branch is gone"
            laneRemoved(record.id)
        case .kept(let why): text = "\(lane.branch) is kept in \(lane.worktree): \(why)"
        }
        // One that is kept is tried at each start of the app, and said once.
        if store.log(swarm: record.id).last(where: { $0.kind == .lane })?.detail != text {
            store.append(SwarmLogEntry(at: currentTime, kind: .lane, detail: text), swarm: record.id)
        }
    }
}
