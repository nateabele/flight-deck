import FleetKit
import Foundation
import Observation

/// What an utterance does (spec §4.3, §4.4, §4.6, §4.7, §6.2). `VoiceSession` hears the words;
/// this decides what they mean for the target and acts: answers, plan decisions, interrupts,
/// prompts, the status digest and read-outs. Everything it says goes through the session's one
/// queue at tier 1, because each line answers what the maintainer just said.
///
/// **Two waits, and nothing else is held.** A prompt, a question answer and a plan send-back
/// stay on the voice bar for `undoWindow` before they go (§4.7 "implicit"): the screen is in
/// view, so a visible Undo beats a spoken confirm. Plan approve and interrupt cannot be taken
/// back, so they are restated and wait `readbackWindow` for "confirm", and only "confirm". An
/// allow or a deny goes at once: the read-out was the question (§4.6).
///
/// **A pending command is re-aimed when it fires, not trusted.** The target's `openPromptCall`
/// and plan gate are captured when the words are heard and compared when the 2 s or the 8 s
/// is up. If either moved, the command is dropped, "That question moved on" is spoken and the
/// new prompt is read; it is never sent against a prompt nobody heard. The Mac's own
/// `prompt_changed` refusal gets the same treatment, for the race this check cannot see.
///
/// **A new command commits the pending one.** Words heard while an undo is pending send it
/// now, then are handled themselves: speech is sequential, and "fix the build" then "and add a
/// test" means both. Only "stop" and the Undo button cancel. A readback is the opposite, as the
/// spec says: anything but "confirm" cancels it.
///
/// **Refused, not queued.** With the Mac gone every command gets "Not connected." and nothing
/// is kept to send later (§4.7); the same holds when the connection drops during the undo.
@MainActor @Observable
final class VoiceCommander {
    enum Pending: Equatable {
        /// The recognised words, sent at `deadline` unless undone.
        case undo(text: String, deadline: Date)
        /// The restated act, dropped at `deadline` unless confirmed.
        case readback(action: String, deadline: Date)
    }

    static let undoWindow: TimeInterval = 2
    static let readbackWindow: TimeInterval = 8
    /// Misses on one prompt before "Use the screen": the first gets the retry line, the second
    /// the options again (§4.7).
    static let retries = 2

    /// The canonical forms a readback restates; `VoiceLines.readback` adds "for <title>".
    static let approveAction = "Approve the plan"
    static let interruptAction = "Interrupt the agent"

    private(set) var pending: Pending?

    /// What a prompt-bound command was aimed at, compared again when it fires.
    private struct Aim: Equatable {
        let call: OpenPromptIdentity
        let gate: String?
    }

    private struct Work {
        let session: UUID
        /// Nil for a command that is not an answer to anything (a prompt, an interrupt).
        let aim: Aim?
        let send: (WireSession) -> Void
    }

    /// The answers collected so far for a multi-question form, keyed by its call.
    private struct Form {
        let session: UUID
        let call: String
        var answers: [[AnswerSelection]]
    }

    @ObservationIgnored private let fleet: VoiceFleetPort
    @ObservationIgnored private let session: VoiceSession
    @ObservationIgnored private let scheduler: VoiceScheduler
    @ObservationIgnored private var work: Work?
    @ObservationIgnored private var timer: VoiceTimer?
    @ObservationIgnored private var form: Form?
    @ObservationIgnored private var misses: (call: String, count: Int)?
    /// The chunks of the last read-out still unread, for "read more". `plan` is the call id of
    /// the plan gate they came from, nil for a reply: they are continued only while that is
    /// still what the session has open.
    @ObservationIgnored private var unread: (session: UUID, chunks: [String], plan: String?)?

