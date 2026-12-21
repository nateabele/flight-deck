import FleetKit
import Foundation

/// Carries out a phone's answer to the dialog a session is blocked on.
///
/// The only type that knows a `SessionStore` and a transcript on this path — the role
/// `TimelineService` plays for history, split from it for the same reason it is split from the
/// store: each stays testable without the other, and the thing needing both is here.
///
/// **The answer path has no cache and must not have one.** The open call is re-derived from the
/// transcript on every answer. A `served` table would be faster and would fail the case this
/// service exists for: the user approves a dialog in the terminal, claude raises the next one
/// immediately, and the session **never leaves `waiting`** — so the phone's card can still be
/// showing the old dialog when a thumb comes down, and a cached entry would still match it.
/// The re-derivation does not match, because the new dialog is a different call.
///
/// `WireSession.openPromptCall` now pushes that supersede, so a phone should learn about it and
/// stop offering the old card. That reduces how often a stale answer is *sent*; it does not
/// make this check optional. A frame can be in flight, dropped, or applied by a client that
/// ignores the field, and this is the only thing standing between any of those and a keystroke
/// at a real terminal.
///
/// The *push* side (`pushedOpenPrompt`, `polledOpenPrompt`) does cache, keyed on the transcript
/// file's stamp rather than on the session — a different thing from the `served` table above,
/// and safe for the reason `derive(_:polled:)` gives.
///
/// The read is a tail — `tailRecords` records the overwhelmingly common time, widening (see
/// `maxTailRecords`) up to a handful of times only when a smaller read proves inconclusive —
/// done once per human tap, on the main queue, inline in `FleetService.apply`'s `.answerPrompt`
/// arm, which always answers synchronously (unlike `.newSession`, which always answers after
/// awaiting its tab's creation). That is a deliberate trade
/// against a cache and it is the cheaper of the two in the ordinary case: `TimelineService`
/// takes its read off the main actor because a *page* is parsed on every activity change, which
/// is two orders of magnitude more often and larger. A widened read is not cheap — see
/// `maxTailRecords` — but it stays rare: it only happens when the common case has already missed.
///
/// Changes no fleet state and emits no `FleetEvent`, exactly as `TimelineService` does not:
/// what the phone answered becomes visible through the status the agent writes and the
/// transcript it appends.
@MainActor
final class PromptService {
    private let store: SessionStore

    /// Test seam, in the shape and for the reason `TimelineService.reader` is one: the file
    /// read is the thing tests must substitute, and `@Sendable` and free of `self` so what
    /// crosses is a function value and two values, never the service or the store.
    ///
    /// **"Last records" means last *conversational* records, and `hasMore` is why that
    /// distinction is carried up here at all.** Claude Code interleaves its own bookkeeping
    /// lines — `last-prompt`, `custom-title`, `mode`, and others — into the same transcript
    /// file, and `ClaudeTimelineMapper` correctly maps every one of them to no items. A small
    /// fixed window can therefore land entirely on a run of bookkeeping and read as "nothing
    /// open" when a real dialog sits one line above it — not a one-time artifact: the same
    /// batch recurs for as long as a session sits idle. `TranscriptPager.page` already computes
    /// whether more history precedes the window it returned; `hasMore` carries that fact up so
    /// `openPrompt(inSession:)` can widen instead of trusting an empty read that had somewhere
    /// else to look. See the widen loop there.
    var tail: @Sendable (URL, Int) -> (lines: [SourceLine], hasMore: Bool) = { url, limit in
        let page = TranscriptPager.page(url: url, anchor: .latest, limit: limit)
        return (page?.lines ?? [], page?.hasMore ?? false)
    }

    /// How many records back to look, first.
    ///
    /// **Small on purpose, and almost always enough.** An open call is always among the last
    /// *conversational* records — claude cannot proceed past a dialog — so one would nearly
    /// always do. A handful is read so that a `tool_result` for an *earlier* call is inside the
    /// window and cannot make an already-answered call look open, which is the only way this
    /// can be wrong in the dangerous direction. What it is not proof against is a run of
    /// non-conversational bookkeeping lines crowding the real dialog out of the window — see
    /// `maxTailRecords` and the widen loop in `openPrompt(inSession:)`.
    nonisolated static let tailRecords = 8

    /// The window for a call the hook log NAMED, which may not be the newest open call. A
    /// parallel batch puts every call, then every answered call's result, after the named
    /// one, so the plain window can hold the batch's tail without its front.
    nonisolated static let namedTailRecords = 32

    /// The first window for every call open in the current turn, not only the newest. Wide, because
    /// a turn runs to hundreds of records; read once per dialog, not per tick.
    nonisolated static let pendingCallRecords = 256

    /// The hard ceiling the widen loop in `openPrompt(inSession:)` will not read past.
    ///
    /// A stop, not a suggestion: the loop must terminate fast on a hot path (every registry
    /// tick, per waiting session), and this is what bounds it when a transcript is nothing but
    /// bookkeeping all the way up — a malformed file, or a session old enough to predate the
    /// window entirely. Reached, or `hasMore` false first, and the answer is `"prompt_changed"`,
    /// exactly what a miss has always meant.
    ///
    /// **This number's own headroom is theoretical past roughly 1000 records on a typical
    /// transcript, not a promise of "always this cheap."** `TranscriptPager.backwards` reads in
    /// 512KB windows up to its own `maxScan` ceiling (`TimelineLimits.window * 16`, 8MB), and
    /// real Claude transcripts run several KB per raw line near the tail — so a `limit: 4096`
    /// request can force the pager to exhaust its whole byte budget without ever returning that
    /// many lines. `TranscriptPager` itself is the real limiter above that point; this constant
    /// only bounds how many *widen attempts* the loop below will make. The loop's own progress
    /// guard (`lines.count > previousCount`) is what keeps a session stuck at the pager's byte
    /// ceiling from paying for repeat widenings that cannot possibly return more.
    nonisolated static let maxTailRecords = 4096

