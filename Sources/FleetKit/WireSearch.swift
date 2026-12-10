import Foundation

/// How many transcript hits BM25 selects before recency reorders them (§7).
///
/// Shared rather than duplicated: `SearchModel.transcriptLimit` on the app side is
/// `@MainActor`-isolated, so a socket callback on the Mac cannot read it to clamp a phone's
/// `FleetRequest.search` limit. One constant both sides can see, with no actor hop.
public enum SearchLimits {
    /// How many transcript hits BM25 selects before recency reorders them.
    public static let maxHits = 200
}

/// One conversation the Mac's index knows a name for.
///
/// The phone matches names over these locally, so search over history feels the same as
/// search over open tabs. At a few hundred conversations the whole catalogue is tens of
/// kilobytes, which is why it is shipped rather than queried per keystroke.
public struct WireConversation: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let projectPath: String
    /// `AgentID.rawValue`. See `TranscriptHit.agent` for why this crosses as a raw string
    /// rather than an `AgentID` — `FleetKit` compiles for iOS and has no adapters to name.
    public let agent: String
    /// `.cloud` for a cloud session, nil for local — see `TranscriptHit.origin`. A cloud
    /// entry's `projectPath` is "" when no local checkout matched its repo.
    public let origin: ConversationOrigin?
    /// See `TranscriptHit.repo`.
    public let repo: String?
    /// See `TranscriptHit.branch`.
    public let branch: String?
    /// See `TranscriptHit.cloudState`.
    public let cloudState: String?
    /// The conversation's last update — its recency on the phone, which has no other. A cloud
    /// session's `updatedAt`; for a local conversation, its newest message as the Mac's index
    /// records it (`SearchIndex.conversationActivity()`), nil when the index has no dated
    /// message for it. A bare `Date` under the same no-strategy caveat as
    /// `WireConversationCatalogue.sessionActivity`.
    public let updatedAt: Date?

    public init(
        id: String, name: String, projectPath: String, agent: String = "claude",
        origin: ConversationOrigin? = nil, repo: String? = nil, branch: String? = nil,
        cloudState: String? = nil, updatedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.projectPath = projectPath
        self.agent = agent
        self.origin = origin
        self.repo = repo
        self.branch = branch
        self.cloudState = cloudState
        self.updatedAt = updatedAt
    }

    /// Hand-written so a payload from a build that predates this field decodes as "claude"
    /// rather than throwing — the same reasoning as `TranscriptHit.init(from:)`.
    /// `WireConversationCatalogue` decodes its whole `conversations` array in one shot, so an
    /// old-shaped element failing here would otherwise drop every conversation in the reply,
    /// not just the one missing the field.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        projectPath = try c.decode(String.self, forKey: .projectPath)
        agent = try c.decodeIfPresent(String.self, forKey: .agent) ?? "claude"
        // Through a string, as `TranscriptHit` does: an origin a later Mac adds becomes nil
        // here rather than throwing away the whole catalogue.
        origin = try c.decodeIfPresent(String.self, forKey: .origin)
            .flatMap(ConversationOrigin.init(rawValue:))
        repo = try c.decodeIfPresent(String.self, forKey: .repo)
        branch = try c.decodeIfPresent(String.self, forKey: .branch)
        cloudState = try c.decodeIfPresent(String.self, forKey: .cloudState)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt)
    }
}

