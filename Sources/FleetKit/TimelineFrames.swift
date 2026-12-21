import Foundation

/// Where in a transcript a client wants to read from.
///
/// Cursors are **byte offsets into the source file, always at a line boundary**, and they are
/// opaque to the client: it never computes one, only echoes back a `start` or an `end` it was
/// given. That is what keeps the file format out of the protocol.
public enum TimelineAnchor: Equatable, Sendable {
    /// The newest records. What opening a session asks for.
    case latest
    /// The records ending immediately before this offset. What scrolling up asks for.
    case before(Int)
    /// Whatever has been appended since this offset. What a screen already open asks for.
    case after(Int)
    /// The records either side of this offset. What opening a search hit asks for.
    case around(Int)

    /// The wire spelling. A table rather than a derivation, for the same reason
    /// `FleetEventTag` is one: a case rename must not silently become a protocol break.
    var name: String {
        switch self {
        case .latest: return "latest"
        case .before: return "before"
        case .after: return "after"
        case .around: return "around"
        }
    }

    var cursor: Int? {
        switch self {
        case .latest: return nil
        case .before(let cursor), .after(let cursor), .around(let cursor): return cursor
        }
    }

    /// Returns nil for a name this build has never heard of, and for a name that needs a
    /// cursor and was sent without one.
    ///
    /// **This is the one place in the timeline vocabulary that deliberately does NOT take
    /// `TimelineItem.Kind`'s decode-unknown-rather-than-throw route, and the difference is
    /// direction.** `Kind` travels Mac → phone and is *rendered*: an unrecognised kind has a
    /// safe fallback, and throwing would let one new Mac disconnect every phone in the field.
    /// An anchor travels phone → Mac and is *executed*: there is no fallback that is not a
    /// wrong answer. Silently reading `"around"` as `.latest` would serve the opposite end of
    /// the file from the one that was asked for, which is the same class of quiet lie
    /// `TimelinePage.reset` exists to prevent. `FleetCommand` refuses an unknown `op` for the
    /// same reason and in the same direction.
    ///
    /// The cost is real and is named here rather than hidden: `FleetSocket.receive` ends the
    /// connection on a frame it cannot parse, so a future phone that invented an anchor once
    /// lost its whole fleet socket over a history fetch — and, because a reconnect's first
    /// frame resets `FleetConnector`'s backoff and an open screen re-issues the same fetch,
    /// lost it again every second, forever. `FleetSocketServer`'s `onUndecodable` hook pays
    /// that cost instead: a `req` this build cannot parse is refused `err`/`unsupported` on
    /// its own `cid` and the loop reads on. It needs no `FleetRequest` case for "a request I
    /// do not understand", which is the reason this was left open — the refusal is made from
    /// the raw bytes, before there is a `FleetRequest` at all.
    init?(name: String, cursor: Int?) {
        switch (name, cursor) {
        case ("latest", _): self = .latest
        case ("before", let cursor?): self = .before(cursor)
        case ("after", let cursor?): self = .after(cursor)
        case ("around", let cursor?): self = .around(cursor)
        default: return nil
        }
    }
}

/// One page of one session's conversation.
public struct TimelinePage: Codable, Equatable, Sendable {
    /// The tab this is about. Echoed back so a client with two fetches in flight can tell
    /// them apart without holding the request beside the `cid`.
    public var session: UUID
    /// In file order, oldest first, for every anchor — including `.before`, where the client
    /// asked for them backwards. Reversing at the reader means every client renders the same
    /// way and nobody has to remember which anchor produced which order.
    public var items: [TimelineItem]
    /// The offset of the first included record's line. Feed it back as `.before(start)` to
    /// page further up.
    public var start: Int
    /// The offset just past the last included record's line. Feed it back as `.after(end)` to
    /// pick up whatever has been appended since.
    public var end: Int
    /// Whether anything precedes `start`. False means the top of the transcript.
    public var hasMore: Bool
    /// The transcript this cursor came from is gone — it shrank, or was replaced. The client
    /// must **discard what it holds** and re-fetch `.latest`; item ids are byte offsets, so
    /// a replaced file makes every held id name a different record.
    ///
    /// The explicit signal is required, not an optimisation, for the same reason §4's
    /// re-snapshot is: silently serving from wherever the file happens to be now is how a
    /// phone ends up confidently displaying a conversation that no longer exists.
    public var reset: Bool
    /// Which file the cursors index: an opaque token that changes when the transcript at
    /// this session is a different file, even one at least as long as the cursor.
    ///
    /// `reset` only sees a file that SHRANK past the cursor (`TranscriptPager.reset`), so a
    /// replacement as long as the old one read as a continuation. Harmless-ish while a feed
    /// lived for one screen visit; not once the phone keeps a feed on disk across launches
    /// (`TimelineFeedCache`), where "a different conversation is at this tab now" is an
    /// ordinary thing to have happened overnight. A client compares it with the token its
    /// held cursors came with and treats a difference exactly as it treats `reset`.
    ///
    /// `nil` from a Mac built before it. A client must then not trust held cursors across a
    /// launch, which is why the cache refuses to keep a feed with no token.
    public var source: String?

