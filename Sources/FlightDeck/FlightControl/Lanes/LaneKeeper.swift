import Foundation
import IntakeKit

/// Chooses where a new swarm works, makes the worktree of a branch lane, and removes it when the lane is
/// done. The swarm's record is what is saved; this only knows what is under way.
@MainActor
final class LaneKeeper {
    enum Choice: Equatable { case main(note: String?), branch(name: String, worktree: String, index: Int) }

    /// Why a worktree is not ready, as the swarm's banner says it.
    struct Failure: Error, Equatable { var why: String }

    /// The runs of the projects' setup commands. `GateRunner` keeps them: they outlive the app.
    @MainActor
    struct Setup {
        /// Starts a command in the lane's worktree.
        var start: (_ command: String, _ lane: LaneRef) async throws -> UUID
        var state: (UUID) -> GateRunner.State
        var cancel: (UUID) -> Void
        var log: (UUID) -> URL
        /// Between two looks at a run.
        var pause: () async -> Void = { try? await Task.sleep(for: .seconds(1)) }
    }

    private let worktrees: LaneWorktree
    private let git: LandingGit
    /// Asked again for each worktree: a pulled change to the commands takes the approval away.
    private let settings: (String) -> LaneReadiness
    private let setup: Setup
    private let exists: (String) -> Bool
    /// The project gets a branch lane. Before its branch is cut (`LaneVisibility.laneStarted`).
    private let laneStarted: (String) -> Void

    /// By worktree: two swarms can want the same one, when an intake is stopped and started again.
    private var making: [String: (swarm: UUID, task: Task<Result<Void, Failure>, Never>)] = [:]
    private var removing: [String: Task<LaneWorktree.Removal, Never>] = [:]
    /// Swarms that were stopped while their worktree was made.
    private var stopped: Set<UUID> = []

