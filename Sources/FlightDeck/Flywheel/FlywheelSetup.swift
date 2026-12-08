import Foundation
import IntakeKit

/// One-time per-repo setup for a flywheel project: `enable` installs Flight Deck's commit guard,
/// and the task sync hook, and `initialize` first bootstraps a plain (non-flywheel) repo's
/// `.beads/` and AGENTS.md. Both are idempotent: they run only the steps that are still missing.
/// Neither flips any project flag; the store does that separately.
struct FlywheelSetup {
    let runner: FlywheelProcessRunner
    let brPath: String
    let hooks: (URL) -> RepoHooks

    init(runner: FlywheelProcessRunner = SystemFlywheelProcessRunner(), brPath: String = "br",
         hooks: @escaping (URL) -> RepoHooks = RepoHooks.init(project:)) {
        self.runner = runner
        self.brPath = brPath
        self.hooks = hooks
    }

    init(tools: FlywheelToolPaths) { self.init(brPath: tools.br) }

    static let guardStep = "commit guard"
    static let taskSyncStep = "task sync hook"

    /// Runs only the missing steps. Returns the human-readable list of steps actually performed.
    /// The hooks are read and changed in one go, so that little can change in between, and off the
    /// main actor, because that can wait 10 seconds for a commit that is running.
    @discardableResult
    func enable(repo: URL) async throws -> [String] {
        let hooks = hooks(repo)
        return try await offloaded {
            let (facts, install) = try Self.install(hooks)
            var plan = install
            var steps = plan.changesNothing ? [] : [Self.guardStep]
            if let taskSync = Self.missingTaskSync(facts) {
                plan.steps.append(taskSync)
                steps.append(Self.taskSyncStep)
            }
            _ = try hooks.apply(plan, backup: Self.hookBackup(facts))
            return steps
        }
    }

    /// What is there and what Enable would change. Throws if nothing may be changed.
    private static func install(_ hooks: RepoHooks) throws -> (facts: HookFacts, plan: HookPlan) {
        do {
            let facts = try hooks.facts()
            let plan = HookPlan.make(facts, mode: .install)
            if let refusal = plan.refusal { throw refusal }
            return (facts, plan)
        } catch {
            throw FlywheelError.hooksRefused(error.localizedDescription)
        }
    }

    /// Only where Flight Deck's own runner is in the hooks folder: no other hook would run it. A
    /// script of the user's by that name is kept.
    private static func missingTaskSync(_ facts: HookFacts) -> HookStep? {
        let status = HookStatus(facts)
        guard status.inPlace, !status.beadsSyncInstalled else { return nil }
        let url = taskSyncHook(in: facts.hooksDir), data = Data(beadsSyncHookContents.utf8)
        if let there = facts.seen[url.path], there.link != nil || there.data != data || there.mode & 0o100 != 0 { return nil }
        return .write(url, data, mode: 0o755, why: taskSyncStep)
    }

    /// Where the hooks and git config that Enable and Remove change are copied first: in the
    /// repository's own git folder, because its config can hold a password.
    static func hookBackup(_ facts: HookFacts) -> URL { facts.commonDir.appendingPathComponent("flight-deck-hooks-backup") }

