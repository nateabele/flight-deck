import Foundation

/// The first prompt a hand-off agent gets (L3-U §5.5). Nothing else is migrated: the new agent
/// learns what happened only from this text, the transcript it points at, and the repo — so
/// every line is an instruction it can act on.
public enum HandoffPrompt {
    private static let maxFiles = 20, maxWorktrees = 3

    /// `stack` as in `TaskPrompt.text`. `ownWorktrees`: the folders that name the task, in a project whose agents
    /// work in worktrees of their own (`OwnWorktrees`); nil in every other project.
    public static func render(_ r: HandoffRequest, stack: String? = nil, ownWorktrees: [String]? = nil) -> String {
        var lines = ["You are continuing task \(r.task.id), started by \(r.oldAgent), which stopped because its account reached its usage limit."]
        if let t = r.transcript {
            switch t.locator {
            case .path(let path):
                lines.append("Its transcript is at \(path) (\(t.format)). Read it to understand what was done and decided.")
            case .command(let command):
                lines.append("Its transcript is available from `\(command)` (\(t.format)). Read it to understand what was done and decided.")
            }
            if !t.howToRead.isEmpty { lines.append(t.howToRead) }
        } else {
            // §7: the hand-off still runs; the prompt says so and points at what is left.
            lines.append("Its transcript is not available. Lean on `git diff` and the task's notes in `br show \(r.task.id)` to understand what was done and decided.")
        }
        if let lane = r.task.lane { lines.append(TaskPrompt.rule(of: lane)) }
        if let stack { lines.append(TaskPrompt.rule(ofStack: stack)) }
        // Only a branch's checkout is named: the agent starts in either one, but it may look for the
        // work in the main checkout, which its tab is filed under.
        let place = r.task.lane.map { " in \(LockText.shownFolder($0.worktree))" } ?? ""
        if let ownWorktrees, r.task.lane == nil {
            // The main checkout, which the agent starts in, may show nothing of it.
            let more = ownWorktrees.count - maxWorktrees
            let folders = ownWorktrees.prefix(maxWorktrees).map(LockText.shownFolder).joined(separator: ", ") + (more > 0 ? " and \(more) more" : "")
            let place = switch ownWorktrees.count {
            case 0: "a worktree of its own, and `git worktree list` shows where. Check that it"
            case 1: "a worktree of its own: \(folders). Check that it"
            default: "one of these worktrees: \(folders). Check which one"
            }
            // Only its name says whose a worktree is.
            lines.append("\(r.oldAgent)'s work may be in \(place) is for this task, then run `git status` and `git diff` there and in the main checkout "
                + "before changing anything. The work may be half done.")
        } else {
            lines.append("Run `git status` and `git diff`\(place) before changing anything. The work may be half done.")
        }
        if !r.reservedFiles.isEmpty {
            // Every file it edited is here, and a prompt that is too long would never be typed.
            let more = r.reservedFiles.count - maxFiles
            let files = r.reservedFiles.prefix(maxFiles).map(LockText.shown).joined(separator: ", ")
            lines.append("Flight Deck moved its file locks to you. These files may hold uncommitted work: \(files)\(more > 0 ? " and \(more) more" : "").")
        }
        lines.append("Then finish the task as described in `br show \(r.task.id)`.")
        return lines.joined(separator: "\n")
    }
}

/// The real `HandoffPlanner` (L3-0): a swarm agent gets a request exactly when the account its
/// lease names is over hard in that lease's pool.
///
/// The transcript and locked-file lookups are injected because both live app-side (adapter
/// capabilities, the lock service). They are `@Sendable` to satisfy the contract; the app's closures
/// hop with `MainActor.assumeIsolated`, which holds because the hand-off driver calls this from
/// the main actor.
public final class LedgerHandoffPlanner: HandoffPlanner, @unchecked Sendable {
    private let reader: CapacityReader
    private let transcript: @Sendable (SessionRef) -> TranscriptPointer?
    private let reservedFiles: @Sendable (SwarmAgentSnapshot) -> [String]

    public init(reader: CapacityReader,
                transcript: @escaping @Sendable (SessionRef) -> TranscriptPointer?,
                reservedFiles: @escaping @Sendable (SwarmAgentSnapshot) -> [String]) {
        self.reader = reader; self.transcript = transcript; self.reservedFiles = reservedFiles
    }

    public func request(for agent: SwarmAgentSnapshot) -> HandoffRequest? {
        // A slot lease (`id == nil`) is a local pool's concurrency, never quota.
        guard let lease = agent.lease, let task = agent.task else { return nil }
        // AccountRef == compares harness + id, so a renamed account still matches its lease.
        // The id guard keeps an id-less (label-keyed) lease from matching by ==.
        guard lease.account.id != nil else { return nil }
        let mine = reader.headroom(pool: lease.pool).first { $0.account == lease.account }
        guard mine?.state == .overHard else { return nil }
        return HandoffRequest(task: task, block: agent.block, oldAgent: agent.agentName, oldSession: agent.session,
                              transcript: transcript(agent.session), reservedFiles: reservedFiles(agent),
                              fromAccount: lease.account)
    }
}
