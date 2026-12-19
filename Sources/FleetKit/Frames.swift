import Foundation

/// Why a snapshot arrived. A client that asked to resume and got a snapshot instead needs
/// to know it lost history, because that is the moment any local "since you were away"
/// affordance becomes a lie.
public enum SnapshotReason: String, Codable, Equatable, Sendable {
    /// The client asked for everything (`lastSeq == 0`).
    case initial
    /// The client asked to resume from before the ring's floor.
    case seqTooOld
}

/// What a client chose, in the one dialog a session is blocked on.
///
/// **This is the only thing this feature puts on the wire.** There is no request for the
/// question and no frame that carries it: which dialog is open, and what it says, are
/// *derived* on both ends by `OpenPrompt.find` over a transcript the phone already fetched
/// and the Mac already owns. Only the answer travels. Nothing was left out here.
///
/// **Three cases, and the absence of a fourth is a security property rather than an
/// omission.** Where claude's permission dialog offers a *"Yes, and don't ask again for Bash
/// commands in /Users/me"* row, that row is a **durable grant** — one that outlives the tap,
/// made from a phone, from a label a fixed-width terminal wrapped. No case here names it, so
/// there is no index a client can send and no button a card can draw; and
/// `SessionStore.answerPrompt`'s `.allow` arm targets the dialog's FIRST row and nothing else.
/// A phone cannot widen its own future authority. (Captured dialogs from claude 2.1.241 show a
/// Bash permission offering only two rows, with no such option present — the property is what
/// holds when a build does offer one.) Do not add a case for it.
///
/// **`deny` is Escape, and that is the point.** The refusal path — the one a worried person
/// reaches for from a pocket, having read four words of a command — sends one key event and
/// reads nothing off the screen; the session's transcript then closes the call
/// `is_error=True "The user doesn't want to proceed with this tool use. The tool use was
/// rejected"`, which is a real denial and not a dismissal. It carries no index and no label
/// because it needs none: it cannot be wrong about which row it is on, because it is not on a
/// row. Every parsing risk in this feature therefore lives on the approval side, which is
/// where it belongs.
///
/// `option` is for `AskUserQuestion` only, where the Mac has the real labels from its own
/// transcript. `label` is a **cross-check**, never an instruction: the Mac matches its own copy
/// on screen and refuses when the client's disagrees. Nothing a client sends becomes a keystroke.
/// One chosen option, named twice.
///
/// The label travels beside the index for the reason `PromptAnswer.option` carries one: the
/// Mac checks the label against its own copy of the transcript before it counts a single
/// arrow, so a phone naming words this transcript never held is refused rather than trusted.
///
/// **Or the reader's own words.** `text` non-nil is the dialog's "Type something" row, which
/// claude draws under every question's options and writes into no transcript — so there is no
/// label to cross-check, and `index` is pinned to the row's position (the question's option
/// count) and `label` left empty. Use `typed(_:optionCount:)` rather than spelling that out.
///
/// **An older Mac refuses it without a keystroke.** Its synthesized decoder ignores `text`, and
/// an index one past the options fails the label check in `SessionStore.answerPrompt` before a
/// key moves — so the phone gating on `WireSession.acceptsTypedAnswers` is a courtesy, not the
/// safety property.
public struct AnswerSelection: Codable, Equatable, Sendable {
    public let index: Int
    public let label: String
    /// What the reader typed, or `nil` for one of the question's own options.
    public let text: String?

    public init(index: Int, label: String, text: String? = nil) {
        self.index = index
        self.label = label
        self.text = text
    }

    /// The "Type something" row, answered with `text`.
    public static func typed(_ text: String, optionCount: Int) -> AnswerSelection {
        AnswerSelection(index: optionCount, label: "", text: text)
    }
}

public enum PromptAnswer: Codable, Equatable, Sendable {
    case option(index: Int, label: String)
    /// Every answer to a set of questions, at once: one array per question, in the order the
    /// questions are asked, each entry naming an option by index AND by label.
    ///
    /// **One command, not one per question.** A set is answered as a unit — the Mac walks the
    /// whole dialog and commits at the end — so a half-collected set can never be started, and
    /// one token still means one answer for the duplicate guard.
    case answers([[AnswerSelection]])
    /// A permission dialog's first row.
    case allow
    /// Escape.
    case deny

    enum CodingKeys: String, CodingKey { case answer, index, label, answers }

    /// Internal and `CaseIterable` where `FleetCommand.Op` is `private`, because this is the
    /// wire vocabulary the security property is stated in: `AnswerFrameCodingTests` counts
    /// these cases, and that assertion is the only thing that fails when a fourth is added.
    enum Tag: String, Codable, CaseIterable { case option, allow, deny, answers }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .option(let index, let label):
            try c.encode(Tag.option, forKey: .answer)
            try c.encode(index, forKey: .index)
            try c.encode(label, forKey: .label)
        case .allow:
            try c.encode(Tag.allow, forKey: .answer)
        case .deny:
            try c.encode(Tag.deny, forKey: .answer)
        case .answers(let selections):
            try c.encode(Tag.answers, forKey: .answer)
            try c.encode(selections, forKey: .answers)
        }
    }

    /// An unrecognised value throws, like `FleetCommand`'s `op` and unlike
    /// `TimelineItem.Kind`'s. Direction decides: this travels phone → Mac and is *executed*,
    /// and there is no default that is not a wrong answer — here, a keystroke in a live
    /// terminal. `TimelineAnchor.init(name:cursor:)` makes the same argument at length.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Tag.self, forKey: .answer) {
        case .option:
            self = .option(
                index: try c.decode(Int.self, forKey: .index),
                label: try c.decode(String.self, forKey: .label)
            )
        case .allow: self = .allow
        case .deny: self = .deny
        case .answers:
            self = .answers(try c.decode([[AnswerSelection]].self, forKey: .answers))
        }
    }
}

/// Something the client asks the Mac to do.
///
/// `ack` means *dispatched*, not done — see §4. Typing into a pty has no delivery
/// confirmation, so the observable effect always arrives separately as a northbound event.
/// One rule for both agents beats commands whose meaning depends on which agent is behind
/// them.
public enum FleetCommand: Codable, Equatable, Sendable {
    case markRead(id: UUID)
    case markUnread(id: UUID)

    /// Close tab `id`, exactly as closing it on the Mac would.
    ///
    /// Destructive and deliberately not softened: there is no "closed" state to return from,
    /// which is why the phone puts this behind a full-swipe confirmation rather than a tap.
    /// The Mac records history the same way it does for a local close, so the recovery story
    /// is the one that already exists rather than a second one invented for the phone.
    case closeSession(id: UUID)

    /// Reopen the closed tab `session`, exactly as ⌘⇧T aimed at that entry would.
    ///
    /// **Unreachable until `FleetRequest.recentlyClosed` has been answered, and that ordering
    /// is load-bearing.** `FleetCommand` throws on an unknown op and a `cmd` is NOT salvaged by
    /// `FleetSocketServer`'s `onUndecodable` — only a `req` is — so sending this to a Mac built
    /// before the feature would drop the connection. It is safe because an old Mac refuses the
    /// request, which leaves the phone with no section and no row to tap, and because
    /// `FleetModel.refreshRecentlyClosed` clears its cached list on that refusal rather than
    /// leaving the last answer standing — so a Mac downgraded under a live phone loses the
    /// section on its next refresh instead of leaving a cached row from before it that is now
    /// tappable into an undecodable command.
    ///
    /// A no-op on the Mac when the entry has gone: ⌘⇧T consumed it, or it aged past
    /// `ClosedSessionHistory.depth`. Answered with `ack` either way — the tab is in the fleet
    /// list in both outcomes, so there is nothing a refusal would tell the phone.
    case reopenClosed(session: UUID)

    /// Which session this client is looking at, or `nil` when it has left one.
    ///
    /// Presence, not state: the Mac shows it beside the tab so somebody at the desk can see
    /// their phone is on that conversation. Deliberately NOT part of the fleet snapshot —
    /// it is a property of a live connection, dies with it, and putting it in replicated
    /// state would mean an event for something that cannot be replayed meaningfully.
    case viewing(session: UUID?)

    /// Rename tab `id`.
    ///
    /// The title is sanitised on the Mac, per agent, and the two agents differ: claude's
    /// rename is typed at a pty, so shell metacharacters are stripped, while codex's is
    /// JSON-RPC and only needs trimming. That difference is why no cleaning happens here —
    /// a client that pre-sanitised would either be wrong for one agent or duplicate a rule
    /// that lives on `AgentAdapter`.
    case renameSession(id: UUID, title: String)

    /// Collapse or expand project `id`'s session list.
    ///
    /// Carries the target state rather than toggling, so two clients disagreeing about what
    /// is currently collapsed cannot ping-pong: the last writer wins and both converge on the
    /// value it sent. `SessionStore.setCollapsed` already no-ops when nothing changes, so a
    /// redundant command costs an early return and no event.
    case setProjectCollapsed(id: UUID, isCollapsed: Bool)

    /// Act on bookmark `id`. Only for a Mac whose snapshot carries `bookmarks`: an older one
    /// drops the socket on an op it does not know. A no-op on a bookmark that has gone, answered
    /// `ack`, because the list the client already has says so.
    case bookmark(id: UUID, action: BookmarkAction)

    /// Open a new session in project `id`, with that project's defaults.
    ///
    /// No agent, account or working directory on the wire. Everything a new tab needs is
    /// already resolved on the Mac — `newSession(in:)` picks the launch account, mints the
    /// title and inherits the project's directory — and a phone that supplied any of it would
    /// be a second place those defaults live.
    ///
    /// **`agent` and `accountIndex` are both optional and both nil is today's behaviour** — the
    /// project's defaults, which is what a plain tap on `+` still sends. They arrive together,
    /// from a row of the menu `FleetRequest.newSessionOptions` answered, and `accountIndex` is a
    /// *position* rather than an id for the reason `WireNewSessionOption` gives: an account id
    /// resolves to a home directory and may not travel.
    ///
    /// A position can go stale between the fetch and the tap. The Mac re-resolves the menu and
    /// **checks the agent matches** before using the index; if it does not, it falls back to the
    /// project's default rather than opening a session as an account nobody chose. A refusal is
    /// recoverable and a silent wrong account is not.
    ///
    /// `model` and `effort` launch this one tab on a model and effort other than the project's
    /// settings (`LaunchOverrides`), for agents that take them; an agent that cannot is refused
    /// `launch_failed` rather than opened on its defaults. They need `agent`. An older Mac
    /// ignores both keys.
    ///
    /// `worktree` opens the tab in a new git worktree of the project's repository, on a new
    /// branch of that name cut from `base` (the checkout's `HEAD` when nil). The Mac makes it
    /// and answers `ServerFrame.sessionWorktree` with where. **An older Mac ignores both keys,
    /// opens the tab in the project and answers a plain `session`**, so a client that sent
    /// `worktree` must read that answer as a refusal.
    case newSession(project: UUID, agent: String? = nil, accountIndex: Int? = nil,
                    model: String? = nil, effort: String? = nil, worktree: String? = nil, base: String? = nil)

    /// Type `text` into tab `id`'s live agent and submit it.
    ///
    /// **A `cmd` and not a `req`, and `FleetRequest`'s own doc comment draws the line.** A
    /// request asks the Mac to *tell* the client something and its whole point is the data
    /// carried back; a command asks the Mac to *do* something, and `ack` means dispatched,
    /// not done — a rule §4 states because typing into a pty has no delivery confirmation.
    /// This is the operation that rule was written for. Its observable effect arrives
    /// separately, as the `.userTurn` the agent writes into its own transcript and the phone
    /// reads back over the history channel.
    ///
    /// Making it a request would mean inventing a second reply payload beside `TimelinePage`,
    /// widening `ServerFrame.page`, and retyping `FleetConnector.pending` — a change across a
    /// shipped channel to carry a boolean the transcript settles anyway. What made a request
    /// tempting is that a `cmd` told the caller nothing; that is closed instead by
    /// `FleetConnector.send(_:then:)`, which correlates the `ack` on the same `cid`.
    ///
    /// `token` is the client's own idempotency key, minted once per composed message. It is
    /// the entire answer to "what if the phone retries" — see `SessionStore.submitPrompt`,
    /// which dedupes on it and acks a repeat without queueing anything.
    ///
    /// `voice` says the text was dictated and the sender will speak the reply aloud. It is
    /// encoded **only when true**, so every existing frame is byte-identical and an older Mac
    /// decoding a voice frame simply ignores the unknown key.
    case prompt(id: UUID, token: UUID, text: String, voice: Bool = false)