    init(worktrees: LaneWorktree, git: LandingGit, settings: @escaping (String) -> LaneReadiness, setup: Setup,
         laneStarted: @escaping (String) -> Void,
         exists: @escaping (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) {
        self.worktrees = worktrees; self.git = git; self.settings = settings; self.setup = setup
        self.laneStarted = laneStarted; self.exists = exists
    }

    // MARK: Choosing

    /// Where a swarm that is launched now works. The first that applies:
    /// 1. Its intake's last swarm had a branch that is still there: that one.
    /// 2. Its intake's last swarm has agents on tasks in the main checkout: there, with their edits.
    /// 3. No other swarm is live, or it runs no intake: the main checkout.
    /// 4. A branch of its own, if the project is set up for that.
    /// 5. The main checkout, with a note that says why.
    ///
    /// `others`: the project's other swarms, stopped ones too, because a lane that was kept keeps its number.
    func choose(project: String, intake: UUID?, title: String, others: [SwarmRecord], previous: SwarmRecord?) -> Choice {
        let taken = Set(others.filter(\.keepsLane).compactMap(\.laneIndex))
        let free = (1...).first { !taken.contains($0) } ?? 1
        if let previous, let lane = previous.laneRef {
            // One whose folder somebody deleted is made again from its branch, which may have the only copy
            // of its work.
            if hasWorktree(lane.worktree) || previous.isLaneMade {
                let index = previous.laneIndex.flatMap { taken.contains($0) ? nil : $0 } ?? free
                return .branch(name: lane.branch, worktree: lane.worktree, index: index)
            }
        } else if let previous, previous.agents.contains(where: { $0.task != nil }) {
            return .main(note: nil)
        }
        guard let intake, others.contains(where: { $0.state != .stopped }) else { return .main(note: nil) }
        switch settings(project) {
        case .ready:
            return .branch(name: LaneNames.branch(title: title, intake: intake),
                           worktree: LaneNames.worktree(checkout: project, title: title, intake: intake), index: free)
        case .notSetUp: return .main(note: "separate branches are not set up for this project")
        case .needsApproval: return .main(note: "the commands for separate branches wait for your approval")
        case .invalid(let why): return .main(note: "the settings for separate branches cannot be used: \(why)")
        }
    }

    /// Whether a worktree is there, and is not being removed.
    func hasWorktree(_ path: String) -> Bool { removing[path] == nil && exists(path) }

    /// The one stack that all lanes of the project share, if they share one.
    func sharedStack(_ project: String) -> String? {
        switch settings(project) {
        case .ready(let settings), .needsApproval(let settings): settings.stack == .shared ? settings.stackName : nil
        case .notSetUp, .invalid: nil
        }
    }

    // MARK: Making

    /// Makes the lane's worktree, or completes it, and runs the setup command in it. `started` gets the run
    /// of that command, to be saved: an app that restarts meanwhile waits for the same run.
    ///
    /// A call for a worktree that is being made for the same swarm gets that answer. One for another swarm
    /// waits its turn.
    func prepare(_ record: SwarmRecord, started: @escaping (UUID) -> Void = { _ in }) async -> Result<Void, Failure> {
        guard let lane = record.laneRef else { return .success(()) }
        stopped.remove(record.id)
        while true {
            if let removing = removing[lane.worktree] { _ = await removing.value; continue }
            guard let running = making[lane.worktree] else { break }
            let result = await running.task.value
            if running.swarm == record.id { return result }
        }
        let task = Task { () -> Result<Void, Failure> in
            // Before the answer is given: whoever waits for it looks here again at once.
            defer { making[lane.worktree] = nil }
            return await make(record, lane, started)
        }
        making[lane.worktree] = (record.id, task)
        return await task.value
    }

    private func make(_ record: SwarmRecord, _ lane: LaneRef, _ started: (UUID) -> Void) async -> Result<Void, Failure> {
        let settings: LaneSettings
        switch self.settings(record.project) {
        case .ready(let ready): settings = ready
        case .notSetUp: return .failure(Failure(why: "separate branches are not set up for this project"))
        case .needsApproval: return .failure(Failure(why: "its setup and test commands wait for your approval"))
        case .invalid(let why): return .failure(Failure(why: why))
        }
        laneStarted(record.project)
        do {
            try await worktrees.create(checkout: record.project, branch: lane.branch, path: lane.worktree, base: "HEAD", copy: settings.copy)
        } catch {
            return .failure(Failure(why: Self.describe(error)))
        }
        guard let command = settings.setup?.trimmingCharacters(in: .whitespacesAndNewlines), !command.isEmpty else { return .success(()) }
        // From before the app restarted, or from before the swarm was stopped. One that failed is tried again.
        if let last = record.setupRun, await end(of: last) == .finished(0) { return .success(()) }
        guard !stopped.contains(record.id) else { return .failure(Failure(why: "the swarm was stopped")) }
        let run: UUID
        do { run = try await setup.start(command, lane) } catch {
            return .failure(Failure(why: "its setup command could not start: \(error)"))
        }
        started(run)
        if stopped.contains(record.id) { setup.cancel(run) }
        let log = setup.log(run).path
        switch await end(of: run) {
        case .finished(0): return .success(())
        case .finished(let code): return .failure(Failure(why: "its setup command failed with exit code \(code). Its log: \(log)"))
        case .timedOut: return .failure(Failure(why: "its setup command took too long. Its log: \(log)"))
        case .interrupted, .running: return .failure(Failure(why: "its setup command was cut off. Its log: \(log)"))
        }
    }

    private func end(of run: UUID) async -> GateRunner.State {
        while true {
            let state = setup.state(run)
            guard state == .running else { return state }
            await setup.pause()
        }
    }

    /// The swarm was stopped. Its worktree stays as it is, and its setup command is ended.
    func stop(_ record: SwarmRecord) {
        guard record.laneRef != nil else { return }
        stopped.insert(record.id)
        if let run = record.setupRun { setup.cancel(run) }
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case LaneWorktree.Failure.pathInUse(let path): "\(path) is there already, and is not this branch's worktree"
        case LaneWorktree.Failure.branchInUse(let branch): "the branch \(branch) is checked out somewhere else"
        case LaneWorktree.Failure.copyFailed(let path, let why): "\(path) could not be copied: \(why)"
        case LaneWorktree.Failure.git(let why): why
        default: error.localizedDescription
        }
    }

    // MARK: Ending

    /// Whether the branch has commits that the main checkout's branch lacks. True also when git cannot say:
    /// a lane that is thought to have landed is removed.
    func hasUnlandedWork(_ record: SwarmRecord) async -> Bool {
        guard let lane = record.laneRef else { return false }
        guard let tip = await git.tip("refs/heads/" + lane.branch, in: record.project) else { return true }
        return await git.contains(tip, in: "HEAD", checkout: record.project) != true
    }

    func mainBranch(of project: String) async -> String? { await git.branch(of: project) }

    /// Removes a lane that has landed (`LaneWorktree.remove`, which looks again whether it may).
    func retire(_ record: SwarmRecord, main: String) async -> LaneWorktree.Removal {
        guard let lane = record.laneRef else { return .removed }
        if let running = removing[lane.worktree] { return await running.value }
        if making[lane.worktree] != nil { return .kept("its worktree is in use again") }
        let task = Task { [worktrees] () -> LaneWorktree.Removal in
            defer { removing[lane.worktree] = nil }
            return await worktrees.remove(checkout: record.project, branch: lane.branch, path: lane.worktree, main: main)
        }
        removing[lane.worktree] = task
        return await task.value
    }
}

extension LaneKeeper.Setup {
    /// `environment` is what the command gets, next to the number of its lane.
    static func live(gates: GateRunner, environment: @escaping () async -> [String: String]) -> Self {
        Self(start: { command, lane in
                var environment = await environment()
                environment["FLIGHT_DECK_LANE_INDEX"] = String(lane.index)
                gates.sweep(keeping: [])
                return try gates.start(command, in: lane.worktree, environment: environment)
             },
             state: { gates.state($0) }, cancel: { gates.cancel($0) }, log: { gates.log($0) })
    }
}