    /// Where a `PromptLifecycleRecord` goes. A seam on the SINK rather than a `#if DEBUG`
    /// around the recording, for the reason `SessionStore.answerAbortSink` is one: the failure
    /// this exists for reproduces only on the installed Release build, so what gets recorded
    /// must be identical in both configurations and only the destination is replaced in a test.
    ///
    /// `PromptLifecycleObserver` files through this property too rather than owning a second
    /// one, so a dialog's whole life — opened on the push side, refused here — reads as one
    /// stream and a test substitutes one closure to see all of it.
    var lifecycleSink: (PromptLifecycleRecord) -> Void = PromptLifecycleLog.record

    /// The last answer the scheduled probe derived for each tab, keyed by the transcript it
    /// read and that file's stamp at the time. See `derive(_:polled:)`.
    private var derived: [UUID: Derived] = [:]

    private struct Derived {
        let url: URL
        let stamp: TranscriptStamp
        /// `AgentOpenPromptReader.auxiliaryStamp` at the time of the read.
        var auxiliary: String? = nil
        let result: Result<OpenPrompt, TimelineErrorCode>
    }

    /// Tabs with a widened read running off the main actor. At most one per tab: a
    /// transcript growing faster than an 8MB scan finishes must not stack scans up.
    private var widening: Set<UUID> = []

    /// Called on the main actor when an off-main widen lands an answer the last poll could
    /// not give. `FleetService` points this at `SessionStore.recommitStatuses`, so the answer
    /// reaches the wire now rather than on the next registry tick.
    var onPolledSettled: (() -> Void)?

    /// Where a widened scan runs. Concurrent because widens for different tabs are
    /// independent; `widening` already keeps one tab from having two.
    private static let widenQueue = DispatchQueue(
        label: "dev.flightdeck.prompt-widen", qos: .utility, attributes: .concurrent
    )

    /// When the claude process behind a tab started, or nil if unknown. A test seam: see
    /// `subagentHoldsOpenCall`.
    var agentStartedAt: (UUID) -> Date?

    init(store: SessionStore) {
        self.store = store
        pendingDialog = { [weak store] in store?.pendingDialog(for: $0) }
        agentStartedAt = { [weak store] id in
            guard let pid = store?.claudePID(of: id),
                  let micros = ProcessTree().startTime(of: pid) else { return nil }
            return Date(timeIntervalSince1970: TimeInterval(micros) / 1_000_000)
        }
    }

    /// Answer the dialog `session` is blocked on, if `call` still names it.
    ///
    /// Three refusals before anything is typed. `not_waiting` — nothing is blocked, so there
    /// is nothing to answer and a keystroke would land in the input bar. `unsupported_agent`
    /// — this build cannot type into that agent's terminal at all. `prompt_changed` — the
    /// newest unanswered call is not the one named, which covers both the user answering in
    /// the terminal and the agent having moved to its next dialog.
    ///
    /// Everything below this — the screen, the shape of the answer — is
    /// `SessionStore.answerPrompt`'s to refuse, and its code is forwarded verbatim. Splitting
    /// a check across two files is how the two drift, which is why the agent refusal here is
    /// `AgentAdapter.dialogDriver` — the *same question* the store asks, of the same object —
    /// plus `openPrompt`, which is this file's own half and is asked of the same adapter
    /// rather than hardcoded to one agent's transcript grammar.
    ///
    /// The three refusals themselves live in `openPrompt(inSession:)`, so a caller that needs
    /// to *see* the open dialog reads it through the same gauntlet this answers against — see
    /// that method for why it is not a second copy.
    func answer(
        session: UUID, agent: String?, call: String, answer: PromptAnswer, token: UUID,
        voice: Bool = false
    ) -> Result<Void, TimelineErrorCode> {
        let result = dispatchAnswer(session: session, agent: agent, call: call, answer: answer, token: token)
        // Wrapped rather than written at each `.success` below: the screen-derived path and the
        // transcript path both end an accepted answer, and both need the marker. A deny never
        // continues the agent's turn with the person's words, so it has nothing to condition.
        // `call` is the verified id: every success above compared it to the open prompt's.
        if voice, case .success = result, answer != .deny {
            voiceTurns.answered(tab: session, call: call, token: token)
        }
        return result
    }

    /// Writes the voice-turn marker for a spoken answer. Replaced in tests.
    var voiceTurns = VoiceTurnWriter()