    /// Answer the dialog that tab `id` is blocked on.
    ///
    /// **The only frame the answering feature adds, in either direction.** Nothing asks the
    /// Mac what the question is: `OpenPrompt.find` runs on both ends over the same transcript
    /// — the phone's copy from the history channel, the Mac's own tail — so the question is
    /// derived, never served. What is missing without this case is only the write path.
    ///
    /// `call` is the blocked tool call's `tool_use_id`, and it is **derived independently on
    /// both ends** rather than served by one and echoed by the other. That is what closes the
    /// race: the Mac re-derives on this path and refuses a call that is no longer the newest
    /// unanswered one (`prompt_changed`), typing nothing.
    ///
    /// It closes the harder race too, which a served-and-echoed id would not: the user approves
    /// in the terminal, claude raises the next dialog immediately, and the session **never
    /// leaves `waiting`**, so a card that looks live can be describing a dialog that is gone. A
    /// cache of "what I last served" still matches there. A re-derivation does not, because the
    /// new dialog is a different call.
    ///
    /// `WireSession.openPromptCall` makes that supersede visible to a client, so the tap is
    /// less likely to be sent at all — but it is the phone being *told*, not the Mac being
    /// convinced. What arrives here is still judged against a fresh derivation, always.
    ///
    /// `token` is the client's own idempotency key, minted once per tap, for the reason
    /// `.prompt`'s is: the socket can drop between the command landing and its `ack` being
    /// read, so a retry must be free.
    ///
    /// `agent` names the subagent whose transcript holds `call`, when the dialog is a
    /// subagent's. Absent for the conversation's own dialog, which is every older client.
    ///
    /// `voice` is the same flag `.prompt` carries: the answer was spoken. Encoded only when
    /// true; it shares the flattened object with `PromptAnswer`, whose keys it does not use.
    case answerPrompt(id: UUID, token: UUID, call: String, answer: PromptAnswer,
                      agent: String? = nil, voice: Bool = false)

    /// One comment on an open plan gate. `block` is an **index into the Mac's own
    /// `PlanBlocks.split` of the plan**, never the text: the Mac resolves it against its own
    /// copy, so a phone cannot name a phrase this plan never held. Same principle as
    /// `PromptAnswer.option` carrying a label the Mac cross-checks — applied one level up,
    /// where the payload is prose rather than a keystroke.
    ///
    /// `nil` is a global comment, which needs no anchor.
    case annotatePlan(id: UUID, token: UUID, call: String, text: String, block: Int?)

    /// Approve or request changes. **Both carry feedback**, because approving with notes is a
    /// real outcome — `POST /api/approve` takes a `feedback` field for exactly that.
    ///
    /// `voice` is the same flag `.prompt` carries, encoded only when true.
    case resolvePlan(id: UUID, token: UUID, call: String, approve: Bool, feedback: String?,
                     voice: Bool = false)

    /// Escape at a dialog this Mac cannot name.
    ///
    /// **It carries no call id, and that is the whole reason it exists.** `answerPrompt` is
    /// judged against the call the client had on screen — derived independently on both ends,
    /// then compared, which is what closes the race described on that case. Here there is no
    /// call to derive on either end: the transcript record that would have named it was never
    /// written (an upstream claude bug), so the Mac has nothing to re-derive and a phone has
    /// nothing to have read off its own copy. A call id here would not be a cross-check, it
    /// would be a client's unverifiable claim about a screen neither end can parse — exactly
    /// the trust `answerPrompt.call` exists to avoid extending. So this acts on the session
    /// rather than on a call, which is also why it is gated behind an explicit opt-in rather
    /// than riding on `answerPrompt`'s existing plumbing: see `WireSession.allowsBlockedAbort`.
    case abortPrompt(id: UUID, token: UUID)

    /// Stop the turn this tab's agent is running: the agent's own stop key (Escape, or Ctrl+C
    /// for grok), or its API where it has one (opencode). Refused `not_busy` for an idle tab,
    /// whose draft the key would clear, and `waiting` for a tab in a dialog, where the key is a
    /// denial: `answerPrompt` and `abortPrompt` say that with intent.
    ///
    /// An older Mac drops the socket on an unknown `op`, so a phone sends this only to a Mac
    /// that advertises it.
    case interruptSession(id: UUID)

    /// The phone steering a Flight Control intake: transport key, default play, a note, and a
    /// note's withdrawal. `id` is the intake's, `token` the idempotency key (a retry after a
    /// lost ack must not queue a second Step or a second note).
    ///
    /// **Sent only when the intake's detail has `steer == true`.** An older Mac throws on an
    /// unknown `op` and, because `FleetSocketServer.onUndecodable` salvages only `req`, drops
    /// the socket — so the capability rides the detail and the phone checks it first.
    /// Every string here decodes unjudged (`command`, `mode`, `kind`): a refusal is an `err`
    /// code from `IntakeService`, never a throw that ends the connection.
    case intakeTape(id: UUID, token: UUID, command: String, stage: String?)
    case intakeDefaultPlay(id: UUID, token: UUID, mode: String)
    /// Re-run what halted planning: a failed round, or a failed/interrupted intake. **Sent only
    /// when the detail has `retry == true`** (an older Mac drops the socket on this unknown op).
    case intakeRetry(id: UUID, token: UUID)
    case intakeNote(id: UUID, token: UUID, noteID: UUID, kind: String, text: String,
                    checkpoint: Int?, block: Int?, quote: String?)
    case intakeRemoveNote(id: UUID, token: UUID, noteID: UUID)
    /// The phone retyping a pending note (`kind` is a `NoteKind` raw value, decoded unjudged).
    /// **Sent only when the detail has `noteKind == true`** — an older Mac drops the socket on
    /// this unknown op, so the phone falls back to delete and re-add.
    case intakeSetNoteKind(id: UUID, token: UUID, noteID: UUID, kind: String)
    /// The phone choosing a fidelity (`preset` is a `Preset` raw value) for an intake waiting on
    /// one; the Mac runs `IntakeService.choose`. **Sent only when the detail has `choose == true`**
    /// — an older Mac drops the socket on this unknown op, as for the four above.
    case intakeChoose(id: UUID, token: UUID, preset: String)
    /// The phone answering the open clarifying round by choosing. `round` is the exchange index
    /// and `digest` the round's `WireQuestions.digest` the phone was shown, so answers typed
    /// against a round the Mac has since moved past, or replaced at the same index by a retry,
    /// are refused (`stale_questions`) rather than applied to different questions.
    /// **Sent only when the detail has `structuredQuestions == true`** — an older Mac drops the
    /// socket on this unknown op.
    case intakeAnswer(id: UUID, token: UUID, round: Int, digest: String, answers: [WireStructuredAnswer])
    /// The phone starting a fidelity with its Rounds edited (`intake.start`): `config` is what the
    /// phone wants to run, `base` the preset's stock config it edited from. The Mac refuses with
    /// `rounds_changed` when the stock config is no longer `base`, and otherwise runs
    /// `IntakeService.beginShaping` with `config` as its own Start does. **A sibling of
    /// `intakeChoose` rather than a field on it**, so an older Mac drops the socket on the unknown
    /// op instead of starting the stock config and ignoring the edit; sent only when the detail
    /// has `editRounds == true`.
    case intakeStart(id: UUID, token: UUID, preset: String, config: WireRoundConfig, base: WireRoundConfig)
    /// The phone saving an edit to a shaping intake's Rounds (`intake.rounds`), with the config it
    /// edited from. The Mac refuses a stale `base` (`rounds_changed`), applies the Mac's own
    /// shaping rules (a stage that already ran stays as it was, nothing changes while a round
    /// runs) and answers a refusal as `refused: <the Mac's sentence>`. Sent only when the detail
    /// has `editRounds == true`.
    case intakeRounds(id: UUID, token: UUID, config: WireRoundConfig, base: WireRoundConfig)
    /// The phone asking a thread something (`intake.thread.send`): a reply to thread `threadID`,
    /// or a new thread when it is nil — about `anchor` (the reader's block and phrase, as for
    /// `intakeNote`), or the whole plan when that is nil too. The conversation itself is a read,
    /// `FleetRequest.intakeThreadGet`. **Sent only when the detail has `threads == true`** — an
    /// older Mac drops the socket on this unknown op, as on the four below.
    case intakeThreadSend(id: UUID, token: UUID, threadID: UUID?, anchor: WireThreadAnchor?, text: String)
    /// The phone answering the questions a thread's turn asked (`intake.thread.answer`), as
    /// `intakeAnswer` answers a triage round; it queues the thread's next turn.
    /// `turn` is the seq of the turn whose questions these answer (C-I1); a Mac refuses
    /// `stale_questions` when it is not the newest. Optional and additive: an older phone omits it.
    case intakeThreadAnswer(id: UUID, token: UUID, threadID: UUID, answers: [WireStructuredAnswer], turn: Int? = nil)
    /// The phone resolving a thread (`intake.thread.resolve`); it takes no more turns until it
    /// is reopened.
    case intakeThreadResolve(id: UUID, token: UUID, threadID: UUID)
    /// The phone's Stop on one thread's running turn (`intake.thread.stop`): that turn's agent is
    /// cancelled and the turn ends, marked stopped. **Sent only when the detail says
    /// `threadStop == true`** — an older Mac drops the socket on this unknown op.
    case intakeThreadStop(id: UUID, token: UUID, threadID: UUID)
    /// The phone's ✓ or ✗ on a thread's diff (`intake.diff.decide`). Refused with `diff_stale`
    /// when a newer round left the diff unrebasable: accepting it would apply a guess.
    case intakeDiffDecide(id: UUID, token: UUID, threadID: UUID, diffID: UUID, accept: Bool)
    /// The phone starting a new intake (`intake.create`): `id` is the phone's own, minted before
    /// the send so it can open that intake's screen without waiting for the Mac's answer, and
    /// `intent` is the outcome as typed. The Mac runs the same capture its Triage button does.
    /// **Sent only to a project whose snapshot has `canCreateIntake == true`** — an older Mac
    /// drops the socket on this unknown op, and there is no intake yet to carry a flag on.
    /// `allowedNamedPaths` is the resubmission after the Mac refused with `named_paths_outside`: the
    /// LIST of paths the person approved (the ones the refusal showed), which planning may then read,
    /// read-only. The Mac grants only those of them that the request still names; a path that has
    /// appeared since is refused again. Omitted when nil, so an older Mac sees the frame it always did.
    case intakeCreate(id: UUID, token: UUID, project: UUID, intent: String, allowedNamedPaths: [String]? = nil)
    /// The phone dropping, restoring or confirming one op of an intake in review
    /// (`intake.reviewOp`). `op` is the op's STABLE index (`WireReviewTask.op`), not a position
    /// in the amended list; `action` is `drop`, `restore` (undoes a drop) or `confirm` (drift).
    /// A drop takes its linked edges and follow-ups with it, as on the Mac. The read is
    /// `FleetRequest.intakeReview`. **Sent only when the detail has `review == true`** — an older
    /// Mac drops the socket on this unknown op, as on the two below. `action` decodes unjudged.
    case intakeReviewOp(id: UUID, token: UUID, op: Int, action: String)
    /// A review edit the Mac's task views make, by node id (`WireReviewTask.id`), through the
    /// same amendments (`intake.reviewEdit`): `set` changes `fields` (name to value, an empty
    /// value clearing it; all or none) of `task`, `link` makes `task` depend on `other`, `unlink`
    /// removes that dependency, `undo` undoes the last edit not yet undone and `redo` the one undone
    /// last (the Mac's own edits included, one history for both; only that edit goes back). Refused with `not_in_review`, `unknown_task`,
    /// `unknown_field`, `not_editable`, `cycle`, `duplicate_link`, `no_such_link`,
    /// `nothing_to_undo`, `nothing_to_redo`, `stale`, …; a sentence the plan's own checks gave answers as
    /// `refused: <sentence>`. The CLI sends it; the phone does not. `action` decodes unjudged.
    case intakeReviewEdit(id: UUID, token: UUID, action: String, task: String?, fields: [String: String]?, other: String?)
    /// The phone releasing a reviewed plan as tasks (`intake.release`): the Mac's own
    /// `IntakeService.release`, after re-checking the whole gate (undecided drift, nothing to
    /// write, an export that would refuse). Acked once release has STARTED, not when it ends —
    /// the phone follows `state` through the detail. `release_blocked` when the gate is shut.
    case intakeRelease(id: UUID, token: UUID)
    /// The phone sending tasks back to planning with a note (`intake.sendBack`). `chosen` are node
    /// ids (`WireReviewTask.id`). The Mac's refusal is a sentence ("Write a note saying what to
    /// change.") and answers as `refused: <sentence>` (`RoundsRefusal`).
    case intakeSendBack(id: UUID, token: UUID, note: String, chosen: [String])
    /// The phone answering a released task's blocked swarm agent (`intake.blockerReply`). `task`
    /// is the row's node id (`WireReviewTask.id`, as `intakeSendBack` addresses it), `blockerKey`
    /// the `WireTaskBlocker.key` answered. `answers` by field id: a choice's option, a multi's options, a check's `"true"`
    /// (or none), a text's value. The Mac words the reply and types it into the agent's tab;
    /// `not_blocked` when that block is over or has changed, and a failed send answers as
    /// `refused: <sentence>`. **Sent only when the detail has `blockerReply == true`.**
    case intakeBlockerReply(id: UUID, token: UUID, task: String, blockerKey: String, answers: [String: [String]], note: String)
    /// Throwing an intake away (`intake.discard`), the Mac's Discard: it leaves the list, and nothing
    /// already written to tasks is undone. Refused while releasing (`release_in_progress`) and for a
    /// released intake (`intake_released`: archive it instead). Not offered by the phone.
    case intakeDiscard(id: UUID, token: UUID)
    /// Archiving an intake (`intake.archive`), the Mac's Archive and a released bar's Dismiss: it
    /// leaves the active list and stays on disk. While a round is running the Mac asks "Stop and
    /// archive?"; here `stopRunning` is the yes, and without it the answer is `round_running` and
    /// nothing changes. Refused while releasing; already archived is an ack. `stopRunning` is
    /// omitted from the frame when false.
    case intakeArchive(id: UUID, token: UUID, stopRunning: Bool = false)
    /// Bringing an archived intake back (`intake.unarchive`). A plan stopped by its archive stays
    /// stopped. Not archived is an ack.
    case intakeUnarchive(id: UUID, token: UUID)
    /// Turning Flight Control on or off for a project (`project.flightControl`), as the project
    /// menu's "Enable"/"Set Up"/"Turn Off Flight Control…" do. Idempotent by state, so no token.
    /// Answered once the setup (or the swarm's drain) has finished, so it can take a while.
    /// Whether it is on is the snapshot's `WireProject.intakes != nil`.
    case setFlightControl(project: UUID, enabled: Bool)

