import FleetKit
import Foundation

/// Everything the Mac does about plan gates: find them, describe them, act on them.
///
/// **Polled rather than pushed, because there is nothing to push.** A blocking
/// `PermissionRequest` hook writes a registry file and then waits; nothing signals Flight
/// Deck. The poll is a directory read of a handful of small files, and the cost is bounded by
/// caching the plan per call id — see `planFetchCount` in the tests.
///
/// **The plan is fetched once per gate.** A gate can stay open for four days; the plan behind
/// one call id cannot change, because a revision is a *new* `ExitPlanMode` call with a new id.
@MainActor
final class PlanGateService {

    struct Gate {
        /// Where the gate lives, and so how it is answered.
        enum Source {
            /// A Plannotator server, spoken to over HTTP.
            case plannotator(PlannotatorRegistry.Entry)
            /// grok's plan overlay, answered by key (`GrokPlanDriver`).
            case grok
        }

        let source: Source
        let startedAt: String
        let callID: String
        let plan: String
        let blocks: PlanBlocks
        var annotationCount: Int
        /// What this Mac itself posted, for when the gate's store cannot be read at resolve
        /// time — see `resolve`.
        var posted: [PlanFeedback.Comment] = []
    }

    /// Test seams, in the shape `PromptService.tail` is one.
    var registryDirectory: URL = PlannotatorRegistry.defaultDirectory
    var isAlive: (pid_t) -> Bool = PlannotatorRegistry.processIsAlive
    var parentOf: (pid_t) -> pid_t? = PlannotatorRegistry.parentProcess
    var makeClient: (Int) -> PlanGateClient = { PlanGateClient(port: $0) }
    /// The `ExitPlanMode` call id for a session, from the transcript. Injected rather than
    /// reached for, so this class needs neither a store nor a pager.
    ///
    /// `async` because the production lookup reads and parses the transcript, which it does
    /// off the main actor.
    var callID: (UUID) async -> String?
    /// A cheap fingerprint of the session's transcript. `callID` is re-asked only when it, or
    /// the registry entry, changes; `nil` (the default) means "cannot tell" and is never cached.
    var transcriptStamp: (UUID) -> ClaudeOpenPlanGate.Stamp? = { _ in nil }
    /// A grok session's `updates.jsonl`, nil for any other agent. grok raises a plan review as an
    /// open `exit_plan_mode` call with no Plannotator behind it, so this is its half of what
    /// `registryDirectory` and `callID` are for claude.
    var grokTranscript: (UUID) -> URL? = { _ in nil }
    /// Answers a grok plan overlay by key. A seam so this class needs no terminal.
    var grokDrive: (UUID, GrokPlanDriver.Action) async -> Result<Void, TimelineErrorCode> = { _, _ in
        .failure("unsupported_agent")
    }
    /// The `claude` pid backing a session.
    var pid: (UUID) -> pid_t?
    /// Every session this Mac knows.
    var sessions: () -> [UUID]

    private var gates: [UUID: Gate] = [:]
    private var resolvedTokens: [UUID: [UUID]] = [:]
    /// Comment tokens already posted, per session — `resolvedTokens`' twin, and spec §6 asks
    /// for both: *"`token` gives the same idempotency `answeredPromptTokens` gives
    /// `prompt.answer`"*, for `plan.annotate` as much as for `plan.resolve`. Nothing retries a
    /// command today (`FleetModel.sendPrompt` is at-most-once), so this changes no behaviour
    /// now — it is what stops the day someone adds a retry layer from silently double-posting
    /// every comment, and what stops the parameter from reading as implemented while being
    /// dropped on the floor.
    private var annotatedTokens: [UUID: Set<UUID>] = [:]
    /// Call ids this Mac has already resolved. The Plannotator hook sleeps for a beat before
    /// its server stops, so the registry file backing a gate we just resolved can outlive the
    /// resolve by ~1.5s — long enough for the next poll to see it as still open. A tombstone
    /// stops that poll from re-fetching a plan and re-opening a gate the phone already closed.
    private var resolvedCallIDs: Set<String> = []
    /// Single-flight guard: two overlapping `refresh()` calls (a slow poll and the next timer
    /// firing before it returns) must not both decide the same new gate needs fetching. The
    /// second call is dropped rather than queued — the next timer tick will simply try again.
    private var isRefreshing = false
    /// The last `callID` answer per session, hits and misses alike. A stale registry entry
    /// (process alive, every `ExitPlanMode` already answered) otherwise re-reads the whole
    /// transcript on every poll to learn "nothing open" again.
    private var callMemo: [UUID: CallMemo] = [:]
    /// The last grok read per session, keyed on the transcript's stamp, so an idle grok tab costs
    /// a `stat` per poll rather than a tail parse.
    private var grokMemo: [UUID: (stamp: ClaudeOpenPlanGate.Stamp, open: GrokPlanGate.Open?)] = [:]