    public init(
        session: UUID, items: [TimelineItem], start: Int, end: Int,
        hasMore: Bool, reset: Bool, source: String? = nil
    ) {
        self.session = session
        self.items = items
        self.start = start
        self.end = end
        self.hasMore = hasMore
        self.reset = reset
        self.source = source
    }

    enum CodingKeys: String, CodingKey { case session, items, start, end, hasMore, reset, source }

    /// Hand-written for the same reason `TimelineItem.Body`'s is: the two flags are false on
    /// the ordinary page and absent costs less than `false` on a cellular link.
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(session, forKey: .session)
        try c.encode(items, forKey: .items)
        try c.encode(start, forKey: .start)
        try c.encode(end, forKey: .end)
        if hasMore { try c.encode(hasMore, forKey: .hasMore) }
        if reset { try c.encode(reset, forKey: .reset) }
        try c.encodeIfPresent(source, forKey: .source)
    }

    /// This one travels Mac → phone, so it is the direction where a peer can send something
    /// this build has never heard of. Two properties keep that survivable and both are
    /// deliberate: a keyed container ignores keys it has no case for, so a field added to a
    /// later page decodes here as though it were absent; and `items` carries its unknown
    /// values inside `TimelineItem.Kind`/`.Status`, which decode to `.unknown` rather than
    /// throwing. A page from a newer Mac therefore renders with the parts this build
    /// understands instead of ending the connection.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        session = try c.decode(UUID.self, forKey: .session)
        items = try c.decode([TimelineItem].self, forKey: .items)
        start = try c.decode(Int.self, forKey: .start)
        end = try c.decode(Int.self, forKey: .end)
        hasMore = try c.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
        reset = try c.decodeIfPresent(Bool.self, forKey: .reset) ?? false
        source = try c.decodeIfPresent(String.self, forKey: .source)
    }
}

/// Something the client asks the Mac to **tell** it.
///
/// Separate from `FleetCommand`, which asks the Mac to **do** something. The distinction is
/// load-bearing rather than tidy: a command's reply is `ack`, and `ack` means *dispatched,
/// not done* (spec §4) because typing into a pty has no delivery confirmation. That is the
/// right contract for `markRead` and a wrong one for a page, whose whole point is the data it
/// carries back. Two verbs, two reply shapes.
public enum FleetRequest: Codable, Equatable, Sendable {
    case peer(WirePeerRequest)
    case canvas(WireCanvasRequest)
    /// `limit` counts source **records**, not items — one record can carry several. Clamped
    /// to `TimelineLimits.maxLimit` by the reader rather than refused here.
    case timeline(session: UUID, anchor: TimelineAnchor, limit: Int, agent: String? = nil)

    /// The rows of project `project`'s New Session menu.
    ///
    /// **A request rather than snapshot state**, for the reason `WireNewSessionOptions`
    /// records: the rows come from preferences, preferences emit no fleet events, and a
    /// snapshot that changes with nothing recorded is what `FleetReplicator`'s drift check
    /// exists to catch. Same shape as `timeline` — ask, get an answer on the `cid`, keep it
    /// out of the log.
    case newSessionOptions(project: UUID)

    /// Every reopenable tab the Mac is holding, across all projects.
    ///
    /// **A request rather than snapshot state**, for the reason `newSessionOptions` records and
    /// a sharper one: the history is not rebuildable from fleet events. `sessionRemoved` carries
    /// an id and nothing else — no project path, no index, no pinned conversation — so a
    /// `FleetReplicator` replay could not reconstruct it and its drift assertion would fail.
    ///
    /// **Global rather than per-project, unlike `newSessionOptions`.** That one is per-project
    /// because each project resolves genuinely different rows out of preferences; here there is
    /// one stack on the Mac and bucketing it by `projectPath` on the phone is a filter, not a
    /// second implementation. It is also one frame per refresh instead of N, which matters
    /// because the phone refreshes this on every fleet event.
    case recentlyClosed

    /// Every address this Mac can currently be reached on, best-first.
    ///
    /// **A request rather than snapshot state**, for the reason `newSessionOptions` records:
    /// addresses come from the network, the network emits no fleet events, and a snapshot
    /// that changes with nothing recorded is what `FleetReplicator`'s drift check exists to
    /// catch. It is also what the pairing code cannot do on its own — a QR is scanned once
    /// and its addresses are true only on the day it was drawn.
    case macEndpoints

    /// The whole catalogue of conversations the Mac's index knows a name for, plus every
    /// live tab's recency. Answered with `WireConversationCatalogue` — see its doc comment
    /// for why recency rides this reply rather than `WireSession`.
    case conversations

    /// Search `query` over transcript content. `limit` is clamped to `SearchLimits.maxHits`
    /// by the reader rather than refused here, the same contract `timeline`'s `limit` keeps.
    case search(query: String, limit: Int)

