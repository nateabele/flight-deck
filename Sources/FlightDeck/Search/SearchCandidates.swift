import FleetKit
import Foundation
import IntakeKit

/// Flattens the deck and the index into the one list `SearchModel` matches names against.
///
/// Three sources: open tabs, the projects holding them, and every conversation the index has
/// a name for. A conversation that already has a tab is contributed by the tab and *not*
/// again by the index, so it appears once rather than twice with two different meanings for
/// Return.
///
/// **Where recency comes from.** The conversation's newest message, as the index records it
/// (`activity`, from `SearchIndex.conversationActivity()`), for all three. The index is the one
/// place that knows where each transcript lives: a stat of `ClaudeSession.transcriptURL`
/// guesses `~/.claude/projects`, which is wrong for a tab on any other account and for every
/// non-claude agent, and dated those rows to year 1. `modified` (the transcript's mtime) is
/// only the fallback for a tab the index has nothing for yet (one opened moments ago). Both
/// are injected so all of this is testable without touching a filesystem.
///
/// **Cloud sessions are a fourth source**, read from `cloud` rather than `conversations`
/// (which lists them too, under the same ids — they are skipped there). They are not
/// filtered to the sidebar, their recency is the session's own `updatedAt`, and one that has
/// been teleported here is hidden once its local conversation has a row of its own in this
/// same list — see `cloudRow` and `hasVisibleLocalRow`.
enum SearchCandidates {
    static func build(
        repos: [Repo],
        conversations: [String: IndexedConversation],
        cloud: [StoredCloudSession] = [],
        listedOwners: Set<String> = [],
        activity: [String: Date] = [:],
        modified: (URL) -> Date
    ) -> [NameCandidate] {
        var candidates: [NameCandidate] = []
        var claimed: Set<String> = []

        for repo in repos {
            var newest = Date.distantPast
            for session in repo.sessions {
                let conversation = session.pinnedConversationID.uuidString.lowercased()
                claimed.insert(conversation)
                let stamp = activity[conversation] ?? modified(ClaudeSession.transcriptURL(
                    sessionID: session.pinnedConversationID,
                    workingDirectory: session.transcriptDirectory
                ))
                newest = max(newest, stamp)
                candidates.append(NameCandidate(
                    id: session.id.uuidString,
                    kind: .session(session.id),
                    name: session.title,
                    projectPath: repo.url.path,
                    projectName: repo.displayName,
                    lastActivity: stamp,
                    conversationID: conversation,
                    agent: session.agent.rawValue
                ))
            }
            candidates.append(NameCandidate(
                id: "project:\(repo.url.path)",
                kind: .project,
                name: repo.displayName,
                projectPath: repo.url.path,
                projectName: repo.displayName,
                lastActivity: newest,
                conversationID: nil,
                // A project is not an agent; unused for `.project` kinds. Spelled out rather
                // than left to the default so the choice is visible here, not implicit.
                agent: AgentID.claude.rawValue
            ))
        }

        // `SQLiteSearchIndex.prune` drops a project's message and source rows once it leaves
        // the sidebar, but never its `conversation` rows — so `conversationNames()` keeps
        // answering for a project that is no longer open. Filtered here rather than in the
        // index: leaving a closed project's conversations in this list would offer a name
        // match `SearchActivation.plan` cannot honour without silently re-adding the project
        // to the sidebar the user removed it from on purpose.
        let openProjects = Set(repos.map(\.url.path))
        let cloudIDs = Set(cloud.map(\.summary.id.rawValue))

        // Sorted by id so the list is deterministic regardless of dictionary ordering —
        // `SearchRanker`'s final tiebreak is the result id, and a candidate list that
        // reshuffled between calls would defeat it.
        for (id, conversation) in conversations.sorted(by: { $0.key < $1.key })
        where !claimed.contains(id) && !cloudIDs.contains(id)
            && openProjects.contains(conversation.projectPath) {
            candidates.append(NameCandidate(
                id: "conversation:\(id)",
                kind: .conversation(id),
                name: conversation.name,
                projectPath: conversation.projectPath,
                projectName: URL(fileURLWithPath: conversation.projectPath).lastPathComponent,
                // From the index, never a stat: stat-ing every historical transcript would
                // put a filesystem walk on the ⌘K keystroke. One the index has no file for
                // sorts last within its tier.
                lastActivity: activity[id] ?? .distantPast,
                conversationID: id,
                agent: conversation.agent
            ))
        }

        // Not filtered to `openProjects`: a cloud session is opened by teleporting it into a
        // checkout, not by resuming inside a sidebar project, so there is no removed project
        // for it to silently re-add. Sorted by id for the same determinism as above.
        let visibleLocally = hasVisibleLocalRow(
            conversations: conversations, openProjects: openProjects, openConversations: claimed
        )
        for stored in cloud.sorted(by: { $0.summary.id.rawValue < $1.summary.id.rawValue }) {
            guard case .shown(let newerInCloud) = cloudRow(
                stored, hasVisibleLocalRow: visibleLocally
            ) else { continue }
            let summary = stored.summary
            let path = stored.projectPath ?? ""
            candidates.append(NameCandidate(
                id: "conversation:\(summary.id.rawValue)",
                kind: .conversation(summary.id.rawValue),
                name: summary.displayTitle,
                projectPath: path,
                projectName: path.isEmpty ? "" : URL(fileURLWithPath: path).lastPathComponent,
                // Unlike a local conversation, a cloud one has a real time to sort by, and
                // the listing already carries it.
                lastActivity: summary.updatedAt,
                conversationID: summary.id.rawValue,
                agent: AgentID.claude.rawValue,
                origin: .cloud,
                repo: summary.repo,
                branch: summary.branch,
                cloudState: summary.state.rawValue,
                accountID: stored.preferredOwner(listed: listedOwners),
                newerInCloud: newerInCloud
            ))
        }
        return candidates
    }