    private func dispatchAnswer(
        session: UUID, agent: String?, call: String, answer: PromptAnswer, token: UUID
    ) -> Result<Void, TimelineErrorCode> {
        // **A dialog the Mac read off the screen has no transcript to be derived from**, so the
        // comparison below could only ever refuse it. Its call id is the screen's own
        // (`ScreenPromptID`), and the store re-reads the screen and compares THAT — the same
        // question, asked of the only thing that can answer it. Never a subagent's: a screen
        // dialog is the tab's own.
        if ScreenPromptID.isScreenDerived(call) {
            guard agent == nil else {
                record(session, sent: call, open: nil, code: "prompt_changed")
                return .failure("prompt_changed")
            }
            let outcome = store.answerScreenPrompt(call, with: answer, in: session, token: token)
            record(session, sent: call, open: store.openPromptCalls[session], code: outcome.errorCode)
            if let code = outcome.errorCode { return .failure(TimelineErrorCode(code)) }
            return .success(())
        }
        let derived: Result<OpenPrompt, TimelineErrorCode>
        if let agent, case .success(let read) = preflight(session),
           let vouched = read.reader.vouchedSubagentPrompt(inTranscriptAt: read.url, agent: agent) {
            // An agent whose own files say a subagent's call is a dialog (grok: the child's
            // unresolved `permission_requested`) needs no hook log to vouch for it. The reader
            // validates the id before it builds a path.
            derived = .success(vouched)
        } else if let agent {
            // Checked before any path is built: this id came off the wire.
            guard SubagentID.isValid(agent) else {
                record(session, sent: call, open: nil, code: "unknown_agent")
                return .failure("unknown_agent")
            }
            // A subagent's open call is only a dialog if the hook log named it; otherwise it
            // may be a running tool, and typing an answer would land in the wrong place.
            guard let dialog = pendingDialog(session), dialog.agentID == agent,
                  dialog.callID == call else {
                record(session, sent: call, open: nil, code: "prompt_changed")
                return .failure("prompt_changed")
            }
            switch preflight(session) {
            case .failure(let code): derived = .failure(code)
            case .success:
                derived = subagentOpenPrompt(session, agent: agent, named: call)
                    .map { .success($0) } ?? .failure("prompt_changed")
            }
        } else if let attributed = attributedSubagentPrompt(session) {
            // The dialog on screen is a subagent's, so a main-agent call cannot be what the
            // tap answers: the parent's derivation would offer whatever tool the main agent
            // has in flight, and Allow would land on the subagent's dialog — a different
            // command from the one the phone showed ("The Plan", 2026-10-09). The subagent's
            // call id never equals a main-agent call's, so this refuses `prompt_changed` and
            // logs the call that IS open.
            derived = .success(attributed.open)
        } else {
            let own = openPrompt(inSession: session)
            derived = namingMainAgentFront(session, own) ?? own
        }
        switch derived {
        case .failure(let code):
            // **The pairing the prompt log exists for, in the case that produces the report.**
            // A tap refused here reaches the phone as *"Your Mac has moved on from this"* with
            // nothing anywhere saying what this Mac thought was open instead — and `open=none`
            // is a different fault from `open=<some other call>`: the first is a Mac that has
            // no dialog at all while a phone draws one, the second is an ordinary race.
            record(session, sent: call, open: nil, code: code.code)
            return .failure(code)
        case .success(let open):
            // **The comparison this whole service exists for.** The derivation says what the
            // terminal is blocked on now; `call` says what the phone was showing when a thumb
            // came down. They are only the same dialog if they are the same call.
            guard open.callID == call else {
                record(session, sent: call, open: open.callID, code: "prompt_changed")
                return .failure("prompt_changed")
            }

            let outcome = store.answerPrompt(open, with: answer, in: session, token: token)
            // Accepted answers are recorded too, and that is not noise: without a line for the
            // tap that matched, a log holding no refusal cannot be told apart from one where
            // the tap never arrived at the Mac at all.
            record(session, sent: call, open: open.callID, code: outcome.errorCode)
            if let code = outcome.errorCode { return .failure(TimelineErrorCode(code)) }
            // The dialog is gone from the screen now. With a parallel batch the next call's
            // dialog is already up, and it must be named before this call's tool finishes.
            store.dialogAnswered(in: session, callID: open.callID)
            return .success(())
        }
    }

    private func record(_ session: UUID, sent: String, open: String?, code: String?) {
        lifecycleSink(PromptLifecycleRecord(
            session: session, event: .answer(sent: sent, open: open, code: code)
        ))
    }

    /// The same question `openPrompt` answers, asked the way the **push** side has to ask it:
    /// without waking anything up.
    ///
    /// Two callers, both of which run on a schedule rather than on a tap —
    /// `SessionStore.commitStatuses` on every registry tick, and `PromptLifecycleObserver` on
    /// every activity edge. The agent test runs FIRST and exists only to keep this free of
    /// side effects: `openPrompt` resolves the tab's transcript, and that resolution builds
    /// and memoizes the agent's adapter — for codex, a whole `CodexStack` with a runtime and
    /// an index watcher in it. Reporting what is on screen must never be the thing that brings
    /// one into existence.
    ///
    /// The refusal is the same string from the same property `openPrompt` would have returned,
    /// so nothing is decided differently here; only the order is.
    func pushedOpenPrompt(inSession session: UUID) -> Result<OpenPrompt, TimelineErrorCode> {
        if store.agent(of: session) == .codex {
            let open = store.status(for: session)?.activity == .waiting ? store.codexOpenPrompt(for: session) : nil
            offers[session] = open
            return open.map { .success($0) } ?? .failure("prompt_changed")
        }
        guard let agent = store.agent(of: session),
              agent.dialogDriver != nil,
              let reader = agent.openPromptReader
        else { return .failure("unsupported_agent") }
        // Never nil: an unpolled derive always settles inline.
        let result = attributingSubagents(session, derive(session, polled: false), polled: false)
            ?? .failure("prompt_changed")
        recordOffer(session, result, reader: reader)
        return result
    }

    /// `pushedOpenPrompt` for `SessionStore`'s registry tick, which must never block the main
    /// actor on a widened read. Nil means "not known yet": the first window missed, a wider
    /// read is running off the main actor, and `onPolledSettled` fires when it lands.
    func polledOpenPrompt(inSession session: UUID) -> Result<OpenPrompt, TimelineErrorCode>? {
        if store.agent(of: session) == .codex {
            let open = store.status(for: session)?.activity == .waiting ? store.codexOpenPrompt(for: session) : nil
            offers[session] = open
            return open.map { .success($0) } ?? .failure("prompt_changed")
        }
        guard let agent = store.agent(of: session),
              agent.dialogDriver != nil,
              let reader = agent.openPromptReader
        else { return .failure("unsupported_agent") }
        let result = attributingSubagents(session, derive(session, polled: true), polled: true)
        recordOffer(session, result, reader: reader)
        return result
    }

    /// The dialog the last push/poll derivation found for `session`, in words, when it must be
    /// SENT rather than derived on the phone — nil otherwise. Read by `SessionStore` straight
    /// after `openPromptProbe` succeeds, the way `openPromptAgent(inSession:)` is, so the id and
    /// the words come from one derivation and can never name two different calls.
    func offeredOpenPrompt(inSession session: UUID) -> OpenPrompt? { offers[session] }

    /// Written by every scheduled derivation, cleared by every one that does not qualify, so an
    /// entry never outlives the dialog it describes. See `offeredOpenPrompt(inSession:)`.
    private var offers: [UUID: OpenPrompt] = [:]

    /// **Only for a reader whose transcript cannot carry the dialog**
    /// (`AgentOpenPromptReader.transcriptCarriesOpenPrompt`). For claude and grok the phone
    /// derives the card from its own copy of the transcript, and sending the words as well
    /// would be two sources for one card that could disagree. A subagent's dialog is never
    /// offered either: it is read from the subagent's own file, which the phone fetches.
    private func recordOffer(
        _ session: UUID, _ result: Result<OpenPrompt, TimelineErrorCode>?,
        reader: any AgentOpenPromptReader
    ) {
        if !reader.transcriptCarriesOpenPrompt, case .success(let open)? = result,
           attributedAgents[session] == nil {
            offers[session] = open
        } else {
            offers[session] = nil
        }
    }