    private struct CallMemo {
        let pid: pid_t
        let startedAt: String
        let stamp: ClaudeOpenPlanGate.Stamp
        let call: String?
    }

    init(callID: @escaping (UUID) async -> String?,
         pid: @escaping (UUID) -> pid_t?,
         sessions: @escaping () -> [UUID]) {
        self.callID = callID
        self.pid = pid
        self.sessions = sessions
    }

    /// Re-read the registry. Gates that vanished are dropped; new ones have their plan
    /// fetched exactly once.
    ///
    /// This class is reentrant during the `await` below — an `annotate` or `resolve` call for
    /// a session this refresh already decided to keep can run while a *different* session's
    /// plan is still being fetched. So gates that need no fetch are never touched, and each
    /// freshly-fetched gate is written into `gates` one key at a time as its fetch completes,
    /// rather than assembled into a separate dictionary and swapped in at the end — a wholesale
    /// swap would silently undo whatever `annotate`/`resolve` mutated on another session while
    /// this refresh was suspended fetching.
    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        let live = PlannotatorRegistry.planGates(
            in: registryDirectory, isAlive: isAlive, parentOf: parentOf
        )

        var toFetch: [(session: UUID, entry: PlannotatorRegistry.Entry, call: String)] = []
        var keep: Set<UUID> = []

        var grokOpen: [UUID: GrokPlanGate.Open] = [:]

        for session in sessions() {
            if let transcript = grokTranscript(session) {
                if let open = await grokGate(session, transcript: transcript) { grokOpen[session] = open }
                continue
            }
            guard let claudePID = pid(session), let entry = live[claudePID] else { continue }
            guard let call = await openCall(for: session, entry: entry) else { continue }
            // Resolved and tombstoned: do not resurrect it just because the registry file is
            // still on disk.
            if resolvedCallIDs.contains(call) { continue }
            // Already held, and the call has not moved: keep it, plan and all — no fetch, no
            // touch, so nothing here can race a concurrent mutation on this session.
            if let existing = gates[session], existing.callID == call,
               case .plannotator(let held) = existing.source, held.pid == entry.pid {
                keep.insert(session)
                continue
            }
            toFetch.append((session, entry, call))
        }

        // Drop gates for sessions no longer live or eligible. The scan above can suspend in
        // `openCall`, but only `refresh` (single-flight) ever adds a gate and each session's
        // `gates[session]` read follows its own await, so a concurrent `resolve` can only have
        // removed what this would drop anyway.
        let wanted = keep.union(toFetch.map(\.session)).union(grokOpen.keys)
        for session in gates.keys where !wanted.contains(session) {
            gates[session] = nil
        }
        let sessionsNow = Set(sessions())
        for session in callMemo.keys where !sessionsNow.contains(session) || live[pid(session) ?? 0] == nil {
            callMemo[session] = nil
        }

        for (session, open) in grokOpen {
            // Resolved by this Mac a moment ago: the transcript may not have closed the call yet.
            if resolvedCallIDs.contains(open.callID) { gates[session] = nil; continue }
            // Held already with the call unmoved: left alone, annotation count and all.
            if let existing = gates[session], existing.callID == open.callID { continue }
            gates[session] = Gate(source: .grok, startedAt: open.startedAt, callID: open.callID,
                                 plan: open.plan, blocks: PlanBlocks.split(open.plan), annotationCount: 0)
        }

