import Foundation
import IntakeKit

struct SwarmBackendError: Error, Equatable { let message: String }

/// Everything the swarm asks of br. A protocol so the controller is tested against a
/// scripted fake (`FakeSwarmBackend`) and the argv is tested once, here, against `MultiRunner`.
@MainActor
protocol SwarmBackend: AnyObject {
    func readyTasks(project: URL) async -> Result<[ReadyTask], SwarmBackendError>
    func taskDetail(_ id: String, project: URL) async -> TaskDetail?
    func status(_ id: String, project: URL) async -> TaskStatusReading?
    /// Every bead's id to its status in one read (`br list --all`); nil when the read fails.
    func taskStatuses(project: URL) async -> [String: String]?
    /// The tasks it depends on, closed ones included; nil when the read fails.
    func dependencies(of id: String, project: URL) async -> [String]?
    func claim(_ id: String, actor: String, project: URL) async -> ClaimOutcome
    func returnToOpen(_ id: String, project: URL) async -> Bool
    func writeBlock(_ block: ExecutionBlock, task: String, existingContext: String?, project: URL) async -> Bool
    /// Minutes of wall-clock work for one agent, from claim to close (`br update --estimate`).
    func setEstimate(_ id: String, minutes: Int, project: URL) async -> Bool
    /// Unmet need beads a blocked agent's task may be linked to instead of filing a duplicate.
    func openNeeds(project: URL) async -> [OpenNeed]
    /// A deferred need bead with `description` then the need's `fd-need` block; its id, or nil. Asked again
    /// with the same `key`, it answers the one it made then.
    func createNeed(title: String, description: String, need: Need, key: String?, project: URL) async -> String?
    /// `dependent` waits on `dependency` (a `blocks` edge). An edge that already exists is success.
    func addDependency(_ dependent: String, on dependency: String, project: URL) async -> Bool
    func comment(_ id: String, _ text: String, project: URL) async -> Bool
    /// Every path `git status --porcelain` lists in the project's checkout.
    func dirtyPaths(project: URL) async -> [String]
    /// A closed task goes back to open, with nobody on it and `comment` on it. True also for one that is
    /// open already.
    func reopen(_ id: String, comment: String, project: URL) async -> Bool
    /// A new task of `intake` and its id, or nil. Asked again with the same `key`, also by an app that
    /// restarted in between, it answers the task it made then.
    func createTask(title: String, description: String, block: ExecutionBlock, intake: UUID, key: String, project: URL) async -> String?
    /// How the task is to be run, as its own record says. Nil when that names nothing, or cannot be read.
    func block(of id: String, project: URL) async -> ExecutionBlock?
}

extension SwarmBackend {
    func createNeed(title: String, description: String, need: Need, project: URL) async -> String? {
        await createNeed(title: title, description: description, need: need, key: nil, project: project)
    }
}

/// `br` through the same `FlywheelProcessRunner` seam Observe and release use. Every call runs with
/// `cwd` = the project, which is how br finds `.beads`.
@MainActor
final class BrSwarmBackend: SwarmBackend {
    private let runner: FlywheelProcessRunner
    private let brPath: String
    private let gitPath: String
    /// Who br records for the swarm's own writes, as `returnToOpen` names it.
    private let actor = "flight-deck"

    init(runner: FlywheelProcessRunner, brPath: String = "br", gitPath: String = "git") {
        self.runner = runner; self.brPath = brPath; self.gitPath = gitPath
    }

    convenience init(tools: FlywheelToolPaths) {
        self.init(runner: SystemFlywheelProcessRunner(), brPath: tools.br)
    }

    private func run(_ exe: String, _ args: [String], _ project: URL) async -> (stdout: String, exitCode: Int32)? {
        try? await runner.run(exe, args, cwd: project.path)
    }

    func readyTasks(project: URL) async -> Result<[ReadyTask], SwarmBackendError> {
        guard let ready = await run(brPath, ["ready", "--json"], project), ready.exitCode == 0,
              let rows = SwarmTaskDecoding.readyRows(Data(ready.stdout.utf8)) else {
            return .failure(SwarmBackendError(message: "br ready failed"))
        }
        // A scheduler that fails or changes schema degrades to priority order rather than
        // stopping the swarm: the ready set is what must be right, the order is a preference.
        let scheduler = await run(brPath, ["scheduler", "--format", "json"], project)
        let ranks = scheduler.flatMap { $0.exitCode == 0 ? SwarmTaskDecoding.schedulerRanks(Data($0.stdout.utf8)) : nil } ?? [:]
        // `br ready` does not carry `agent_context` (probed, br 0.6.0), so blocks come from here.
        // Unlike the scheduler this must not degrade: a pinned/manual block is binding, and with no
        // contexts every task would look block-less, so it would be re-routed and `writeBlock`
        // would overwrite its `agent_context`. A failed list is a failed read, like `br ready`.
        guard let list = await run(brPath, ["list", "--status", "open", "--json"], project), list.exitCode == 0,
              let contexts = SwarmTaskDecoding.listContexts(Data(list.stdout.utf8)) else {
            return .failure(SwarmBackendError(message: "br list failed"))
        }
        return .success(SwarmTaskDecoding.join(ready: rows, ranks: ranks, contexts: contexts))
    }

    func taskDetail(_ id: String, project: URL) async -> TaskDetail? {
        guard let out = await run(brPath, ["show", id, "--json"], project), out.exitCode == 0 else { return nil }
        return SwarmTaskDecoding.detail(Data(out.stdout.utf8))
    }

    func status(_ id: String, project: URL) async -> TaskStatusReading? {
        await taskDetail(id, project: project).map { TaskStatusReading(status: $0.status, assignee: $0.assignee, revision: $0.revision) }
    }