    /// Pause or resume project `project`'s swarm (L3-S §8). Idempotent by state, so no token.
    /// Sent only for a project whose snapshot carries `swarm`, which an older Mac never sends —
    /// an unknown `op` would end the socket. `swarm` names one of the project's swarms (a
    /// `WireSwarm.id`, `no_swarm` when it is not in that project); nil, and absent on the wire,
    /// means every live swarm in the project, which is all an older phone can send.
    case swarmPause(project: UUID, swarm: UUID? = nil)
    case swarmResume(project: UUID, swarm: UUID? = nil)
    /// Starts project `project`'s swarm as the launch sheet's Launch button does (`swarm.start`):
    /// `intake` limits it to that released intake's tasks (nil: every ready task), `cap` and
    /// `poolCaps` are the sheet's steppers, each defaulting to what the sheet opens with when
    /// nil (`FleetRequest.swarmOptions` reads them). Refused with `already_running` while the
    /// project has a swarm that is not stopped, `no_tasks` when none of the tasks routes, and
    /// `bad_option` for a cap outside the sheet's range. `token` makes a resend after a lost ack
    /// start one swarm. CLI only: the phone sends no `swarm.start`, so it has no flag to gate on.
    case swarmStart(project: UUID, token: UUID, intake: UUID?, cap: Int?, poolCaps: [String: Int]?)
    /// Stops project `project`'s swarm, as the launch sheet's and the menu's Stop Swarm do
    /// (`swarm.stop`). Idempotent by state, so no token; `no_swarm` when the project never had one.
    /// `swarm` as `swarmPause`'s.
    case swarmStop(project: UUID, swarm: UUID? = nil)
    /// Confirm or decline a pending hand-off on session `id` (L3-U's driver decides; L3-S routes).
    case handoffConfirm(id: UUID)
    case handoffDecline(id: UUID)

    /// The phone telling the Mac a message it sent was lost (`client.lostMessage`): never
    /// acked, never typed, never seen in the transcript, or refused. See `LostMessageDetector`
    /// for what counts, and `LostMessageReport` for what travels.
    ///
    /// `token` is a fresh idempotency key minted once per report and reused for every resend
    /// of it, so a retry after a lost ack is free: the Mac logs and dispatches on the first
    /// and acks the rest. It is NOT the lost message's token (that is `report.messageToken`).
    ///
    /// **An older Mac throws on this op and drops the socket**, since `onUndecodable` salvages
    /// only a `req`. The phone has no capability to check this against, so
    /// `FleetModel.flushLostMessages` stops sending after the link has dropped twice with a
    /// report in flight.
    case reportLostMessage(token: UUID, report: LostMessageReport)

    enum CodingKeys: String, CodingKey {
        case op, id, token, text, call, answer, index, label
        case isCollapsed, project, title, agent, accountIndex
        case block, approve, feedback
        case command, stage, mode, noteID, kind, checkpoint, quote, preset, config, base
        case round, digest, answers
        case threadID, anchor, diffID, accept, turn
        case intent, report, allowedNamedPaths
        case action, chosen
        case task, blockerKey
        case fields, other
        case model, effort, worktree
        case voice
        case intake, cap, poolCaps, swarm
        case enabled, stop
        case bookmarkAction
    }

    /// Every `op` this type's frames carry, for `flightdeck raw --help`.
    public static var opNames: [String] { Op.allCases.map(\.rawValue) }

