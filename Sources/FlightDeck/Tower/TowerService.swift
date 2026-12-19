import FleetKit
import Foundation

/// The control tower on the Mac: one request's words in, one line to speak out.
///
/// Each request is one model call over the fleet's handles (never its ids, never a transcript),
/// whose actions are checked by `TowerGate` and carried out by `TowerExecutor`. The model only
/// suggests: a close, a plan approval and an allow the person did not just hear are held as
/// `pending` until a `confirm` names them, and a yes is re-checked against the fleet as it is
/// then, not as it was when the model chose.
///
/// A question about a session ("did the tests pass?") comes back as `investigate`, which is
/// answered by `TowerInvestigation` from the transcript through read-only lookups. That path
/// holds the model and the lookups and never the executor, and its reply format has no actions:
/// a line planted in a transcript cannot become an action, whatever the model makes of it.
///
/// The conversation ("you: …" / "tower: …") is kept in memory only, so follow-ups like "no,
/// the other one" have something to refer to, and so are the last investigation's notes, so
/// "and the other failure?" starts from what was read. Neither is logged or written to disk,
/// and both start fresh after four quiet hours.
@MainActor
final class TowerService {
    static let quietReset: TimeInterval = 4 * 3600
    /// How long a `TowerRequest.latestPending` yes stays good. Two minutes covers a person
    /// reading the question and typing `--yes`; past it, nobody remembers what the yes was for.
    static let latestPendingWindow: TimeInterval = 120
    /// Replies kept for a repeated token: a dropped connection resends the same request.
    static let keptReplies = 50
    /// Conversation lines the model sees. Enough for "no, Auth" and "do that again"; a bound
    /// so a long day does not grow every model call.
    static let recentLines = 20

    static let unreachable = "I can't reach the tower model. Try again, or use the screen."
    static let unreadable = "I couldn't read the tower model's answer, so I did nothing. Try again, or use the screen."
    static let nothingWaiting = "Nothing is waiting for a yes."
    static let switchedLine = "Switched to the second model."
    static let busyLine = "I'm still on the last one."
    static let tookTooLong = "That took too long, so I stopped. Check the screen before you ask again."
    static let stoppedLine = "Stopped."
    /// How long one request may take before the tower gives up on it. Longer than the slowest
    /// honest request: an action-model call with its switch-over (12 s) then an investigation
    /// (20 s and an 8 s closing call), or an open that waits 30 s for its session. Without it, a
    /// model that never answers (no backup, a `claude` stuck on a prompt) and a caller that has
    /// gone left the tower answering "I'm still on the last one" until the app restarted.
    static let requestDeadline: Duration = .seconds(60)

    let executor: TowerExecutor
    private let port: TowerFleetPort
    private let lookups: TowerLookupPort
    /// The investigation's clock: its twenty seconds and its "Checking." after two.
    private let clock: any Clock<Duration>
    /// A model per request, so a change in Settings applies to the next one, and so
    /// `FallbackTowerModel.switched` reports this request's switch rather than any earlier one.
    private let makeModel: @MainActor () -> TowerModel
    /// The session on the Mac's screen, for a request that names none (the CLI without --session).
    private let selected: () -> UUID?
    private let now: () -> Date
    private let deadline: Duration

    private struct Held {
        let id: UUID
        let resolved: TowerResolved
        let at: Date
        /// The request that made it, so a request abandoned at its deadline takes its hold with it.
        let request: UUID
    }
    /// The one action waiting for a yes, and only until the next request. Any request that is not
    /// its yes clears it, whoever sent it: a yes is for the question the person just heard, and
    /// a hold left standing across "allow it" (asked back as a question) let a bare `--yes` close
    /// the session from two requests before.
    private var held: Held?

    private var recent: [String] = []
    /// The last investigation's question, lookups, results and answer. Transcript text: it goes
    /// back only to the next investigation, never to the action model's prompt.
    private var lastFindings: String?
    private var lastSay: String?
    private var lastActivity: Date?
    /// "Switched to the second model" is said once per conversation, not once per request.
    private var saidSwitched = false