    /// Resume conversation `conversationID` — from project `projectPath` — into a new tab.
    ///
    /// The project path travels alongside the id rather than being looked up from it: the
    /// conversation may be one the phone learned about from `WireConversationCatalogue` and
    /// the Mac may since have removed that project, and a path handed back is what lets the
    /// Mac decide whether to open it under an existing project or refuse.
    ///
    /// A cloud session's id (`cse_…`) is not a UUID. For one, `projectPath` names the checkout
    /// to teleport into and may be empty, leaving the Mac to find one. `allowPicker` says
    /// whether the Mac may then ask its user to choose a folder (`needs_mac`) rather than
    /// refusing (`needs_checkout`): true for the phone, false for the CLI, which cannot see the
    /// Mac's screen. Absent on the wire means true and only false is encoded, so a frame from
    /// an older phone, or to an older Mac, is the one it has always been.
    case openConversation(conversationID: String, projectPath: String, allowPicker: Bool = true)
    /// An intake's screen content (spec §6.2). `ifNot`: the etag the phone holds — the Mac
    /// answers `nil` when it still matches, so an idle poll costs a few dozen bytes.
    case intakeDetail(id: UUID, ifNot: String?)
    /// A checkpoint's plan (nil: the head), with a block diff against its parent when `changes`.
    case intakePlan(id: UUID, checkpoint: Int?, changes: Bool)
    /// One ask thread's conversation (`intake.thread.get`): its turns after seq `since` (all of
    /// them when nil), answered with `WireThreadPage`. A request, not a `FleetCommand`, because
    /// it answers with data on its `cid` and writes nothing — `intakePlan`'s shape. Sent only
    /// when the detail has `threads == true`.
    case intakeThreadGet(id: UUID, threadID: UUID, since: Int?)
    /// An intake's Review and Release content (`intake.review`), answered with `WireReleaseReview`:
    /// the tasks under review, the gate and its reason, and the confirmation sentence, all worked
    /// out on the Mac. A request, not a `FleetCommand`, because it answers with data on its `cid`
    /// and writes nothing — `intakePlan`'s shape. Sent only when the detail has `review == true`.
    case intakeReview(id: UUID)
    /// An intake's full task view (`intake.tasks`), answered with `WireIntakeTasks`: what the Mac's
    /// Tasks view shows once the plan is in review or released, plus the estimate history. `fresh`
    /// asks for current live status: the Mac starts reading the graph if nothing is and answers
    /// after that first read, within a bound. Absent on the wire unless true. A request, not a
    /// `FleetCommand`: it writes nothing. The phone never sends it.
    case intakeTasks(id: UUID, fresh: Bool = false)
    /// The project's archived intakes (`intake.archived`), answered with `[WireArchivedIntake]`:
    /// what `intake.unarchive` needs ids for, since the snapshot lists only active ones. A
    /// request, not a `FleetCommand`: it answers with data on its `cid` and writes nothing.
    /// The phone does not send it.
    case intakeArchived(project: UUID)
    /// A byte range of one visual revision's snapshot or listed file (`intake.visual.fetch`), answered
    /// with `WireFileChunk` as `fileRead` is. A request, not a `FleetCommand`: it answers with
    /// bytes on its `cid` and writes nothing. Not a `fileRead` either, which is scoped to a tab
    /// session and a path; this is scoped to an intake and a visual. `part` is a
    /// `WireVisualPart` (`snapshot…` or `file:<path>`). Sent only when the detail has `visuals == true`.
    case intakeVisualFetch(id: UUID, visualID: String, revision: Int, part: String, offset: Int64, limit: Int)
    /// Every paired host and its link state — `flightdeck host ls`. Answered from the Mac's
    /// own registry, so it costs no round trip to any host and works with all of them offline.
    case hostList
    /// One host's toolchain (`flightdeck host info <name>`), fetched live over its link.
    /// `name` is matched exactly and case-insensitively, never as a prefix: a CLI that picked
    /// "mini-2" for "mini" would run work on the wrong machine.
    case hostInfo(name: String)
    /// A delegated-execution subcommand (`flightdeck run`, `ps`, `recipe ls`, …). One case
    /// forwarding to `DelegateRequest` rather than fifteen here: its ops encode flat beside
    /// `op` exactly as these do, so the wire is the same, and every switch over requests
    /// gains one arm instead of fifteen.
    case delegate(DelegateRequest)
    /// A cloud-infra subcommand (`flightdeck infra up`, `ls`, …), forwarding to `InfraRequest`
    /// for `delegate`'s reason. Its ops all begin `infra.`, which is how the decoder below
    /// tells the two apart.
    case infra(InfraRequest)
    /// The accounts tab `session`'s agent could move to (`flightdeck account list`,
    /// `/switch-account`). Answered with `WireAccountChoices`; reads only.
    case accountList(session: UUID)
    /// Moves tab `session`'s conversation to `target` — an account's email or name, or a pool's
    /// label or id (`flightdeck account switch`). Answered with `WireAccountSwitchResult`
    /// BEFORE the move starts: the agent that asked is the one the move retires.
    case accountSwitch(session: UUID, target: String)
    /// Asks the app to show its account picker over tab `session` (`flightdeck account pick`,
    /// the codex and grok prompt hooks, which cannot draw a pane of their own). Answered at once
    /// with the same `WireAccountSwitchResult` as `accountSwitch`: `ok` means the picker is up,
    /// and the move, if the user chooses one, is a later `requestAccountSwitch` in the app.
    case accountPick(session: UUID)
    /// Moves tab `session`'s conversation into the project at `projectPath`, an absolute path
    /// that need not be open yet (`flightdeck move`): its transcript, the agent's working
    /// directory, and the tab's place in the sidebar. Answered with `WireProjectMoveResult`
    /// BEFORE the move starts, for `accountSwitch`'s reason.
    case sessionMove(session: UUID, projectPath: String)
    /// Up to `limit` bytes of a file a link in tab `session`'s transcript names, from
    /// `offset`. `path` is the link as written — absolute, `~/`, or relative, which the Mac
    /// resolves against the tab's working directory, because that is what the agent that
    /// wrote the link meant by it. `maxPixel`: the file is an image, and one larger than this
    /// on its long side comes back re-encoded to fit (`WireFileChunk.downsampled`).
    case fileRead(session: UUID, path: String, offset: Int64, limit: Int, maxPixel: Int? = nil)
    /// `fileRead` for a bookmark: `path` nil is the document itself, read from wherever it is now
    /// (the original, the main checkout, or the copy the Mac kept); otherwise a file it links.
    /// Its own request because a bookmark outlives its tab, and `fileRead` needs a live one.
    case bookmarkRead(id: UUID, path: String?, offset: Int64, limit: Int, maxPixel: Int? = nil)
    /// Puts a file on the bookmarks list (`flightdeck bookmark add`), answered `ServerFrame.bookmarked`.
    /// Only the local CLI asks, and the Mac answers a phone `out_of_scope`.
    case bookmarkAdd(WireBookmarkRequest)
    /// What the launch sheet offers for project `project` (`flightdeck swarm options`): the
    /// caps it opens with and their range, the agents, models and pools it offers, and the
    /// tasks it would show — an intake's when `intake` is set, every ready task otherwise.
    /// Answered with `WireSwarmOptions`; reads only. **A request rather than snapshot state**, for
    /// the reason `newSessionOptions` records. Only the local CLI asks.
    case swarmOptions(project: UUID, intake: UUID?)
    /// Why task `task` of project `project` is or is not being worked on (`flightdeck swarm why`):
    /// the Flight Control reconciler's line from its last pass, answered with `WireSwarmWhy`.
    /// Reads only. Only the local CLI asks; a Mac from before it answers `unsupported`.
    case swarmWhy(project: UUID, task: String)
    /// A file-lock question or change (`flightdeck lock …`, the agents' edit and commit hooks),
    /// answered with `ServerFrame.lock`. Only the local CLI asks, and the Mac answers a phone
    /// `out_of_scope`; a Mac from before it answers `unsupported`.
    case lock(WireLockRequest)
    /// A question or an answer about a branch on its way to main (`flightdeck landing …`), answered
    /// with `ServerFrame.landing`. Only the local CLI asks, and the Mac answers a phone
    /// `out_of_scope`; a Mac from before it answers `unsupported`.
    case landing(WireLandingRequest)
    /// Opens a bug report's DRAFT in the app (`flightdeck bug-report open`), answered at once with
    /// `ServerFrame.bugReport`. Nothing is sent: a person does that in the app's sheet. Only the
    /// local CLI asks, and the Mac answers a phone `out_of_scope`.
    case bugReportOpen(WireBugReportDraft)
    /// Where the report `id` stands (`flightdeck bug-report status`). Reads only; local like the above.
    case bugReportStatus(id: UUID)
    /// The slash commands tab `session`'s agent takes, for the phone composer's completion
    /// list: the agent's built-ins plus, for claude, the skills its transcript last listed.
    /// Answered with `ServerFrame.slashCommands`; reads only. A request rather than snapshot
    /// state for `newSessionOptions`'s reason: the list comes from a file, not fleet events.
    case slashCommands(session: UUID)
    /// An image the phone's composer pasted or picked, for tab `session`: the Mac writes it
    /// where the tab's agent can read it and answers `ServerFrame.imageSaved` with the path,
    /// which the phone then puts in the message text. A write into the tab's own directory,
    /// scoped like `prompt`. `data` is already encoded and bounded by the phone
    /// (`PromptImages.encode`); the Mac refuses anything that is not an image or is larger
    /// than `PromptImageLimits.maxBytes`. `format` is the extension the phone encoded as
    /// (`png`, `jpeg`), a hint only: the Mac names the file from the bytes it was sent.
    case imageUpload(session: UUID, data: Data, format: String)
    /// Puts the direction brief of the guided project at `project`, an absolute path, in front of
    /// the Mac's user to confirm (`flightdeck guide confirm-brief`). With `wait` it is answered
    /// `briefWaiting` and then `briefConfirmed` once they have; without, `ack` at once. The card stays
    /// up if the caller goes first, and asking again joins it. A request, not a `FleetCommand`, because the answer is what the caller came for and a
    /// command's `ack` cannot carry it. Only the local CLI asks; a Mac from before it answers
    /// `unsupported`.
    case guideConfirmBrief(project: String, wait: Bool)
    /// Changes the stage beside the calling tab's terminal (`fd-guide keys|show|building`). `change` is
    /// GuideKit's `StageChange` as `StageRules.text` writes it, and is text here because this module is
    /// compiled for the phone and GuideKit is not. It names no tab: the app takes the caller's own, so
    /// no tab can put words on another's keys. Local only. Answered with `.ack`, or with
    /// `stage_refused` and a sentence, or `no_stage`.
    case guideStage(change: String)
    /// One spoken (or typed) request to the control tower (`flightdeck tower`, and the phone's
    /// voice bar to come), answered with `ServerFrame.towerReply`. A request, not a
    /// `FleetCommand`, because the reply is what the caller came for: the line to speak, what
    /// was done and what waits for a yes. It can act on any session, so a tab's agent reaches it
    /// only at full scope (`ControlScope`). A Mac from before it answers `unsupported`.
    case tower(TowerRequest)

