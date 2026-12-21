import FleetKit
import Foundation

/// `flightdeck landing`: how an intake's branch reaches main. People use `status`, `log` and `retry`.
/// The last four are the answers of the Integrator, the agent tab that Flight Deck asks when a
/// landing needs a hand; the app knows which landing that is from the tab, so they name no intake.
/// `--intake` is for a person who answers in the Integrator's place. `--about` names the question, so
/// that a late answer cannot count for the next one.
public enum LandingCommand: Equatable {
    /// `project` as typed; none lets the app decide.
    case status(project: String?)
    /// `intake` as typed (`CLIIntakeResolver`).
    case log(intake: String)
    case retry(intake: String)
    case resolved(intake: String?, about: String? = nil)
    case blame(tasks: [String], reason: String, intake: String?, about: String? = nil)
    case file(title: String, body: String?, intake: String?, about: String? = nil)
    case notOurs(reason: String, intake: String?, about: String? = nil)
}

enum LandingArguments {
    /// The help page the four Integrator verbs share.
    static let integratorTopic = "landing integrator"
    static let integratorVerbs: Set<String> = ["resolved", "blame", "file", "not-ours"]

    static func parse(_ c: inout CLIArguments.Cursor, input: CLIInputs.MessageSource) throws -> CLICommand {
        let sub = try c.requirePositional("landing: missing subcommand (status, log or retry)")
        let verb = "landing \(sub)"
        switch sub {
        case "status":
            let project = c.optionalPositional()
            if let flag = c.nextFlag() { throw CLIArguments.Cursor.unknownFlag(flag, in: verb) }
            return .landing(.status(project: project))
        case "log":
            return .landing(.log(intake: try intake(&c, verb)))
        case "retry":
            return .landing(.retry(intake: try intake(&c, verb)))
        case "resolved":
            var intake: String?, about: String?
            while let flag = c.nextFlag() {
                switch flag {
                case "--about": about = try question(&c, verb)
                case "--intake": intake = try c.require(after: flag)
                default: throw CLIArguments.Cursor.unknownFlag(flag, in: verb)
                }
            }
            return .landing(.resolved(intake: intake, about: about))
        case "blame":
            var reason: String?, file: String?, intake: String?, about: String?
            while let flag = c.nextFlag() {
                switch flag {
                case "--reason": reason = try c.require(after: flag)
                case "--file": file = try c.require(after: flag)
                case "--about": about = try question(&c, verb)
                case "--intake": intake = try c.require(after: flag)
                default: throw CLIArguments.Cursor.unknownFlag(flag, in: verb)
                }
            }
            var tasks = [try c.requirePositional("\(verb): missing task")]
            while let next = c.optionalPositional() { tasks.append(next) }
            return .landing(.blame(tasks: tasks, reason: try words(reason, file, input, verb, "--reason"), intake: intake, about: about))
        case "file":
            var title: String?, body: String?, file: String?, intake: String?, about: String?
            while let flag = c.nextFlag() {
                switch flag {
                case "--title": title = try c.require(after: flag)
                case "--body": body = try c.require(after: flag)
                case "--file": file = try c.require(after: flag)
                case "--about": about = try question(&c, verb)
                case "--intake": intake = try c.require(after: flag)
                default: throw CLIArguments.Cursor.unknownFlag(flag, in: verb)
                }
            }
            guard let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CLIUsageError("\(verb): missing --title TEXT") }
            // A title is one line: it heads a task, and a newline would start its description.
            guard !title.contains(where: \.isNewline) else { throw CLIUsageError("\(verb): --title is one line; put the rest in --body") }
            let text = body == nil && file == nil ? nil : try input.resolve(inline: body, file: file, verb: verb)
            return .landing(.file(title: title, body: text, intake: intake, about: about))
        case "not-ours":
            var reason: String?, file: String?, intake: String?, about: String?
            while let flag = c.nextFlag() {
                switch flag {
                case "--reason": reason = try c.require(after: flag)
                case "--file": file = try c.require(after: flag)
                case "--about": about = try question(&c, verb)
                case "--intake": intake = try c.require(after: flag)
                default: throw CLIArguments.Cursor.unknownFlag(flag, in: verb)
                }
            }
            return .landing(.notOurs(reason: try words(reason, file, input, verb, "--reason"), intake: intake, about: about))
        default:
            throw CLIUsageError("landing: unknown subcommand \"\(sub)\"")
        }
    }

    private static func intake(_ c: inout CLIArguments.Cursor, _ verb: String) throws -> String {
        let name = try c.requirePositional("\(verb): missing intake")
        if let flag = c.nextFlag() { throw CLIArguments.Cursor.unknownFlag(flag, in: verb) }
        return name
    }

    /// What `--about` names. Never empty: sent as nothing, it would answer whatever question is open.
    private static func question(_ c: inout CLIArguments.Cursor, _ verb: String) throws -> String {
        let id = try c.require(after: "--about").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { throw CLIUsageError("\(verb): --about is empty") }
        return id
    }

    /// A reason, from `--reason TEXT` (`-` is stdin) or `--file PATH`, and never empty: the answer is
    /// read by the person who sees the landing's history.
    private static func words(_ inline: String?, _ file: String?, _ input: CLIInputs.MessageSource, _ verb: String, _ flag: String) throws -> String {
        guard inline != nil || file != nil else { throw CLIUsageError("\(verb): missing \(flag) TEXT") }
        let text = try input.resolve(inline: inline, file: file, verb: verb)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CLIUsageError("\(verb): \(flag) is empty") }
        return text
    }
}