    init(fleet: VoiceFleetPort, session: VoiceSession, scheduler: VoiceScheduler = .live) {
        self.fleet = fleet
        self.session = session
        self.scheduler = scheduler
        session.onUtterance = { [weak self] in self?.handle($0) }
        // Voice off drops whatever was waiting, at once: an undo, and a readback whose
        // "confirm" would otherwise still be honoured if voice came back on inside the 8 s.
        session.onTurnOff = { [weak self] in self?.cancelPending() }
        // An announced voice reply cut to its brief: "read more" continues it.
        session.onReplyRead = { [weak self] id, rest in self?.unread = (id, rest, nil) }
    }

    // MARK: Utterances

    func handle(_ utterance: String) {
        if case .readback = pending {
            let intent = VoiceGrammar.parse(utterance, in: VoiceContext(awaitingReadback: true))
            if intent == .confirm { return fire() }
            cancelPending()
            if Self.isGlobal(intent) { run(intent) }
            return
        }

        // Global words need no prompt, so they never wait on a page fetch: "stop" is instant.
        let bare = VoiceGrammar.parse(utterance, in: VoiceContext(hasTarget: false))
        if Self.isGlobal(bare) { return run(bare) }

        // A "confirm" with no readback live (it timed out, or was never asked for) is
        // swallowed. Sent on, it would reach the agent as a bare "confirm" user turn, which an
        // agent may read as consent to whatever it last proposed in prose.
        if VoiceGrammar.parse(utterance, in: VoiceContext(awaitingReadback: true)) == .confirm {
            return say(VoiceLines.nothingToConfirm)
        }

        if case .undo = pending { fire() }
        guard let target = session.target, liveSession(target) != nil else { return pickSession(named: utterance) }
        guard fleet.isConnected else { return say(VoiceLines.notConnected) }
        fleet.fetchOpenPrompt(for: target) { [weak self] prompt in
            guard let self else { return }
            guard let current = liveSession(target) else { return say(VoiceLines.noSession) }
            act(on: utterance, at: current, prompt: prompt)
        }
    }

    /// The Undo button: the pending command is not sent.
    func undo() {
        guard case .undo = pending else { return }
        cancelPending()
    }

    private func act(on utterance: String, at wire: WireSession, prompt fetched: OpenPrompt?) {
        // While a gate is open the dialog under it *is* the gate (the ExitPlanMode call), so
        // "approve" must reach the plan's readback, never an allow sent at once.
        let prompt = wire.planGate == nil ? fetched : nil
        // A walk belongs to one dialog: any other (or none) starts the next one from its first question.
        if let walk = form, walk.session != wire.id || walk.call != prompt?.callID { form = nil }
        let context = VoiceContext(
            prompt: prompt, questionIndex: form?.answers.count ?? 0, planGate: wire.planGate,
            acceptsTypedAnswers: wire.acceptsTypedAnswers, hasTarget: true
        )
        let intent = VoiceGrammar.parse(utterance, in: context)
        if intent != .noMatch { misses = nil }
        let aim = Aim(call: wire.openPromptCall, gate: wire.planGate?.callID)

        switch intent {
        case .allow, .deny:
            guard case .permission(let call, _, _)? = prompt else { return }
            let allow = intent == .allow
            answer(allow ? .allow : .deny, call: call, on: wire,
                   ack: allow ? VoiceLines.allowed : VoiceLines.denied, beginsTurn: allow)

        case .select(let picks):
            guard case .question(let call, let questions)? = prompt else { return }
            let options = questions[context.questionIndex].options
            collect(picks.map { AnswerSelection(index: $0, label: options[$0].label) },
                    call: call, questions: questions, on: wire, heard: utterance, aim: aim)

        case .other(let text):
            guard case .question(let call, let questions)? = prompt else { return }
            guard let typed = PromptCard.typedAnswer(text) else { return say(VoiceLines.useScreen) }
            let options = questions[context.questionIndex].options
            collect([.typed(typed, optionCount: options.count)],
                    call: call, questions: questions, on: wire, heard: utterance, aim: aim)

        case .approvePlan:
            guard let gate = wire.planGate else { return }
            readback(Self.approveAction, on: wire, aim: aim) { [weak self] wire in
                self?.resolve(gate, approve: true, feedback: nil, on: wire, ack: VoiceLines.approved)
            }

        case .sendBack(let feedback):
            guard let gate = wire.planGate else { return }
            hold(utterance, on: wire, aim: aim) { [weak self] wire in
                self?.resolve(gate, approve: false, feedback: feedback, on: wire, ack: VoiceLines.sentBack)
            }

        case .interrupt:
            // Only a busy tab has a turn to stop, when the words are heard and again when
            // "confirm" fires it: a tab that finished inside the 8 s gets no interrupt it no
            // longer needs. The Mac refuses one while the tab waits on a dialog (§6.1).
            guard wire.activity == "busy" else { return say(Self.notBusyLine(wire)) }
            readback(Self.interruptAction, on: wire, aim: nil) { [weak self] wire in
                guard let self else { return }
                guard wire.activity == "busy" else { return say(Self.notBusyLine(wire)) }
                fleet.interrupt(wire.id) { [weak self] in
                    self?.finished($0, session: wire.id) { self?.say(VoiceLines.interrupted) }
                }
            }

        case .prompt(let text):
            // Waiting, yet no dialog or gate was found: the page fetch failed, the veto hid a
            // stale page, or the timeline lags. Whatever was said ("yes", "two") was aimed at a
            // dialog this phone cannot see, so it is never typed to the agent as a prompt.
            if wire.activity == "waiting", prompt == nil, wire.planGate == nil {
                return say(VoiceLines.useScreen)
            }
            hold(utterance, on: wire, aim: nil) { [weak self] wire in self?.sendPrompt(text, to: wire) }

        case .noMatch:
            missed(prompt, at: wire, questionIndex: context.questionIndex)

        case .confirm, .stop, .voiceOff, .sayAgain, .status, .next, .readIt, .readMore, .openIt:
            run(intent)
        }
    }