    func taskStatuses(project: URL) async -> [String: String]? {
        guard let out = await run(brPath, ["list", "--all", "--json", "--limit", "0"], project), out.exitCode == 0 else { return nil }
        return SwarmTaskDecoding.statuses(Data(out.stdout.utf8))
    }

    func dependencies(of id: String, project: URL) async -> [String]? {
        guard let out = await run(brPath, ["show", id, "--json"], project), out.exitCode == 0 else { return nil }
        return SwarmTaskDecoding.dependencies(Data(out.stdout.utf8))
    }

    func claim(_ id: String, actor: String, project: URL) async -> ClaimOutcome {
        guard let out = await run(brPath, ["update", id, "--claim", "--actor", actor, "--json"], project) else {
            return .failed("br did not run")
        }
        return SwarmTaskDecoding.claimOutcome(exitCode: out.exitCode, stdout: out.stdout)
    }

    /// The same argv release delivery's reclaim uses (`IntakeDelivery.swift:96`); `--assignee ""`
    /// was probed to clear the assignee to null.
    func returnToOpen(_ id: String, project: URL) async -> Bool {
        await run(brPath, ["update", id, "--status", "open", "--assignee", "", "--actor", "flight-deck"], project)?.exitCode == 0
    }

    /// Read-merge-write: the block is merged into whatever `agent_context` already holds, so br's
    /// own governing instructions in the same field survive an override.
    func writeBlock(_ block: ExecutionBlock, task: String, existingContext: String?, project: URL) async -> Bool {
        guard let json = try? ExecutionBlockCodec.encode(block, into: existingContext) else { return false }
        return await run(brPath, ["update", task, "--agent-context", json], project)?.exitCode == 0
    }

    func setEstimate(_ id: String, minutes: Int, project: URL) async -> Bool {
        await run(brPath, ["update", id, "--estimate", "\(minutes)"], project)?.exitCode == 0
    }

    /// A failed read is no open needs: the worst case is a duplicate need, which the Needs
    /// inspector merges.
    func openNeeds(project: URL) async -> [OpenNeed] {
        guard let out = await run(brPath, ["list", "--status", "deferred", "-l", "need", "--json"], project),
              out.exitCode == 0 else { return [] }
        return SwarmTaskDecoding.openNeeds(Data(out.stdout.utf8)) ?? []
    }

    func createNeed(title: String, description: String, need: Need, key: String?, project: URL) async -> String? {
        // Not an intake's stamp: a need is no part of one.
        let reference = key.map { "flightdeck:" + $0 }
        let args = ["create", "--title", title, "-t", "task", "--status", "deferred",
                    "-l", need.labels.joined(separator: ","),
                    "--description", NeedBlock.appending(need, to: description)]
            + (reference.map { ["--external-ref", $0] } ?? []) + ["--actor", actor, "--json"]
        guard let out = await run(brPath, args, project) else { return nil }
        guard out.exitCode == 0 else { return reference.flatMap { BeadWriter.duplicateStampOwner(out.stdout, ref: $0) } }
        return SwarmTaskDecoding.detail(Data(out.stdout.utf8))?.id
    }

    /// br exits 0 and prints "Dependency already exists" for an edge it has (probed).
    func addDependency(_ dependent: String, on dependency: String, project: URL) async -> Bool {
        guard let out = await run(brPath, ["dep", "add", dependent, dependency, "--type", EdgeKind.blocks.rawValue,
                                           "--actor", actor], project) else { return false }
        return out.exitCode == 0 || out.stdout.contains("Dependency already exists")
    }

    func comment(_ id: String, _ text: String, project: URL) async -> Bool {
        await run(brPath, ["comments", "add", id, text, "--actor", actor], project)?.exitCode == 0
    }

    /// The comment first: the swarm may hand the task out the moment it is open. `br reopen` keeps the last
    /// assignee (probed, br 0.6.0), which would read as somebody's claim, so that is cleared after it.
    func reopen(_ id: String, comment text: String, project: URL) async -> Bool {
        guard await comment(id, text, project: project),
              await run(brPath, ["reopen", id, "--actor", actor], project)?.exitCode == 0 else { return false }
        return await returnToOpen(id, project: project)
    }

    func createTask(title: String, description: String, block: ExecutionBlock, intake: UUID, key: String, project: URL) async -> String? {
        guard let context = try? ExecutionBlockCodec.encode(block, into: nil) else { return nil }
        let stamp = IntakeStamp(intake: intake, tempId: key).externalRef
        let args = ["create", "--title", title, "-t", "task", "-p", "1", "--description", description,
                    "--agent-context", context, "--external-ref", stamp, "--actor", actor, "--json"]
        guard let out = await run(brPath, args, project) else { return nil }
        guard out.exitCode == 0 else { return BeadWriter.duplicateStampOwner(out.stdout, ref: stamp) }
        return SwarmTaskDecoding.detail(Data(out.stdout.utf8))?.id
    }

    func block(of id: String, project: URL) async -> ExecutionBlock? {
        struct Row: Decodable { var agent_context: String? }
        guard let out = await run(brPath, ["show", id, "--json"], project), out.exitCode == 0,
              let row = try? JSONDecoder().decode([Row].self, from: Data(out.stdout.utf8)).first,
              case .success(let block) = ExecutionBlockCodec.decode(agentContext: row.agent_context) else { return nil }
        return block
    }

    func dirtyPaths(project: URL) async -> [String] {
        guard let out = await run(gitPath, ["status", "--porcelain"], project), out.exitCode == 0 else { return [] }
        return out.stdout.split(separator: "\n").compactMap { line in
            guard line.count > 3 else { return nil }
            // `XY path`, or `XY old -> new` for a rename: the path as it is now.
            return line.dropFirst(3).components(separatedBy: " -> ").last
        }
    }
}