enum LandingStatus { static let ok = "ok", refused = "refused", none = "none" }

enum LandingErrors {
    /// How an app that cannot land branches answers: one from before them, or one still without them.
    static let noLandings: Set<String> = ["unsupported", "unhandled", "not_implemented"]
}

enum LandingOutput {
    /// What the app says about a landing: its own sentence, or the raw stage when it sent none (and
    /// when this build does not know the stage, as printed).
    static func words(_ landing: WireLanding) -> String {
        let line = landing.line.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = line.isEmpty ? landing.stage : line
        return landing.needsYou ? text + " (needs you)" : text
    }

    static func table(_ rows: [WireLandingRow], now: Date) -> String {
        var cells = [["INTAKE", "BRANCH", "WAVE", "LANDING", "SINCE"]]
        for row in rows {
            guard let landing = row.landing else {
                cells.append([row.title, row.branch, "-", "no landing", "-"])
                continue
            }
            cells.append([row.title, row.branch, landing.wave.map(String.init) ?? "-", words(landing),
                          CLIOutput.relative(landing.since, now: now)])
        }
        return CLIOutput.columns(cells)
    }
}

/// What a landing verb needs from the `CLIRunner` around it (`LockRunnerHooks`' reason).
struct LandingRunnerHooks {
    var send: (FleetRequest) -> Int
    var expect: (_ cid: Int, _ handler: @escaping (ServerFrame) -> Void) -> Void
    var out: (String) -> Void
    var err: (String) -> Void
    /// One error line the way every verb prints it, then exit 1.
    var fail: (_ code: String, _ message: String?) -> Void
    var finish: (Int32) -> Void
    /// The id of the project `P` names, or nil after the runner has reported why not and finished (exit 2).
    var resolveProject: (String) -> UUID?
    /// The same for an intake.
    var resolveIntake: (String) -> UUID?
}

/// One landing verb from request to exit: 0 done, 1 refused, 2 usage, 69 not running (the runner's).
/// Every answer is the app's own, asked just now: nothing here remembers an older one.
final class LandingCommandRunner {
    private let command: LandingCommand
    private let wantsJSON: Bool
    private let askedJSON: Bool
    private let hooks: LandingRunnerHooks
    private let now: () -> Date
    /// A request is out and its answer has not come.
    private var awaiting = false
    /// What the request does: a read changes nothing, so a lost answer is only worth trying again.
    private var changes = false

    init(command: LandingCommand, wantsJSON: Bool, askedJSON: Bool, hooks: LandingRunnerHooks, now: @escaping () -> Date = Date.init) {
        self.command = command
        self.wantsJSON = wantsJSON
        self.askedJSON = askedJSON
        self.hooks = hooks
        self.now = now
    }

    /// The socket dropped. True when this runner has ended the command because of it.
    func disconnected() -> Bool {
        guard awaiting else { return false }
        awaiting = false
        if changes {
            hooks.err("Flight Deck closed the connection before it answered, so this may or may not have happened. Run `flightdeck landing status` to see.")
            hooks.finish(1)
        } else {
            hooks.err("Flight Deck closed the connection. Try again.")
            hooks.finish(69)
        }
        return true
    }

