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
/// **Where recency comes from.** The transcript's modification date, for all three. There is
/// no per-session activity timestamp anywhere in the model, and the file already records
/// exactly this — a live session appends to it constantly — so introducing one would
/// duplicate a fact that can then disagree with itself. `modified` is injected so all of this
/// is testable without touching a filesystem.
///
/// **Cloud sessions are a fourth source**, read from `cloud` rather than `conversations`
/// (which lists them too, under the same ids — they are skipped there). They are not
/// filtered to the sidebar, their recency is the session's own `updatedAt`, and one that has
/// been teleported here is hidden once its local conversation exists — see `cloudRow`.
enum SearchCandidates {
    static func build(
        repos: [Repo],
        conversations: [String: IndexedConversation],
        cloud: [StoredCloudSession] = [],
        transcriptExists: (UUID) -> Bool = { _ in false },
        modified: (URL) -> Date
    ) -> [NameCandidate] {
        var candidates: [NameCandidate] = []
        var claimed: Set<String> = []

        for repo in repos {
            var newest = Date.distantPast
            for session in repo.sessions {
                let conversation = session.pinnedConversationID.uuidString.lowercased()
                claimed.insert(conversation)
                let stamp = modified(ClaudeSession.transcriptURL(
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
                // Unknown without stat-ing every historical transcript, which would put a
                // filesystem walk on the ⌘K keystroke. Historical conversations therefore
                // sort last within their tier, which is the right default: anything with a
                // live tab is more likely to be what you want.
                lastActivity: .distantPast,
                conversationID: id,
                agent: conversation.agent
            ))
        }

        // Not filtered to `openProjects`: a cloud session is opened by teleporting it into a
        // checkout, not by resuming inside a sidebar project, so there is no removed project
        // for it to silently re-add. Sorted by id for the same determinism as above.
        for stored in cloud.sorted(by: { $0.summary.id.rawValue < $1.summary.id.rawValue }) {
            guard case .shown(let newerInCloud) = cloudRow(stored, transcriptExists: transcriptExists)
            else { continue }
            let summary = stored.summary
            let path = stored.projectPath ?? ""
            candidates.append(NameCandidate(
                id: "conversation:\(summary.id.rawValue)",
                kind: .conversation(summary.id.rawValue),
                name: summary.title,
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
                accountID: stored.owners.first,
                newerInCloud: newerInCloud
            ))
        }
        return candidates
    }

    /// The `transcriptExists` both callers pass: does the index know this conversation by
    /// name? Only `SearchIndexBuilder` writes names, and only from a transcript it read, so
    /// this answers "a local transcript exists" — and, more to the point, "the local row the
    /// hidden cloud row defers to is actually in this list". A file check would also need the
    /// owning account's projects root, and could say yes before the index had a row to show.
    static func indexedLocally(
        _ conversations: [String: IndexedConversation]
    ) -> (UUID) -> Bool {
        { conversations[$0.uuidString.lowercased()] != nil }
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
    /// says so. A link whose transcript does not exist yet hides nothing: the teleport has
    /// not landed, so there is no local row to stand in for this one.
    ///
    /// Shared with `FleetService.conversationCatalogue`, so the phone gets the same rows.
    static func cloudRow(
        _ stored: StoredCloudSession, transcriptExists: (UUID) -> Bool
    ) -> CloudRow {
        guard let newest = stored.links.max(by: { $0.teleportedAt < $1.teleportedAt })
        else { return .shown(newerInCloud: false) }
        let newer = stored.summary.updatedAt > newest.teleportedAt
        if !newer && transcriptExists(newest.localConversationID) { return .hidden }
        return .shown(newerInCloud: newer)
    }
}
