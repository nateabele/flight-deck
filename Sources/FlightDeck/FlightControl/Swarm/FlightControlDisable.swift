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
    /// Every project where Flight Control is on.
    var on: @MainActor () -> [URL] = { [] }

    /// Runs git, off the main actor.
    func plannedChanges(repo: URL) async -> [String] {
        let hooks = hooks(repo)
        var lines: [String] = []
        do {
            let removal = try await offloaded { HookRemoval(try hooks.facts()) }
            if !removal.plan.changesNothing {
                if let keep = Self.keep(try await sharing(repo)) {
                    lines.append(keep)
                } else {
                    if removal.removesGuard { lines.append("Uninstall the commit guard") }
                    if removal.taskSync != nil { lines.append("Delete the task-sync commit hook") }
                }
            }
        } catch {
            return [error.localizedDescription]
        }
        if Self.hasAgentsSection(repo) { lines.append("Remove the task-tracker section from AGENTS.md") }
        lines.append("Keep the task data in the repo")
        return lines
    }

    /// The hooks first, so that if they cannot be changed nothing else is. `kept` is why they were kept.
    @discardableResult
    func remove(repo: URL) async throws -> (done: [String], kept: String?) {
        let hooks = hooks(repo)
        let sharing = try await sharing(repo)
        if sharing.contains(where: { $0.standardizedFileURL.path == repo.standardizedFileURL.path }) {
            throw FlywheelError.hooksRefused("Flight Control is on in this project. Turn it off, then try again.")
        }
        let keep = Self.keep(sharing)
        var (done, kept) = try await offloaded { () -> ([String], String?) in
            let facts = try hooks.facts()
            let removal = HookRemoval(facts)
            if removal.plan.changesNothing || keep != nil { return ([], removal.plan.changesNothing ? nil : keep) }
            _ = try hooks.apply(removal.plan, backup: FlywheelSetup.hookBackup(facts))
            return ((removal.removesGuard ? ["guard"] : []) + (removal.taskSync == nil ? [] : ["hook"]), nil)
        }
        if Self.hasAgentsSection(repo) {
            // `br agents --remove` backs AGENTS.md up to AGENTS.md.bak and leaves it in the
            // user's repo. A backup this removal created is ours to delete; one that was
            // already there is the user's and stays.
            let backup = repo.appendingPathComponent("AGENTS.md.bak")
            let hadBackup = FileManager.default.fileExists(atPath: backup.path)
            if let args = Self.brAgentsRemoveArgs,
               (try? await runner.run(brPath, args, cwd: repo.path))?.exitCode == 0,
               !Self.hasAgentsSection(repo) {
                if !hadBackup { try? FileManager.default.removeItem(at: backup) }
                done.append("agents")
            } else if removeAgentsSectionByHand(repo) {
                done.append("agents")
            }
        }
        return (done, kept)
    }

    /// The projects in `repo`'s repository where Flight Control is on. They use the same hooks: every
    /// worktree does, and every folder in one.
    private func sharing(_ repo: URL) async throws -> [URL] {
        let mine = hooks(repo)
        let others = await on().map { (project: $0, hooks: hooks($0)) }
        return try await offloaded {
            guard !others.isEmpty, let repository = try mine.repository() else { return [] }
            return try others.filter { try $0.hooks.repository() == repository }.map(\.project)
        }
    }

    private static func keep(_ sharing: [URL]) -> String? {
        sharing.isEmpty ? nil : "Keep the commit hooks: they are shared with "
            + sharing.map(\.lastPathComponent).joined(separator: " and ") + ", where Flight Control is on"
    }

    private func removeAgentsSectionByHand(_ repo: URL) -> Bool {
        let agentsURL = repo.appendingPathComponent("AGENTS.md")
        guard let range = Self.agentsSectionRange(repo), var text = try? String(contentsOf: agentsURL, encoding: .utf8) else { return false }
        text.removeSubrange(range)
        while text.hasSuffix("\n\n") { text.removeLast() }
        return (try? text.write(to: agentsURL, atomically: true, encoding: .utf8)) != nil
    }

    static func hasAgentsSection(_ repo: URL) -> Bool { agentsSectionRange(repo) != nil }

    private static func agentsSectionRange(_ repo: URL) -> Range<String.Index>? {
        guard let text = try? String(contentsOf: repo.appendingPathComponent("AGENTS.md"), encoding: .utf8),
              let start = text.range(of: agentsSectionStart) else { return nil }
        guard let endMarker = agentsSectionEnd else { return start.lowerBound..<text.endIndex }
        guard let end = text.range(of: endMarker, range: start.upperBound..<text.endIndex) else { return nil }
        let afterNewline = text[end.upperBound...].first == "\n" ? text.index(after: end.upperBound) : end.upperBound
        return start.lowerBound..<afterNewline
    }
}

/// What Remove does to a repository's hooks.
struct HookRemoval {
    let plan: HookPlan
    let removesGuard: Bool
    /// The task sync hook, if it is Flight Deck's to delete.
    let taskSync: URL?

    init(_ facts: HookFacts) {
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
    }
}

// In an extension, so the struct keeps its memberwise init.
extension FlightControlRepoRemoval {
    init(tools: FlywheelToolPaths, hooks: @escaping (URL) -> RepoHooks, on: @escaping @MainActor () -> [URL]) {
        self.init(runner: SystemFlywheelProcessRunner(), brPath: tools.br, hooks: hooks, on: on)
    }
}
