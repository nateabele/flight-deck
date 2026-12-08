import Foundation
import IntakeKit

/// Spec §9 "Turn off Flight Control": FD stops acting on the repo and gives back what it took.
/// Hooks, AGENTS.md and `.beads` stay exactly as they are.
@MainActor
struct FlightControlOff {
    struct Report: Equatable {
        var reopened: [String]
        var released: [String]
    }

    let swarm: SwarmService?
    let backend: SwarmBackend
    /// Every FD-booted agent in the project (sessions with an Agent Mail identity).
    let agents: (String) -> [(session: UUID, agentName: String)]
    let stopObserving: (String) -> Void
    let setEnabled: (String, Bool) -> Void

    /// The setting goes off first: every stop below is an event the swarm reconciler passes on,
    /// and a pass that still saw the project on would relaunch a swarm that takes back the claims
    /// this is reopening (`IntakeService.reconcileIntakes` hands in only projects that are on).
    func run(project: String) async -> Report {
        let key = FlywheelObserveService.key(project)
        setEnabled(key, false)
        let reopened = await swarm?.turnOff(project: key) ?? []
        var released: [String] = []
        for (_, name) in agents(key) {
            if await backend.releaseReservations(agent: name, project: URL(fileURLWithPath: key, isDirectory: true)) {
                released.append(name)
            }
        }
        stopObserving(key)
        return Report(reopened: reopened, released: released)
    }
}

/// Spec §9 "Remove from repo…": undoes what Flight Control setup wrote, after a confirmation that
/// lists it. Never touches `.beads`.
struct FlightControlRepoRemoval {
    /// `br agents --add`'s fence (`FlywheelSetup.agentsSectionMarker`) — referenced, never copied.
    static let agentsSectionStart = FlywheelSetup.agentsSectionMarker
    /// Probed with br 0.6.0: the section closes with this line (note: no `-v1`, unlike the opener).
    static let agentsSectionEnd: String? = "<!-- end-br-agent-instructions -->"
    /// Probed: `br agents --remove` exists (it backs up to AGENTS.md.bak, which `remove` deletes
    /// when it was not there before). The string surgery below is the fallback when it exits non-zero.
    static let brAgentsRemoveArgs: [String]? = ["agents", "--remove", "--force"]

    let runner: FlywheelProcessRunner
    var brPath = "br"
    var hooks: (URL) -> RepoHooks = RepoHooks.init(project:)

    /// Runs git, off the main actor.
    func plannedChanges(repo: URL) async -> [String] {
        let hooks = hooks(repo)
        var lines: [String] = []
        do {
            let hooks = try await offloaded { try HookRemoval(hooks) }
            if hooks.removesGuard { lines.append("Uninstall the commit guard") }
            if hooks.taskSync != nil { lines.append("Delete the task-sync commit hook") }
        } catch {
            return [error.localizedDescription]
        }
        if agentsSectionRange(repo) != nil { lines.append("Remove the task-tracker section from AGENTS.md") }
        lines.append("Keep the task data in the repo")
        return lines
    }

    /// The hooks first, so that if they cannot be changed nothing else is.
    @discardableResult
    func remove(repo: URL) async throws -> [String] {
        let hooks = hooks(repo)
        var done = try await offloaded { () -> [String] in
            let removal = try HookRemoval(hooks)
            _ = try hooks.apply(removal.plan, backup: removal.backup)
            return (removal.removesGuard ? ["guard"] : []) + (removal.taskSync == nil ? [] : ["hook"])
        }
        if agentsSectionRange(repo) != nil {
            // `br agents --remove` backs AGENTS.md up to AGENTS.md.bak and leaves it in the
            // user's repo. A backup this removal created is ours to delete; one that was
            // already there is the user's and stays.
            let backup = repo.appendingPathComponent("AGENTS.md.bak")
            let hadBackup = FileManager.default.fileExists(atPath: backup.path)
            if let args = Self.brAgentsRemoveArgs,
               (try? await runner.run(brPath, args, cwd: repo.path))?.exitCode == 0,
               agentsSectionRange(repo) == nil {
                if !hadBackup { try? FileManager.default.removeItem(at: backup) }
                done.append("agents")
            } else if removeAgentsSectionByHand(repo) {
                done.append("agents")
            }
        }
        return done
    }

    private func removeAgentsSectionByHand(_ repo: URL) -> Bool {
        let agentsURL = repo.appendingPathComponent("AGENTS.md")
        guard let range = agentsSectionRange(repo), var text = try? String(contentsOf: agentsURL, encoding: .utf8) else { return false }
        text.removeSubrange(range)
        while text.hasSuffix("\n\n") { text.removeLast() }
        return (try? text.write(to: agentsURL, atomically: true, encoding: .utf8)) != nil
    }

    private func agentsSectionRange(_ repo: URL) -> Range<String.Index>? {
        guard let text = try? String(contentsOf: repo.appendingPathComponent("AGENTS.md"), encoding: .utf8),
              let start = text.range(of: Self.agentsSectionStart) else { return nil }
        guard let endMarker = Self.agentsSectionEnd else { return start.lowerBound..<text.endIndex }
        guard let end = text.range(of: endMarker, range: start.upperBound..<text.endIndex) else { return nil }
        let afterNewline = text[end.upperBound...].first == "\n" ? text.index(after: end.upperBound) : end.upperBound
        return start.lowerBound..<afterNewline
    }
}

/// What Remove does to a repository's hooks.
private struct HookRemoval {
    let plan: HookPlan
    let removesGuard: Bool
    /// The task sync hook, if it is Flight Deck's to delete.
    let taskSync: URL?
    let backup: URL

    /// Runs git.
    init(_ hooks: RepoHooks) throws {
        let facts = try hooks.facts()
        let url = FlywheelSetup.taskSyncHook(in: facts.hooksDir)
        let name = String(url.path.dropFirst(facts.hooksDir.path.count + 1))
        let file = facts.seen[url.path]
        let isOurs = FlywheelSetup.taskSyncVersions.contains { Data($0.utf8) == file?.data } && file?.link == nil
            && !facts.outside && !facts.tracked.contains(name) && !facts.linkedFolders.contains { name.hasPrefix($0 + "/") }
        // Planned as if it were gone already: the runner stays for as long as it has a script to run.
        var rest = facts
        if isOurs { rest.files[name] = nil }
        var plan = HookPlan.make(rest, mode: .remove)
        removesGuard = !plan.changesNothing
        if isOurs { plan.steps.insert(.delete(url, why: FlywheelSetup.taskSyncStep), at: 0) }
        self.plan = plan
        taskSync = isOurs ? url : nil
        backup = FlywheelSetup.hookBackup(facts)
    }
}

// In an extension, so the struct keeps its memberwise init.
extension FlightControlRepoRemoval {
    init(tools: FlywheelToolPaths, hooks: @escaping (URL) -> RepoHooks) {
        self.init(runner: SystemFlywheelProcessRunner(), brPath: tools.br, hooks: hooks)
    }
}
