import FleetKit
import Foundation
import IntakeKit

/// What the index knows about a conversation: its newest name, and which project it
/// belongs to. Defined here rather than beside its consumer so the protocol, the SQLite
/// implementation and `SearchCandidates` all name one type.
struct IndexedConversation: Equatable, Sendable {
    let name: String
    let projectPath: String
    /// `AgentID.rawValue`. A conversation with no open tab still has to resume as the right
    /// agent, and this row is the only record of which one it was.
    let agent: String
}

/// A cloud session as the index holds it: the last listing's summary plus everything the
/// sync has learned about it locally.
struct StoredCloudSession: Equatable, Sendable {
    let summary: CloudSessionSummary
    /// Account ids that listed this session on their last complete listing, sorted. The
    /// session row lives exactly as long as this is non-empty — see `finishCloudListing`.
    let owners: [String]
    /// The highest message sequence whose text is stored. nil before the first ingest.
    let lastSequence: Int?
    /// The local checkout this session's repo matched, or nil when none did.
    let projectPath: String?
    /// The session `updatedAt` the stored text reflects. The sync refetches messages when
    /// `summary.updatedAt` is newer than this. nil before the first ingest.
    let textAsOf: Date?
    /// Every teleport of this session to this Mac, oldest first.
    let links: [CloudLink]

    /// The owner a teleport runs as: the first whose last listing succeeded (`listed`, from
    /// `CloudSessionSync`) — the first owner may be signed out — else the first.
    func preferredOwner(listed: Set<String>) -> String? {
        owners.first(where: listed.contains) ?? owners.first
    }
}

/// One teleport of a cloud session into a local conversation. One-to-many: a session can be
/// teleported more than once, into different worktrees or from different accounts, and
/// every one of those local conversations stays linked back to it.
struct CloudLink: Equatable, Sendable {
    let cloudID: CloudSessionID
    let localConversationID: UUID
    let accountID: String
    /// The main checkout the teleport worktree was created from.
    let checkoutPath: String
    let worktreePath: String
    let teleportedAt: Date
}

/// One transcript file as the index last saw it: the answer to "which copy of this
/// conversation is current, and whose home is it in".
struct IndexedTranscript: Equatable, Sendable {
    let path: String
    let workingDirectory: String
    /// `AgentID.rawValue`.
    let agent: String
    /// The account home the corpus walk found this file under (`CLAUDE_CONFIG_DIR`,
    /// `CODEX_HOME`, …). nil when only a live tab has reported the file so far: a live watcher
    /// does not know which home it tails, so the caller infers the home from `path`.
    let accountHome: String?
    /// The file's modification time when it was last indexed or appended to.
    let modified: Date
}

/// One move of a conversation between account homes, as `SearchIndex.recordMove` logs it.
struct TranscriptMove: Equatable, Sendable {
    let conversationID: String
    /// `AgentID.rawValue`.
    let agent: String
    let fromHome: String
    let toHome: String
    /// The main transcript file before and after. Empty when the agent stores none (OpenCode,
    /// whose session lives in a database).
    let fromPath: String
    let toPath: String
    let movedAt: Date
    /// Why it moved: `rollover` (smart-sleep thaw), `switch-account` (the user asked), or
    /// `resume` (a search result resumed under another account).
    let reason: String
}