    // MARK: Questions

    /// One question's picks. A form of several is walked question by question and sent once,
    /// as one `.answers`, when the last is answered: the Mac commits a form as a unit.
    private func collect(
        _ picks: [AnswerSelection], call: String, questions: [PromptQuestion],
        on wire: WireSession, heard: String, aim: Aim
    ) {
        var answers = form?.answers ?? []
        answers.append(picks)
        if answers.count < questions.count {
            form = Form(session: wire.id, call: call, answers: answers)
            let next = questions[answers.count]
            return say(VoiceLines.question(next, offerOther: wire.acceptsTypedAnswers), opensFollowUp: true)
        }
        form = nil
        let labels = answers.flatMap { $0.map { $0.text ?? $0.label } }
        hold(heard, on: wire, aim: aim) { [weak self] wire in
            self?.answer(.answers(answers), call: call, on: wire,
                         ack: VoiceLines.answered(labels), beginsTurn: true)
        }
    }

    /// No match on an open prompt (§4.7): the retry line, then the prompt again, then the
    /// screen. A question nothing here can answer goes to the screen at once.
    private func missed(_ prompt: OpenPrompt?, at wire: WireSession, questionIndex: Int) {
        let line: (_ attempt: Int) -> String?
        let call: String
        if let gate = wire.planGate {
            call = gate.callID
            line = { _ in VoiceLines.planReady(wire.title, planTitle: SpokenText.planTitle(gate.plan)) }
        } else if let prompt {
            call = prompt.callID
            switch prompt {
            case .permission(_, let tool, let summary):
                line = { _ in VoiceLines.permission(wire.title, tool: tool, summary: summary) }
            case .question(_, let questions):
                let q = questions[min(questionIndex, questions.count - 1)]
                guard q.isAnswerable, !q.freeTextOnly else { return say(VoiceLines.useScreen) }
                line = { attempt in
                    attempt == 1
                        ? VoiceLines.retry(optionCount: q.options.count)
                        : VoiceLines.question(q, offerOther: wire.acceptsTypedAnswers)
                }
            case .signIn:
                return say(VoiceLines.useScreen)
            }
        } else {
            return
        }
        let attempt = (misses?.call == call ? misses?.count ?? 0 : 0) + 1
        misses = (call, attempt)
        if attempt > Self.retries { return say(VoiceLines.useScreen) }
        if let text = line(attempt) { say(text, opensFollowUp: true) }
    }

