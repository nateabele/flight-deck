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
    /// The person stopped using separate branches in the project: those that exist go on, no new one is cut.
    private let isStopped: (String) -> Bool
    /// The project's agents use worktrees of their own, and the person did not choose branches all the same.
    /// From memory: `choose` waits for nothing.
    private let hasOwnWorktrees: (String) -> Bool
    /// The person set up branches beside the agents' own worktrees.
    private let choseBranches: (String) -> Bool
    /// As `settings`, for an intake that has no branch yet: an approval for the branches that exist is none.
    private let newSettings: (String) -> LaneReadiness
    /// The project gets a branch lane. Before its branch is cut (`LaneVisibility.laneStarted`).
    private let laneStarted: (String) -> Void

    /// By worktree: two swarms can want the same one, when an intake is stopped and started again.
    private var making: [String: (swarm: UUID, task: Task<Result<Void, Failure>, Never>)] = [:]
    /// Ends git's part of that.
    private var giveUp: [String: () -> Void] = [:]
    private var removing: [String: Task<LaneWorktree.Removal, Never>] = [:]
    /// Swarms that were stopped while their worktree was made.
    private var stopped: Set<UUID> = []

    /// How long making one worktree may take, its setup command not counted.
    private let limit: Duration

    init(worktrees: LaneWorktree, git: LandingGit, settings: @escaping (String) -> LaneReadiness, setup: Setup,
         laneStarted: @escaping (String) -> Void, isStopped: @escaping (String) -> Bool = { _ in false },
         hasOwnWorktrees: @escaping (String) -> Bool = { _ in false }, choseBranches: @escaping (String) -> Bool = { _ in false },
         newSettings: ((String) -> LaneReadiness)? = nil, limit: Duration = .seconds(600),
         exists: @escaping (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) {
        self.worktrees = worktrees; self.git = git; self.settings = settings; self.setup = setup
        self.laneStarted = laneStarted; self.isStopped = isStopped; self.hasOwnWorktrees = hasOwnWorktrees
        self.choseBranches = choseBranches; self.newSettings = newSettings ?? settings; self.limit = limit; self.exists = exists
    }

    // MARK: Choosing

    /// Where a swarm that is launched now works. The first that applies:
    /// 1. Its intake's last swarm had a branch that is still there: that one.
    /// 2. Its intake's last swarm has agents on open tasks in the main checkout: there, with their edits.
    /// 3. No other swarm is live, or it runs no intake: the main checkout.
    /// 4. A branch of its own, if the project is set up for that, the person did not stop using branches, and
    ///    its agents do not already work in worktrees of their own: those would go around the landing.
    /// 5. The main checkout, with a note that says why.
    ///
    /// `others`: the project's other swarms, stopped ones too, because a lane that was kept keeps its number.
    /// `isOpen`: a stopped swarm's agents keep the tasks they had, also those that were closed since.
    func choose(project: String, intake: UUID?, title: String, others: [SwarmRecord], previous: SwarmRecord?,
                isOpen: (String) -> Bool = { _ in true }) -> Choice {
        let taken = Set(others.filter(\.keepsLane).compactMap(\.laneIndex))
        let free = (1...).first { !taken.contains($0) } ?? 1
        if let previous, let lane = previous.laneRef {
            // One whose folder somebody deleted is made again from its branch, which may have the only copy
            // of its work.
            if hasWorktree(lane.worktree) || previous.isLaneMade {
                let index = previous.laneIndex.flatMap { taken.contains($0) ? nil : $0 } ?? free
                return .branch(name: lane.branch, worktree: lane.worktree, index: index)
            }
        }
        guard let intake, others.contains(where: { $0.state != .stopped }) else { return .main(note: nil) }
        if let previous, previous.laneRef == nil, previous.agents.contains(where: { $0.task.map(isOpen) ?? false }) {
            return .main(note: Self.tasksInMain)
        }
        guard !isStopped(project) else { return .main(note: Self.stopped) }
        guard !hasOwnWorktrees(project) else { return .main(note: Self.ownWorktrees) }
        switch newSettings(project) {
        case .ready:
            return .branch(name: LaneNames.branch(title: title, intake: intake),
                           worktree: LaneNames.worktree(checkout: project, title: title, intake: intake), index: free)
        case .notSetUp: return .main(note: "separate branches are not set up")
        case .needsApproval: return .main(note: "the commands for separate branches wait for your approval")
        case .invalid(let why): return .main(note: "the settings for separate branches cannot be used: \(why)")
        }
    }

    nonisolated static let tasksInMain = "its agents still have tasks in the main checkout"

    static let stopped = "separate branches are turned off"

    /// `nonisolated`: `LaneCard` compares a note with it outside the main actor.
    nonisolated static let ownWorktrees = "this project's agents already use their own worktrees"

    /// Whether the project got its branches after a swarm started in main because of `note`. Reads the project's
    /// settings file.
    ///
    /// Those may have been approved long before a swarm that shares main because of the agents' worktrees. Its
    /// reason is saved, and stands until the person sets up branches all the same. The worktrees are not asked:
    /// right after a start nobody has looked for them yet.
    func isSetUp(_ project: String, since note: String?) -> Bool {
        guard let note, !isStopped(project), note != Self.ownWorktrees || choseBranches(project) else { return false }
        if case .ready = newSettings(project) { return true }
        return false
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
        if case .failure(let failure) = await create(record, lane, settings) { return .failure(failure) }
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

    /// The branch is cut from main, never from what the main checkout is on: that may be somebody's
    /// unfinished work, which would land with the lane.
    ///
    /// Answers after `limit` whatever git does, and at once when the swarm is stopped: a disk that went away
    /// can keep git for ever, and everybody who waits for this worktree with it.
    private func create(_ record: SwarmRecord, _ lane: LaneRef, _ settings: LaneSettings) async -> Result<Void, Failure> {
        let (answers, answer) = AsyncStream.makeStream(of: Result<Void, Failure>.self)
        let work = Task { [worktrees, git] in
            switch await git.mainBranch(named: settings.main, in: record.project) {
            case .missing(let why): answer.yield(.failure(Failure(why: why)))
            case .unknown: answer.yield(.failure(Failure(why: "git could not say which branch is main")))
            case .unapproved(let why): answer.yield(.failure(Failure(why: why)))
            case .branch(let main):
                do {
                    try Task.checkCancellation()
                    try await worktrees.create(checkout: record.project, branch: lane.branch, path: lane.worktree, base: "refs/heads/" + main,
                                               copy: settings.copy)
                    answer.yield(.success(()))
                } catch { answer.yield(.failure(Failure(why: Self.describe(error)))) }
            }
        }
        func end(because why: String) {
            // First, or the cancelled work could answer before it.
            answer.yield(.failure(Failure(why: why)))
            work.cancel()
        }
        let timer = Task { [limit] in
            guard (try? await Task.sleep(for: limit)) != nil else { return }
            end(because: "git was not done after 10 minutes")
        }
        giveUp[lane.worktree] = { end(because: "the swarm was stopped") }
        defer { timer.cancel(); giveUp[lane.worktree] = nil }
        for await first in answers { return first }
        return .failure(Failure(why: "the swarm was stopped"))
    }

    private func end(of run: UUID) async -> GateRunner.State {
        while true {
            let state = setup.state(run)
            guard state == .running else { return state }
            await setup.pause()
        }
    }

    /// The swarm was stopped. Its worktree stays as it is, and what still makes it is ended.
    func stop(_ record: SwarmRecord) {
        guard let lane = record.laneRef else { return }
        stopped.insert(record.id)
        if making[lane.worktree]?.swarm == record.id { giveUp[lane.worktree]?() }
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

    /// Whether the branch has commits that main lacks. True also when git cannot say: a lane that is thought
    /// to have landed is removed. A lane with no branch any more has nothing.
    func hasUnlandedWork(_ record: SwarmRecord) async -> Bool {
        guard let lane = record.laneRef else { return false }
        guard let branches = await git.branches(in: record.project) else { return true }
        guard let tip = branches.tips[lane.branch] else { return false }
        guard case .branch(let main) = await mainBranch(of: record.project) else { return true }
        return await git.contains(tip, in: "refs/heads/" + main, checkout: record.project) != true
    }

    /// Whether the lane's branch is gone. False when git cannot say.
    func hasNoBranch(_ record: SwarmRecord) async -> Bool {
        guard let lane = record.laneRef, let branches = await git.branches(in: record.project) else { return false }
        return branches.tips[lane.branch] == nil
    }

    /// The one answer to which branch is main in a project, for everybody who cuts, compares or lands. Only an
    /// approved name counts: a `main` that a pull changed, and settings that are gone, are `.unapproved` until the
    /// person approves, because merging a branch into a lane, or noting a lane as landed on it, could not be undone
    /// by restoring the old text. Git's default is no exception: it is not what was approved. A lane exists only in a
    /// project that was set up, and no lane is cut in this state, so a project without lanes never asks.
    func mainBranch(of project: String) async -> LandingGit.Main {
        switch settings(project) {
        case .ready(let settings): await git.mainBranch(named: settings.main, in: project)
        case .needsApproval: .unapproved(LandingText.needsApproval)
        case .notSetUp: .unapproved(LandingText.notSetUp)
        // It may name another one than the usual.
        case .invalid: .unknown
        }
    }

    /// The same from branches that were just read.
    func mainBranch(of project: String, among branches: LandingGit.Branches) -> LandingGit.Main {
        switch settings(project) {
        case .ready(let settings): LandingGit.mainBranch(named: settings.main, among: branches)
        case .needsApproval: .unapproved(LandingText.needsApproval)
        case .notSetUp: .unapproved(LandingText.notSetUp)
        case .invalid: .unknown
        }
    }

    /// How the lane's worktree stands to its branch; nil when git cannot say.
    func place(_ record: SwarmRecord) async -> LandingGit.Place? {
        guard let lane = record.laneRef else { return nil }
        return await git.place(of: lane.worktree, on: lane.branch)
    }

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