/// Storage for the searchable half of transcripts.
///
/// A protocol so `SearchModel` can be tested against an in-memory stub while the real thing
/// talks to SQLite. Everything here is synchronous and throwing; callers run it off the main
/// actor.
protocol SearchIndex: AnyObject {
    /// Adds `messages`, records `ref`'s agent, provenance and working directory against its
    /// source row regardless of `offset`, and — only when `offset` is non-nil — also records
    /// that `ref.url` has been read through that byte position.
    ///
    /// Takes the whole `TranscriptRef` rather than a URL plus a project path because the
    /// index now files four facts about a transcript (project, agent, provenance, working
    /// directory) and passing them as loose parameters is how three of them get forgotten at
    /// one of the two call sites.
    ///
    /// `nil` means live ingest: add the rows and refresh this source's metadata, but do NOT
    /// touch its read position. The live watcher starts at end-of-file, so its byte position
    /// is the wrong number to record as indexing progress — recording it would make the
    /// backfill start there and silently never index that conversation's history, which is
    /// exactly the history ⌘K exists to search. Metadata has no equivalent hazard: a live tab
    /// knows its own agent and working directory the moment it attaches, so recording them
    /// immediately is correct rather than merely convenient — see `SQLiteSearchIndex.ingest`'s
    /// own comment for how a live ingest and a later backfill of the same file reconcile.
    /// An `offset` of 0 means the file restarted and this source's rows are replaced.
    func ingest(_ messages: [IndexedMessage], for ref: TranscriptRef, offset: UInt64?) throws

    /// Where reading `source` should resume. 0 for a file never seen.
    func readOffset(for source: URL) -> UInt64

    /// `query` is an FTS5 MATCH expression from `FTS5Query.match`, never raw user text.
    /// Local hits are limited to `projects`; cloud hits ignore it and come back with
    /// `origin == .cloud` and their session's repo, branch and state.
    func search(_ query: String, projects: [String], limit: Int) throws -> [TranscriptHit]

    /// `search`, scoped to the conversations in `ids` before LIMIT, so one conversation's hits
    /// are never crowded out by everyone else's. For the tower's per-session search.
    func search(_ query: String, conversations ids: [String], projects: [String], limit: Int) throws -> [TranscriptHit]

    /// Conversation id → its name and project, for rows and for name matching over
    /// conversations that have no open tab.
    func conversationNames() throws -> [String: IndexedConversation]

    /// Records what a conversation is called, which project it belongs to, and which agent
    /// wrote it, so a result row for a conversation with no open tab is still named and
    /// resumable as the right agent.
    func setConversationName(
        _ name: String, projectPath: String, agent: String, for id: String
    ) throws

    /// Drops everything outside the current scope. Cloud sources (`cloud:<id>`) are never
    /// pruned here: their scope is an account's listing, not the sidebar, and only
    /// `finishCloudListing` removes them.
    func prune(keepingSources: Set<URL>, projects: Set<String>) throws

    /// Conversation id → when it last said something: its newest indexed message, whichever
    /// account home or agent wrote it. ⌘K dates its rows with this, because a stat of a guessed
    /// path cannot know a tab's account or agent, and a file's mtime moves whenever a resumed
    /// tab appends bookkeeping. A conversation with no dated message is absent.
    func conversationActivity() throws -> [String: Date]

    /// Shown in a name-match row when known. Cheap enough to call per visible row.
    func messageCount(forConversation id: String) throws -> Int

    /// Where a conversation's transcript lives, for a caller that holds only a conversation id.
    ///
    /// Distinct from `conversationNames()` on purpose: that answers "what is this called",
    /// which is a property of the conversation, while this answers "which file, which
    /// directory did it run in, and which agent wrote it", which are properties of the
    /// transcript. Also the more reliable of the two for `agent`: `conversationNames()` reads
    /// the `conversation` table, which a naming pass leaves unwritten for a conversation it
    /// could not name (an `exec`-provenance codex rollout, say), while the `source` row this
    /// reads is written for every ingested message regardless. Returns nil for a conversation
    /// the index has no message rows for.
    func transcriptLocation(
        forConversation id: String
    ) throws -> (workingDirectory: String, transcriptPath: String, agent: String)?

    /// The current copy of a conversation's transcript: of every indexed file for it, the
    /// newest. Moves leave one copy. Older builds copied instead, so the same conversation can
    /// still be on disk in two homes, and the stale twin must never be the one resumed. nil
    /// for a conversation the index has no file for.
    func currentTranscript(forConversation id: String) throws -> IndexedTranscript?