    /// Turns a plain git repo — one `FlywheelProjectProbe` finds no `.beads/` in — into a flywheel
    /// project, then runs `enable`'s own steps on it. Composes the same safe primitives
    /// `flywheel-new` runs for an existing repo (`br init`, `br agents --add`) rather than shelling
    /// out to `flywheel-new` itself, which also runs `git init` (wrong here — the project already is
    /// a repo), `ntm init` (NTM hooks this app doesn't use) and `cm init --repo` (unrelated
    /// repo memory) — none of which "Set Up Flight Control…" asked for. Idempotent the same way
    /// `enable` is, but NOT on one shared gate: `br init` is gated on `.beads/`, and
    /// `br agents --add` on its OWN marker (`hasAgentsSection`, below). Sharing the first
    /// used to mean a `br init` that succeeded followed by a `br agents --add` that failed left
    /// `.beads/` on disk, so a re-run skipped the agents step forever — `AGENTS.md` never got its
    /// section.
    @discardableResult
    func initialize(repo: URL) async throws -> [String] {
        // Before `br` writes anything: a project whose hooks are refused is left as it was.
        let hooks = hooks(repo)
        try await offloaded { _ = try Self.install(hooks) }

        var steps: [String] = []
        if !FlywheelProjectProbe.withoutHooks(of: repo).hasBeads {
            let (stdout, exitCode) = try await runner.run(
                brPath, ["init", "--prefix", Self.beadsPrefix(for: repo), "--actor", NSUserName()],
                cwd: repo.path
            )
            guard exitCode == 0 else {
                throw FlywheelError.initializeStep(step: "br init", exitCode: exitCode, output: stdout)
            }
            steps.append("task workspace (br init)")
        }

        if !Self.hasAgentsSection(repo: repo) {
            let (agentsOutput, agentsExitCode) = try await runner.run(
                brPath, ["agents", "--add", "--force"], cwd: repo.path
            )
            guard agentsExitCode == 0 else {
                throw FlywheelError.initializeStep(
                    step: "br agents --add", exitCode: agentsExitCode, output: agentsOutput
                )
            }
            steps.append("AGENTS.md (br agents --add)")
        }

        steps.append(contentsOf: try await enable(repo: repo))
        return steps
    }

    /// The fence `br agents --add` wraps its appended section in. `FlywheelProjectProbe` has
    /// no signal for it — that probe only reads git hooks and `.beads/` — so `hasAgentsSection`
    /// checks directly rather than growing `FlywheelStatus` for one caller.
    static let agentsSectionMarker = "<!-- br-agent-instructions-v1 -->"

    /// Whether `AGENTS.md` already carries `br agents --add`'s fenced section — see the gate
    /// on `initialize`'s `br agents --add` step for why this is checked on its own rather than
    /// folded into `hasBeads`. `br agents --add --force` is non-destructive (it backs up
    /// the file to `AGENTS.md.bak` and appends inside the fence, never overwriting
    /// hand-authored content) and idempotently re-fences on every run, so calling it again when
    /// the fence is already present would be harmless — this check exists to make a *missing*
    /// section resumable, not to avoid a redundant call.
    private static func hasAgentsSection(repo: URL) -> Bool {
        let url = repo.appendingPathComponent("AGENTS.md")
        guard let contents = try? String(contentsOf: url, encoding: .utf8) else { return false }
        return contents.contains(agentsSectionMarker)
    }

    /// The task sync hook `enable` installs, and its path — public to removal (L3-S). Every worktree
    /// of the repository runs it, and one with no tasks must still be able to commit: there,
    /// `git add` would fail.
    static let beadsSyncHookContents = "#!/bin/sh\n[ -d .beads ] || exit 0\nbr sync --flush-only\ngit add -A .beads\n"
    /// That, and what earlier versions installed. Only a file that is exactly one of these is Flight
    /// Deck's to delete.
    static let taskSyncVersions = [beadsSyncHookContents, "#!/bin/sh\nbr sync --flush-only\ngit add -A .beads\n"]
    static func taskSyncHook(in hooksDir: URL) -> URL { hooksDir.appendingPathComponent("hooks.d/pre-commit/60-beads-sync.sh") }

    /// `br init --prefix` wants a short identifier, not a path — mirrors `flywheel-new`'s own
    /// derivation (lowercase, non-alphanumeric collapsed to `-`, capped at 16 chars) so a
    /// project Flight Deck sets up gets the same style of issue ID a manually-run
    /// `flywheel-new` would have given it.
    private static func beadsPrefix(for repo: URL) -> String {
        let lowered = repo.lastPathComponent.lowercased()
        let dashed = lowered.map { $0.isWhitespace ? "-" : String($0) }.joined()
        let slug = String(dashed.filter { $0.isLetter || $0.isNumber || $0 == "-" }.prefix(16))
        return slug.isEmpty ? "proj" : slug
    }
}