        for (session, entry, call) in toFetch {
            // A session lands here either brand new (nothing to clear) or because its call
            // id/pid moved on from what `gates[session]` still holds — a superseded gate. On
            // any failure below, that old entry must not keep being projected as though it
            // were still the live one: clear it rather than `continue` past it.
            guard let plan = await makeClient(entry.port).plan() else {
                gates[session] = nil
                continue
            }
            // Re-check after the await: this call may have been resolved (and tombstoned)
            // while its plan was in flight. Same reasoning — whatever is in `gates[session]`
            // is stale either way, so clear it rather than leave it standing.
            if resolvedCallIDs.contains(call) {
                gates[session] = nil
                continue
            }
            gates[session] = Gate(source: .plannotator(entry), startedAt: entry.startedAt, callID: call,
                                 plan: plan, blocks: PlanBlocks.split(plan), annotationCount: 0)
        }
    }

    /// `GrokPlanGate.open`, memoized on the transcript's stamp; read before the scan so an append
    /// that lands mid-scan is seen on the next poll.
    private func grokGate(_ session: UUID, transcript: URL) async -> GrokPlanGate.Open? {
        let stamp = ClaudeOpenPlanGate.Stamp(of: transcript)
        if let stamp, let memo = grokMemo[session], memo.stamp == stamp { return memo.open }
        let open = await GrokPlanGate.open(transcriptAt: transcript)
        grokMemo[session] = stamp.map { ($0, open) }
        return open
    }

    /// `callID(session)`, memoized on the registry entry and the transcript's stamp. The stamp is
    /// read *before* the scan, so an append that lands mid-scan changes it and is rescanned on
    /// the next poll rather than being papered over.
    private func openCall(for session: UUID, entry: PlannotatorRegistry.Entry) async -> String? {
        let stamp = transcriptStamp(session)
        if let stamp, let memo = callMemo[session], memo.stamp == stamp,
           memo.pid == entry.pid, memo.startedAt == entry.startedAt {
            return memo.call
        }
        let call = await callID(session)
        if let stamp {
            callMemo[session] = CallMemo(pid: entry.pid, startedAt: entry.startedAt,
                                         stamp: stamp, call: call)
        } else {
            callMemo[session] = nil
        }
        return call
    }

    func gate(for session: UUID) -> WirePlanGate? {
        guard let gate = gates[session] else { return nil }
        // **`tier` is a constant here, and that is the scope cut rather than an oversight.**
        // This build only ever mints `"annotate"`: a gate exists only because a Plannotator
        // server was found for it, and a live server is exactly what pinning needs. The
        // `verdict` tier — a gate with no server behind it, resolved through `answerPrompt`
        // instead — is a stated scope cut: the plan's own self-review says its Tier 2 path is
        // "not implemented by any task above" (line 1843). So the phone's readers of that tier
        // (`WirePlanGate.tier`, `PlanReviewScreen.limitedNotice`) describe a shape nothing on
        // this side produces yet, and `Wire.swift`'s doc comments read as though both ship.
        return WirePlanGate(
            callID: gate.callID, tier: "annotate", plan: gate.plan,
            startedAt: gate.startedAt, annotationCount: gate.annotationCount
        )
    }

    /// Post one comment. `block` is resolved against **this** Mac's split of the plan.
    ///
    /// `token` is checked exactly as `resolve`'s is, and for the same reason: a retry must
    /// comment once. See `annotatedTokens`.
    func annotate(
        session: UUID, call: String, text: String, block: Int?, token: UUID
    ) async -> Result<Void, TimelineErrorCode> {
        // Before anything is sent, as in `resolve`: a retry posts nothing twice.
        if annotatedTokens[session, default: []].contains(token) { return .success(()) }
        guard let gate = gates[session] else { return .failure("not_waiting") }
        guard gate.callID == call else { return .failure("prompt_changed") }

        var originalText: String?
        if let block {
            // Out of range is a refusal, not a silent downgrade: the phone drew a target this
            // Mac does not have, so the two disagree about the plan and nothing should pin.
            guard let resolved = gate.blocks.block(at: block) else {
                return .failure("unreadable_screen")
            }
            // A non-target IS a silent downgrade to global, deliberately: the phone should not
            // have offered a tap, but the reader's words are real and a global comment carries
            // them without pinning to an arbitrary copy.
            originalText = resolved.isTarget ? resolved.text : nil
        }

        // Claimed before the await rather than after the POST, exactly as `resolve` claims
        // its own: two calls carrying one token can overlap here, and a claim taken after
        // the answer comes back would let the second one through while the first is still
        // in flight — the window the token exists to close.
        annotatedTokens[session, default: []].insert(token)
        let ok: Bool
        switch gate.source {
        case .plannotator(let entry):
            ok = await makeClient(entry.port).annotate(text: text, originalText: originalText)
        case .grok:
            // grok pins to a plan line, which the overlay numbers as `plan.md` does.
            let line = originalText.flatMap { GrokPlanGate.line(ofBlock: $0, inPlan: gate.plan) }
            switch await grokDrive(session, .comment(text, line: line)) {
            case .success: ok = true
            case .failure(let code):
                annotatedTokens[session]?.remove(token)
                return .failure(code)
            }
        }
        guard ok else {
            // The gate did not take it — let a retry through rather than swallowing the
            // reader's words. Same trade `resolve` makes on its own failure.
            annotatedTokens[session]?.remove(token)
            return .failure("unreadable_screen")
        }
        gates[session]?.annotationCount += 1
        gates[session]?.posted.append(PlanFeedback.Comment(text: text, originalText: originalText))
        return .success(())
    }

    /// Approve or request changes, once.
    func resolve(
        session: UUID, call: String, approve: Bool, feedback: String?, token: UUID,
        voice: Bool = false
    ) async -> Result<Void, TimelineErrorCode> {
        // Only an approval: sending a plan back is the person asking for changes in words the
        // phone already carried as feedback, and it ends no tool call with a spoken reply.
        //
        // **Written before the approval is sent, and taken back if it fails.** Plannotator's
        // hook can release `ExitPlanMode`, and claude can fire `PostToolUse`, while this
        // continuation still waits for the main actor after the POST. A marker written after
        // `dispatchResolve` returns could lose that race and leave the reply unconditioned.
        // A refusal before anything is sent (`not_waiting`, `prompt_changed`) also withdraws
        // it: the marker names this call, which is not the one on screen, so it cannot have
        // matched anything in between. A retried token returns `.success` without sending
        // anything; it rewrites the same marker, which is idempotent per token.
        let speaks = voice && approve
        if speaks { voiceTurns.answered(tab: session, call: call, token: token) }
        let result = await dispatchResolve(
            session: session, call: call, approve: approve, feedback: feedback, token: token)
        if speaks, case .failure = result {
            voiceTurns.withdraw(tab: session, token: token)
        }
        return result
    }

    /// Writes the voice-turn marker for a spoken approval. Replaced in tests.
    var voiceTurns = VoiceTurnWriter()

    private func dispatchResolve(
        session: UUID, call: String, approve: Bool, feedback: String?, token: UUID
    ) async -> Result<Void, TimelineErrorCode> {
        // Before anything is sent, exactly as `answerPrompt`'s token test precedes any
        // keystroke: a retry resolves nothing twice.
        if resolvedTokens[session, default: []].contains(token) { return .success(()) }
        guard let gate = gates[session] else { return .failure("not_waiting") }
        guard gate.callID == call else { return .failure("prompt_changed") }

        resolvedTokens[session, default: []].append(token)
        // **The comments go in the verdict, or they go nowhere.** Plannotator hands the hook
        // `feedback` verbatim and never reads its own annotation store, so every comment posted
        // above has to be folded into this one string — see `PlanFeedback`. The gate's store
        // first, so a comment this Mac did not post (or posted before a restart emptied
        // `gates`) still counts; this Mac's own record if the store cannot be read, rather
        // than resolving with nothing, which is the silent loss this exists to stop.
        let entry: PlannotatorRegistry.Entry
        switch gate.source {
        case .plannotator(let found):
            entry = found
        case .grok:
            return await resolveGrok(session: session, call: call, approve: approve,
                                     feedback: feedback, token: token)
        }
        let client = makeClient(entry.port)
        let comments = await client.annotations() ?? gate.posted
        let ok = await client.resolve(
            approved: approve, feedback: PlanFeedback.compose(comments: comments, note: feedback)
        )
        guard ok else {
            // The gate did not take it — let a retry through rather than swallowing the tap.
            resolvedTokens[session]?.removeAll { $0 == token }
            return .failure("unreadable_screen")
        }
        gates[session] = nil
        // Tombstone the call id so a later poll — landing before the Plannotator hook's
        // registry file is actually removed — cannot resurrect what the phone just resolved.
        resolvedCallIDs.insert(call)
        return .success(())
    }

    /// grok's overlay has no verdict-with-body: `a` approves whatever comments are saved, `s` plus a
    /// typed note sends them back. So a note on an approval is saved as one more comment first, and
    /// a rejection with no words gets a stock one — grok will not send an empty revision.
    private func resolveGrok(
        session: UUID, call: String, approve: Bool, feedback: String?, token: UUID
    ) async -> Result<Void, TimelineErrorCode> {
        let note = feedback?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if approve, !note.isEmpty {
            if case .failure(let code) = await grokDrive(session, .comment(note, line: nil)) {
                resolvedTokens[session]?.removeAll { $0 == token }
                return .failure(code)
            }
        }
        let action: GrokPlanDriver.Action = approve
            ? .approve : .requestChanges(note.isEmpty ? "Please revise this plan." : note)
        if case .failure(let code) = await grokDrive(session, action) {
            resolvedTokens[session]?.removeAll { $0 == token }
            return .failure(code)
        }
        gates[session] = nil
        resolvedCallIDs.insert(call)
        return .success(())
    }
}