    private var replies: [UUID: TowerReply] = [:]
    private var replyOrder: [UUID] = []
    private var inFlight: (token: UUID, task: Task<TowerReply, Never>)?

    init(port: TowerFleetPort, lookups: TowerLookupPort, makeModel: @escaping @MainActor () -> TowerModel,
         selected: @escaping () -> UUID?, now: @escaping () -> Date = Date.init,
         clock: any Clock<Duration> = ContinuousClock(), deadline: Duration = TowerService.requestDeadline) {
        self.port = port
        self.lookups = lookups
        self.clock = clock
        self.makeModel = makeModel
        self.selected = selected
        self.now = now
        self.deadline = deadline
        self.executor = TowerExecutor(port: port, now: now)
    }

    /// The Mac app is quitting: held prompts are announced and dropped.
    func shutdown() { executor.shutdown() }

    func handle(_ request: TowerRequest) async -> TowerReply {
        if let kept = replies[request.token] { return kept }
        if let running = inFlight {
            // The same request again while the first is still running (a phone that timed out
            // and resent) waits for the first answer instead of acting twice.
            // Under the same deadline: a resend must not wait forever on a stalled first try.
            if running.token == request.token {
                return await Self.first(of: running.task, orAfter: deadline, on: clock)
                    ?? replies[request.token] ?? TowerReply(say: Self.tookTooLong, errorCode: "model_unavailable")
            }
            // A second request in the middle of one would act on a fleet the first is changing,
            // and interleave two conversations. Not remembered under its token, so a retry runs.
            return withNews(TowerReply(say: Self.busyLine, errorCode: "busy"))
        }
        let task = Task { await self.answer(request) }
        inFlight = (request.token, task)
        // "Stop" is the caller cancelling: passed on, so an investigation ends at once. Only
        // for the first caller; a resend that waits on it above must not cancel it.
        let finished = await withTaskCancellationHandler {
            await Self.first(of: task, orAfter: deadline, on: clock)
        } onCancel: { task.cancel() }
        inFlight = nil
        guard let finished else {
            // Past the deadline. Cancelled, so a `claude` child is killed and the request's
            // remaining steps do not run; its hold goes too, since nobody heard it asked.
            task.cancel()
            if held?.request == request.token { held = nil }
            // Remembered: a step may have run before the stall, and a resend must not run it again.
            let reply = withNews(TowerReply(say: Self.tookTooLong, errorCode: "model_unavailable"))
            remember(reply, for: request.token)
            return reply
        }
        let reply = withNews(finished)
        // An unreachable model or an unreadable answer acted on nothing, so a resend deserves a
        // fresh try rather than the same failure back. A reply that did act (a yes before the
        // failure) is remembered, or the resend would run that yes's words again.
        let actedOnNothing = reply.done.isEmpty && reply.pending == nil
        if !(actedOnNothing && ["model_unavailable", "bad_reply"].contains(reply.errorCode)) {
            remember(reply, for: request.token)
        }
        return reply
    }

    /// `task`'s reply, or nil once `limit` has passed. Not a task group: a group waits for every
    /// child before it returns, so a model that ignores cancellation would hold the deadline
    /// itself hostage. A stop (the caller cancelling) lets the task answer "Stopped" instead.
    private static func first(of task: Task<TowerReply, Never>, orAfter limit: Duration,
                              on clock: any Clock<Duration>) async -> TowerReply? {
        let once = Once()
        return await withCheckedContinuation { (c: CheckedContinuation<TowerReply?, Never>) in
            once.set(c)
            let timer = Task {
                do { try await clock.sleep(for: limit) } catch { return }
                once.resume(nil)
            }
            Task {
                once.resume(await task.value)
                timer.cancel()
            }
        }
    }