/// The answer to `FleetRequest.conversations`.
///
/// **`sessionActivity` is a request's answer, not fleet state — and, deliberately, not a
/// field on `WireSession`.** The plan originally put a `lastActivity` field there; that is
/// cancelled. `WireSession` is what `FleetProjection` builds, and it is the oracle
/// `FleetReplicator`'s drift check compares its folded mirror against after every batch
/// (`checkForDrift`, `"fleet event log drifted from the store — a mutation recorded no
/// event"`) — a snapshot field that changed with nothing recorded would trip that alarm
/// continuously, since a transcript's mtime moves on every write an agent makes and no fleet
/// event records that. So recency rides this reply instead, exactly the reasoning
/// `WireNewSessionOptions` and `FleetRequest.macEndpoints` give for staying requests rather
/// than snapshot state: correlated by `cid`, nothing entering `FleetSnapshot`, out of the
/// drift check's reach entirely.
///
/// Keyed by `uuidString` rather than `[UUID: Date]` — `Codable`'s synthesized encoding for a
/// non-`String`-keyed dictionary is a flat `[key, value, key, value, ...]` array, which is a
/// wire shape nobody wants to debug.
public struct WireConversationCatalogue: Codable, Equatable, Sendable {
    /// Historical conversations: id, name, project path. Live tabs are not included here —
    /// they are already in `FleetSnapshot` — but their recency is, in `sessionActivity`.
    public let conversations: [WireConversation]
    /// Live tab id (`uuidString`) → its transcript's mtime.
    ///
    /// A bare `Date`, against `TimelineItem.at`'s documented reason not to be one — see that
    /// doc comment, and `TranscriptHit.timestamp`'s, which carries the identical exception.
    /// Safe only while neither end sets a date strategy on its `JSONEncoder`/`JSONDecoder`;
    /// both currently use the bare default. Setting one anywhere would shift every timestamp
    /// on this wire silently, with nothing here to catch it.
    public let sessionActivity: [String: Date]
    /// Live tab id (`uuidString`) → the conversation id it is pinned to, lowercased — the key
    /// the index and `conversations` use.
    ///
    /// The phone cannot derive this. A claude tab starts pinned to its own id, but an
    /// in-session `/resume` re-pins it, and a codex tab is pinned to its thread id from birth.
    /// Without it the phone guessed the tab id, so a codex tab's own past conversation showed
    /// up as a second, closed row, and `SearchRanker` could not tell that tab's transcript
    /// hits came from an open session.
    ///
    /// On this reply rather than `WireSession` for the reason `sessionActivity` is: a re-pin
    /// records no fleet event, so a snapshot field would trip `FleetReplicator`'s drift check.
    public let sessionConversations: [String: String]

    public init(
        conversations: [WireConversation], sessionActivity: [String: Date],
        sessionConversations: [String: String] = [:]
    ) {
        self.conversations = conversations
        self.sessionActivity = sessionActivity
        self.sessionConversations = sessionConversations
    }

    /// Hand-written so a reply from a Mac that predates `sessionConversations` decodes as an
    /// empty map rather than throwing — the phone then falls back to the tab id, which is what
    /// it did before the field existed.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        conversations = try c.decode([WireConversation].self, forKey: .conversations)
        sessionActivity = try c.decode([String: Date].self, forKey: .sessionActivity)
        sessionConversations = try c.decodeIfPresent(
            [String: String].self, forKey: .sessionConversations
        ) ?? [:]
    }
}

/// How far the Mac has got through its backfill.
///
/// Carried on a search reply rather than pushed as an event: it is only interesting while
/// somebody is looking at a search field, and an event would log it into the resume cursor.
public struct WireIndexingProgress: Codable, Equatable, Sendable {
    public let done: Int
    public let total: Int

    public init(done: Int, total: Int) {
        self.done = done
        self.total = total
    }
}

/// The answer to `FleetRequest.search`.
///
/// `hits` arrive in BM25 order and are NOT ranked — ranking happens on the phone, where the
/// name half of the results lives. Merging the two halves anywhere else would mean shipping
/// the phone's fleet to the Mac on every keystroke.
public struct WireSearchHits: Codable, Equatable, Sendable {
    public let hits: [TranscriptHit]
    public let indexing: WireIndexingProgress?

    public init(hits: [TranscriptHit], indexing: WireIndexingProgress?) {
        self.hits = hits
        self.indexing = indexing
    }
}