    /// The tab's own derivation missed. If the hook log named a subagent's call
    /// (`pendingDialog`) and that call is still unresolved in the subagent's file, THAT is the
    /// open prompt. If a subagent holds an open call the hook did not name, refuse
    /// `"subagent_prompt"` — never `answerless`, never an answerable call.
    ///
    /// **The failure this exists for (2026-10-05, "Flywheel Planning").** A background
    /// implementer subagent hit a Bash permission dialog. claude drew it in the parent's TUI and
    /// set the parent `waiting` / "permission prompt", but the `tool_use` went to
    /// `subagents/agent-<id>.jsonl`. The parent's transcript ended on a finished turn, so this
    /// refused `prompt_changed`, `answerless` fired five seconds later, and the Mac and phone
    /// both said "Still working (no response needed)" for 90 minutes over a dialog waiting on a
    /// human.
    ///
    /// **An open call alone is not a dialog.** A subagent mid-Bash has an unresolved `tool_use`
    /// too, and offering the phone Allow/Deny for a running tool would type into the wrong
    /// screen. Only a call the PermissionRequest hook NAMED is offered, which is what
    /// `pendingDialog` carries; every other open call stays the `"subagent_prompt"` refusal,
    /// which errs toward claude's own wording on screen.
    ///
    /// **A named subagent dialog is asked first, ahead of the tab's own derivation.** The
    /// parent keeps working while its subagent waits, and the tab reads `waiting` throughout,
    /// so the parent's derivation offers whatever tool the main agent has in flight — a running
    /// call, not a dialog. "The Plan" (2026-10-09) showed four of those in three minutes, and
    /// an Allow tap on one approved the subagent's dialog, a different command.
    ///
    /// **`polled`, the subagent folder is read off the main actor.** Listing it and stamping
    /// every file is a directory walk per waiting tab per registry tick — part of what filled
    /// the main thread with 65 tabs open (2026-10-14). The poll serves the last answer that
    /// walk gave and starts the next; see `polledSubagentHoldsOpenCall`. Either answer is a
    /// refusal, so a stale one can only ever be the wrong refusal for a tick, never an
    /// answerable call.
    private func attributingSubagents(
        _ session: UUID, _ result: Result<OpenPrompt, TimelineErrorCode>?, polled: Bool
    ) -> Result<OpenPrompt, TimelineErrorCode>? {
        if let attributed = attributedSubagentPrompt(session, cached: true) {
            attributedAgents[session] = attributed.agent
            return .success(attributed.open)
        }
        guard case .failure(let code)? = result, code.code == "prompt_changed" else {
            if case .success(let open)? = result { attributedAgents[session] = owningSubagent(session, open) }
            return namingMainAgentFront(session, result)
        }
        attributedAgents[session] = nil
        let holds = polled ? polledSubagentHoldsOpenCall(session) : subagentHoldsOpenCall(session)
        guard let holds else { return nil }
        return holds ? .failure("subagent_prompt") : result
    }

    /// The hook log's subagent dialog, confirmed still unresolved in that subagent's own file.
    /// Nil for a main-agent dialog, no dialog, or one the file has since answered.
    ///
    /// `cached` is the scheduled side's, for the reason `derive` has a cache and `answer` must
    /// not: a tap re-reads the file itself.
    private func attributedSubagentPrompt(
        _ session: UUID, cached: Bool = false
    ) -> (agent: String, open: OpenPrompt)? {
        guard let dialog = pendingDialog(session), let agent = dialog.agentID,
              let open = subagentOpenPrompt(session, agent: agent, named: dialog.callID, cached: cached)
        else { return nil }
        return (agent, open)
    }

    /// The main agent's dialog on screen, when the tab's own derivation found a newer call.
    ///
    /// The derivation takes the NEWEST open call. When the main agent makes several calls in
    /// one turn that each need permission, claude draws the oldest first, and the newest is
    /// queued behind it. The hook log's queue front names the one on screen; if that call is
    /// still open in the transcript, it wins. Otherwise the derivation stands: the front may be
    /// answered with its `PostToolUse` not yet read. The tail is read only on a mismatch, which
    /// a single dialog never has.
    private func namingMainAgentFront(
        _ session: UUID, _ result: Result<OpenPrompt, TimelineErrorCode>?
    ) -> Result<OpenPrompt, TimelineErrorCode>? {
        guard case .success(let open)? = result, let front = pendingDialog(session),
              front.agentID == nil, front.callID != open.callID,
              case .success(let read) = preflight(session),
              let named = read.reader.openPrompt(
                  inTranscriptTail: tail(read.url, Self.namedTailRecords).lines, named: front.callID)
        else { return result }
        return .success(named)
    }

    /// The subagent whose file held the call the last push/poll derivation returned. Written
    /// by `attributingSubagents`, read by `SessionStore` right after the probe succeeds.
    private var attributedAgents: [UUID: String] = [:]
    func openPromptAgent(inSession session: UUID) -> String? { attributedAgents[session] }

    /// The hook log's current dialog for a tab. A seam, like `agentStartedAt`.
    var pendingDialog: (UUID) -> PendingDialog?