    // MARK: Sends

    private func sendPrompt(_ text: String, to wire: WireSession) {
        let token = UUID()
        // Recorded before the send: the Mac may type it, and say so, before the ack lands.
        session.turns.sent(token: token, session: wire.id, at: scheduler.now())
        // And in the long-lived record the tracker is not: it forgets at 60 s, expiry is at 900.
        session.noteSpokenPrompt(token: token, session: wire.id, text: text)
        fleet.sendPrompt(.prompt(id: wire.id, token: token, text: text, voice: true)) { [weak self] result in
            // Forgotten only when the Mac itself refused it: `finished` speaks that, and the Mac
            // never queued it, so no `promptExpired` will come. After a disconnect or a timeout
            // the Mac may hold the prompt and drop it later, and that must still be announced.
            if case .failure(.server) = result { self?.session.forgetSpokenPrompt(token: token) }
            self?.finished(result, session: wire.id) { self?.say(VoiceLines.sent) }
        }
    }

    /// `beginsTurn`: an acked allow or answer starts the voice turn (§6.2). A deny does not;
    /// the Mac writes no marker for it, so its reply is never conditioned.
    private func answer(_ answer: PromptAnswer, call: String, on wire: WireSession, ack: String, beginsTurn: Bool) {
        let command = FleetCommand.answerPrompt(
            id: wire.id, token: UUID(), call: call, answer: answer, agent: wire.openPromptAgent, voice: true
        )
        fleet.answerPrompt(command) { [weak self] result in
            guard let self else { return }
            finished(result, session: wire.id) {
                if beginsTurn { self.session.turns.answered(session: wire.id) }
                self.say(ack)
            }
        }
    }

    /// A plan approve is a voice turn like an answer: the Mac writes the marker when it drives
    /// it (§5.2). A send-back is not, for the same reason as a deny.
    private func resolve(_ gate: WirePlanGate, approve: Bool, feedback: String?, on wire: WireSession, ack: String) {
        let command = FleetCommand.resolvePlan(
            id: wire.id, token: UUID(), call: gate.callID, approve: approve, feedback: feedback, voice: true
        )
        // `resolvePlan` travels through `sendPrompt`, as `PlanReviewModel`'s does.
        fleet.sendPrompt(command) { [weak self] result in
            guard let self else { return }
            finished(result, session: wire.id) {
                if approve { self.session.turns.answered(session: wire.id) }
                self.say(ack)
            }
        }
    }

    private func finished(_ result: Result<Void, FleetRequestError>, session id: UUID, acked: () -> Void) {
        switch result {
        case .success: acked()
        case .failure(.disconnected): say(VoiceLines.notConnected, earcon: .failed)
        case .failure(.server(code: "prompt_changed")): movedOn(id)
        case .failure: say(VoiceLines.useScreen, earcon: .failed)
        }
    }

    // MARK: Undo and readback

    private func hold(_ heard: String, on wire: WireSession, aim: Aim?, send: @escaping (WireSession) -> Void) {
        arm(Work(session: wire.id, aim: aim, send: send),
            as: .undo(text: heard, deadline: scheduler.now().addingTimeInterval(Self.undoWindow)),
            after: Self.undoWindow) { [weak self] in self?.fire() }
    }

