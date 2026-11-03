import FleetKit
import Foundation
import IntakeKit

/// What Return on a search result means.
///
/// Pure and separate from `SessionStore` on purpose: "should this select a tab or launch an
/// agent" is a rule worth testing exhaustively, and testing it inside the store would mean
/// spawning processes to assert a branch.
enum SearchActivation {
    /// A tab currently in the deck, reduced to the two fields activation cares about.
    ///
    /// `conversationID` is a `UUID`, not the raw string a result carries: `UUID.uuidString`
    /// is uppercase, and a transcript filename stem (what `SearchResult.conversationID`
    /// holds) is lowercase. Comparing those as strings would never match, silently defeating
    /// the "already open" check below — typing this as `UUID` makes that mismatch
    /// unrepresentable rather than relying on every caller to remember to lowercase.
    struct ActiveSession: Equatable {
        let id: UUID
        let conversationID: UUID
        /// Set for a tab teleported from a cloud session; a cloud result for that session
        /// selects it.
        var cloudSessionID: CloudSessionID?
    }

    /// What the index knows about one cloud result, beyond what the result itself carries.
    struct CloudActivationFacts {
        /// Every teleport of the session to this Mac.
        let links: [CloudLink]
        /// When the cloud session last changed.
        let updatedAt: Date
        /// Whether a local transcript exists for a linked conversation.
        let transcriptExists: (UUID) -> Bool
        /// Whether a link's worktree directory is still on disk. A transcript without its
        /// worktree is not resumable: claude would run in the main checkout.
        let worktreeExists: (String) -> Bool
    }

    enum Activation: Equatable {
        /// Already open. Select it.
        case select(UUID)
        /// Resume into a new tab under a project that is already in the sidebar.
        ///
        /// `accountID` and `cloudSessionID` are set only for the local copy of a cloud session:
        /// it resumes under the account that teleported it (an `AgentAccount.id.uuidString`, or
        /// `SessionStore.builtInClaudeAccountID`), whose home holds the transcript, not the
        /// project's, and the tab remembers the cloud session it came from.
        case resume(
            conversationID: String, projectPath: String, title: String, agent: AgentID,
            workingDirectory: String, transcriptPath: String,
            accountID: String? = nil, cloudSessionID: CloudSessionID? = nil
        )
        /// The project has left the sidebar since this conversation ran; put it back first.
        case addProjectThenResume(
            projectPath: String, conversationID: String, title: String, agent: AgentID,
            workingDirectory: String, transcriptPath: String,
            accountID: String? = nil, cloudSessionID: CloudSessionID? = nil
        )
        /// A cloud session with no current local copy: bring it to this Mac.
        case teleport(TeleportPlan)
        /// Nothing can be opened; the message says why.
        case refuse(String)
    }

    /// The `.refuse` messages. Named so a caller with no screen to show one on (a phone's or
    /// the CLI's `search.open`) maps each to its wire code by value, not by wording.
    static let noRepository = "This cloud session has no repository to teleport into"
    static let accountNotSignedIn = "This cloud session's account is not signed in on this Mac"
    static let cloudSessionGone = "This cloud session can no longer be found"

