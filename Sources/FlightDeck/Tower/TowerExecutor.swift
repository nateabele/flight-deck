import FleetKit
import Foundation
import OSLog

/// A prompt held until its session's turn ends.
struct TowerWait: Equatable {
    var session: UUID
    var text: String
    var token: UUID
    var since: Date
}

/// Carries out actions the gate already approved, through `TowerFleetPort` (the same store calls
/// a tap makes). It never decides whether an action is allowed: a held "close" or "allow" has
/// had its yes checked before it gets here. What it owns is the words said back and the one
/// thing that outlives a request, the prompts held for a busy session.
@MainActor
final class TowerExecutor {
    private static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "tower")

    /// How long a redirect waits for the interrupted turn to end, and a new session for its
    /// first status. Fixed here and passed to the port, so tests assert them without waiting.
    static let redirectWait: Duration = .seconds(10)
    static let openWait: Duration = .seconds(30)

    private let port: TowerFleetPort
    private let now: () -> Date
    private(set) var waiting: [TowerWait] = []
    /// The names the held prompts were made under: a closed session can no longer say its own.
    private var names: [UUID: String] = [:]
    /// Held prompts this executor already delivered, so a `.duplicate` for one of them is the
    /// expected echo and anything else is a prompt the store refused.
    private var delivered: Set<UUID> = []

    /// Lines the phone plan speaks on its own: a held prompt that went out, or could not, and
    /// "Checking." while a question about a session takes more than two seconds.
    let news: AsyncStream<String>
    private let newsOut: AsyncStream<String>.Continuation

    init(port: TowerFleetPort, now: @escaping () -> Date = Date.init) {
        self.port = port
        self.now = now
        (news, newsOut) = AsyncStream<String>.makeStream()
        port.onFleetChange { [weak self] in self?.recheckWaiting() }
    }

    /// Puts a line on `news` that is not about a held prompt. For the investigation's
    /// "Checking.": there is no streaming reply channel, and the reply itself comes only with
    /// the answer, so `news` is the one way to say something before it.
    func announce(_ line: String) { newsOut.yield(line) }

    // MARK: run

    /// `token` identifies the whole request and `index` the step within it. The store drops a
    /// repeated token per tab whatever the text, so one shared token would swallow a second
    /// prompt to the same session in one request. Each step gets its own token, derived only
    /// from the request token and the index: a resent request derives the same ones and still
    /// dedupes, while two steps never collide.
    func run(_ step: TowerResolved, token request: UUID, index: Int = 0) async -> TowerDone {
        let token = Self.stepToken(request, index)
        switch step.action {
        case .open(let project, let agent, let name, let prompt):
            return await open(project: project, agent: agent, name: name, prompt: prompt, token: token)
        case .investigate, .repeatLast:
            // Neither changes the fleet; the service answers them from the transcript and the
            // last reply. Reaching here is a wiring slip, and says so rather than going quiet.
            return TowerDone(session: step.session, line: "I can't do that one from here.")
        default:
            break
        }
        guard let id = step.session else { return TowerDone(session: nil, line: "Which session?") }
        let name = name(of: id)
        func done(_ line: String) -> TowerDone { TowerDone(session: id, line: line) }

        switch step.action {
        case .prompt(_, let text, let mode):
            return done(await prompt(text, mode: mode, to: id, name: name, token: token))
        case .answer(_, let option, _, let text):
            let view = port.view().sessions.first { $0.id == id }
            guard let call = step.call else { return done("\(name) isn't asking anything.") }
            let answer: PromptAnswer
            if let option {
                guard (view?.optionLabels.indices ?? 0..<0).contains(option - 1) || (view?.optionCount ?? 0) >= option, option >= 1 else {
                    return done("Which option?")
                }
                // The gate counts from 1, the way a person does; the dialog counts from 0.
                let labels = view?.optionLabels ?? []
                let label = labels.indices.contains(option - 1) ? labels[option - 1] : ""
                answer = .answers([[AnswerSelection(index: option - 1, label: label)]])
            } else if let text {
                answer = .answers([[.typed(text, optionCount: view?.optionCount ?? view?.optionLabels.count ?? 0)]])
            } else {
                return done("Which option?")
            }
            return done(Self.line(await port.answer(answer, call: call, in: id, token: token), name))
        case .allow, .deny:
            guard let call = step.call else { return done("\(name) isn't waiting on a request.") }
            var answer = PromptAnswer.deny
            if case .allow = step.action { answer = .allow }
            return done(Self.line(await port.answer(answer, call: call, in: id, token: token), name))
        case .approvePlan(_, let feedback):
            guard let call = step.call else { return done("\(name) has no plan waiting.") }
            let ok = await port.resolvePlan(id, call: call, approve: true, feedback: feedback, token: token)
            return done(ok ? "Approved \(name)'s plan." : "I couldn't approve \(name)'s plan.")
        case .sendBackPlan(_, let feedback):
            guard let call = step.call else { return done("\(name) has no plan waiting.") }
            let ok = await port.resolvePlan(id, call: call, approve: false, feedback: feedback, token: token)
            return done(ok ? "Sent \(name)'s plan back." : "I couldn't send \(name)'s plan back.")
        case .interrupt:
            if let code = port.interrupt(id) { return done(Self.interruptLine(code, name)) }
            return done("Stopped \(name).")
        case .select:
            port.select(id)
            return done("Showing \(name).")
        case .close:
            port.close(id)
            return done("Closed \(name).")
        case .open, .investigate, .repeatLast:
            return done("I can't do that one from here.")
        }
    }

    static func stepToken(_ request: UUID, _ index: Int) -> UUID {
        var b = request.uuid
        // XOR into the last two bytes: index 0 leaves the token unchanged.
        b.14 ^= UInt8(truncatingIfNeeded: index >> 8)
        b.15 ^= UInt8(truncatingIfNeeded: index)
        return UUID(uuid: b)
    }

    // MARK: prompts

    private func prompt(_ text: String, mode: TowerPromptMode, to id: UUID, name: String, token: UUID) async -> String {
        let activity = port.activity(of: id)
        let idle = activity == nil || activity == "idle"
        switch mode {
        case .now:
            return sendLine(port.submit(text, token: token, to: id), name, idle: idle)
        case .redirect:
            if !idle {
                // The store's own interrupt, so an idle tab never gets a key typed into its prompt.
                let code = port.interrupt(id)
                if let code, code != "not_busy" { return Self.interruptLine(code, name) }
                if code == nil, await !port.waitForActivity(id, toBe: "idle", within: Self.redirectWait) {
                    return "\(name) didn't stop, so I sent nothing."
                }
            }
            return sendLine(port.submit(text, token: token, to: id), name, idle: true)
        case .wait:
            if idle { return sendLine(port.submit(text, token: token, to: id), name, idle: true) }
            // A retried request must not hold the same prompt twice.
            if !waiting.contains(where: { $0.token == token && $0.session == id }) {
                waiting.append(TowerWait(session: id, text: text, token: token, since: now()))
                names[id] = name
            }
            return "I'll tell \(name) when it finishes."
        }
    }

    /// "Sent" wording is only for a prompt the store took: `.sent` to a session with nothing
    /// running is "Told"; one that went in mid-turn, or was queued, is "Passed along".
    private func sendLine(_ d: SessionStore.PromptDispatch, _ name: String, idle: Bool) -> String {
        switch d {
        case .sent: return idle ? "Told \(name)." : "Passed along to \(name)."
        case .queued: return "Passed along to \(name)."
        default: return Self.refusal(d, name)
        }
    }

    private static func refusal(_ d: SessionStore.PromptDispatch, _ name: String) -> String {
        switch d {
        case .sent, .queued: return "Told \(name)."   // unreachable: callers take these first
        case .duplicate: return "I already sent that to \(name)."
        case .rejected(.empty): return "There was nothing to send."
        case .rejected(.tooLong): return "That's too long to send."
        case .rejected(.controlCharacters): return "I can't send that text."
        case .unknownSession: return "That session is gone."
        case .unsupportedAgent: return "\(name) can't take typed prompts."
        case .notRunning: return "\(name) isn't running."
        }
    }

    /// The same refusals as a clause, for a held prompt that cannot go out.
    private static func reason(_ d: SessionStore.PromptDispatch, _ name: String) -> String {
        switch d {
        case .unknownSession: return "\(name) closed"
        case .unsupportedAgent: return "\(name) can't take typed prompts"
        case .notRunning: return "\(name) isn't running"
        case .rejected: return "I couldn't send it"
        case .sent, .queued, .duplicate: return ""
        }
    }

    private static func line(_ d: SessionStore.AnswerDispatch, _ name: String) -> String {
        switch d {
        case .dispatched: return "Answered \(name)."
        case .duplicate: return "I already answered \(name)."
        case .unknownSession: return "That session is gone."
        case .unsupportedAgent: return "I can't answer for \(name)'s agent."
        case .notWaiting: return "\(name) isn't waiting on anything."
        case .unanswerable: return "\(name)'s question has to be answered at the Mac."
        case .promptNameable: return "\(name)'s dialog has to be answered at the Mac."
        case .unreadableScreen: return "I couldn't read \(name)'s screen. Try again."
        case .promptChanged: return "\(name)'s question changed. Ask me again."
        }
    }

    private static func interruptLine(_ code: String, _ name: String) -> String {
        switch code {
        case "not_busy": return "\(name) isn't working on anything."
        case "waiting": return "\(name) is waiting on an answer, so I left it alone."
        case "unknown_session": return "That session is gone."
        case "unreadable_screen": return "I couldn't reach \(name)'s terminal."
        default: return "I couldn't stop \(name)."
        }
    }

    // MARK: open

    private func open(project: String?, agent: String?, name: String?, prompt: String?, token: UUID) async -> TowerDone {
        switch await port.open(project: project, agent: agent, name: name) {
        case .failure(let refusal):
            return TowerDone(session: nil, line: refusal.line)
        case .success(let id):
            let shown = port.view().sessions.first { $0.id == id }?.name ?? name ?? "the new session"
            guard let prompt, !prompt.isEmpty else { return TowerDone(session: id, line: "Opened \(shown).") }
            // A session typed into before it has booted can lose the text, so wait for it to
            // report in. If it never does, say so: sending blind is how a first prompt vanishes.
            guard await port.waitForActivity(id, toBe: "idle", within: Self.openWait) else {
                return TowerDone(session: id, line: "Opened \(shown), but I didn't send the prompt.")
            }
            switch port.submit(prompt, token: token, to: id) {
            case .sent, .queued:
                return TowerDone(session: id, line: "Opened \(shown) and told it.")
            case let other:
                return TowerDone(session: id, line: "Opened \(shown). " + Self.refusal(other, shown))
            }
        }
    }

    // MARK: held prompts

    private func name(of id: UUID) -> String {
        port.view().sessions.first { $0.id == id }?.name ?? names[id] ?? "that session"
    }

    /// Runs after any status or session-list change: sends what can go, announces what cannot.
    private func recheckWaiting() {
        guard !waiting.isEmpty else { return }
        let view = port.view()
        var keep: [TowerWait] = []
        for held in waiting {
            guard let s = view.sessions.first(where: { $0.id == held.session }) else {
                newsOut.yield("\(names[held.session] ?? "That session") closed before I could pass on: \(held.text)")
                continue
            }
            guard s.activity == "idle" else { keep.append(held); continue }
            let dispatch = port.submit(held.text, token: held.token, to: held.session)
            switch dispatch {
            case .sent, .queued:
                delivered.insert(held.token)
                newsOut.yield("\(s.name) finished, so I passed on: \(held.text)")
            case .duplicate:
                // Ours already went out under this token: quiet. Any other duplicate means the
                // store dropped the text, and words are never lost without a line.
                if !delivered.contains(held.token) {
                    newsOut.yield("\(s.name) had already taken that message, so I couldn't pass on: \(held.text)")
                }
            default:
                newsOut.yield("\(Self.reason(dispatch, s.name)), so I couldn't pass on: \(held.text)")
            }
        }
        waiting = keep
        names = names.filter { n in waiting.contains { $0.session == n.key } }
    }

    /// The Mac app is quitting. Held prompts live only in memory, so each one is announced and
    /// the log records how many, never what they said: conversation text is not logged.
    func shutdown() {
        guard !waiting.isEmpty else { return }
        Self.logger.info("tower closing with \(self.waiting.count, privacy: .public) held prompts undelivered")
        for held in waiting {
            newsOut.yield("The Mac app closed before I could pass on to \(names[held.session] ?? "that session"): \(held.text)")
        }
        waiting = []
        names = [:]
    }
}