    /// **The 8 s start when the readback has been said, not when it is queued.** "Approve the
    /// plan for X. Say confirm." takes about 2.5 s to speak; a clock started at the queue left
    /// barely 5 s, and a "confirm" late in the follow-up window landed after expiry as "Nothing
    /// to confirm." So the readback is armed with no timer, and the line's end (spoken through,
    /// cut by a press, or dropped) starts the window and resets the deadline. `armed` ties that
    /// end to this readback, so a line from one that was replaced cannot start a timer.
    private func readback(_ action: String, on wire: WireSession, aim: Aim?, send: @escaping (WireSession) -> Void) {
        arm(Work(session: wire.id, aim: aim, send: send),
            as: .readback(action: action, deadline: scheduler.now().addingTimeInterval(Self.readbackWindow)),
            after: nil) { [weak self] in self?.cancelPending() }
        let mine = armed
        say(VoiceLines.readback(action, title: wire.title), opensFollowUp: true) { [weak self] in
            guard let self, armed == mine, case .readback? = pending else { return }
            pending = .readback(action: action, deadline: scheduler.now().addingTimeInterval(Self.readbackWindow))
            timer = scheduler.after(Self.readbackWindow) { [weak self] in self?.cancelPending() }
        }
    }

    /// Bumped by every `arm`, so a readback line ending late can tell whether its readback is
    /// still the pending one.
    @ObservationIgnored private var armed = 0

    /// `after: nil` arms with no timer; the caller starts one later (a readback, at its line's end).
    private func arm(_ work: Work, as pending: Pending, after seconds: TimeInterval?, then: @escaping @MainActor () -> Void) {
        cancelPending()
        armed += 1
        self.work = work
        self.pending = pending
        if let seconds { timer = scheduler.after(seconds, then) }
    }

    /// The pending command goes now, if what it was aimed at is still there.
    private func fire() {
        guard let work else { return }
        cancelPending()
        // Voice mode ended (the app left the foreground) inside the window: nothing is sent
        // on behalf of someone who is no longer listening for the ack.
        guard session.isOn else { return }
        guard let wire = liveSession(work.session) else { return say(VoiceLines.noSession) }
        if let aim = work.aim, aim != Aim(call: wire.openPromptCall, gate: wire.planGate?.callID) {
            return movedOn(wire.id)
        }
        guard fleet.isConnected else { return say(VoiceLines.notConnected) }
        work.send(wire)
    }

    private func cancelPending() {
        timer?.cancel()
        timer = nil
        work = nil
        pending = nil
    }

    /// "That question moved on", then the new prompt, read in the shapes of §4.4.
    private func movedOn(_ id: UUID) {
        form = nil
        misses = nil
        say(VoiceLines.movedOn)
        if let wire = liveSession(id) { session.readOut(wire) }
    }

    // MARK: Global words

    private static func isGlobal(_ intent: VoiceIntent) -> Bool {
        switch intent {
        case .stop, .voiceOff, .sayAgain, .status, .next, .readIt, .readMore, .openIt: true
        default: false
        }
    }

    private func run(_ intent: VoiceIntent) {
        switch intent {
        case .stop:
            session.queue.cut()
            cancelPending()
        case .voiceOff:
            cancelPending()
            session.turnOff()
        case .sayAgain:
            session.queue.sayAgain()
        case .status:
            say(status())
        case .next:
            next()
        case .readIt:
            read(more: false)
        case .readMore:
            read(more: true)
        case .openIt:
            guard let target = session.target else { return say(VoiceLines.noSession) }
            session.requestedOpen = target
        default:
            break
        }
    }

    private func status() -> String {
        let sessions = fleet.voiceSessions
        return VoiceLines.status(
            waiting: sessions.filter(Self.needsInput).map { SpokenText.shortTitle($0.title) },
            stopped: sessions.filter { $0.apiError != nil }.count,
            working: sessions.filter { $0.activity == "busy" }.count,
            droppedFinished: session.takeDroppedFinished()
        )
    }