    enum CodingKeys: String, CodingKey {
        case op, session, anchor, cursor, limit, project, peer, canvas
        case query, conversationID, projectPath, allowPicker
        case intake, ifNot, checkpoint, changes, name, agent, target
        case path, offset, maxPixel
        case threadID, since, fresh
        case visualID, revision, part
        case data, format
        case task, lock, landing, wait, change
        case id, report
        case bookmark, bookmarkRequest
        case tower
    }

    /// Every `op` this type's frames carry, for `flightdeck raw --help`.
    public static var opNames: [String] { Op.allCases.map(\.rawValue) }

    private enum Op: String, Codable, CaseIterable {
        case peer = "peer.request"
        case canvas = "canvas.request"
        case timeline = "timeline.page"
        case newSessionOptions = "session.newOptions"
        case recentlyClosed = "session.recentlyClosed"
        case macEndpoints = "mac.endpoints"
        case conversations = "search.conversations"
        case search = "search.query"
        case openConversation = "search.open"
        case intakeDetail = "intake.detail"
        case intakePlan = "intake.plan"
        case intakeThreadGet = "intake.thread.get"
        case intakeReview = "intake.review"
        case intakeTasks = "intake.tasks"
        case intakeArchived = "intake.archived"
        case intakeVisualFetch = "intake.visual.fetch"
        case hostList = "host.list"
        case hostInfo = "host.info"
        case accountList = "account.list"
        case accountSwitch = "account.switch"
        case accountPick = "account.pick"
        case sessionMove = "session.move"
        case fileRead = "file.read"
        case bookmarkRead = "bookmark.read"
        case bookmarkAdd = "bookmark.add"
        case swarmOptions = "swarm.options"
        case swarmWhy = "swarm.why"
        case lock = "lock.request"
        case landing = "landing.request"
        case bugReportOpen = "bugReport.open"
        case bugReportStatus = "bugReport.status"
        case slashCommands = "session.commands"
        case imageUpload = "session.image"
        case guideConfirmBrief = "guide.confirmBrief"
        case guideStage = "guide.stage"
        case tower = "tower.request"
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .canvas(let request):
            try c.encode(Op.canvas, forKey: .op)
            try c.encode(request, forKey: .canvas)
        case .peer(let request):
            try c.encode(Op.peer, forKey: .op)
            try c.encode(request, forKey: .peer)
        case .timeline(let session, let anchor, let limit, let agent):
            try c.encode(Op.timeline, forKey: .op)
            try c.encode(session, forKey: .session)
            try c.encode(anchor.name, forKey: .anchor)
            // `encodeIfPresent`: `.latest` genuinely has no cursor, and an explicit null
            // would invite a reader to treat it as offset 0 — the opposite end of the file.
            try c.encodeIfPresent(anchor.cursor, forKey: .cursor)
            try c.encode(limit, forKey: .limit)
            // Absent for the conversation's own feed, so an older Mac sees the request it
            // has always seen; present only to ask for one subagent's file instead.
            try c.encodeIfPresent(agent, forKey: .agent)
        case .newSessionOptions(let project):
            try c.encode(Op.newSessionOptions, forKey: .op)
            try c.encode(project, forKey: .project)
        case .recentlyClosed:
            try c.encode(Op.recentlyClosed, forKey: .op)
        case .macEndpoints:
            try c.encode(Op.macEndpoints, forKey: .op)
        case .conversations:
            try c.encode(Op.conversations, forKey: .op)
        case .search(let query, let limit):
            try c.encode(Op.search, forKey: .op)
            try c.encode(query, forKey: .query)
            try c.encode(limit, forKey: .limit)
        case .openConversation(let conversationID, let projectPath, let allowPicker):
            try c.encode(Op.openConversation, forKey: .op)
            try c.encode(conversationID, forKey: .conversationID)
            try c.encode(projectPath, forKey: .projectPath)
            if !allowPicker { try c.encode(false, forKey: .allowPicker) }
        case .intakeDetail(let id, let ifNot):
            try c.encode(Op.intakeDetail, forKey: .op)
            try c.encode(id, forKey: .intake)
            try c.encodeIfPresent(ifNot, forKey: .ifNot)
        case .intakePlan(let id, let checkpoint, let changes):
            try c.encode(Op.intakePlan, forKey: .op)
            try c.encode(id, forKey: .intake)
            try c.encodeIfPresent(checkpoint, forKey: .checkpoint)
            try c.encode(changes, forKey: .changes)
        case .intakeThreadGet(let id, let threadID, let since):
            try c.encode(Op.intakeThreadGet, forKey: .op)
            try c.encode(id, forKey: .intake)
            try c.encode(threadID, forKey: .threadID)
            try c.encodeIfPresent(since, forKey: .since)
        case .intakeReview(let id):
            try c.encode(Op.intakeReview, forKey: .op)
            try c.encode(id, forKey: .intake)
        case .intakeTasks(let id, let fresh):
            try c.encode(Op.intakeTasks, forKey: .op)
            try c.encode(id, forKey: .intake)
            if fresh { try c.encode(true, forKey: .fresh) }
        case .intakeArchived(let project):
            try c.encode(Op.intakeArchived, forKey: .op)
            try c.encode(project, forKey: .project)
        case .intakeVisualFetch(let id, let visualID, let revision, let part, let offset, let limit):
            try c.encode(Op.intakeVisualFetch, forKey: .op)
            try c.encode(id, forKey: .intake)
            try c.encode(visualID, forKey: .visualID)
            try c.encode(revision, forKey: .revision)
            try c.encode(part, forKey: .part)
            try c.encode(offset, forKey: .offset)
            try c.encode(limit, forKey: .limit)
        case .hostList:
            try c.encode(Op.hostList, forKey: .op)
        case .hostInfo(let name):
            try c.encode(Op.hostInfo, forKey: .op)
            try c.encode(name, forKey: .name)
        case .accountList(let session):
            try c.encode(Op.accountList, forKey: .op)
            try c.encode(session, forKey: .session)
        case .accountSwitch(let session, let target):
            try c.encode(Op.accountSwitch, forKey: .op)
            try c.encode(session, forKey: .session)
            try c.encode(target, forKey: .target)
        case .accountPick(let session):
            try c.encode(Op.accountPick, forKey: .op)
            try c.encode(session, forKey: .session)
        case .sessionMove(let session, let projectPath):
            try c.encode(Op.sessionMove, forKey: .op)
            try c.encode(session, forKey: .session)
            try c.encode(projectPath, forKey: .projectPath)
        case .fileRead(let session, let path, let offset, let limit, let maxPixel):
            try c.encode(Op.fileRead, forKey: .op)
            try c.encode(session, forKey: .session)
            try c.encode(path, forKey: .path)
            try c.encode(offset, forKey: .offset)
            try c.encode(limit, forKey: .limit)
            try c.encodeIfPresent(maxPixel, forKey: .maxPixel)
        case .bookmarkRead(let id, let path, let offset, let limit, let maxPixel):
            try c.encode(Op.bookmarkRead, forKey: .op)
            try c.encode(id, forKey: .bookmark)
            try c.encodeIfPresent(path, forKey: .path)
            try c.encode(offset, forKey: .offset)
            try c.encode(limit, forKey: .limit)
            try c.encodeIfPresent(maxPixel, forKey: .maxPixel)
        case .bookmarkAdd(let request):
            try c.encode(Op.bookmarkAdd, forKey: .op)
            try c.encode(request, forKey: .bookmarkRequest)
        case .swarmOptions(let project, let intake):
            try c.encode(Op.swarmOptions, forKey: .op)
            try c.encode(project, forKey: .project)
            try c.encodeIfPresent(intake, forKey: .intake)
        case .swarmWhy(let project, let task):
            try c.encode(Op.swarmWhy, forKey: .op)
            try c.encode(project, forKey: .project)
            try c.encode(task, forKey: .task)
        case .lock(let request):
            try c.encode(Op.lock, forKey: .op)
            try c.encode(request, forKey: .lock)
        case .landing(let request):
            try c.encode(Op.landing, forKey: .op)
            try c.encode(request, forKey: .landing)
        case .bugReportOpen(let report):
            try c.encode(Op.bugReportOpen, forKey: .op)
            try c.encode(report, forKey: .report)
        case .bugReportStatus(let id):
            try c.encode(Op.bugReportStatus, forKey: .op)
            try c.encode(id, forKey: .id)
        case .slashCommands(let session):
            try c.encode(Op.slashCommands, forKey: .op)
            try c.encode(session, forKey: .session)
        case .imageUpload(let session, let data, let format):
            try c.encode(Op.imageUpload, forKey: .op)
            try c.encode(session, forKey: .session)
            try c.encode(data, forKey: .data)
            try c.encode(format, forKey: .format)
        case .guideConfirmBrief(let project, let wait):
            try c.encode(Op.guideConfirmBrief, forKey: .op)
            try c.encode(project, forKey: .project)
            try c.encode(wait, forKey: .wait)
        case .guideStage(let change):
            try c.encode(Op.guideStage, forKey: .op)
            try c.encode(change, forKey: .change)
        case .tower(let request):
            try c.encode(Op.tower, forKey: .op)
            try c.encode(request, forKey: .tower)
        case .delegate(let request):
            try request.encode(to: encoder)
        case .infra(let request):
            try request.encode(to: encoder)
        }
    }

    /// An unrecognised `op` throws, like `FleetCommand`'s and unlike `TimelineItem.Kind`'s.
    /// See `TimelineAnchor.init(name:cursor:)` for the direction argument: a request that
    /// cannot be understood cannot be answered, and guessing at it answers the wrong question.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let op = try c.decode(String.self, forKey: .op)
        guard let known = Op(rawValue: op) else {
            // Not one of ours: an infra or delegation op, or one nobody knows, which still
            // throws (`InfraRequest`'s or `DelegateRequest`'s own `Op` fails to decode it).
            if op.hasPrefix("infra.") {
                self = .infra(try InfraRequest(from: decoder))
            } else {
                self = .delegate(try DelegateRequest(from: decoder))
            }
            return
        }
        switch known {
        case .canvas:
            self = .canvas(try c.decode(WireCanvasRequest.self, forKey: .canvas))
        case .peer:
            self = .peer(try c.decode(WirePeerRequest.self, forKey: .peer))
        case .timeline:
            let name = try c.decode(String.self, forKey: .anchor)
            let cursor = try c.decodeIfPresent(Int.self, forKey: .cursor)
            guard let anchor = TimelineAnchor(name: name, cursor: cursor) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .anchor, in: c,
                    debugDescription: "unknown anchor \"\(name)\""
                        + (cursor == nil ? " (or a cursor was required and absent)" : "")
                )
            }
            self = .timeline(
                session: try c.decode(UUID.self, forKey: .session),
                anchor: anchor,
                limit: try c.decode(Int.self, forKey: .limit),
                agent: try c.decodeIfPresent(String.self, forKey: .agent)
            )
        case .newSessionOptions:
            self = .newSessionOptions(project: try c.decode(UUID.self, forKey: .project))
        case .recentlyClosed:
            self = .recentlyClosed
        case .macEndpoints:
            self = .macEndpoints
        case .conversations:
            self = .conversations
        case .search:
            self = .search(
                query: try c.decode(String.self, forKey: .query),
                limit: try c.decode(Int.self, forKey: .limit)
            )
        case .openConversation:
            self = .openConversation(
                conversationID: try c.decode(String.self, forKey: .conversationID),
                projectPath: try c.decode(String.self, forKey: .projectPath),
                allowPicker: try c.decodeIfPresent(Bool.self, forKey: .allowPicker) ?? true
            )
        case .intakeDetail:
            self = .intakeDetail(id: try c.decode(UUID.self, forKey: .intake),
                                 ifNot: try c.decodeIfPresent(String.self, forKey: .ifNot))
        case .intakePlan:
            self = .intakePlan(id: try c.decode(UUID.self, forKey: .intake),
                               checkpoint: try c.decodeIfPresent(Int.self, forKey: .checkpoint),
                               changes: try c.decodeIfPresent(Bool.self, forKey: .changes) ?? false)
        case .intakeThreadGet:
            self = .intakeThreadGet(id: try c.decode(UUID.self, forKey: .intake),
                                    threadID: try c.decode(UUID.self, forKey: .threadID),
                                    since: try c.decodeIfPresent(Int.self, forKey: .since))
        case .intakeReview:
            self = .intakeReview(id: try c.decode(UUID.self, forKey: .intake))
        case .intakeTasks:
            self = .intakeTasks(id: try c.decode(UUID.self, forKey: .intake),
                                fresh: try c.decodeIfPresent(Bool.self, forKey: .fresh) ?? false)
        case .intakeArchived:
            self = .intakeArchived(project: try c.decode(UUID.self, forKey: .project))
        case .intakeVisualFetch:
            self = .intakeVisualFetch(id: try c.decode(UUID.self, forKey: .intake),
                                      visualID: try c.decode(String.self, forKey: .visualID),
                                      revision: try c.decode(Int.self, forKey: .revision),
                                      part: try c.decode(String.self, forKey: .part),
                                      offset: try c.decodeIfPresent(Int64.self, forKey: .offset) ?? 0,
                                      limit: try c.decode(Int.self, forKey: .limit))
        case .hostList:
            self = .hostList
        case .hostInfo:
            self = .hostInfo(name: try c.decode(String.self, forKey: .name))
        case .accountList:
            self = .accountList(session: try c.decode(UUID.self, forKey: .session))
        case .accountSwitch:
            self = .accountSwitch(session: try c.decode(UUID.self, forKey: .session),
                                  target: try c.decode(String.self, forKey: .target))
        case .accountPick:
            self = .accountPick(session: try c.decode(UUID.self, forKey: .session))
        case .sessionMove:
            self = .sessionMove(session: try c.decode(UUID.self, forKey: .session),
                                projectPath: try c.decode(String.self, forKey: .projectPath))
        case .fileRead:
            self = .fileRead(session: try c.decode(UUID.self, forKey: .session),
                             path: try c.decode(String.self, forKey: .path),
                             offset: try c.decodeIfPresent(Int64.self, forKey: .offset) ?? 0,
                             limit: try c.decode(Int.self, forKey: .limit),
                             maxPixel: try c.decodeIfPresent(Int.self, forKey: .maxPixel))
        case .bookmarkRead:
            self = .bookmarkRead(id: try c.decode(UUID.self, forKey: .bookmark),
                                 path: try c.decodeIfPresent(String.self, forKey: .path),
                                 offset: try c.decodeIfPresent(Int64.self, forKey: .offset) ?? 0,
                                 limit: try c.decode(Int.self, forKey: .limit),
                                 maxPixel: try c.decodeIfPresent(Int.self, forKey: .maxPixel))
        case .bookmarkAdd:
            self = .bookmarkAdd(try c.decode(WireBookmarkRequest.self, forKey: .bookmarkRequest))
        case .swarmOptions:
            self = .swarmOptions(project: try c.decode(UUID.self, forKey: .project),
                                 intake: try c.decodeIfPresent(UUID.self, forKey: .intake))
        case .swarmWhy:
            self = .swarmWhy(project: try c.decode(UUID.self, forKey: .project),
                             task: try c.decode(String.self, forKey: .task))
        case .lock:
            self = .lock(try c.decode(WireLockRequest.self, forKey: .lock))
        case .landing:
            self = .landing(try c.decode(WireLandingRequest.self, forKey: .landing))
        case .bugReportOpen:
            self = .bugReportOpen(try c.decode(WireBugReportDraft.self, forKey: .report))
        case .bugReportStatus:
            self = .bugReportStatus(id: try c.decode(UUID.self, forKey: .id))
        case .slashCommands:
            self = .slashCommands(session: try c.decode(UUID.self, forKey: .session))
        case .imageUpload:
            self = .imageUpload(session: try c.decode(UUID.self, forKey: .session),
                                data: try c.decode(Data.self, forKey: .data),
                                format: try c.decodeIfPresent(String.self, forKey: .format) ?? "")
        case .guideConfirmBrief:
            self = .guideConfirmBrief(project: try c.decode(String.self, forKey: .project),
                                      wait: try c.decodeIfPresent(Bool.self, forKey: .wait) ?? false)
        case .guideStage:
            self = .guideStage(change: try c.decode(String.self, forKey: .change))
        case .tower:
            self = .tower(try c.decode(TowerRequest.self, forKey: .tower))
        }
    }
}