    /// One window of the subagent's own file, read as `waiting`. Nil for an invalid id, a tab
    /// that is not waiting, or no transcript. The id is validated here too because it reaches
    /// a path; the wire edge refuses it first, but this is the layer that builds the path.
    ///
    /// **`cached`, an unchanged file is one `stat`, not a re-read.** While a subagent's dialog is
    /// named by the hook log, every registry tick asked this, and each ask paged the file's tail
    /// off disk and parsed it on the main actor (measured at ~4 ms per 2 Hz tick, ~1% of a core).
    /// The answer is a function of the file's bytes alone, and a new dialog or its answer is an
    /// append, so it is memoized on the file's stamp the way `derive` memoizes the parent's.
    /// The stamp is taken BEFORE the read, so an append racing the read leaves the entry on the
    /// older stamp and the next tick re-reads. A stamp that cannot be read is never cached.
    /// `answer` passes `false` and always reads: a tap is the one place a stale answer is not
    /// acceptable.
    private func subagentOpenPrompt(
        _ session: UUID, agent: String, named callID: String, cached: Bool = false
    ) -> OpenPrompt? {
        guard case .success(let read) = preflight(session),
              let file = read.reader.subagentTranscript(for: read.url, agent: agent) else { return nil }
        let stamp = TranscriptStamp(of: file)
        guard cached, let stamp else {
            subagentTails[session] = nil
            if let stamp, let started = agentStartedAt(session), stamp.modified < started { return nil }
            return read.reader.openPrompt(inSubagentTail: tail(file, Self.namedTailRecords).lines, named: callID)
        }
        if let hit = subagentTails[session], hit.url == file, hit.stamp == stamp, hit.callID == callID {
            return hit.open
        }
        // **A file last written before this claude process started holds no live dialog.** A
        // subagent killed mid-call (a quit, a crash) leaves its `tool_use` unresolved forever,
        // and the hook log's attribution now outlives a relaunch of the app (see
        // `HookEventWatcher`, "Dialogs across a relaunch"), so a restored attribution could
        // otherwise point at a dead process's call and offer Allow for a dialog no screen shows.
        // A live dialog's `tool_use` is that file's last write, so it is always newer than the
        // process. An unknown start time decides nothing and is not cached, the way
        // `scanSubagents` treats it.
        guard let started = agentStartedAt(session) else {
            return read.reader.openPrompt(inSubagentTail: tail(file, Self.namedTailRecords).lines, named: callID)
        }
        let open = stamp.modified < started
            ? nil : read.reader.openPrompt(inSubagentTail: tail(file, Self.namedTailRecords).lines, named: callID)
        subagentTails[session] = SubagentTail(url: file, stamp: stamp, callID: callID, open: open)
        return open
    }

    /// The last `subagentOpenPrompt` answer per tab, for the one subagent file the hook log is
    /// naming. One entry per tab: the dialog moves to another subagent's file rarely, and a
    /// replaced entry is one re-read. Dropped with `derived` when the tab stops waiting.
    private var subagentTails: [UUID: SubagentTail] = [:]

    private struct SubagentTail {
        let url: URL
        let stamp: TranscriptStamp
        /// The call asked for: the answer is a function of the file AND the named call.
        let callID: String
        let open: OpenPrompt?
    }

    /// The subagent the tab's own derivation took its open call from, if any — grok's reader
    /// finds a child's card itself (`AgentOpenPromptReader.owningSubagent`), where claude's is
    /// attributed through the hook log above.
    private func owningSubagent(_ session: UUID, _ open: OpenPrompt) -> String? {
        guard case .success(let read) = preflight(session) else { return nil }
        return read.reader.owningSubagent(of: open, inTranscriptAt: read.url)
    }

    /// Per-tab, per-file answers for `subagentHoldsOpenCall`, keyed on each file's stamp the
    /// way `derived` is keyed on the parent's, so a file that has not changed is one `stat`.
    /// Rebuilt on every pass from the files that pass looked at, and dropped with `derived`
    /// when the tab stops waiting, so it never outgrows the subagents currently in play.
    private var subagentScans: [UUID: [URL: (stamp: TranscriptStamp, open: Bool)]] = [:]

    /// Whether any subagent transcript the tab's current claude process has written ends on an
    /// unresolved call.
    ///
    /// Files last written before that process started are skipped: a subagent killed mid-call
    /// by an earlier process (a quit, a crash, a network drop) leaves its `tool_use` unresolved
    /// forever. In the live conversation that prompted this, 2 of 237 subagent files ended on an
    /// open call, and both were live. If the start time is unknown, every file is considered,
    /// which can only withhold `answerless`, never assert it.
    ///
    /// Each file gets one `tailRecords` window and no widen. A subagent file holds none of the
    /// bookkeeping lines that crowd the parent's tail, so its open call is its last record.
    private func subagentHoldsOpenCall(_ session: UUID) -> Bool {
        guard case .success(let read) = preflight(session),
              let scans = Self.scanSubagents(read, since: agentStartedAt(session),
                                             previous: subagentScans[session] ?? [:], tail: tail)
        else { return false }
        subagentScans[session] = scans
        return scans.values.contains { $0.open }
    }

