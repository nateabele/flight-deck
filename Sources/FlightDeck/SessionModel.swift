import Foundation
import IntakeKit

/// A single terminal session. In this foundation a session is just a titled
/// terminal rooted at a working directory; agent/worktree state comes later.
struct Session: Identifiable, Equatable {
    /// The tab's identity, immutable for its whole life. Keys the surface, the transcript
    /// watcher, the status map, the selection, and every notification. Deliberately NOT
    /// the Claude conversation id — see `pinnedConversationID`.
    let id: UUID
    var title: String
    /// The project the tab is filed under. Changed only by `SessionStore.moveSession` — an
    /// explicit move, or a reported cwd that matches a project *already open* in the sidebar.
    ///
    /// A cwd change on its own deliberately does NOT move the tab any more: `EnterWorktree`
    /// changes `claude`'s cwd to `<project>/.claude/worktrees/<name>`, which is a directory
    /// change *within* a project, and treating it as a resume-into-another-project filed the
    /// tab under a phantom project named after the worktree. Where `claude` is writing is
    /// `transcriptDirectory`'s job, not this field's.
    var workingDirectory: String
    /// Where the session's agent is working right now, including following it into a worktree.
    /// Remains the input to `ClaudeSession.transcriptURL` — claude encodes its live
    /// `process.cwd()` into the project directory name under `~/.claude/projects`, so a tab
    /// that declined to follow would tail a file nothing writes to and lose title sync and
    /// sub-agent counts silently. Equal to `workingDirectory` at birth and follows every
    /// reported cwd change.
    var transcriptDirectory: String
    /// The Claude conversation this tab is currently attached to. Equal to `id` at birth,
    /// because a session Flight Deck starts uses its own tab id as `--session-id`. An
    /// in-session `/resume` repoints it at the resumed conversation.
    var pinnedConversationID: UUID
    /// Which coding agent this tab runs. Defaulted to `.claude` so every session that
    /// predates agent adapters keeps working: a snapshot with no `agent` key decodes to
    /// claude, which is what it has always been.
    var agent: AgentID = .claude
    /// Which login this tab runs as. **nil means the agent's built-in home** (`~/.claude`,
    /// `~/.codex`), not "the current default": every tab that predates accounts decodes as
    /// nil, and its conversation really does live in the built-in home, so it stays correct
    /// even after another account is dragged to the top of the list.
    /// `PreferencesStore.resolvedAccountID(for:in:)` normalises it before use.
    var accountID: UUID?
    /// An absolute transcript path reported by the agent, for agents that report one.
    ///
    /// Distinct from `transcriptDirectory`, which is claude's *input* to path derivation and
    /// follows the live cwd. Codex hands back a full path that does not move when the cwd
    /// changes, so there is nothing to derive and nothing to retarget.
    var transcriptPath: String?
    /// The agent name this tab runs under in a Flight Control project, or nil for a non-flywheel
    /// session. In-memory; persisted via `SessionSnapshot.Entry.flywheelAgentName` (name only —
    /// `project` re-derives from `workingDirectory` on restore).
    var flywheelIdentity: FlywheelIdentity?
    /// The Claude Code Web session this tab was teleported from, or nil for every other tab.
    /// Set by `SessionStore.openTeleport` and persisted via `SessionSnapshot.Entry.cloudSessionID`
    /// so a restore that finds no local transcript yet can teleport again instead of resuming.
    var cloudSessionID: CloudSessionID?
    /// The model and knobs this one tab was started on over its project's settings
    /// (`flightdeck new --model/--effort`, a routed Flight Control tab), or nil. Kept so every
    /// relaunch of the tab — a reopen, an app restart, a resume after its agent exited — starts
    /// it on the same model. Persisted via `SessionSnapshot.Entry.launchOverrides`.
    var launchOverrides: LaunchOverrides?
    /// Whether a swarm opened this tab (`StoreSwarmSpawner`), set at birth and never changed. Its shell
    /// then has `FLIGHT_DECK_SWARM=1`, which is what makes the commit check wait for Flight Deck.
    /// Persisted via `SessionSnapshot.Entry.swarmAgent`. Guided mode reads `isSwarmWorker`, not this.
    ///
    /// On the tab, and not looked up in the swarm's records (`SwarmService.agentRecord`), because
    /// the records cannot answer when it matters: an agent is recorded only after its tab has
    /// launched, a restored tab is relaunched before the records are loaded, and a stopped swarm's
    /// record is dropped when a new one replaces it, while its tabs stay open.
    var swarmAgent = false
    /// The lane a swarm's tab works in, or nil in the main checkout. The tab is filed under the project
    /// (`workingDirectory`) and its agent runs in the lane's worktree. It stays with the tab whatever
    /// relaunches it: an agent that came back in the main checkout would edit and commit there.
    /// Persisted via `SessionSnapshot.Entry.lane`.
    var lane: LaneRef?
    /// The Flight Control intake this tab works for: set once it is seen as an agent of that
    /// intake's swarm (`SessionStore.stampSessionIntakes`), and kept after the agent is done or the
    /// swarm stops, so the tab stays under its intake in the sidebar and on the phone. Persisted via
    /// `SessionSnapshot.Entry.intake`; a closed tab's record keeps it, so a reopen does too.
    var intake: UUID?
    /// The title Flight Deck gave a tab that starts a project: "New project", then its plan's name. While
    /// it is `title` nobody else has named the tab, and it goes on following the plan. Nil for every
    /// other tab. Persisted via `SessionSnapshot.Entry.ownTitle`.
    var ownTitle: String?
    /// Whether a swarm's agent works in this tab, so no person is there to answer it. The one test
    /// for guided mode: the tab's `FD_GUIDE_ROLE` and the app's own gate must agree on it.
    ///
    /// The intake stamp covers an intake's swarm worker launched by a build from before the mark:
    /// nothing else is ever stamped (`SessionStore.stampSessionIntakes`). A swarm with no intake
    /// stamps nothing, so its workers from such a build read as a person's tabs.
    var isSwarmWorker: Bool { swarmAgent || intake != nil }

    init(
        id: UUID = UUID(),
        title: String,
        workingDirectory: String,
        transcriptDirectory: String? = nil,
        pinnedConversationID: UUID? = nil,
        agent: AgentID = .claude,
        accountID: UUID? = nil,
        transcriptPath: String? = nil,
        flywheelIdentity: FlywheelIdentity? = nil,
        cloudSessionID: CloudSessionID? = nil
    ) {
        self.id = id
        self.title = title
        self.workingDirectory = workingDirectory
        self.transcriptDirectory = transcriptDirectory ?? workingDirectory
        self.pinnedConversationID = pinnedConversationID ?? id
        self.agent = agent
        self.accountID = accountID
        self.transcriptPath = transcriptPath
        self.flywheelIdentity = flywheelIdentity
        self.cloudSessionID = cloudSessionID
    }
}

/// A working-directory root that groups sessions. `displayName` is the folder's
/// last path component.
struct Repo: Identifiable, Equatable {
    let id: UUID
    let url: URL
    var displayName: String
    var sessions: [Session]
    /// Whether the sidebar hides this project's session rows. Stored on the model rather
    /// than as view state so it survives a relaunch — see `SessionSnapshot.Project`.
    var isCollapsed: Bool

    init(id: UUID = UUID(), url: URL, sessions: [Session] = [], isCollapsed: Bool = false) {
        self.id = id
        self.url = url
        self.displayName = url.lastPathComponent
        self.sessions = sessions
        self.isCollapsed = isCollapsed
    }
}
