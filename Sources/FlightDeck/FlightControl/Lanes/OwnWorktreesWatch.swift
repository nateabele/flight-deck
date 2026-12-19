import Foundation
import IntakeKit

/// Asks git and the task store whether a project's agents work in worktrees of their own (`OwnWorktrees`).
/// Only reads: no lock, no index, no `br`.
struct OwnWorktreesLook: Sendable {
    var runner: CommandRunner = SystemCommandRunner()
    var environment: @Sendable () async -> [String: String] = { await LandingGit.loginEnvironment() }

    /// Nil when git could not say.
    func run(_ project: String, now: Date = Date()) async -> Bool? {
        guard let entries = await worktrees(project) else { return nil }
        guard entries.count >= OwnWorktrees.needed else { return false }
        guard let times = await times(of: entries, in: project) else { return nil }
        let used = OwnWorktrees.used(entries, times: times, now: now)
        // Before the tasks are read: most leftovers end here.
        guard used.count >= OwnWorktrees.needed else { return false }
        return OwnWorktrees.isDetected(used, tasks: tasks(project))
    }

    private func tasks(_ project: String) -> Set<String> {
        let store = URL(fileURLWithPath: project, isDirectory: true).appendingPathComponent(".beads/issues.jsonl")
        return (try? Data(contentsOf: store)).map(OwnWorktrees.tasks) ?? []
    }

    private func times(of entries: [OwnWorktrees.Entry], in project: String) async -> Data? {
        await git(["rev-list", "--no-walk", "--timestamp", "--ignore-missing"] + Set(entries.map(\.commit)).sorted(), in: project)
    }

    /// Nil when git could not say.
    private func worktrees(_ project: String) async -> [OwnWorktrees.Entry]? {
        guard mayHaveWorktrees(project) else { return [] }
        return await git(["worktree", "list", "--porcelain", "-z"], in: project).map(OwnWorktrees.entries)
    }

    /// The worktrees that name a task, the likeliest first.
    func folders(of task: String, in project: String) async -> [String] {
        guard let entries = await worktrees(project), !entries.isEmpty else { return [] }
        let newest = OwnWorktrees.newestFirst(entries, times: await times(of: entries, in: project) ?? Data())
        return OwnWorktrees.folders(of: task, in: newest, tasks: tasks(project))
    }

    /// Most projects never had a worktree, and need no git to say so.
    private func mayHaveWorktrees(_ project: String) -> Bool {
        let git = URL(fileURLWithPath: project, isDirectory: true).appendingPathComponent(".git")
        var isFolder: ObjCBool = false
        // A folder inside a repository, or a worktree itself: git knows.
        guard FileManager.default.fileExists(atPath: git.path, isDirectory: &isFolder), isFolder.boolValue else { return true }
        return (try? FileManager.default.contentsOfDirectory(atPath: git.appendingPathComponent("worktrees").path))?.isEmpty == false
    }

    private func git(_ arguments: [String], in project: String) async -> Data? {
        // Nothing inherited may re-aim git at another repository.
        var environment = await environment().filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        guard let out = try? await runner.run(executable: "git", arguments: arguments, cwd: URL(fileURLWithPath: project, isDirectory: true),
                                              environment: environment, processGroup: true, onSpawn: nil), out.exitCode == 0 else { return nil }
        return out.stdout
    }
}

/// The answers, in memory. A project is looked at only when somebody asks about it, and then at most every
/// ten minutes.
@MainActor
final class OwnWorktreesWatch {
    static let keeps: TimeInterval = 600

    /// `isDetected` is nil when git has not said yet, or could not.
    private struct Answer { var isDetected: Bool?, at: Date }

    private let ask: @Sendable (String) async -> Bool?
    private let find: @Sendable (_ task: String, _ project: String) async -> [String]
    /// How long somebody waits for git. A launch and an agent's prompt wait with them.
    private let patience: Duration
    private let now: () -> Date
    private var answers: [String: Answer] = [:]
    private var looking: [String: Task<Void, Never>] = [:]

    init(look: @escaping @Sendable (String) async -> Bool? = { await OwnWorktreesLook().run($0) },
         find: @escaping @Sendable (_ task: String, _ project: String) async -> [String] = { await OwnWorktreesLook().folders(of: $0, in: $1) },
         patience: Duration = .seconds(5), now: @escaping () -> Date = Date.init) {
        ask = look; self.find = find; self.patience = patience; self.now = now
    }

    /// What is known already; nil before the first answer.
    func isDetected(_ project: String) -> Bool? { answers[SwarmService.key(project)]?.isDetected }

    /// Looks, unless the answer is recent. False while git does not say: that is the safe side.
    @discardableResult
    func look(_ project: String) async -> Bool {
        let key = SwarmService.key(project)
        let age = answers[key].map { now().timeIntervalSince($0.at) } ?? .infinity
        if !(0..<Self.keeps).contains(age) {
            let deadline = ContinuousClock.now + patience
            await LaneCode.wait(for: looking[key] ?? start(key), until: deadline)
            // Git hangs. Its answer still counts when it comes, but nobody waits for it again. Not when only the
            // one who asked was cancelled, as a window's views are: the next one is to wait, it may be a launch.
            if looking[key] != nil, !Task.isCancelled, ContinuousClock.now >= deadline { answers[key] = Answer(isDetected: answers[key]?.isDetected, at: now()) }
        }
        return answers[key]?.isDetected == true
    }

    private func start(_ key: String) -> Task<Void, Never> {
        let task = Task { [weak self, ask] in
            let found = await ask(key)
            guard let self else { return }
            looking[key] = nil
            answers[key] = Answer(isDetected: found ?? answers[key]?.isDetected, at: now())
        }
        looking[key] = task
        return task
    }

    /// The worktrees that name a task, for an agent that takes it over; nil where the agents have none of their own.
    /// Asked anew, as the worktree may be younger than the answer about the project. Empty when none names the
    /// task, or git does not say in time.
    func folders(of task: String, in project: String) async -> [String]? {
        guard await look(project) else { return nil }
        var folders: [String] = []
        let finding = Task { [find] in folders = await find(task, project) }
        await LaneCode.wait(for: finding, until: .now + patience)
        return folders
    }

    /// Whether the project's new intakes share main because of it. The person's own choice goes first.
    func holdsBack(_ project: String, _ settings: ProjectSettings?) -> Bool {
        isDetected(project) == true && settings?.lanesBesideWorktrees != true
    }
}