    /// `subagentHoldsOpenCall` for the registry tick: the walk runs on `subagentScanQueue` and
    /// this returns the answer the last one gave, nil before there has been one. A walk that
    /// lands a different answer fires `onPolledSettled`, so the change reaches the wire
    /// without waiting a tick; one that lands the same answer fires nothing, or every poll
    /// would schedule the next.
    private func polledSubagentHoldsOpenCall(_ session: UUID) -> Bool? {
        let known = subagentScans[session].map { $0.values.contains { $0.open } }
        guard !subagentScanning.contains(session),
              case .success(let read) = preflight(session) else { return known }
        // No folder, no subagents: answered here with the one `stat`, which is most tabs, and
        // which keeps a tab that never ran one from waiting a round trip for a known "no".
        guard let dir = read.reader.subagentTranscripts(for: read.url),
              FileManager.default.fileExists(atPath: dir.path) else {
            subagentScans[session] = [:]
            return false
        }
        subagentScanning.insert(session)
        let since = agentStartedAt(session), previous = subagentScans[session] ?? [:]
        let tail = self.tail
        Self.subagentScanQueue.async { [weak self] in
            let scans = Self.scanSubagents(read, since: since, previous: previous, tail: tail) ?? [:]
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.subagentScanning.remove(session)
                    // A tab that stopped waiting meanwhile had its entry dropped by `derive`;
                    // writing this back would serve it as the next episode's first answer.
                    guard self.store.status(for: session)?.activity == .waiting else { return }
                    self.subagentScans[session] = scans
                    if scans.values.contains(where: { $0.open }) != known { self.onPolledSettled?() }
                }
            }
        }
        return known
    }

    /// Tabs with a subagent walk running on `subagentScanQueue`. At most one per tab.
    private var subagentScanning: Set<UUID> = []

    /// Serial: the walks are many small reads, and 65 tabs' worth at once would only contend.
    private static let subagentScanQueue = DispatchQueue(
        label: "dev.flightdeck.prompt-subagents", qos: .utility
    )

    /// The walk itself, free of `self` so it can run anywhere: every `jsonl` in the subagent
    /// folder written since `since`, re-reading only those whose stamp moved from `previous`.
    /// Nil when there is no folder to read.
    ///
    /// Not an early return on the first open file: every live file's stamp is recorded, so the
    /// next walk re-reads only the files that changed.
    private nonisolated static func scanSubagents(
        _ read: TranscriptRead, since: Date?,
        previous: [URL: (stamp: TranscriptStamp, open: Bool)],
        tail: @Sendable (URL, Int) -> (lines: [SourceLine], hasMore: Bool)
    ) -> [URL: (stamp: TranscriptStamp, open: Bool)]? {
        guard let dir = read.reader.subagentTranscripts(for: read.url),
              let files = try? FileManager.default.contentsOfDirectory(
                  at: dir, includingPropertiesForKeys: nil
              )
        else { return nil }
        var scans: [URL: (stamp: TranscriptStamp, open: Bool)] = [:]
        for file in files where file.pathExtension == "jsonl" {
            guard let stamp = TranscriptStamp(of: file) else { continue }
            if let since, stamp.modified < since { continue }
            if let hit = previous[file], hit.stamp == stamp {
                scans[file] = hit
                continue
            }
            let lines = tail(file, tailRecords).lines
            scans[file] = (stamp, read.reader.openPrompt(inSubagentTail: lines) != nil)
        }
        return scans
    }

    /// The scheduled side's read, cached on the transcript's stamp.
    ///
    /// **Why a cache is safe here when `answer` must never have one.** The `served` table the
    /// type doc rules out is keyed on the *session*, and a session's open dialog changes with
    /// the session still `waiting`. This is keyed on the *file*: claude writes the next
    /// dialog's `tool_use` when it raises it (see `ClaudeOpenCall`), so a new dialog is an
    /// append, an append moves the stamp, and a moved stamp is a fresh derivation. What the
    /// cache skips is only the re-read of bytes that have not changed, whose answer cannot
    /// have either. `answer` still re-derives inline regardless — a tap is the one place a
    /// microsecond-old answer is not good enough.
    ///
    /// **The failure this exists for (2026-10-05):** a tab `waiting` on a dialog that never
    /// reached its transcript has nothing to find, so every tick widened to the pager's scan
    /// ceiling — a whole 7MB transcript, twice, every 500ms, on the main actor — and Flight
    /// Deck sat at 112% CPU for as long as the tab stayed `waiting`. That tab now costs one
    /// `stat` a tick.
    ///
    /// When `polled`, only the first window is read inline (the common case, and the one that
    /// keeps a freshly blocked tab's card from arriving a poll late); a widen goes to
    /// `widenQueue`. While one is in flight the last answer is served, so neither a stuck
    /// episode nor an open card is reset by a transcript that keeps growing under it — but never
    /// a call that may have been answered. See `lastAnswer`.
    private func derive(_ session: UUID, polled: Bool) -> Result<OpenPrompt, TimelineErrorCode>? {
        // Entries for tabs no longer waiting are dead weight and, worse, would be served as a
        // stale refusal at the start of the tab's next episode.
        derived = derived.filter { store.status(for: $0.key)?.activity == .waiting }
        subagentScans = subagentScans.filter { store.status(for: $0.key)?.activity == .waiting }
        subagentTails = subagentTails.filter { store.status(for: $0.key)?.activity == .waiting }
        attributedAgents = attributedAgents.filter { store.status(for: $0.key)?.activity == .waiting }
        offers = offers.filter { store.status(for: $0.key)?.activity == .waiting }
        let read: TranscriptRead
        switch preflight(session) {
        case .failure(let code): return .failure(code)
        case .success(let r): read = r
        }
        // **Never cached for a reader whose dialog is not in the transcript.** The stamp below
        // is a sound key only because a new dialog is an append to that file; agy raises its
        // next dialog in its step store, and an approval answered at the keyboard can be
        // followed by the next dialog before the transcript moves — the cache would then serve
        // the superseded call, and the phone would keep a card the Mac has left. `scan` reads
        // once and never widens for such a reader, so the uncached read is one bounded look.
        guard read.reader.transcriptCarriesOpenPrompt else {
            return Self.scanToEnd(read, tail: tail)
        }
        // Taken BEFORE the read, so an append racing the read leaves the entry keyed on the
        // older stamp and the next tick re-derives — the safe direction.
        guard let stamp = TranscriptStamp(of: read.url) else {
            // Nothing on disk to key on (not written yet). The pager reads nothing for a
            // missing file, so the uncached derivation is as cheap as a cache hit.
            return Self.scanToEnd(read, tail: tail)
        }
        // The reader's other inputs, taken before the read for the stamp's reason.
        let auxiliary = read.reader.auxiliaryStamp(forTranscriptAt: read.url)
        if let hit = derived[session], hit.url == read.url, hit.stamp == stamp, hit.auxiliary == auxiliary {
            return hit.result
        }
        if !polled {
            let result = Self.scanToEnd(read, tail: tail)
            derived[session] = Derived(url: read.url, stamp: stamp, auxiliary: auxiliary, result: result)
            return result
        }
        if widening.contains(session) { return lastAnswer(session, read) }
        switch Self.scan(read, tail: tail, reads: 1) {
        case .settled(let result):
            derived[session] = Derived(url: read.url, stamp: stamp, auxiliary: auxiliary, result: result)
            return result
        case .needsWider(let step):
            let last = lastAnswer(session, read)
            widen(session, read, stamp: stamp, auxiliary: auxiliary, from: step)
            return last
        }
    }

    /// What to say while a widen is in flight: the last answer, unless it named a call the
    /// newest records mention.
    ///
    /// **A question left open collects records behind it.** Background agents finish and claude
    /// writes `queue-operation`, `pr-link` and the like after the open call, until the first
    /// window no longer holds it. Saying "not known yet" there put `noPrompt` on the wire for a
    /// tick, so the phone's card went away and came back on every such append.
    ///
    /// A call that has been answered has its result among the newest records, and any mention of
    /// the id at all is treated as that: nil, as before. What gets past is an answer with a whole
    /// window of records after it, for the moment the widen takes, and a tap in that moment is
    /// still refused, because `answer` re-derives.
    private func lastAnswer(
        _ session: UUID, _ read: TranscriptRead
    ) -> Result<OpenPrompt, TimelineErrorCode>? {
        guard let last = derived[session] else { return nil }
        guard case .success(let open) = last.result else { return last.result }
        guard last.url == read.url,
              !tail(read.url, Self.tailRecords).lines.contains(where: { $0.text.contains(open.callID) })
        else { return nil }
        return last.result
    }

    private func widen(
        _ session: UUID, _ read: TranscriptRead, stamp: TranscriptStamp, auxiliary: String?,
        from step: WidenStep
    ) {
        widening.insert(session)
        let tail = self.tail
        Self.widenQueue.async { [weak self] in
            let result = Self.scanToEnd(read, tail: tail, from: step)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.widening.remove(session)
                    self.derived[session] = Derived(url: read.url, stamp: stamp, auxiliary: auxiliary,
                                                    result: result)
                    self.onPolledSettled?()
                }
            }
        }
    }

    /// What `session` is blocked on right now, or why nothing here can be answered.
    ///
    /// **Split out of `answer` rather than copied for it.** The answer path and any reader of
    /// the open dialog must agree on all four questions below — is the tab there, is it
    /// waiting, can this build drive and read its agent, and does it have a transcript — and
    /// two copies of that sequence would drift the first time one of them gained a case. The
    /// call-id comparison deliberately stays in `answer`: it is a fact about what the *client*
    /// was looking at, not about what the terminal is blocked on, and a reader has nothing to
    /// compare against.
    ///
    /// Every code returned here is one `answer` has always returned, in the order it has
    /// always returned them.
    func openPrompt(inSession session: UUID) -> Result<OpenPrompt, TimelineErrorCode> {
        if store.agent(of: session) == .codex {
            let open = store.status(for: session)?.activity == .waiting ? store.codexOpenPrompt(for: session) : nil
            offers[session] = open
            return open.map { .success($0) } ?? .failure("prompt_changed")
        }
        return preflight(session).flatMap { Self.scanToEnd($0, tail: tail) }
    }

    /// What `AgentOpenPromptReader.pendingCalls` finds for the permission dialog `open`. Empty when
    /// the calls cannot be read.
    func pendingCalls(for open: OpenPrompt, inSession session: UUID) -> [PendingToolCall] {
        guard case .success(let read) = preflight(session) else { return [] }
        var limit = Self.pendingCallRecords
        while true {
            let (lines, hasMore) = tail(read.url, limit)
            if let calls = read.reader.pendingCalls(for: open, inTranscriptAt: read.url, tail: lines) { return calls }
            guard hasMore, limit < Self.maxTailRecords else { return [] }
            limit = min(limit * 8, Self.maxTailRecords)
        }
    }

    /// Everything `openPrompt` decides before reading a byte, split out so the scheduled
    /// probe (`derive`) asks the same four questions in the same order and only then decides
    /// whether the read itself can be skipped or moved off the main actor.
    private func preflight(_ session: UUID) -> Result<TranscriptRead, TimelineErrorCode> {
        // Resolved once, up front. A tab closed between the tap and here is the ordinary case,
        // not an edge one — the same ruling `TimelineService.page` makes.
        let source = store.timelineSource(of: session)
        if case .unknownSession = source { return .failure("unknown_session") }
        // Checked before any read, because it is the answer most of the time and costs
        // nothing. `OpenPrompt.find` gates on it too and `SessionStore.answerPrompt` gates on
        // it again — a client is not trusted, and neither is a caller — but refusing here is
        // what keeps `not_waiting` distinguishable from `prompt_changed`, which are different
        // sentences on the phone.
        let activity = store.status(for: session)?.activity
        guard activity == .waiting else { return .failure("not_waiting") }

        // **Two facts that were one line for too long.** This used to read `guard case
        // .file(.claude, let url) = source else { return .failure("prompt_changed") }`, so a
        // codex tab — which has a perfectly real `.file(.codex, url)` — was told
        // `prompt_changed`, which the phone renders as "Your Mac has moved on from this."
        // That is untrue, it reads as transient, and it invites a retry that can never
        // succeed: the exact reasoning `submitPrompt` gives for putting its agent test before
        // its status test.
        //
        // Asked of the agent rather than of the source's shape, so a tab with no transcript
        // is not quietly exempted from the question — `.noTranscript` names no agent, and it
        // is the shape a codex sign-in tab has.
        //
        // **Two capabilities, and both are needed here.** Driving a dialog needs a screen
        // grammar (`dialogDriver`); knowing WHICH dialog is on screen needs a transcript
        // grammar (`openPrompt`), and an agent can have either without the other. Codex is
        // exactly that: its approval list is drivable, and it writes nothing to its rollout
        // when the list goes up, so there is no call id for a phone's tap to be checked
        // against. Asking only the first would answer such a tab `prompt_changed` two lines
        // below — *"Your Mac has moved on from this."* for a dialog this build cannot see at
        // all — which is the defect §4.2 of the audit records, through the other door.
        guard let agent = store.agent(of: session),
              agent.dialogDriver != nil,
              let reader = agent.openPromptReader
        else { return .failure("unsupported_agent") }
        // Whatever is left is a tab this Mac can drive AND read, but that has nothing to read
        // *from*: no transcript at all. `prompt_changed` is right for it, and is the only
        // thing that code now means.
        guard case .file(_, let url) = source else { return .failure("prompt_changed") }
        return .success(TranscriptRead(url: url, reader: reader, activity: activity))
    }

    /// The inputs `scan` needs, and nothing that lives on the main actor — which is what lets
    /// a widened read be handed to a background queue whole.
    struct TranscriptRead: Sendable {
        let url: URL
        let reader: any AgentOpenPromptReader
        let activity: SessionActivity?
    }

    /// Where the widen loop is up to: the next `limit` to ask for, and how many lines the
    /// last read returned (`-1` before any read). A value, so a loop paused on the main actor
    /// can be resumed on another queue exactly where it stopped.
    struct WidenStep: Sendable, Equatable {
        var limit: Int
        var previousCount: Int
        static let first = WidenStep(limit: max(1, tailRecords), previousCount: -1)
    }

    enum ScanOutcome: Sendable {
        case settled(Result<OpenPrompt, TimelineErrorCode>)
        /// `reads` ran out before the loop did; resume from this step.
        case needsWider(WidenStep)
    }

    /// **A bounded widen-retry, not a bigger constant.** `Self.tailRecords` finds the open
    /// call the overwhelmingly common time, so the loop starts there and its body runs once
    /// in the ordinary case. But Claude Code interleaves non-conversational bookkeeping
    /// lines into the same transcript file — `last-prompt`, `custom-title`, `mode`, and
    /// others seen in practice, with no promise that list is exhaustive or that a batch of
    /// them is a one-time artifact rather than something that recurs for as long as a
    /// session sits idle — and `ClaudeTimelineMapper` correctly maps every one of them to no
    /// items. A small fixed window can land entirely on such a run and read as "nothing
    /// open" while a real dialog sits just outside it. Rather than guess a bigger constant
    /// and bet against internals this build does not control, each read's own `hasMore`
    /// says whether more history precedes the window just read — "nothing found, but more
    /// exists above" is the signal to look further, not a name for what pushed the dialog
    /// out. `Self.maxTailRecords` is the hard stop: reached, or `hasMore` false, and the
    /// answer is `"prompt_changed"` — exactly what a miss has always meant, never worse.
    ///
    /// `previousCount` is a second, cheaper stop than the record-count ceiling alone. A wider
    /// read is always a superset of a narrower one — `TranscriptPager` only ever extends
    /// backwards from the same anchor — so if a bigger `limit` came back with the same
    /// number of lines as the last attempt, the file itself has run out before the requested
    /// count did (see `maxTailRecords`'s own doc comment: `TranscriptPager`'s byte-scan
    /// ceiling, not this loop's record ceiling, is what actually limits a real transcript).
    /// Widening again in that state cannot possibly find more, only pay for another full
    /// scan of the same bytes — exactly the sustained cost a multi-hour `answerless` episode,
    /// probed on every registry tick, cannot afford to repeat.
    ///
    /// `nonisolated` and static, so the same loop runs inline for a tap and off the main
    /// actor for a scheduled widen — one copy, not two that drift. `reads` caps how many
    /// reads this call performs: `nil` runs the loop to its end, `1` reads the first window
    /// only and hands back the step to resume from.
    nonisolated static func scan(
        _ read: TranscriptRead,
        tail: (URL, Int) -> (lines: [SourceLine], hasMore: Bool),
        from start: WidenStep = .first,
        reads: Int? = nil
    ) -> ScanOutcome {
        var step = start
        var performed = 0
        while true {
            let (lines, hasMore) = tail(read.url, step.limit)
            performed += 1
            if let open = read.reader.openPrompt(inTranscriptAt: read.url, tail: lines, activity: read.activity) {
                return .settled(.success(open))
            }
            // A reader whose dialog is never a transcript record has nothing a wider window
            // could find (see `transcriptCarriesOpenPrompt`): one look, and its answer stands.
            guard read.reader.transcriptCarriesOpenPrompt,
                  hasMore, step.limit < maxTailRecords, lines.count > step.previousCount
            else { return .settled(.failure("prompt_changed")) }
            step = WidenStep(limit: step.limit * 8, previousCount: lines.count)
            if let reads, performed >= reads { return .needsWider(step) }
        }
    }

    /// `scan` with no read budget, which therefore always settles.
    nonisolated static func scanToEnd(
        _ read: TranscriptRead, tail: (URL, Int) -> (lines: [SourceLine], hasMore: Bool),
        from start: WidenStep = .first
    ) -> Result<OpenPrompt, TimelineErrorCode> {
        guard case .settled(let result) = scan(read, tail: tail, from: start)
        else { preconditionFailure("an unbudgeted scan always settles") }
        return result
    }
}