    /// `result.agent` degrades to `.claude` when it names an agent this build does not
    /// recognise — the same fallback `TranscriptHit.agent`'s own doc comment specifies for
    /// the wire decode. A result naming a future agent must still resume as *something*
    /// rather than crash the search panel.
    ///
    /// `workingDirectory` and `transcriptPath` are passed through from the result exactly as
    /// carried — empty means unknown, and it is `SessionStore.openConversation`'s job to
    /// decide what an unknown one falls back to, not this pure planning step's.
    ///
    /// `localLink` is the teleport that made a local result's conversation, when one did.
    static func plan(
        for result: SearchResult,
        openSessions: [ActiveSession],
        projects: [String],
        cloud: CloudActivationFacts? = nil,
        localLink: CloudLink? = nil
    ) -> Activation {
        if case .session(let id) = result.kind { return .select(id) }
        if result.origin == .cloud {
            return planCloud(for: result, openSessions: openSessions, projects: projects, cloud: cloud)
        }

        let agent = AgentID(rawValue: result.agent) ?? .claude

        guard let conversation = result.conversationID else {
            // A project row with no conversation: selecting the project is the closest
            // meaningful action, and the store resolves it to the project's first session.
            return .addProjectThenResume(
                projectPath: result.projectPath, conversationID: "", title: result.title,
                agent: agent, workingDirectory: result.workingDirectory,
                transcriptPath: result.transcriptPath
            )
        }
        // A second `claude --resume` (or a second codex resume, which codex refuses outright
        // rather than merely tolerating badly) on a live conversation means two processes
        // appending one transcript. Selecting the existing tab is both cheaper and the only
        // correct answer, for either agent.
        if let parsed = UUID(uuidString: conversation),
           let open = openSessions.first(where: { $0.conversationID == parsed }) {
            return .select(open.id)
        }

        // A conversation teleported from the cloud (`localLink`) resumes under the account
        // that teleported it, whose home holds its transcript, and remembers its session —
        // whichever row it was found by. In its worktree when the hit did not say where.
        let link = localLink.flatMap { UUID(uuidString: conversation) == $0.localConversationID ? $0 : nil }
        let workingDirectory = result.workingDirectory.isEmpty
            ? link?.worktreePath ?? "" : result.workingDirectory
        return projects.contains(result.projectPath)
            ? .resume(
                conversationID: conversation, projectPath: result.projectPath, title: result.title,
                agent: agent, workingDirectory: workingDirectory,
                transcriptPath: result.transcriptPath,
                accountID: link?.accountID, cloudSessionID: link?.cloudID
            )
            : .addProjectThenResume(
                projectPath: result.projectPath, conversationID: conversation, title: result.title,
                agent: agent, workingDirectory: workingDirectory,
                transcriptPath: result.transcriptPath,
                accountID: link?.accountID, cloudSessionID: link?.cloudID
            )
    }

    /// A cloud result: select its open tab, else resume the newest current local copy whose
    /// worktree is still there, else teleport it (or refuse when there is nowhere to teleport
    /// from).
    private static func planCloud(
        for result: SearchResult,
        openSessions: [ActiveSession],
        projects: [String],
        cloud: CloudActivationFacts?
    ) -> Activation {
        // A cloud row always carries its session id; a result without one names nothing that
        // could be selected, resumed or teleported. `result.id` is no stand-in: it is a row id
        // ("conversation:cse_…", "cse_…#12"), never a session id.
        guard let conversation = result.conversationID else { return .refuse(Self.cloudSessionGone) }
        let cloudID = CloudSessionID(rawValue: conversation)
        if let open = openSessions.first(where: { $0.cloudSessionID == cloudID }) {
            return .select(open.id)
        }

        if let cloud,
           let link = cloud.links
               .filter({ cloud.transcriptExists($0.localConversationID) && cloud.worktreeExists($0.worktreePath) })
               .max(by: { $0.teleportedAt < $1.teleportedAt }),
           cloud.updatedAt <= link.teleportedAt {
            let conversation = link.localConversationID.uuidString.lowercased()
            return projects.contains(link.checkoutPath)
                ? .resume(
                    conversationID: conversation, projectPath: link.checkoutPath,
                    title: result.title, agent: .claude, workingDirectory: link.worktreePath,
                    transcriptPath: "", accountID: link.accountID, cloudSessionID: cloudID
                )
                : .addProjectThenResume(
                    projectPath: link.checkoutPath, conversationID: conversation,
                    title: result.title, agent: .claude, workingDirectory: link.worktreePath,
                    transcriptPath: "", accountID: link.accountID, cloudSessionID: cloudID
                )
        }

        guard let repo = result.repo else { return .refuse(Self.noRepository) }
        guard let accountID = result.accountID else { return .refuse(Self.accountNotSignedIn) }
        return .teleport(TeleportPlan(
            cloudID: cloudID, accountID: accountID, title: result.title, repo: repo,
            branch: result.branch, checkout: result.projectPath.isEmpty ? nil : result.projectPath
        ))
    }
}