    /// Logs `move` and re-points every indexed row of each file in `files` at its new path
    /// and home, in one transaction, so a moved conversation stays searchable without being
    /// re-read. Rows the index already held for a destination path (a stale twin from an
    /// older build) are dropped first: the moved file replaced that file on disk.
    func recordMove(_ move: TranscriptMove, files: [MovedTranscript]) throws

    /// Every logged move of a conversation, oldest first.
    func moves(forConversation id: String) throws -> [TranscriptMove]

    // MARK: Cloud sessions

    /// Records `sessions` as listed by `account` at `listedAt`: refreshes each session's
    /// summary and conversation name, and marks `account` as one of its owners. Keeps what
    /// the sync learned locally (last sequence, project path, text-as-of).
    func upsertCloudSessions(
        _ sessions: [CloudSessionSummary], account: String, listedAt: Date
    ) throws

    /// Ends a COMPLETE listing of `account`: drops its ownership of every session not in
    /// `listed`, then deletes every session no account owns any more, with its messages, FTS
    /// rows and conversation row. Links outlive the session — they record local conversations.
    func finishCloudListing(account: String, listed: Set<CloudSessionID>) throws

    /// Drops every ownership by an account not in `accounts` — one removed since, or one whose
    /// owner key changed (a uuid becoming `builtin:claude`, or back) — then deletes every
    /// session no account owns any more, as `finishCloudListing` does. Only after a sync in
    /// which every account in `accounts` listed in full: anything less proves nothing gone.
    func retainCloudOwners(_ accounts: Set<String>) throws

    /// Stores a cloud session's compact message text, in one transaction: `source` is
    /// `cloud:<id>` and `offset` is the message's sequence, and re-ingesting a sequence
    /// replaces it rather than doubling it. Records `lastSequence`, and `textAsOf` — the
    /// session `updatedAt` this text reflects. A session with no stored row (deleted by
    /// `finishCloudListing` while its fetch was in flight) stores nothing and does not throw.
    func ingestCloudMessages(
        _ messages: [CloudIndexedMessage], for id: CloudSessionID, lastSequence: Int,
        textAsOf: Date
    ) throws

    /// Every stored cloud session, newest `updatedAt` first.
    func cloudSessions() throws -> [StoredCloudSession]

    /// Files a session (its messages and conversation row too) under a local checkout, or
    /// under `""` when `path` is nil. Cloud hits ignore the project filter either way; this
    /// is what a hit reports as its project.
    func setCloudProjectPath(_ path: String?, for id: CloudSessionID) throws

    /// Records one teleport. Recording the same (session, local conversation) pair again
    /// replaces it.
    func recordCloudLink(_ link: CloudLink) throws

    /// The teleport that made local conversation `id`, newest first when (oddly) more than one
    /// did, or nil for a conversation that never came from the cloud. Answers after its cloud
    /// session has gone too: links outlive sessions.
    func cloudLink(forLocalConversation id: UUID) throws -> CloudLink?
}

/// Defaults for the transcript-move members, so an in-memory test stub that predates them
/// still conforms. A stub that answers nil here makes `SessionStore.openConversation` fall
/// back to the result's own transcript path, which is what it did before moves were tracked.
extension SearchIndex {
    /// For stubs only: filtering after LIMIT is exactly the crowding the real index avoids in
    /// SQL (`SQLiteSearchIndex.searchSQL`).
    func search(_ query: String, conversations ids: [String], projects: [String], limit: Int) throws -> [TranscriptHit] {
        try search(query, projects: projects, limit: limit).filter { ids.contains($0.conversationID) }
    }
    func currentTranscript(forConversation id: String) throws -> IndexedTranscript? { nil }
    func recordMove(_ move: TranscriptMove, files: [MovedTranscript]) throws {}
    func moves(forConversation id: String) throws -> [TranscriptMove] { [] }
    func conversationActivity() throws -> [String: Date] { [:] }
}