    /// With no session in focus, an utterance is a session's name: the session it names
    /// becomes the target, and a question or plan it is waiting on is read out at once.
    private func pickSession(named utterance: String) {
        let sessions = fleet.voiceSessions
        switch VoiceGrammar.matchSession(utterance, among: sessions.map { ($0.id, $0.title) }) {
        case .one(let id):
            guard let wire = liveSession(id) else { return say(VoiceLines.noSessionNamed) }
            session.setTarget(id)
            say(VoiceLines.talkingTo(wire.title))
            if Self.needsInput(wire) || wire.planGate != nil { session.readOut(wire) }
        case .many(let ids):
            say(VoiceLines.whichSession(ids.compactMap { liveSession($0)?.title }))
        case .none:
            say(VoiceLines.noSessionNamed)
        }
    }

    /// The next session needing input after the target, in Sessions-list order, wrapping round
    /// (§4.3). It becomes the target and its prompt is read.
    private func next() {
        let sessions = fleet.voiceSessions
        let start = session.target.flatMap { t in sessions.firstIndex { $0.id == t } }.map { $0 + 1 } ?? 0
        let order = sessions[start...] + sessions[..<start]
        guard let next = order.first(where: Self.needsInput) else {
            return say(VoiceLines.status(waiting: [], stopped: 0, working: 0, droppedFinished: 0))
        }
        session.setTarget(next.id)
        session.readOut(next)
    }

    /// "Read it" reads what is open, in the order a listener would expect: the plan up for
    /// review, else the question or permission request the session is waiting on, else the last
    /// reply. A plan used to be unreachable here: an agent that had said nothing since the
    /// prompt answered "Nothing to read." with a plan on screen.
    ///
    /// A reply that fits in one chunk is read whole. A longer one (or a plan) opens with its
    /// first chunk and the offer of the rest (§6.3), and "read more" continues in chunks.
    ///
    /// **It always answers.** With the link down it says so, rather than reading a question the
    /// phone still holds from before. When the link drops while a fetch is out, the connector
    /// fails the fetch before it reports the loss, so `isConnected` still reads true here and
    /// "I couldn't get the text" is said. Keep that: a fast redial can finish between two
    /// connection checks, and then "Lost the Mac." is never said. The callbacks' own
    /// `isConnected` guards cover only an answer that lands after the loss was reported.
    ///
    /// *Builder's call:* whether a reply was conditioned is not recorded anywhere the phone
    /// keeps, so length decides. A conditioned reply is one to three short sentences (§5.4),
    /// which is one chunk, so it is read whole; an unconditioned long one gets the brief.
    private func read(more: Bool, rereads: Int = 0) {
        guard let target = session.target else { return say(VoiceLines.noSession) }
        let wire = liveSession(target)
        // "Read more" continues only what is still open: chunks of a plan that was answered or
        // replaced, or of a reply once a plan is up, would be read out of context.
        if more, let unread, unread.session == target, unread.plan == wire?.planGate?.callID {
            guard let chunk = unread.chunks.first else { return say(VoiceLines.endOfReply) }
            self.unread = (target, Array(unread.chunks.dropFirst()), unread.plan)
            return say(chunk, opensFollowUp: true)
        }
        guard fleet.isConnected else { return say(VoiceLines.notConnected) }
        if let gate = wire?.planGate { return readPlan(gate, of: target, rereads: rereads) }
        guard let wire, Self.needsInput(wire) else { return readReply(of: target, rereads: rereads) }
        fleet.fetchOpenPrompt(for: target) { [weak self] prompt in
            guard let self, fleet.isConnected else { return }
            guard let live = liveSession(target) else {
                unread = nil
                return say(VoiceLines.noSession)
            }
            // A plan can open while the fetch is out; it is what is open now.
            if live.planGate != nil { return reread(of: target, after: rereads) }
            switch prompt {
            case .permission?, .question?:
                unread = nil
                // The prompt is already fetched: speaking it does not ask the Mac again. Not
                // spoken means it was answered meanwhile, so read what is open now instead.
                if !session.speakFetched(prompt, for: live) { reread(of: target, after: rereads) }
            case .signIn?, nil:
                readReply(of: target, rereads: rereads)
            }
        }
    }