    /// Resumes a continuation once, from whichever side gets there first.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var c: CheckedContinuation<TowerReply?, Never>?
        func set(_ c: CheckedContinuation<TowerReply?, Never>) { lock.withLock { self.c = c } }
        func resume(_ value: TowerReply?) {
            let c: CheckedContinuation<TowerReply?, Never>? = lock.withLock { defer { self.c = nil }; return self.c }
            c?.resume(returning: value)
        }
    }

    /// `reply` with the notices no reply has said yet in front of it: a held prompt that could
    /// not go out, a passed-along one the store let expire. `flightdeck tower` reads only its own
    /// reply, so this is where it hears them; said once, then forgotten.
    private func withNews(_ reply: TowerReply) -> TowerReply {
        let news = executor.takeUnheard()
        guard !news.isEmpty else { return reply }
        var told = reply
        told.say = (news + [reply.say]).filter { !$0.isEmpty }.joined(separator: " ")
        return told
    }

    // MARK: one request

    private func answer(_ request: TowerRequest) async -> TowerReply {
        let start = now()
        if let last = lastActivity, start.timeIntervalSince(last) > Self.quietReset { forgetConversation() }
        // Anything but the hold's own yes moves the conversation on, and the hold goes with it.
        // A yes that names no hold (the CLI's `latestPending`) is therefore only ever for a hold
        // made by the request just before it.
        // Whether the yes is still good (the two-minute window) is `confirmHeld`'s to decide.
        let itsYes = request.confirm.map { $0 == held?.id || $0 == TowerRequest.latestPending } ?? false
        if !itsYes { held = nil }

        let reply: TowerReply
        if let confirm = request.confirm {
            let yes = await confirmHeld(confirm, request: request, at: start)
            // "Yes, and tell Auth to rebase": the words after the yes are a request of their own,
            // and dropping them would lose words without a line. They go to the model with the
            // yes stripped off, so it cannot read the yes as a second confirm. Their steps start
            // at index 1: the yes ran as step 0 of this token, and two steps sharing a derived
            // token would make the store drop the second as a duplicate.
            if let rest = Self.afterYes(request.text) {
                var more = request
                more.text = rest
                more.confirm = nil
                reply = Self.joined(yes, await carryOut(more, at: start, firstIndex: 1))
            } else {
                reply = yes
            }
        } else {
            reply = await carryOut(request, at: start)
        }

        // Abandoned at its deadline or stopped: the caller never heard this reply, so it is not
        // part of the conversation the next request refers back to.
        if Task.isCancelled { return reply }
        let said = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        recent.append("you: " + (said.isEmpty && request.confirm != nil ? "yes" : said))
        recent.append("tower: " + reply.say)
        if recent.count > Self.recentLines { recent.removeFirst(recent.count - Self.recentLines) }
        if reply.errorCode == nil { lastSay = reply.say }
        lastActivity = now()
        return reply
    }

    private func carryOut(_ request: TowerRequest, at start: Date, firstIndex: Int = 0) async -> TowerReply {
        let words = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return TowerReply(say: "I didn't hear anything.") }

        let view = port.view()
        let context = TowerContext(view: view, selected: request.selected ?? selected(), recent: recent,
                                   lastRead: request.lastRead)
        let user = TowerInstructions.user(context: context, said: words)
        let model = makeModel()
        let wasSwitched = Self.switched(model)
        var reply = await act(request, at: start, view: view, user: user, model: model, firstIndex: firstIndex)
        // Read after everything ran, investigations included: a switch on one of the
        // investigation's calls is a switch the person should hear about too.
        if reply.errorCode == nil, !wasSwitched, Self.switched(model), !saidSwitched {
            saidSwitched = true
            reply.say = Self.switchedLine + " " + reply.say
        }
        return reply
    }

    /// One model call over `view`, then its actions through the gate and the executor.
    private func act(_ request: TowerRequest, at start: Date, view: TowerFleetView, user: String,
                     model: TowerModel, firstIndex: Int) async -> TowerReply {
        // One retry on a reply that does not parse: small models slip on the schema now and then,
        // and a second try is cheaper for the person than saying it again.
        var plan: TowerPlan?
        for _ in 0..<2 where plan == nil {
            let data: Data
            do {
                data = try await model.complete(system: TowerInstructions.system, user: user, schema: TowerPlan.jsonSchema)
            } catch {
                return TowerReply(say: Self.unreachable, errorCode: "model_unavailable")
            }
            plan = try? TowerPlan.decode(data)
        }
        guard let plan else { return TowerReply(say: Self.unreadable, errorCode: "bad_reply") }
        // Stopped, or abandoned at the deadline, while the model thought: nothing it chose runs.
        if Task.isCancelled { return TowerReply(say: Self.stoppedLine) }

        var lines: [String] = []

        // A question means the model could not tell what was meant: acting on the rest would be
        // acting on a guess, so nothing runs and the question is the whole reply.
        if let question = plan.question?.trimmingCharacters(in: .whitespacesAndNewlines), !question.isEmpty {
            return TowerReply(say: (lines + [question]).joined(separator: " "), asking: true)
        }
        // Nothing to do: the model's own words are the answer ("Auth wants to push to master.").
        guard !plan.actions.isEmpty else {
            // `TowerPlan.decode` refuses a reply with no actions and no words, but a `say` of
            // only spaces gets through and would reach the person as silence.
            guard let say = plan.say?.trimmingCharacters(in: .whitespacesAndNewlines), !say.isEmpty else {
                return TowerReply(say: Self.unreadable, errorCode: "bad_reply")
            }
            return TowerReply(say: (lines + [say]).joined(separator: " "))
        }

        var done: [TowerDone] = []
        var pending: TowerPending?
        var asking = false
        var toldRest = false
        let steps = TowerGate.check(plan.actions, in: view, lastRead: request.lastRead)
        for (index, (action, step)) in zip(plan.actions, steps).enumerated() {
            // A stop or the deadline between steps: the rest do not run, and no hold is made
            // for a question nobody will hear.
            if Task.isCancelled { break }
            if case .repeatLast = action {
                lines.append(lastSay ?? "I haven't said anything yet.")
                continue
            }
            switch step {
            case .ask(let line):
                lines.append(line)
                asking = true
            case .run(let resolved):
                if case .investigate(let sessions, let question) = action {
                    lines.append(await investigate(question, sessions: sessions, model: model, view: view))
                    continue
                }
                let result = await executor.run(resolved, token: request.token, index: firstIndex + index)
                done.append(result)
                lines.append(result.line)
            case .hold(let resolved, let line):
                guard let session = resolved.session else {
                    // The gate holds only session actions, so this is a wiring slip; it says so
                    // rather than holding a yes for nothing.
                    lines.append("I couldn't tell which session that was for.")
                    continue
                }
                guard pending == nil else {
                    // One yes, one action: a second held action is not dropped silently.
                    if !toldRest { lines.append("Ask me again for the rest."); toldRest = true }
                    continue
                }
                let id = UUID()
                held = Held(id: id, resolved: resolved, at: start, request: request.token)
                pending = TowerPending(id: id, session: session, line: line)
                lines.append(line)
            }
        }
        // The model's `say` is not used once something ran: the executor's lines say what
        // happened, and a model's "Done!" for a step that was refused is the "sent when it was
        // not" failure the spec names.
        return TowerReply(say: lines.joined(separator: " "), done: done, pending: pending, asking: asking)
    }

    private func confirmHeld(_ id: UUID, request: TowerRequest, at start: Date) async -> TowerReply {
        guard let current = held else { return TowerReply(say: Self.nothingWaiting) }
        let named = id == current.id
        let latest = id == TowerRequest.latestPending && start.timeIntervalSince(current.at) <= Self.latestPendingWindow
        guard named || latest else {
            held = nil
            return TowerReply(say: Self.nothingWaiting)
        }
        held = nil
        switch TowerGate.confirm(current.resolved, in: port.view()) {
        case .run(let resolved):
            let result = await executor.run(resolved, token: request.token, index: 0)
            return TowerReply(say: result.line, done: [result])
        case .hold(let resolved, let line):
            // The request changed while the person thought: the new one is read out and held.
            guard let session = resolved.session else { return TowerReply(say: line, asking: true) }
            let next = UUID()
            held = Held(id: next, resolved: resolved, at: start, request: request.token)
            return TowerReply(say: line, pending: TowerPending(id: next, session: session, line: line))
        case .ask(let line):
            return TowerReply(say: line, asking: true)
        }
    }

    /// Answers a question from the sessions' transcripts. Holds the model and the lookups only:
    /// nothing here can reach `executor`, which is what keeps transcript text from acting.
    private func investigate(_ question: String, sessions: [String], model: TowerModel,
                             view: TowerFleetView) async -> String {
        // Handles are sidebar positions in the snapshot the action model chose from. Read live,
        // a session opened or closed above them mid-investigation would answer about another.
        let lookups = (self.lookups as? TowerLookups)?.pinned(to: view) ?? self.lookups
        let investigation = TowerInvestigation(
            model: { user in
                try await model.complete(system: TowerInvestigation.instructions, user: user,
                                         schema: TowerInvestigation.jsonSchema)
            },
            lookups: lookups, clock: clock)
        let executor = self.executor
        let found = await investigation.investigate(
            question: question, sessions: sessions, earlier: lastFindings,
            onSlow: { Task { @MainActor in executor.announce(TowerInvestigation.checking) } })
        lastFindings = found.notes
        return found.answer
    }

    // MARK: memory

    private func forgetConversation() {
        // A held action goes too: a yes hours later, from a card left on a phone, is not an
        // answer to anything the person still has in mind.
        held = nil
        recent = []
        lastFindings = nil
        lastSay = nil
        saidSwitched = false
    }

    private func remember(_ reply: TowerReply, for token: UUID) {
        replies[token] = reply
        replyOrder.append(token)
        if replyOrder.count > Self.keptReplies {
            replies[replyOrder.removeFirst()] = nil
        }
    }

    /// Words that only say yes, two-word yeses, and the joins that lead from a yes into a new request.
    private static let yesWords: Set<String> = ["yes", "yeah", "yep", "yup", "sure", "ok", "okay", "please",
                                                  "confirm", "confirmed", "allowed", "approved"]
    private static let yesPairs: Set<[String]> = [["do", "it"], ["go", "ahead"], ["sounds", "good"]]
    private static let joins: Set<String> = ["and", "then", "also", "plus", "so"]

    /// The request that follows a yes, or nil when the words are a bare yes ("yes", "yeah, go
    /// ahead", or nothing). Leading yes-words and joins are dropped; everything from the first
    /// other word on is kept as said. Pairs only as pairs, so "yes, do the tests" keeps its "do".
    static func afterYes(_ text: String) -> String? {
        let words = text.split(whereSeparator: { $0.isWhitespace })
        let bare = words.map { $0.lowercased().filter { $0.isLetter } }
        var i = 0
        while i < words.count {
            if bare[i].isEmpty || yesWords.contains(bare[i]) || joins.contains(bare[i]) { i += 1; continue }
            if i + 1 < words.count, yesPairs.contains([bare[i], bare[i + 1]]) { i += 2; continue }
            break
        }
        guard i < words.count else { return nil }
        return words[i...].joined(separator: " ")
    }

    /// A yes and the request after it, as one reply: what each did, in order.
    private static func joined(_ yes: TowerReply, _ rest: TowerReply) -> TowerReply {
        TowerReply(say: [yes.say, rest.say].filter { !$0.isEmpty }.joined(separator: " "),
                   done: yes.done + rest.done,
                   // The later hold is the one `held` now names.
                   pending: rest.pending ?? yes.pending,
                   asking: yes.asking || rest.asking,
                   errorCode: rest.errorCode)
    }

    private static func switched(_ model: TowerModel) -> Bool {
        (model as? FallbackTowerModel)?.switched ?? false
    }
}