    private enum Op: String, Codable, CaseIterable {
        case markRead = "session.markRead"
        case markUnread = "session.markUnread"
        case prompt = "session.prompt"
        case answerPrompt = "prompt.answer"
        case closeSession = "session.close"
        case reopenClosed = "session.reopen"
        case setProjectCollapsed = "project.collapse"
        case bookmark = "bookmark"
        case newSession = "session.new"
        case renameSession = "session.rename"
        case viewing = "session.viewing"
        case annotatePlan = "plan.annotate"
        case resolvePlan = "plan.resolve"
        case abortPrompt = "prompt.abort"
        case interruptSession = "session.interrupt"
        case intakeTape = "intake.tape"
        case intakeDefaultPlay = "intake.defaultPlay"
        case intakeRetry = "intake.retry"
        case intakeNote = "intake.note"
        case intakeRemoveNote = "intake.removeNote"
        case intakeSetNoteKind = "intake.setNoteKind"
        case intakeChoose = "intake.choose"
        case intakeAnswer = "intake.answer"
        case intakeStart = "intake.start"
        case intakeRounds = "intake.rounds"
        case intakeThreadSend = "intake.thread.send"
        case intakeThreadAnswer = "intake.thread.answer"
        case intakeThreadResolve = "intake.thread.resolve"
        case intakeThreadStop = "intake.thread.stop"
        case intakeDiffDecide = "intake.diff.decide"
        case intakeCreate = "intake.create"
        case intakeReviewOp = "intake.reviewOp"
        case intakeReviewEdit = "intake.reviewEdit"
        case intakeRelease = "intake.release"
        case intakeSendBack = "intake.sendBack"
        case intakeBlockerReply = "intake.blockerReply"
        case intakeDiscard = "intake.discard"
        case intakeArchive = "intake.archive"
        case intakeUnarchive = "intake.unarchive"
        case setFlightControl = "project.flightControl"
        case swarmPause = "swarm.pause"
        case swarmResume = "swarm.resume"
        case swarmStart = "swarm.start"
        case swarmStop = "swarm.stop"
        case handoffConfirm = "handoff.confirm"
        case handoffDecline = "handoff.decline"
        case reportLostMessage = "client.lostMessage"
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .markRead(let id):
            try c.encode(Op.markRead, forKey: .op)
            try c.encode(id, forKey: .id)
        case .markUnread(let id):
            try c.encode(Op.markUnread, forKey: .op)
            try c.encode(id, forKey: .id)
        case .closeSession(let id):
            try c.encode(Op.closeSession, forKey: .op)
            try c.encode(id, forKey: .id)
        case .reopenClosed(let session):
            try c.encode(Op.reopenClosed, forKey: .op)
            // Under `.id`, which already means "the session this command addresses" in
            // `markRead`, `closeSession` and `renameSession`. A new key for the same meaning
            // would be a second spelling of one idea.
            try c.encode(session, forKey: .id)
        case .viewing(let session):
            try c.encode(Op.viewing, forKey: .op)
            // Absent rather than null when leaving: one short line in a dump either way.
            try c.encodeIfPresent(session, forKey: .id)
        case .renameSession(let id, let title):
            try c.encode(Op.renameSession, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(title, forKey: .title)
        case .bookmark(let id, let action):
            try c.encode(Op.bookmark, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(action, forKey: .bookmarkAction)
        case .setProjectCollapsed(let id, let isCollapsed):
            try c.encode(Op.setProjectCollapsed, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(isCollapsed, forKey: .isCollapsed)
        case .newSession(let project, let agent, let accountIndex, let model, let effort, let worktree, let base):
            try c.encode(Op.newSession, forKey: .op)
            try c.encodeIfPresent(model, forKey: .model)
            try c.encodeIfPresent(effort, forKey: .effort)
            try c.encodeIfPresent(worktree, forKey: .worktree)
            try c.encodeIfPresent(base, forKey: .base)
            try c.encode(project, forKey: .project)
            // `encodeIfPresent`, so a plain `+` tap puts exactly the bytes on the wire it put
            // there before this feature existed — and an older Mac decoding it sees the frame
            // it has always seen.
            try c.encodeIfPresent(agent, forKey: .agent)
            try c.encodeIfPresent(accountIndex, forKey: .accountIndex)
        case .prompt(let id, let token, let text, let voice):
            try c.encode(Op.prompt, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
            try c.encode(text, forKey: .text)
            if voice { try c.encode(true, forKey: .voice) }
        case .answerPrompt(let id, let token, let call, let answer, let agent, let voice):
            try c.encode(Op.answerPrompt, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
            try c.encode(call, forKey: .call)
            try c.encodeIfPresent(agent, forKey: .agent)
            if voice { try c.encode(true, forKey: .voice) }
            // Flattened into the same object rather than nested, exactly as `ClientFrame`
            // flattens a command into a frame: two keyed containers over one encoder merge
            // into a single JSON object, and one command reading as one line is what makes a
            // dump usable.
            try answer.encode(to: encoder)
        case .annotatePlan(let id, let token, let call, let text, let block):
            try c.encode(Op.annotatePlan, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
            try c.encode(call, forKey: .call)
            try c.encode(text, forKey: .text)
            try c.encodeIfPresent(block, forKey: .block)
        case .resolvePlan(let id, let token, let call, let approve, let feedback, let voice):
            try c.encode(Op.resolvePlan, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
            try c.encode(call, forKey: .call)
            try c.encode(approve, forKey: .approve)
            try c.encodeIfPresent(feedback, forKey: .feedback)
            if voice { try c.encode(true, forKey: .voice) }
        case .intakeTape(let id, let token, let command, let stage):
            try c.encode(Op.intakeTape, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
            try c.encode(command, forKey: .command)
            try c.encodeIfPresent(stage, forKey: .stage)
        case .intakeRetry(let id, let token):
            try c.encode(Op.intakeRetry, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
        case .intakeDefaultPlay(let id, let token, let mode):
            try c.encode(Op.intakeDefaultPlay, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
            try c.encode(mode, forKey: .mode)
        case .intakeNote(let id, let token, let noteID, let kind, let text, let checkpoint, let block, let quote):
            try c.encode(Op.intakeNote, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
            try c.encode(noteID, forKey: .noteID)
            try c.encode(kind, forKey: .kind)
            try c.encode(text, forKey: .text)
            try c.encodeIfPresent(checkpoint, forKey: .checkpoint)
            try c.encodeIfPresent(block, forKey: .block)
            try c.encodeIfPresent(quote, forKey: .quote)
        case .intakeRemoveNote(let id, let token, let noteID):
            try c.encode(Op.intakeRemoveNote, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
            try c.encode(noteID, forKey: .noteID)
        case .intakeSetNoteKind(let id, let token, let noteID, let kind):
            try c.encode(Op.intakeSetNoteKind, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
            try c.encode(noteID, forKey: .noteID)
            try c.encode(kind, forKey: .kind)
        case .intakeChoose(let id, let token, let preset):
            try c.encode(Op.intakeChoose, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
            try c.encode(preset, forKey: .preset)
        case .intakeAnswer(let id, let token, let round, let digest, let answers):
            try c.encode(Op.intakeAnswer, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
            try c.encode(round, forKey: .round)
            try c.encode(digest, forKey: .digest)
            try c.encode(answers, forKey: .answers)
        case .intakeStart(let id, let token, let preset, let config, let base):
            try c.encode(Op.intakeStart, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
            try c.encode(preset, forKey: .preset)
            try c.encode(config, forKey: .config)
            try c.encode(base, forKey: .base)
        case .intakeRounds(let id, let token, let config, let base):
            try c.encode(Op.intakeRounds, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
            try c.encode(config, forKey: .config)
            try c.encode(base, forKey: .base)
        case .intakeThreadSend(let id, let token, let threadID, let anchor, let text):
            try c.encode(Op.intakeThreadSend, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
            // Absent, not null, for a new thread and for the whole plan.
            try c.encodeIfPresent(threadID, forKey: .threadID)
            try c.encodeIfPresent(anchor, forKey: .anchor)
            try c.encode(text, forKey: .text)
        case .intakeThreadAnswer(let id, let token, let threadID, let answers, let turn):
            try c.encode(Op.intakeThreadAnswer, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
            try c.encode(threadID, forKey: .threadID)
            try c.encode(answers, forKey: .answers)
            try c.encodeIfPresent(turn, forKey: .turn)
        case .intakeThreadResolve(let id, let token, let threadID):
            try c.encode(Op.intakeThreadResolve, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
            try c.encode(threadID, forKey: .threadID)
        case .intakeThreadStop(let id, let token, let threadID):
            try c.encode(Op.intakeThreadStop, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
            try c.encode(threadID, forKey: .threadID)
        case .intakeDiffDecide(let id, let token, let threadID, let diffID, let accept):
            try c.encode(Op.intakeDiffDecide, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
            try c.encode(threadID, forKey: .threadID)
            try c.encode(diffID, forKey: .diffID)
            try c.encode(accept, forKey: .accept)
        case .intakeCreate(let id, let token, let project, let intent, let allowedNamedPaths):
            try c.encode(Op.intakeCreate, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
            try c.encode(project, forKey: .project)
            try c.encode(intent, forKey: .intent)
            try c.encodeIfPresent(allowedNamedPaths, forKey: .allowedNamedPaths)
        case .intakeReviewOp(let id, let token, let op, let action):
            try c.encode(Op.intakeReviewOp, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
            try c.encode(op, forKey: .index)
            try c.encode(action, forKey: .action)
        case .intakeReviewEdit(let id, let token, let action, let task, let fields, let other):
            try c.encode(Op.intakeReviewEdit, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
            try c.encode(action, forKey: .action)
            try c.encodeIfPresent(task, forKey: .task)
            try c.encodeIfPresent(fields, forKey: .fields)
            try c.encodeIfPresent(other, forKey: .other)
        case .intakeRelease(let id, let token):
            try c.encode(Op.intakeRelease, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
        case .intakeSendBack(let id, let token, let note, let chosen):
            try c.encode(Op.intakeSendBack, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
            try c.encode(note, forKey: .text)
            try c.encode(chosen, forKey: .chosen)
        case .intakeBlockerReply(let id, let token, let task, let blockerKey, let answers, let note):
            try c.encode(Op.intakeBlockerReply, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
            try c.encode(task, forKey: .task)
            try c.encode(blockerKey, forKey: .blockerKey)
            try c.encode(answers, forKey: .answers)
            try c.encode(note, forKey: .text)
        case .intakeDiscard(let id, let token):
            try c.encode(Op.intakeDiscard, forKey: .op); try c.encode(id, forKey: .id); try c.encode(token, forKey: .token)
        case .intakeArchive(let id, let token, let stopRunning):
            try c.encode(Op.intakeArchive, forKey: .op); try c.encode(id, forKey: .id); try c.encode(token, forKey: .token)
            if stopRunning { try c.encode(true, forKey: .stop) }
        case .intakeUnarchive(let id, let token):
            try c.encode(Op.intakeUnarchive, forKey: .op); try c.encode(id, forKey: .id); try c.encode(token, forKey: .token)
        case .setFlightControl(let project, let enabled):
            try c.encode(Op.setFlightControl, forKey: .op)
            try c.encode(project, forKey: .project)
            try c.encode(enabled, forKey: .enabled)
        case .swarmPause(let project, let swarm):
            try c.encode(Op.swarmPause, forKey: .op); try c.encode(project, forKey: .project)
            try c.encodeIfPresent(swarm, forKey: .swarm)
        case .swarmResume(let project, let swarm):
            try c.encode(Op.swarmResume, forKey: .op); try c.encode(project, forKey: .project)
            try c.encodeIfPresent(swarm, forKey: .swarm)
        case .swarmStart(let project, let token, let intake, let cap, let poolCaps):
            try c.encode(Op.swarmStart, forKey: .op)
            try c.encode(project, forKey: .project)
            try c.encode(token, forKey: .token)
            // Each option absent when defaulted, so "the sheet's default" is never a number this build chose.
            try c.encodeIfPresent(intake, forKey: .intake)
            try c.encodeIfPresent(cap, forKey: .cap)
            try c.encodeIfPresent(poolCaps, forKey: .poolCaps)
        case .swarmStop(let project, let swarm):
            try c.encode(Op.swarmStop, forKey: .op); try c.encode(project, forKey: .project)
            try c.encodeIfPresent(swarm, forKey: .swarm)
        case .handoffConfirm(let id):
            try c.encode(Op.handoffConfirm, forKey: .op); try c.encode(id, forKey: .id)
        case .handoffDecline(let id):
            try c.encode(Op.handoffDecline, forKey: .op); try c.encode(id, forKey: .id)
        case .reportLostMessage(let token, let report):
            try c.encode(Op.reportLostMessage, forKey: .op)
            try c.encode(token, forKey: .token)
            try c.encode(report, forKey: .report)
        case .abortPrompt(let id, let token):
            try c.encode(Op.abortPrompt, forKey: .op)
            try c.encode(id, forKey: .id)
            try c.encode(token, forKey: .token)
        case .interruptSession(let id):
            try c.encode(Op.interruptSession, forKey: .op)
            try c.encode(id, forKey: .id)
        }
    }

    /// `op` is read BEFORE `id`, where the two-case version read `id` first. That mattered
    /// not at all while every case had the same one field and matters now: a prompt missing
    /// its `token` must be refused as the *prompt* it claimed to be, and an answer missing its
    /// `call` as the *answer* it claimed to be — an intent with nothing to apply it to, which
    /// accepted would act on whatever dialog happened to be up.
    ///
    /// **`text` is decoded as an ordinary `String` and is never judged here.** An unknown
    /// `op` throws — the phone → Mac direction rule `FleetRequest` states, because a command
    /// that cannot be understood cannot be executed. But a *length* or *content* refusal must
    /// not throw, and the reason is `FleetSocketServer.onUndecodable`: it salvages
    /// `t == "req"` and nothing else, deliberately, so a `cmd` this build cannot parse ends
    /// the socket. A phone that pasted a control character would lose its fleet connection,
    /// reconnect, and — with the text still sitting in its composer — be one tap from doing it
    /// again. So hostile text decodes cleanly and `SessionStore.submitPrompt` refuses it with
    /// an `err` code the phone can render into a sentence.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Op.self, forKey: .op) {
        case .markRead:
            self = .markRead(id: try c.decode(UUID.self, forKey: .id))
        case .markUnread:
            self = .markUnread(id: try c.decode(UUID.self, forKey: .id))
        case .closeSession:
            self = .closeSession(id: try c.decode(UUID.self, forKey: .id))
        case .reopenClosed:
            self = .reopenClosed(session: try c.decode(UUID.self, forKey: .id))
        case .viewing:
            self = .viewing(session: try c.decodeIfPresent(UUID.self, forKey: .id))
        case .renameSession:
            self = .renameSession(
                id: try c.decode(UUID.self, forKey: .id),
                // Never judged here, for the reason the class comment above gives about
                // `text`: a `cmd` this build cannot decode ends the socket, so a hostile or
                // over-long title must decode cleanly and be refused by the store.
                title: try c.decode(String.self, forKey: .title)
            )
        case .bookmark:
            self = .bookmark(id: try c.decode(UUID.self, forKey: .id),
                             action: try c.decode(BookmarkAction.self, forKey: .bookmarkAction))
        case .setProjectCollapsed:
            self = .setProjectCollapsed(
                id: try c.decode(UUID.self, forKey: .id),
                isCollapsed: try c.decode(Bool.self, forKey: .isCollapsed)
            )
        case .newSession:
            self = .newSession(
                project: try c.decode(UUID.self, forKey: .project),
                agent: try c.decodeIfPresent(String.self, forKey: .agent),
                accountIndex: try c.decodeIfPresent(Int.self, forKey: .accountIndex),
                model: try c.decodeIfPresent(String.self, forKey: .model),
                effort: try c.decodeIfPresent(String.self, forKey: .effort),
                worktree: try c.decodeIfPresent(String.self, forKey: .worktree),
                base: try c.decodeIfPresent(String.self, forKey: .base)
            )
        case .prompt:
            self = .prompt(
                id: try c.decode(UUID.self, forKey: .id),
                token: try c.decode(UUID.self, forKey: .token),
                text: try c.decode(String.self, forKey: .text),
                voice: try c.decodeIfPresent(Bool.self, forKey: .voice) ?? false
            )
        case .answerPrompt:
            self = .answerPrompt(
                id: try c.decode(UUID.self, forKey: .id),
                token: try c.decode(UUID.self, forKey: .token),
                call: try c.decode(String.self, forKey: .call),
                answer: try PromptAnswer(from: decoder),
                agent: try c.decodeIfPresent(String.self, forKey: .agent),
                voice: try c.decodeIfPresent(Bool.self, forKey: .voice) ?? false
            )
        case .annotatePlan:
            self = .annotatePlan(
                id: try c.decode(UUID.self, forKey: .id),
                token: try c.decode(UUID.self, forKey: .token),
                call: try c.decode(String.self, forKey: .call),
                text: try c.decode(String.self, forKey: .text),
                block: try c.decodeIfPresent(Int.self, forKey: .block)
            )
        case .resolvePlan:
            self = .resolvePlan(
                id: try c.decode(UUID.self, forKey: .id),
                token: try c.decode(UUID.self, forKey: .token),
                call: try c.decode(String.self, forKey: .call),
                approve: try c.decode(Bool.self, forKey: .approve),
                feedback: try c.decodeIfPresent(String.self, forKey: .feedback),
                voice: try c.decodeIfPresent(Bool.self, forKey: .voice) ?? false
            )
        case .abortPrompt:
            self = .abortPrompt(
                id: try c.decode(UUID.self, forKey: .id),
                token: try c.decode(UUID.self, forKey: .token)
            )
        case .interruptSession:
            self = .interruptSession(id: try c.decode(UUID.self, forKey: .id))
        case .intakeTape:
            self = .intakeTape(
                id: try c.decode(UUID.self, forKey: .id),
                token: try c.decode(UUID.self, forKey: .token),
                command: try c.decode(String.self, forKey: .command),
                stage: try c.decodeIfPresent(String.self, forKey: .stage)
            )
        case .intakeRetry:
            self = .intakeRetry(
                id: try c.decode(UUID.self, forKey: .id),
                token: try c.decode(UUID.self, forKey: .token)
            )
        case .intakeDefaultPlay:
            self = .intakeDefaultPlay(
                id: try c.decode(UUID.self, forKey: .id),
                token: try c.decode(UUID.self, forKey: .token),
                mode: try c.decode(String.self, forKey: .mode)
            )
        case .intakeNote:
            self = .intakeNote(
                id: try c.decode(UUID.self, forKey: .id),
                token: try c.decode(UUID.self, forKey: .token),
                noteID: try c.decode(UUID.self, forKey: .noteID),
                kind: try c.decode(String.self, forKey: .kind),
                text: try c.decode(String.self, forKey: .text),
                checkpoint: try c.decodeIfPresent(Int.self, forKey: .checkpoint),
                block: try c.decodeIfPresent(Int.self, forKey: .block),
                quote: try c.decodeIfPresent(String.self, forKey: .quote)
            )
        case .intakeRemoveNote:
            self = .intakeRemoveNote(
                id: try c.decode(UUID.self, forKey: .id),
                token: try c.decode(UUID.self, forKey: .token),
                noteID: try c.decode(UUID.self, forKey: .noteID)
            )
        case .intakeSetNoteKind:
            self = .intakeSetNoteKind(
                id: try c.decode(UUID.self, forKey: .id),
                token: try c.decode(UUID.self, forKey: .token),
                noteID: try c.decode(UUID.self, forKey: .noteID),
                kind: try c.decode(String.self, forKey: .kind)
            )
        case .intakeChoose:
            self = .intakeChoose(
                id: try c.decode(UUID.self, forKey: .id),
                token: try c.decode(UUID.self, forKey: .token),
                preset: try c.decode(String.self, forKey: .preset)
            )
        case .intakeAnswer:
            self = .intakeAnswer(
                id: try c.decode(UUID.self, forKey: .id),
                token: try c.decode(UUID.self, forKey: .token),
                round: try c.decode(Int.self, forKey: .round),
                digest: try c.decode(String.self, forKey: .digest),
                answers: try c.decode([WireStructuredAnswer].self, forKey: .answers)
            )
        case .intakeStart:
            self = .intakeStart(
                id: try c.decode(UUID.self, forKey: .id),
                token: try c.decode(UUID.self, forKey: .token),
                preset: try c.decode(String.self, forKey: .preset),
                config: try c.decode(WireRoundConfig.self, forKey: .config),
                base: try c.decode(WireRoundConfig.self, forKey: .base)
            )
        case .intakeRounds:
            self = .intakeRounds(
                id: try c.decode(UUID.self, forKey: .id),
                token: try c.decode(UUID.self, forKey: .token),
                config: try c.decode(WireRoundConfig.self, forKey: .config),
                base: try c.decode(WireRoundConfig.self, forKey: .base)
            )
        case .intakeThreadSend:
            self = .intakeThreadSend(
                id: try c.decode(UUID.self, forKey: .id),
                token: try c.decode(UUID.self, forKey: .token),
                threadID: try c.decodeIfPresent(UUID.self, forKey: .threadID),
                anchor: try c.decodeIfPresent(WireThreadAnchor.self, forKey: .anchor),
                text: try c.decode(String.self, forKey: .text)
            )
        case .intakeThreadAnswer:
            self = .intakeThreadAnswer(
                id: try c.decode(UUID.self, forKey: .id),
                token: try c.decode(UUID.self, forKey: .token),
                threadID: try c.decode(UUID.self, forKey: .threadID),
                answers: try c.decode([WireStructuredAnswer].self, forKey: .answers),
                turn: try c.decodeIfPresent(Int.self, forKey: .turn)
            )
        case .intakeThreadResolve:
            self = .intakeThreadResolve(
                id: try c.decode(UUID.self, forKey: .id),
                token: try c.decode(UUID.self, forKey: .token),
                threadID: try c.decode(UUID.self, forKey: .threadID)
            )
        case .intakeThreadStop:
            self = .intakeThreadStop(
                id: try c.decode(UUID.self, forKey: .id),
                token: try c.decode(UUID.self, forKey: .token),
                threadID: try c.decode(UUID.self, forKey: .threadID)
            )
        case .intakeDiffDecide:
            self = .intakeDiffDecide(
                id: try c.decode(UUID.self, forKey: .id),
                token: try c.decode(UUID.self, forKey: .token),
                threadID: try c.decode(UUID.self, forKey: .threadID),
                diffID: try c.decode(UUID.self, forKey: .diffID),
                accept: try c.decode(Bool.self, forKey: .accept)
            )
        case .intakeCreate:
            self = .intakeCreate(
                id: try c.decode(UUID.self, forKey: .id),
                token: try c.decode(UUID.self, forKey: .token),
                project: try c.decode(UUID.self, forKey: .project),
                intent: try c.decode(String.self, forKey: .intent),
                allowedNamedPaths: try c.decodeIfPresent([String].self, forKey: .allowedNamedPaths)
            )
        case .intakeReviewOp:
            self = .intakeReviewOp(
                id: try c.decode(UUID.self, forKey: .id),
                token: try c.decode(UUID.self, forKey: .token),
                op: try c.decode(Int.self, forKey: .index),
                action: try c.decode(String.self, forKey: .action)
            )
        case .intakeReviewEdit:
            self = .intakeReviewEdit(
                id: try c.decode(UUID.self, forKey: .id),
                token: try c.decode(UUID.self, forKey: .token),
                action: try c.decode(String.self, forKey: .action),
                task: try c.decodeIfPresent(String.self, forKey: .task),
                fields: try c.decodeIfPresent([String: String].self, forKey: .fields),
                other: try c.decodeIfPresent(String.self, forKey: .other)
            )
        case .intakeRelease:
            self = .intakeRelease(
                id: try c.decode(UUID.self, forKey: .id),
                token: try c.decode(UUID.self, forKey: .token)
            )
        case .intakeSendBack:
            self = .intakeSendBack(
                id: try c.decode(UUID.self, forKey: .id),
                token: try c.decode(UUID.self, forKey: .token),
                note: try c.decode(String.self, forKey: .text),
                chosen: try c.decode([String].self, forKey: .chosen)
            )
        case .intakeBlockerReply:
            self = .intakeBlockerReply(
                id: try c.decode(UUID.self, forKey: .id),
                token: try c.decode(UUID.self, forKey: .token),
                task: try c.decode(String.self, forKey: .task),
                blockerKey: try c.decode(String.self, forKey: .blockerKey),
                answers: try c.decode([String: [String]].self, forKey: .answers),
                note: try c.decode(String.self, forKey: .text)
            )
        case .intakeDiscard:
            self = .intakeDiscard(id: try c.decode(UUID.self, forKey: .id), token: try c.decode(UUID.self, forKey: .token))
        case .intakeArchive:
            self = .intakeArchive(id: try c.decode(UUID.self, forKey: .id), token: try c.decode(UUID.self, forKey: .token),
                                  stopRunning: try c.decodeIfPresent(Bool.self, forKey: .stop) ?? false)
        case .intakeUnarchive:
            self = .intakeUnarchive(id: try c.decode(UUID.self, forKey: .id), token: try c.decode(UUID.self, forKey: .token))
        case .setFlightControl:
            self = .setFlightControl(project: try c.decode(UUID.self, forKey: .project),
                                     enabled: try c.decode(Bool.self, forKey: .enabled))
        case .swarmPause:
            self = .swarmPause(project: try c.decode(UUID.self, forKey: .project),
                               swarm: try c.decodeIfPresent(UUID.self, forKey: .swarm))
        case .swarmResume:
            self = .swarmResume(project: try c.decode(UUID.self, forKey: .project),
                                swarm: try c.decodeIfPresent(UUID.self, forKey: .swarm))
        case .swarmStart:
            self = .swarmStart(
                project: try c.decode(UUID.self, forKey: .project),
                token: try c.decode(UUID.self, forKey: .token),
                intake: try c.decodeIfPresent(UUID.self, forKey: .intake),
                cap: try c.decodeIfPresent(Int.self, forKey: .cap),
                poolCaps: try c.decodeIfPresent([String: Int].self, forKey: .poolCaps)
            )
        case .swarmStop:
            self = .swarmStop(project: try c.decode(UUID.self, forKey: .project),
                              swarm: try c.decodeIfPresent(UUID.self, forKey: .swarm))
        case .handoffConfirm: self = .handoffConfirm(id: try c.decode(UUID.self, forKey: .id))
        case .handoffDecline: self = .handoffDecline(id: try c.decode(UUID.self, forKey: .id))
        case .reportLostMessage:
            self = .reportLostMessage(
                token: try c.decode(UUID.self, forKey: .token),
                report: try c.decode(LostMessageReport.self, forKey: .report)
            )
        }
    }
}

/// Client → Mac.
public enum ClientFrame: Codable, Equatable, Sendable {
    /// The first frame on every socket. TLS-PSK has already established *who* this is, so
    /// this is a resume point rather than a credential. `0` means "I have nothing".
    ///
    /// `device` is what the client *calls itself* — the Mac has no other way to learn it, so
    /// without this a paired phone can only ever be listed under a placeholder. It is a
    /// claim, not a credential: identity is the slot the handshake proved, and a client is
    /// free to send nothing at all, which is what `nil` means.
    ///
    /// `caps` is what this client can be *asked*, and it is the whole compatibility story for
    /// `ServerFrame.phoneRequest` — see `FleetCapability`. Defaulted so every existing
    /// construction site compiles unchanged, exactly as `FleetEvent.activityChanged`'s
    /// `openPromptCall` is.
    ///
    /// `caller` is optional and omitted when nil, for the same reason `device` is: a client
    /// with nothing to claim must put the same bytes on the wire it always did. Only a
    /// local-mode server honours it — see Task 3 — a socket-paired phone has no caller to name.
    ///
    /// `epoch` is the `ServerFrame.snapshot` epoch that `lastSeq` was counted in, echoed back.
    /// A `seq` alone cannot say which run of the Mac issued it — `FleetEventLog` starts again
    /// at zero on every launch — so a phone resuming across a Mac restart used to be replayed
    /// the new run's events on top of the old run's fleet. With the epoch the Mac can tell, and
    /// answers a mismatch with a snapshot. `nil` is every client built before it, and every
    /// client holding nothing to resume: both get exactly the answer they always did.
    case hello(lastSeq: Int, device: String?, caps: [String] = [], caller: String? = nil,
               epoch: String? = nil)
    case cmd(cid: Int, FleetCommand)
    /// Ask, rather than tell. See `FleetRequest` for why this is not a `cmd`.
    case req(cid: Int, FleetRequest)
    /// The reply to `ServerFrame.phoneRequest(.logs)`, correlated on the Mac's `cid`.
    ///
    /// **A second `cid` space, travelling the other way, and the two cannot collide.** A
    /// client's numbers appear in `req`/`cmd` and come back in `page`/`ack`/`err`; the Mac's
    /// appear in `phoneRequest` and come back here. Neither end ever looks a number up in the
    /// other's table, because the frame types that carry them are disjoint.
    case logs(cid: Int, WirePhoneLogs)
    /// The mirror of `ServerFrame.err`: this client will not answer that request, and why.
    ///
    /// Codes a phone produces: `unhandled` (this build has no provider wired), `unsupported`
    /// (an `ask` it could not parse — see `FleetClient.connect`'s salvage), and `unreadable`
    /// (`OSLogStore` refused). A Mac must treat any unrecognised code as "no logs", the same
    /// rule `FleetRequestError.server` states for the other direction.
    case refused(cid: Int, code: String)

    enum CodingKeys: String, CodingKey { case t, lastSeq, device, caps, cid, logs, code, caller, epoch }

    private enum Tag: String, Codable { case hello, cmd, req, logs, refused }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .hello(let lastSeq, let device, let caps, let caller, let epoch):
            try c.encode(Tag.hello, forKey: .t)
            try c.encode(lastSeq, forKey: .lastSeq)
            // `encodeIfPresent`, so a client with no name to claim emits the same two-key
            // frame it always did rather than an explicit `"device":null`.
            try c.encodeIfPresent(device, forKey: .device)
            // Omitted when empty, for the same reason `device` is omitted when nil: a client
            // claiming nothing must put the same bytes on the wire it always did, so an older
            // Mac reading a dump sees the frame it has always seen.
            if !caps.isEmpty { try c.encode(caps, forKey: .caps) }
            // `encodeIfPresent`, same reason as `device`: the phone never sets this, and must
            // keep putting the same bytes on the wire it always did.
            try c.encodeIfPresent(caller, forKey: .caller)
            // `encodeIfPresent`, same reason again: a client resuming nothing claims no epoch.
            try c.encodeIfPresent(epoch, forKey: .epoch)
        case .cmd(let cid, let command):
            try c.encode(Tag.cmd, forKey: .t)
            try c.encode(cid, forKey: .cid)
            // Flattened into the same object rather than nested under an "op" key, so a
            // command reads as one line in a dump. Two keyed containers over one encoder
            // merge into a single JSON object.
            try command.encode(to: encoder)
        case .req(let cid, let request):
            try c.encode(Tag.req, forKey: .t)
            try c.encode(cid, forKey: .cid)
            // Flattened into the same object, exactly as `cmd` flattens its command: two
            // keyed containers over one encoder merge into a single JSON object, and one
            // request reading as one line is what makes a packet dump usable.
            try request.encode(to: encoder)
        case .logs(let cid, let logs):
            try c.encode(Tag.logs, forKey: .t)
            try c.encode(cid, forKey: .cid)
            // Nested under its own key rather than flattened, unlike `cmd` and `req`: those
            // carry a handful of scalars that read well inline, and this carries an array of
            // records that would bury the `t` and the `cid` a reader is scanning for.
            try c.encode(logs, forKey: .logs)
        case .refused(let cid, let code):
            try c.encode(Tag.refused, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(code, forKey: .code)
        }
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Tag.self, forKey: .t) {
        case .hello:
            // `decodeIfPresent`, not `decode`: a phone built before `device` existed sends a
            // `hello` without it, and that frame must still attach rather than throw — the
            // Mac would otherwise stop talking to every already-paired device on upgrade.
            // `caps` is read the same way and for the same reason, one feature later: every
            // phone in the field today sends a `hello` without it, and "claims nothing" is
            // exactly what an empty list means. `caller` follows suit, one feature later still,
            // and `epoch` one after that.
            self = .hello(lastSeq: try c.decode(Int.self, forKey: .lastSeq),
                          device: try c.decodeIfPresent(String.self, forKey: .device),
                          caps: try c.decodeIfPresent([String].self, forKey: .caps) ?? [],
                          caller: try c.decodeIfPresent(String.self, forKey: .caller),
                          epoch: try c.decodeIfPresent(String.self, forKey: .epoch))
        case .cmd:
            self = .cmd(cid: try c.decode(Int.self, forKey: .cid),
                        try FleetCommand(from: decoder))
        case .req:
            self = .req(cid: try c.decode(Int.self, forKey: .cid),
                        try FleetRequest(from: decoder))
        case .logs:
            self = .logs(cid: try c.decode(Int.self, forKey: .cid),
                         try c.decode(WirePhoneLogs.self, forKey: .logs))
        case .refused:
            self = .refused(cid: try c.decode(Int.self, forKey: .cid),
                            // A `String` rather than an enum, the same decode-unknown rule
                            // `FleetRequestError.server` states for the other direction: a
                            // newer phone inventing a code must leave an older Mac printing
                            // "the phone said no" rather than failing to parse the frame.
                            code: try c.decode(String.self, forKey: .code))
        }
    }
}

/// Mac → client. Northbound frames are sequenced; replies to commands are correlated.
public enum ServerFrame: Codable, Equatable, Sendable {
    /// A private, unsequenced CLI result. JSON stays a string here so the public fleet wire
    /// does not acquire Claude's internal envelope schema or its versioning obligations.
    case peer(cid: Int, json: String)
    case canvas(cid: Int, json: String)
    /// `epoch` names the run of the Mac that counted `seq` — see `ClientFrame.hello`'s
    /// `epoch`, which is this value coming back. Optional and omitted when nil, so a Mac built
    /// before it and every test fixture keep their bytes; an older phone's keyed decode never
    /// reads the key, so sending it to one costs nothing.
    case snapshot(seq: Int, fleet: FleetSnapshot, reason: SnapshotReason, epoch: String? = nil)
    case event(seq: Int, FleetEvent)
    /// "That was the whole replay: you are current." Sent after a resume's replayed events,
    /// including after none at all, and only to a client that advertised
    /// `FleetCapability.caughtUp` — an older phone cannot decode it and would lose its socket.
    ///
    /// **It exists because a resume that is already current used to be answered with
    /// silence**, and silence is indistinguishable from a `hello` that was never heard.
    /// `FleetConnector` picks its race winner, and reports `.connected`, on the first frame a
    /// candidate delivers — so a phone that resumed onto a fleet nothing had changed in got no
    /// frame, never won its race, and redialled every `raceTimeout` while the list said
    /// "Connecting…". Rare while a phone only resumed mid-run; the ordinary case once it
    /// resumes from a fleet cached on disk overnight.
    ///
    /// Carries no `seq`, deliberately: it describes the stream rather than standing in it, and
    /// a client's resume point is whatever the events before it left it at.
    case caughtUp
    case ack(cid: Int)
    /// `message` is for a human and optional: `code` stays the machine-readable contract every
    /// caller matches on. Added for `host.info`, whose refusals carry facts the code cannot —
    /// which hosts are paired, when one was last seen — and that the CLI has no other way to
    /// learn. Omitted from the wire when nil, so every existing `err` keeps its bytes.
    case err(cid: Int, code: String, message: String? = nil)
    /// The reply to `ClientFrame.req`. Correlated by `cid` and deliberately **not**
    /// sequenced: a history fetch is not fleet state, and giving it a `seq` would let a
    /// client paging back through an hour of transcript move the resume point it hands the
    /// Mac on its next `hello`.
    case page(cid: Int, TimelinePage)
    /// The reply to `FleetRequest.newSessionOptions`. Unsequenced for the same reason `page`
    /// is: a menu is not fleet state, and giving it a `seq` would move the resume point a
    /// client hands back on its next `hello`.
    case newSessionOptions(cid: Int, WireNewSessionOptions)
    /// The reply to `FleetRequest.macEndpoints`. Unsequenced for the same reason `page` and
    /// `newSessionOptions` are: a list of addresses is not fleet state, and giving it a `seq`
    /// would move the resume point a client hands back on its next `hello`.
    case macEndpoints(cid: Int, [String])
    /// The reply to `FleetRequest.recentlyClosed`. Unsequenced for the same reason `page` and
    /// `newSessionOptions` are: a reopen list is not fleet state, and giving it a `seq` would
    /// move the resume point a client hands back on its next `hello`.
    case recentlyClosed(cid: Int, [WireClosedSession])
    /// The reply to `FleetRequest.conversations`. Unsequenced for the same reason `page` is:
    /// see `WireConversationCatalogue`'s doc comment for why its recency field lives here
    /// and not on `FleetSnapshot`.
    case conversations(cid: Int, WireConversationCatalogue)
    /// The reply to `FleetRequest.search`. Unsequenced for the same reason `page` is: a set
    /// of search results is not fleet state.
    case searchHits(cid: Int, WireSearchHits)
    /// The reply to `FleetRequest.openConversation`: the tab it was opened into.
    case session(cid: Int, UUID)
    /// The reply to a `FleetCommand.newSession` that asked for a `worktree`: the tab, and the
    /// absolute path of the worktree it runs in. A case of its own so `session` keeps its shape.
    case sessionWorktree(cid: Int, UUID, path: String)
    /// The Mac asking the **phone** something — the only frame here that is not an answer.
    ///
    /// Correlated by a `cid` from the Mac's own space and answered with `ClientFrame.logs` or
    /// `ClientFrame.refused`. Deliberately **not** sequenced, for the reason `page` is not: a
    /// diagnostic fetch is not fleet state, and a `seq` on one would move the resume point the
    /// phone hands back on its next `hello`.
    ///
    /// **Never sent to a client that did not advertise it** — see `FleetCapability`. A phone
    /// built before this frame existed cannot decode it and would lose its socket, so the
    /// `caps` gate is the compatibility mechanism and this frame is merely what it protects.
    case phoneRequest(cid: Int, PhoneRequest)
    /// The reply to `FleetRequest.intakeDetail`; `nil` means unchanged since the request's
    /// `ifNot`. Unsequenced, like `page`: a screen's content is not fleet state.
    case intakeDetail(cid: Int, WireIntakeDetail?)
    /// The reply to `FleetRequest.intakePlan`. Unsequenced, like `page`.
    case intakePlan(cid: Int, WireIntakePlan)
    /// The reply to `FleetRequest.intakeThreadGet`. Unsequenced, like `page`: a conversation
    /// fetched on demand is not fleet state.
    case intakeThread(cid: Int, WireThreadPage)
    /// The reply to `FleetRequest.intakeReview`. Unsequenced, like `page`: a review read on
    /// demand is not fleet state.
    case intakeReview(cid: Int, WireReleaseReview)
    /// The reply to `FleetRequest.intakeTasks`. Unsequenced, like `intakeReview`.
    case intakeTasks(cid: Int, WireIntakeTasks)
    /// The reply to `FleetRequest.intakeArchived`. Unsequenced, like `page`: archived intakes
    /// are not in the snapshot, and listing them is a read on demand.
    case archivedIntakes(cid: Int, [WireArchivedIntake])
    /// The reply to `FleetRequest.fileRead`. Unsequenced, like `page`: a file is not fleet state.
    case fileChunk(cid: Int, WireFileChunk)
    /// The reply to `FleetRequest.hostList`. Unsequenced, like `page`: link state is not
    /// fleet state. Only the local CLI asks today; a paired phone that sent
    /// `host.list` would be answered like any other client, so nothing here depends on the
    /// phone staying silent. The phone app simply has no screen for it.
    case hostList(cid: Int, [WireHost])
    /// The reply to `FleetRequest.hostInfo`. Unsequenced, like `page`.
    case hostInfo(cid: Int, WireHostInfo)

    // The replies to `FleetRequest.delegate` (see `DelegationControlWire.swift`). All
    // unsequenced, like `page`: a run is not fleet state. Only the local CLI asks, so none is
    // ever sent to a phone. Unlike every reply above, one request may draw several of them on
    // its `cid` (started, notices, output, then exit), which is what makes a run a stream.

    /// `run`/`exec`/`up`/`restart` accepted; the first frame of a stream.
    case delegateStarted(cid: Int, WireDelegateStarted)
    /// A line for the CLI's stderr from Flight Deck itself, not the run: the screen queue,
    /// a reconnect. Printed as `flightdeck: <message>`.
    case delegateNotice(cid: Int, message: String)
    /// Run output. `stream` is "stdout" | "stderr" | "pty", a `String` for `WireHost.status`'s
    /// reason. `offset` is `data`'s byte offset in the run's output, which a CLI that lost
    /// the app resumes from with `delegate.logs`/`delegate.wait` `from`.
    case delegateOutput(cid: Int, stream: String, offset: Int64, data: Data)
    /// The run ended; `status` is what the CLI exits with (the code, or 128+signal). A
    /// terminal frame: nothing follows it on its `cid`.
    case delegateExit(cid: Int, status: Int32)
    /// The reply to `delegate.ps`.
    case delegateRuns(cid: Int, [WireDelegateRunRow])
    /// The reply to `delegate.diff`.
    case delegatePatch(cid: Int, WireDelegatePatch)
    /// The reply to `delegate.apply`.
    case delegateApplied(cid: Int, WireDelegateApplied)
    /// The reply to `recipe.ls`.
    case recipes(cid: Int, WireRecipeBook)
    /// The reply to `recipe.check`: one line per problem, empty when the file is valid.
    case recipeCheck(cid: Int, problems: [String])
    /// The reply to `host.disk`.
    case hostDisk(cid: Int, [WireWorkspaceUsage])
    /// The reply to `FleetRequest.accountList`. Unsequenced, like `page`.
    case accountChoices(cid: Int, WireAccountChoices)
    /// The reply to `FleetRequest.accountSwitch`. Unsequenced, like `page`; sent before the
    /// move it announces begins.
    case accountSwitched(cid: Int, WireAccountSwitchResult)
    /// The reply to `FleetRequest.sessionMove`. Unsequenced, like `page`; sent before the move
    /// it announces begins.
    case projectMoved(cid: Int, WireProjectMoveResult)

    // The replies to `FleetRequest.infra` (see `InfraControlWire.swift`). Unsequenced and sent
    // only to the local CLI that asked, like the delegation replies; `up` and `down` stream.

    /// One step of an `up` or `down`; more frames follow on its `cid`.
    case infraProgress(cid: Int, line: String)
    /// `up` or `extend` done: the machine as it now is. Terminal.
    case infraMachine(cid: Int, WireInfraMachine)
    /// The reply to `infra.ls`: every machine, each orphan as `kind:id`, and each cloud the
    /// orphan scan could not read (cloud → why). Both are empty unless orphans were asked for.
    case infraList(cid: Int, [WireInfraMachine], orphans: [String], unreadable: [String: String] = [:])
    /// The reply to `infra.doctor`.
    case infraDoctor(cid: Int, [WireInfraCheck])
    /// `down` done: the machine or orphan is gone. Terminal.
    case infraDone(cid: Int)
    /// The reply to `infra.budget`.
    case infraBudget(cid: Int, WireSessionBudget)
    /// The reply to `infra.seedKey`: the machine's deploy key as it now is.
    case infraSeedKey(cid: Int, WireSeedKey)
    /// The reply to `FleetRequest.swarmOptions`. Unsequenced, like `page`: the launch options are
    /// not fleet state. Sent only to the local CLI that asked.
    case swarmOptions(cid: Int, WireSwarmOptions)
    /// The reply to `FleetRequest.swarmWhy`. Unsequenced, like `swarmOptions`, and sent only to
    /// the local CLI that asked.
    case swarmWhy(cid: Int, WireSwarmWhy)
    /// The reply to `FleetRequest.lock`. Unsequenced, like `swarmWhy`, and sent only to the local
    /// caller that asked.
    case lock(cid: Int, WireLockReply)
    /// The reply to `FleetRequest.landing`. Unsequenced, like `lock`, and sent only to the local
    /// caller that asked.
    case landing(cid: Int, WireLandingReply)
    /// The reply to `FleetRequest.bugReportOpen` and `.bugReportStatus`. Unsequenced, like `lock`,
    /// and sent only to the local caller that asked.
    case bugReport(cid: Int, WireBugReport)
    /// The reply to `FleetRequest.bookmarkAdd`. Unsequenced: the list itself changes by
    /// `bookmarks.changed`. Sent only to the local caller that asked.
    case bookmarked(cid: Int, WireBookmarked)
    /// The reply to `FleetRequest.slashCommands`: the commands tab's agent takes, for the
    /// phone composer's completion list. Unsequenced, like `page`.
    case slashCommands(cid: Int, [WireSlashCommand])
    /// The reply to `FleetRequest.imageUpload`: the absolute path on the Mac the image was
    /// written to. Unsequenced, like `page`: a file on disk is not fleet state.
    case imageSaved(cid: Int, path: String)
    /// The reply to a waiting `FleetRequest.guideConfirmBrief`: the person confirmed the brief, or
    /// chose to keep editing. Unsequenced, like `page`, and sent only to the local CLI that asked.
    case briefConfirmed(cid: Int, confirmed: Bool)
    /// A waiting `guideConfirmBrief` was taken and the person is being asked; `briefConfirmed` follows
    /// on its `cid`. `tellsTab`: the Mac knows which tab asked, and gives it the answer if the caller
    /// stops waiting.
    case briefWaiting(cid: Int, tellsTab: Bool)
    /// The reply to `FleetRequest.tower`: the line to speak, what was done and what waits for a
    /// yes. Unsequenced, like `page`, and sent only to the connection that asked: the tower's
    /// conversation is the asker's, not fleet state.
    case towerReply(cid: Int, TowerReply)

    enum CodingKeys: String, CodingKey {
        case t, seq, fleet, reason, epoch, cid, code, message, page, options, endpoints, peerJSON, canvasJSON
        case conversations, hits, session, closed, detail, plan, hosts, info
        case run, stream, data, status, runs, patch, applied, recipes, problems, offset, usage
        case line, machine, machines, orphans, unreadable, checks, choices, switched, budget, seedKey
        case file, thread, review, tasks, moved, worktree, swarmOptions, archived, commands
        case path, swarmWhy, lock, landing, report, confirmed, tellsTab, bookmarked
        case tower
    }

    /// Undotted, deliberately, and the newer five along with it — see the decoder below.
    private enum Tag: String, Codable {
        case canvas, peer, snapshot, caughtUp, ack, err, page, options, endpoints, conversations, hits, session
        case ask, closed, intakeDetail, intakePlan, intakeThread, intakeReview, intakeTasks, hosts, hostInfo, archivedIntakes
        case delegateStarted, delegateNotice, delegateOutput, delegateExit, delegateRuns
        case delegatePatch, delegateApplied, recipes, recipeCheck, hostDisk
        case infraProgress, infraMachine, infraList, infraDoctor, infraDone, infraBudget, infraSeedKey
        case accountChoices, accountSwitched, projectMoved
        case fileChunk
        case sessionWorktree
        case swarmOptions
        case swarmWhy
        case lock
        case landing
        case bugReport
        case bookmarked
        case slashCommands
        case imageSaved
        case briefConfirmed, briefWaiting
        case towerReply
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .canvas(let cid, let json):
            try c.encode(Tag.canvas, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(json, forKey: .canvasJSON)
        case .peer(let cid, let json):
            try c.encode(Tag.peer, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(json, forKey: .peerJSON)
        case .snapshot(let seq, let fleet, let reason, let epoch):
            try c.encode(Tag.snapshot, forKey: .t)
            try c.encode(seq, forKey: .seq)
            try c.encode(fleet, forKey: .fleet)
            try c.encode(reason, forKey: .reason)
            try c.encodeIfPresent(epoch, forKey: .epoch)
        case .caughtUp:
            try c.encode(Tag.caughtUp, forKey: .t)
        case .event(let seq, let event):
            try c.encode(seq, forKey: .seq)
            // The event supplies its own `t`; the frame adds only the sequence. One flat
            // object per change is what makes a dump readable.
            try event.encode(to: encoder)
        case .ack(let cid):
            try c.encode(Tag.ack, forKey: .t)
            try c.encode(cid, forKey: .cid)
        case .err(let cid, let code, let message):
            try c.encode(Tag.err, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(code, forKey: .code)
            try c.encodeIfPresent(message, forKey: .message)
        case .page(let cid, let page):
            try c.encode(Tag.page, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(page, forKey: .page)
        case .newSessionOptions(let cid, let options):
            try c.encode(Tag.options, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(options, forKey: .options)
        case .macEndpoints(let cid, let list):
            try c.encode(Tag.endpoints, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(list, forKey: .endpoints)
        case .recentlyClosed(let cid, let closed):
            try c.encode(Tag.closed, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(closed, forKey: .closed)
        case .conversations(let cid, let catalogue):
            try c.encode(Tag.conversations, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(catalogue, forKey: .conversations)
        case .searchHits(let cid, let hits):
            try c.encode(Tag.hits, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(hits, forKey: .hits)
        case .session(let cid, let session):
            try c.encode(Tag.session, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(session, forKey: .session)
        case .sessionWorktree(let cid, let session, let path):
            try c.encode(Tag.sessionWorktree, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(session, forKey: .session)
            try c.encode(path, forKey: .worktree)
        case .phoneRequest(let cid, let request):
            try c.encode(Tag.ask, forKey: .t)
            try c.encode(cid, forKey: .cid)
            // Flattened into the same object, exactly as `ClientFrame.req` flattens its
            // request: two keyed containers over one encoder merge into a single JSON object,
            // and one request reading as one line is what makes a packet dump usable.
            try request.encode(to: encoder)
        case .intakeDetail(let cid, let detail):
            try c.encode(Tag.intakeDetail, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encodeIfPresent(detail, forKey: .detail)
        case .intakePlan(let cid, let plan):
            try c.encode(Tag.intakePlan, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(plan, forKey: .plan)
        case .intakeThread(let cid, let page):
            try c.encode(Tag.intakeThread, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(page, forKey: .thread)
        case .intakeReview(let cid, let review):
            try c.encode(Tag.intakeReview, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(review, forKey: .review)
        case .intakeTasks(let cid, let tasks):
            try c.encode(Tag.intakeTasks, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(tasks, forKey: .tasks)
        case .archivedIntakes(let cid, let archived):
            try c.encode(Tag.archivedIntakes, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(archived, forKey: .archived)
        case .fileChunk(let cid, let file):
            try c.encode(Tag.fileChunk, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(file, forKey: .file)
        case .hostList(let cid, let hosts):
            try c.encode(Tag.hosts, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(hosts, forKey: .hosts)
        case .hostInfo(let cid, let info):
            try c.encode(Tag.hostInfo, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(info, forKey: .info)
        case .delegateStarted(let cid, let started):
            try c.encode(Tag.delegateStarted, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(started, forKey: .run)
        case .delegateNotice(let cid, let message):
            try c.encode(Tag.delegateNotice, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(message, forKey: .message)
        case .delegateOutput(let cid, let stream, let offset, let data):
            try c.encode(Tag.delegateOutput, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(stream, forKey: .stream)
            try c.encode(offset, forKey: .offset)
            try c.encode(data, forKey: .data)
        case .delegateExit(let cid, let status):
            try c.encode(Tag.delegateExit, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(status, forKey: .status)
        case .delegateRuns(let cid, let runs):
            try c.encode(Tag.delegateRuns, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(runs, forKey: .runs)
        case .delegatePatch(let cid, let patch):
            try c.encode(Tag.delegatePatch, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(patch, forKey: .patch)
        case .delegateApplied(let cid, let applied):
            try c.encode(Tag.delegateApplied, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(applied, forKey: .applied)
        case .recipes(let cid, let book):
            try c.encode(Tag.recipes, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(book, forKey: .recipes)
        case .recipeCheck(let cid, let problems):
            try c.encode(Tag.recipeCheck, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(problems, forKey: .problems)
        case .hostDisk(let cid, let usage):
            try c.encode(Tag.hostDisk, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(usage, forKey: .usage)
        case .infraProgress(let cid, let line):
            try c.encode(Tag.infraProgress, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(line, forKey: .line)
        case .infraMachine(let cid, let machine):
            try c.encode(Tag.infraMachine, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(machine, forKey: .machine)
        case .infraList(let cid, let machines, let orphans, let unreadable):
            try c.encode(Tag.infraList, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(machines, forKey: .machines)
            try c.encode(orphans, forKey: .orphans)
            try c.encode(unreadable, forKey: .unreadable)
        case .infraDoctor(let cid, let checks):
            try c.encode(Tag.infraDoctor, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(checks, forKey: .checks)
        case .infraDone(let cid):
            try c.encode(Tag.infraDone, forKey: .t)
            try c.encode(cid, forKey: .cid)
        case .infraBudget(let cid, let budget):
            try c.encode(Tag.infraBudget, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(budget, forKey: .budget)
        case .infraSeedKey(let cid, let key):
            try c.encode(Tag.infraSeedKey, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(key, forKey: .seedKey)
        case .swarmOptions(let cid, let options):
            try c.encode(Tag.swarmOptions, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(options, forKey: .swarmOptions)
        case .swarmWhy(let cid, let why):
            try c.encode(Tag.swarmWhy, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(why, forKey: .swarmWhy)
        case .lock(let cid, let reply):
            try c.encode(Tag.lock, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(reply, forKey: .lock)
        case .landing(let cid, let reply):
            try c.encode(Tag.landing, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(reply, forKey: .landing)
        case .bugReport(let cid, let report):
            try c.encode(Tag.bugReport, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(report, forKey: .report)
        case .bookmarked(let cid, let reply):
            try c.encode(Tag.bookmarked, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(reply, forKey: .bookmarked)
        case .slashCommands(let cid, let commands):
            try c.encode(Tag.slashCommands, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(commands, forKey: .commands)
        case .towerReply(let cid, let reply):
            try c.encode(Tag.towerReply, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(reply, forKey: .tower)
        case .imageSaved(let cid, let path):
            try c.encode(Tag.imageSaved, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(path, forKey: .path)
        case .briefConfirmed(let cid, let confirmed):
            try c.encode(Tag.briefConfirmed, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(confirmed, forKey: .confirmed)
        case .briefWaiting(let cid, let tellsTab):
            try c.encode(Tag.briefWaiting, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(tellsTab, forKey: .tellsTab)
        case .accountChoices(let cid, let choices):
            try c.encode(Tag.accountChoices, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(choices, forKey: .choices)
        case .accountSwitched(let cid, let result):
            try c.encode(Tag.accountSwitched, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(result, forKey: .switched)
        case .projectMoved(let cid, let result):
            try c.encode(Tag.projectMoved, forKey: .t)
            try c.encode(cid, forKey: .cid)
            try c.encode(result, forKey: .moved)
        }
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Try the frame's own tags first; anything else is an event's tag, which is why
        // the two namespaces must never collide. `FleetEventTag`'s values are all dotted
        // and none of these are, which keeps that a property rather than a promise.
        if let tag = try? c.decode(Tag.self, forKey: .t) {
            switch tag {
            case .canvas:
                self = .canvas(cid: try c.decode(Int.self, forKey: .cid), json: try c.decode(String.self, forKey: .canvasJSON))
            case .peer:
                self = .peer(cid: try c.decode(Int.self, forKey: .cid), json: try c.decode(String.self, forKey: .peerJSON))
            case .snapshot:
                self = .snapshot(seq: try c.decode(Int.self, forKey: .seq),
                                 fleet: try c.decode(FleetSnapshot.self, forKey: .fleet),
                                 reason: try c.decode(SnapshotReason.self, forKey: .reason),
                                 epoch: try c.decodeIfPresent(String.self, forKey: .epoch))
            case .caughtUp:
                self = .caughtUp
            case .ack:
                self = .ack(cid: try c.decode(Int.self, forKey: .cid))
            case .err:
                // `decodeIfPresent`: every Mac before `host.info` sends no message.
                self = .err(cid: try c.decode(Int.self, forKey: .cid),
                            code: try c.decode(String.self, forKey: .code),
                            message: try c.decodeIfPresent(String.self, forKey: .message))
            case .page:
                self = .page(cid: try c.decode(Int.self, forKey: .cid),
                             try c.decode(TimelinePage.self, forKey: .page))
            case .options:
                self = .newSessionOptions(
                    cid: try c.decode(Int.self, forKey: .cid),
                    try c.decode(WireNewSessionOptions.self, forKey: .options)
                )
            case .endpoints:
                self = .macEndpoints(
                    cid: try c.decode(Int.self, forKey: .cid),
                    try c.decode([String].self, forKey: .endpoints)
                )
            case .closed:
                self = .recentlyClosed(
                    cid: try c.decode(Int.self, forKey: .cid),
                    try c.decode([WireClosedSession].self, forKey: .closed)
                )
            case .conversations:
                self = .conversations(
                    cid: try c.decode(Int.self, forKey: .cid),
                    try c.decode(WireConversationCatalogue.self, forKey: .conversations)
                )
            case .hits:
                self = .searchHits(
                    cid: try c.decode(Int.self, forKey: .cid),
                    try c.decode(WireSearchHits.self, forKey: .hits)
                )
            case .session:
                self = .session(
                    cid: try c.decode(Int.self, forKey: .cid),
                    try c.decode(UUID.self, forKey: .session)
                )
            case .sessionWorktree:
                self = .sessionWorktree(
                    cid: try c.decode(Int.self, forKey: .cid),
                    try c.decode(UUID.self, forKey: .session),
                    path: try c.decode(String.self, forKey: .worktree)
                )
            case .ask:
                self = .phoneRequest(
                    cid: try c.decode(Int.self, forKey: .cid),
                    try PhoneRequest(from: decoder)
                )
            case .intakeDetail:
                self = .intakeDetail(cid: try c.decode(Int.self, forKey: .cid),
                                     try c.decodeIfPresent(WireIntakeDetail.self, forKey: .detail))
            case .intakePlan:
                self = .intakePlan(cid: try c.decode(Int.self, forKey: .cid),
                                   try c.decode(WireIntakePlan.self, forKey: .plan))
            case .intakeThread:
                self = .intakeThread(cid: try c.decode(Int.self, forKey: .cid),
                                     try c.decode(WireThreadPage.self, forKey: .thread))
            case .intakeReview:
                self = .intakeReview(cid: try c.decode(Int.self, forKey: .cid),
                                     try c.decode(WireReleaseReview.self, forKey: .review))
            case .intakeTasks:
                self = .intakeTasks(cid: try c.decode(Int.self, forKey: .cid),
                                    try c.decode(WireIntakeTasks.self, forKey: .tasks))
            case .archivedIntakes:
                self = .archivedIntakes(cid: try c.decode(Int.self, forKey: .cid),
                                        try c.decode([WireArchivedIntake].self, forKey: .archived))
            case .fileChunk:
                self = .fileChunk(cid: try c.decode(Int.self, forKey: .cid),
                                  try c.decode(WireFileChunk.self, forKey: .file))
            case .hosts:
                self = .hostList(cid: try c.decode(Int.self, forKey: .cid),
                                 try c.decode([WireHost].self, forKey: .hosts))
            case .hostInfo:
                self = .hostInfo(cid: try c.decode(Int.self, forKey: .cid),
                                 try c.decode(WireHostInfo.self, forKey: .info))
            case .delegateStarted:
                self = .delegateStarted(cid: try c.decode(Int.self, forKey: .cid),
                                        try c.decode(WireDelegateStarted.self, forKey: .run))
            case .delegateNotice:
                self = .delegateNotice(cid: try c.decode(Int.self, forKey: .cid),
                                       message: try c.decode(String.self, forKey: .message))
            case .delegateOutput:
                self = .delegateOutput(cid: try c.decode(Int.self, forKey: .cid),
                                       stream: try c.decode(String.self, forKey: .stream),
                                       offset: try c.decode(Int64.self, forKey: .offset),
                                       data: try c.decode(Data.self, forKey: .data))
            case .delegateExit:
                self = .delegateExit(cid: try c.decode(Int.self, forKey: .cid),
                                     status: try c.decode(Int32.self, forKey: .status))
            case .delegateRuns:
                self = .delegateRuns(cid: try c.decode(Int.self, forKey: .cid),
                                     try c.decode([WireDelegateRunRow].self, forKey: .runs))
            case .delegatePatch:
                self = .delegatePatch(cid: try c.decode(Int.self, forKey: .cid),
                                      try c.decode(WireDelegatePatch.self, forKey: .patch))
            case .delegateApplied:
                self = .delegateApplied(cid: try c.decode(Int.self, forKey: .cid),
                                        try c.decode(WireDelegateApplied.self, forKey: .applied))
            case .recipes:
                self = .recipes(cid: try c.decode(Int.self, forKey: .cid),
                                try c.decode(WireRecipeBook.self, forKey: .recipes))
            case .recipeCheck:
                self = .recipeCheck(cid: try c.decode(Int.self, forKey: .cid),
                                    problems: try c.decode([String].self, forKey: .problems))
            case .hostDisk:
                self = .hostDisk(cid: try c.decode(Int.self, forKey: .cid),
                                 try c.decode([WireWorkspaceUsage].self, forKey: .usage))
            case .infraProgress:
                self = .infraProgress(cid: try c.decode(Int.self, forKey: .cid),
                                      line: try c.decode(String.self, forKey: .line))
            case .infraMachine:
                self = .infraMachine(cid: try c.decode(Int.self, forKey: .cid),
                                     try c.decode(WireInfraMachine.self, forKey: .machine))
            case .infraList:
                // `unreadable` absent reads as every account scanned: `orphans` is then the
                // whole answer.
                self = .infraList(cid: try c.decode(Int.self, forKey: .cid),
                                  try c.decode([WireInfraMachine].self, forKey: .machines),
                                  orphans: try c.decodeIfPresent([String].self, forKey: .orphans) ?? [],
                                  unreadable: try c.decodeIfPresent([String: String].self, forKey: .unreadable) ?? [:])
            case .infraDoctor:
                self = .infraDoctor(cid: try c.decode(Int.self, forKey: .cid),
                                    try c.decode([WireInfraCheck].self, forKey: .checks))
            case .infraDone:
                self = .infraDone(cid: try c.decode(Int.self, forKey: .cid))
            case .infraBudget:
                self = .infraBudget(cid: try c.decode(Int.self, forKey: .cid),
                                    try c.decode(WireSessionBudget.self, forKey: .budget))
            case .infraSeedKey:
                self = .infraSeedKey(cid: try c.decode(Int.self, forKey: .cid),
                                     try c.decode(WireSeedKey.self, forKey: .seedKey))
            case .swarmOptions:
                self = .swarmOptions(cid: try c.decode(Int.self, forKey: .cid),
                                     try c.decode(WireSwarmOptions.self, forKey: .swarmOptions))
            case .swarmWhy:
                self = .swarmWhy(cid: try c.decode(Int.self, forKey: .cid),
                                 try c.decode(WireSwarmWhy.self, forKey: .swarmWhy))
            case .lock:
                self = .lock(cid: try c.decode(Int.self, forKey: .cid),
                             try c.decode(WireLockReply.self, forKey: .lock))
            case .landing:
                self = .landing(cid: try c.decode(Int.self, forKey: .cid),
                                try c.decode(WireLandingReply.self, forKey: .landing))
            case .bugReport:
                self = .bugReport(cid: try c.decode(Int.self, forKey: .cid),
                                  try c.decode(WireBugReport.self, forKey: .report))
            case .bookmarked:
                self = .bookmarked(cid: try c.decode(Int.self, forKey: .cid),
                                   try c.decode(WireBookmarked.self, forKey: .bookmarked))
            case .slashCommands:
                self = .slashCommands(cid: try c.decode(Int.self, forKey: .cid),
                                      try c.decode([WireSlashCommand].self, forKey: .commands))
            case .towerReply:
                self = .towerReply(cid: try c.decode(Int.self, forKey: .cid),
                                   try c.decode(TowerReply.self, forKey: .tower))
            case .imageSaved:
                self = .imageSaved(cid: try c.decode(Int.self, forKey: .cid),
                                   path: try c.decode(String.self, forKey: .path))
            case .briefConfirmed:
                self = .briefConfirmed(cid: try c.decode(Int.self, forKey: .cid),
                                       confirmed: try c.decode(Bool.self, forKey: .confirmed))
            case .briefWaiting:
                self = .briefWaiting(cid: try c.decode(Int.self, forKey: .cid),
                                     tellsTab: try c.decode(Bool.self, forKey: .tellsTab))
            case .accountChoices:
                self = .accountChoices(cid: try c.decode(Int.self, forKey: .cid),
                                       try c.decode(WireAccountChoices.self, forKey: .choices))
            case .accountSwitched:
                self = .accountSwitched(cid: try c.decode(Int.self, forKey: .cid),
                                        try c.decode(WireAccountSwitchResult.self, forKey: .switched))
            case .projectMoved:
                self = .projectMoved(cid: try c.decode(Int.self, forKey: .cid),
                                     try c.decode(WireProjectMoveResult.self, forKey: .moved))
            }
            return
        }
        self = .event(seq: try c.decode(Int.self, forKey: .seq),
                      try FleetEvent(from: decoder))
    }
}

public extension ServerFrame {
    /// The `cid` a reply answers, or nil for the two sequenced state frames. What `flightdeck raw`
    /// correlates on. A switch rather than a decode of `FleetSocket.CorrelatedFrame` so that a new
    /// reply case cannot compile until someone decides whether it is correlated.
    var correlationID: Int? {
        switch self {
        case .canvas(let cid, _): return cid
        case .peer(let cid, _): return cid
        case .snapshot, .event, .caughtUp: return nil
        case .ack(let cid), .err(let cid, _, _), .page(let cid, _), .newSessionOptions(let cid, _),
             .macEndpoints(let cid, _), .recentlyClosed(let cid, _), .conversations(let cid, _),
             .searchHits(let cid, _), .session(let cid, _), .sessionWorktree(let cid, _, _), .phoneRequest(let cid, _),
             .intakeDetail(let cid, _), .intakePlan(let cid, _), .intakeThread(let cid, _), .intakeReview(let cid, _), .intakeTasks(let cid, _), .archivedIntakes(let cid, _), .fileChunk(let cid, _), .hostList(let cid, _),
             .hostInfo(let cid, _), .delegateStarted(let cid, _), .delegateNotice(let cid, _),
             .delegateOutput(let cid, _, _, _), .delegateExit(let cid, _), .delegateRuns(let cid, _),
             .delegatePatch(let cid, _), .delegateApplied(let cid, _), .recipes(let cid, _),
             .recipeCheck(let cid, _), .hostDisk(let cid, _), .infraProgress(let cid, _),
             .infraMachine(let cid, _), .infraList(let cid, _, _, _), .infraDoctor(let cid, _), .infraDone(let cid),
             .infraBudget(let cid, _), .infraSeedKey(let cid, _), .accountChoices(let cid, _), .accountSwitched(let cid, _),
             .projectMoved(let cid, _), .swarmOptions(let cid, _), .swarmWhy(let cid, _), .lock(let cid, _), .landing(let cid, _), .bugReport(let cid, _), .bookmarked(let cid, _), .slashCommands(let cid, _), .imageSaved(let cid, _),
             .briefConfirmed(let cid, _), .briefWaiting(let cid, _), .towerReply(let cid, _):
            return cid
        }
    }
}