/// Why a request did not produce a page.
public enum FleetRequestError: Error, Equatable, Sendable {
    /// The socket went away before the reply arrived. A client that does not surface this
    /// spins forever on a fetch that will never land.
    case disconnected
    /// The Mac answered `err`. Codes this plan produces: `unknown_session` (no such tab),
    /// `no_transcript` (the tab's agent reports no transcript file — a codex thread whose
    /// `thread/start` never returned a path), `unreadable`, `stopped` (the service is gone).
    /// Two more come from the socket rather than the reader and are not this plan's to
    /// produce: `unhandled`, from a Mac whose `onRequest` is not wired at all, and
    /// `unsupported`, from one that could not parse the request. A client must treat any
    /// unrecognised code as "no page".
    ///
    /// **`unreadable` is showable and retryable, and it covers two states on purpose**: a path
    /// that is not there yet — the ordinary state of a claude tab before its first turn — and
    /// a transcript that exists and holds no line boundary to page from, which is what a file
    /// mid-first-record looks like. Render it as "no history yet" and let the next fetch try
    /// again. It deliberately is NOT an empty page: that answer is indistinguishable from a
    /// genuinely empty conversation, so it would have a phone state permanently and falsely
    /// that a conversation with history in it is empty. See `TimelineReadFailure` on the Mac.
    ///
    /// A `String` rather than an enum, and that is the decode-unknown rule in this direction:
    /// `err` travels Mac → phone, so a newer Mac inventing a code must leave an older phone
    /// showing "the Mac said no" rather than failing to parse the frame at all. Same reason
    /// `WireSession.agent` is a `String`.
    ///
    /// The answer channel adds four, all refusals a person can act on: `prompt_changed` (your
    /// Mac has moved on — what is up now is not what you tapped), `not_waiting` (nothing is
    /// blocked on this tab), `unreadable_screen` (the terminal could not be read, or another
    /// injection is resolving — try again in a moment), and `unanswerable` (a shape this Mac
    /// will not drive; see `PromptQuestion.unanswerable`). `unsupported_agent` and
    /// `unknown_session` keep the meanings `FleetCommand.prompt` gave them.
    ///
    /// Phone search adds `unknown_conversation` (no such id, from `.openConversation`) and
    /// `launch_failed`: the conversation is real, but `SessionStore.openConversation`'s own
    /// launch refused it — a dangling or relocated account, the same two states
    /// `launchAccount`'s doc comment documents. Kept distinct from `unknown_conversation` on
    /// purpose, so a phone can tell "no such conversation" from "found it, could not open it"
    /// rather than folding both into one dead end.
    ///
    /// Opening a cloud session adds four: `needs_mac` (no checkout of its repository was
    /// found, and the Mac is now asking its user to choose a folder), `needs_checkout` (the
    /// same, from a request that said `allowPicker: false` — pass a `projectPath`),
    /// `no_repository` (the session has no repository to teleport into) and
    /// `account_unavailable` (the account that owns it is not signed in on the Mac).
    ///
    /// Also `index_unavailable`, from `.search` and `.conversations`: `store.searchIndex` was
    /// nil — `AppDelegate`'s `try? SQLiteSearchIndex(at:)` can leave it that way for the life
    /// of the process — or the read itself threw. Refused rather than answered with an empty
    /// hit list or catalogue, which would tell a phone "No Results" or "no history", a claim
    /// about the corpus §9 of the spec forbids making from a position of not knowing.
    case server(code: String)
}