    /// The open plan, from the gate when the Mac sent its text, else from the transcript.
    private func readPlan(_ gate: WirePlanGate, of target: UUID, rereads: Int) {
        if let plan = gate.plan, !plan.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return speakPlan(plan, gate: gate, of: target)
        }
        fleet.latestItems(for: target) { [weak self] result in
            guard let self, fleet.isConnected else { return }
            // The fetch took time: if the plan was answered or replaced meanwhile, its text is
            // stale news and speaking it would describe a decision already made. "Read it" still
            // answers, with whatever is open now.
            guard liveSession(target)?.planGate?.callID == gate.callID else {
                return reread(of: target, after: rereads)
            }
            guard let items = try? result.get(),
                  let plan = SessionTimelineScreen.transcriptPlan(for: gate, in: items)
            else {
                unread = nil
                return say(VoiceLines.couldNotRead)
            }
            speakPlan(plan, gate: gate, of: target)
        }
    }

    /// Reads what is open now, after a fetch found the world had moved. At most `maxRereads`
    /// times in a row, so a gate that keeps changing under successive fetches ends in "I could
    /// not read that" rather than in a loop.
    private func reread(of target: UUID, after rereads: Int) {
        guard rereads < Self.maxRereads else {
            unread = nil
            return say(VoiceLines.couldNotRead)
        }
        read(more: false, rereads: rereads + 1)
    }

    private static let maxRereads = 2

    private func speakPlan(_ plan: String, gate: WirePlanGate, of target: UUID) {
        let chunks = SpokenText.planChunks(plan)
        guard let first = chunks.first else {
            unread = nil
            return say(VoiceLines.couldNotRead)
        }
        let rest = Array(chunks.dropFirst())
        unread = (target, rest, gate.callID)
        say(rest.isEmpty ? first : first + " " + VoiceLines.readMoreOffer, opensFollowUp: true)
    }

    /// The last reply, cleaned: whole when it fits in one chunk, else its brief and the offer.
    private func readReply(of target: UUID, rereads: Int) {
        fleet.latestItems(for: target) { [weak self] result in
            guard let self, fleet.isConnected else { return }
            // A plan that opened while the fetch was out outranks the reply.
            if liveSession(target)?.planGate != nil { return reread(of: target, after: rereads) }
            guard let items = try? result.get() else {
                unread = nil
                return say(VoiceLines.couldNotRead)
            }
            let text = SpokenText.lastReply(in: items).map(SpokenText.clean) ?? ""
            guard !text.isEmpty else {
                unread = nil
                return say(VoiceLines.nothingToRead)
            }
            if SpokenText.chunks(text).count <= 1 {
                unread = (target, [], nil)
                return say(text, opensFollowUp: true)
            }
            let cut = SpokenText.briefAndRest(text)
            unread = (target, cut.rest, nil)
            say(cut.rest.isEmpty ? cut.brief : cut.brief + " " + VoiceLines.readMoreOffer, opensFollowUp: true)
        }
    }

    // MARK: Helpers

    private static func notBusyLine(_ wire: WireSession) -> String {
        wire.activity == "waiting" ? VoiceLines.waitingNotWorking : VoiceLines.notWorking
    }

    private static func needsInput(_ s: WireSession) -> Bool { s.activity == "waiting" && !s.answerless }

    private func liveSession(_ id: UUID) -> WireSession? { fleet.voiceSessions.first { $0.id == id } }

    /// Silent once voice mode is off: an ack or a fetched read-out landing after that must
    /// not speak from a phone the maintainer has stopped listening to.
    private func say(
        _ line: String, earcon: Earcon? = nil, opensFollowUp: Bool = false, onEnd: (() -> Void)? = nil
    ) {
        guard session.isOn else { return }
        session.queue.enqueue(line, tier: 1, earcon: earcon, opensFollowUp: opensFollowUp, onEnd: onEnd)
    }
}