/// A transcript's identity and extent, from one `stat`: what the scheduled probe keys its
/// cache on. The inode catches a file replaced rather than appended to; size and the
/// nanosecond mtime catch every append. `stat` rather than `URL.resourceValues`, which
/// caches on the URL object and can answer with the value from an earlier look.
struct TranscriptStamp: Equatable, Sendable {
    let device: Int32
    let inode: UInt64
    let size: Int64
    let mtimeSeconds: Int
    let mtimeNanoseconds: Int

    /// From numbers already in hand, such as a `getattrlistbulk` listing (`DirectoryStamps`),
    /// which carries the same five a `stat` does and so compares equal to `init?(of:)`.
    init(device: Int32, inode: UInt64, size: Int64, mtimeSeconds: Int, mtimeNanoseconds: Int) {
        self.device = device
        self.inode = inode
        self.size = size
        self.mtimeSeconds = mtimeSeconds
        self.mtimeNanoseconds = mtimeNanoseconds
    }

    init?(of url: URL) {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        mtimeSeconds = info.st_mtimespec.tv_sec
        mtimeNanoseconds = info.st_mtimespec.tv_nsec
    }

    /// The mtime as a `Date`, for comparing against a process start.
    var modified: Date {
        Date(timeIntervalSince1970: TimeInterval(mtimeSeconds)
            + TimeInterval(mtimeNanoseconds) / 1_000_000_000)
    }
}

extension TimelineErrorCode {
    /// A code built at runtime rather than written as a literal. `ExpressibleByStringLiteral`
    /// covers every call site in `TimelineService`; this covers the one place a code arrives
    /// from `SessionStore.AnswerDispatch` as a `String`.
    init(_ code: String) { self.init(stringLiteral: code) }
}