    func start() {
        typealias Op = WireLandingRequest.Op
        switch command {
        case .status(let token):
            var project: String?
            if let token {
                guard let id = hooks.resolveProject(token) else { return }
                project = id.uuidString
            }
            ask(WireLandingRequest(op: Op.status, project: project)) { [self] reply in
                // Only what this build knows is shown: a newer app's status is a refusal, as for the other verbs.
                guard reply.status == LandingStatus.ok || reply.status == LandingStatus.none else { return refuse(reply) }
                if wantsJSON { hooks.out(CLIOutput.json(reply)) }
                else if reply.landings.isEmpty { hooks.out(Self.said(reply, "No intake has a branch of its own.")) }
                else { hooks.out(LandingOutput.table(reply.landings, now: now())) }
                hooks.finish(0)
            }
        case .log(let name):
            guard let id = hooks.resolveIntake(name) else { return }
            ask(WireLandingRequest(op: Op.log, intake: id.uuidString)) { [self] reply in
                guard reply.status == LandingStatus.ok else { return refuse(reply) }
                if askedJSON { hooks.out(CLIOutput.json(reply)) } else { printLog(reply) }
                hooks.finish(0)
            }
        case .retry(let name):
            guard let id = hooks.resolveIntake(name) else { return }
            answered(WireLandingRequest(op: Op.retry, intake: id.uuidString), done: "Landing again.")
        case .resolved(let name, let about):
            guard let id = optionalIntake(name) else { return }
            answered(WireLandingRequest(op: Op.resolved, intake: id.value?.uuidString, about: about), done: "Done.")
        case .blame(let tasks, let reason, let name, let about):
            guard let id = optionalIntake(name) else { return }
            answered(WireLandingRequest(op: Op.blame, intake: id.value?.uuidString, tasks: tasks, text: reason, about: about), done: "Done.")
        case .file(let title, let body, let name, let about):
            guard let id = optionalIntake(name) else { return }
            answered(WireLandingRequest(op: Op.file, intake: id.value?.uuidString, title: title, text: body, about: about), done: "Done.")
        case .notOurs(let reason, let name, let about):
            guard let id = optionalIntake(name) else { return }
            answered(WireLandingRequest(op: Op.notOurs, intake: id.value?.uuidString, text: reason, about: about), done: "Done.")
        }
    }

    /// A box, so "no intake named" and "resolution failed" differ: the caller stops on nil.
    private func optionalIntake(_ name: String?) -> Box? {
        guard let name else { return Box(value: nil) }
        return hooks.resolveIntake(name).map { Box(value: $0) }
    }
    private struct Box { var value: UUID? }

    private func printLog(_ reply: WireLandingReply) {
        let paths = reply.landings.map { row in row.log ?? "No log yet for \(row.branch)." }
        if paths.isEmpty { hooks.out("There is no log yet.") } else { paths.forEach(hooks.out) }
        if let text = reply.text, !text.isEmpty { hooks.out(text) }
    }

    private static func said(_ reply: WireLandingReply, _ fallback: String) -> String {
        if let text = reply.text, !text.isEmpty { return text }
        return fallback
    }

    /// A verb that changes something: its sentence, or `done`.
    private func answered(_ request: WireLandingRequest, done: String) {
        ask(request) { [self] reply in
            guard reply.status == LandingStatus.ok else { return refuse(reply) }
            hooks.out(askedJSON ? CLIOutput.json(reply) : Self.said(reply, done))
            hooks.finish(0)
        }
    }

    private func ask(_ request: WireLandingRequest, _ answered: @escaping (WireLandingReply) -> Void) {
        let cid = hooks.send(.landing(request))
        awaiting = true
        changes = !WireLandingRequest.Op.readOps.contains(request.op)
        hooks.expect(cid) { [self] frame in
            awaiting = false
            switch frame {
            case .landing(_, let reply): answered(reply)
            case .err(_, let code, _) where LandingErrors.noLandings.contains(code):
                hooks.fail(code, "this Flight Deck cannot land branches. Update it.")
            case .err(_, let code, let message): hooks.fail(code, message)
            default: hooks.fail("unexpected_reply", nil)
            }
        }
    }

    /// `refused`, and `none` where a verb needed something to act on. The app's words go to stderr.
    private func refuse(_ reply: WireLandingReply) {
        if askedJSON { hooks.out(CLIOutput.json(reply)) }
        hooks.err(Self.said(reply, reply.status == LandingStatus.none ? "There is nothing to land." : "Flight Deck did not do that."))
        hooks.finish(1)
    }
}