    /// Does this local conversation have a row of its own in the list being built? Either an
    /// open tab is pinned to it (`openConversations`, lowercased — the ids `build` claims), or
    /// the index names it AND its project is in the sidebar, which is exactly the filter the
    /// local half applies. Hiding a cloud row behind anything weaker — a conversation the
    /// index knows but whose project is closed — would list the conversation zero times.
    ///
    /// The tab case is what covers a fresh teleport: the tab is open before its transcript
    /// has been indexed, and it already stands in for the cloud row.
    ///
    /// Shared with `FleetService.conversationCatalogue`, which passes the same three inputs.
    static func hasVisibleLocalRow(
        conversations: [String: IndexedConversation], openProjects: Set<String>,
        openConversations: Set<String>
    ) -> (UUID) -> Bool {
        { id in
            let key = id.uuidString.lowercased()
            if openConversations.contains(key) { return true }
            guard let known = conversations[key] else { return false }
            return openProjects.contains(known.projectPath)
        }
    }

    enum CloudRow: Equatable {
        case hidden
        case shown(newerInCloud: Bool)
    }

    /// Whether a cloud session gets a row, and how it is labelled.
    ///
    /// Judged against the NEWEST teleport only. Once that teleport has a local conversation
    /// and the cloud has not moved since, the local row is the same conversation and the
    /// cloud row would be a duplicate. If the cloud has moved on, both show — the local row
    /// is still a real conversation, and the cloud one now holds more — and the cloud row
    /// says so. A link with no visible local row hides nothing — not teleported yet, or its
    /// project is closed — because nothing else in the list would stand in for this one.
    ///
    /// Shared with `FleetService.conversationCatalogue`, so the phone gets the same rows.
    static func cloudRow(
        _ stored: StoredCloudSession, hasVisibleLocalRow: (UUID) -> Bool
    ) -> CloudRow {
        guard let newest = stored.links.max(by: { $0.teleportedAt < $1.teleportedAt })
        else { return .shown(newerInCloud: false) }
        let newer = stored.summary.updatedAt > newest.teleportedAt
        if !newer && hasVisibleLocalRow(newest.localConversationID) { return .hidden }
        return .shown(newerInCloud: newer)
    }
}
