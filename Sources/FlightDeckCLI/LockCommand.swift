import FleetKit
import Foundation

/// `flightdeck lock`: which agent is editing which file. The last two are hidden and run by hooks
/// (`LockHookEntry`), never by `CLIRunner`.
public enum LockCommand: Equatable {
    /// `project` as typed; none is the caller's own project, or every project from a shell.
    case list(project: String?)
    /// Paths as typed (`LockPath`).
    case why(path: String)
    case add(paths: [String], shared: Bool)
    case release(paths: [String], all: Bool)
    case wait(path: String, timeout: TimeInterval)
    /// `lock check --staged`: git's commit guard.
    case check
    /// `lock edit-hook --agent A`: what an agent runs before each edit.
    case editHook(EditHook.Agent)
}

enum LockArguments {
    static let defaultWait = 90
    /// An agent's shell command is cut off at 10 minutes.
    static let longestWait = 540

    static func parse(_ c: inout CLIArguments.Cursor) throws -> CLICommand {
        let sub = try c.requirePositional("lock: missing subcommand (list, why, add, release or wait)")
        let verb = "lock \(sub)"
        switch sub {
        case "list":
            return .lock(.list(project: c.optionalPositional()))
        case "why":
            return .lock(.why(path: try path(&c, verb)))
        case "add":
            var shared = false
            while let flag = c.nextFlag() {
                guard flag == "--shared" else { throw CLIArguments.Cursor.unknownFlag(flag, in: verb) }
                shared = true
            }
            return .lock(.add(paths: try paths(&c, verb), shared: shared))
        case "release":
            var all = false
            while let flag = c.nextFlag() {
                guard flag == "--all" else { throw CLIArguments.Cursor.unknownFlag(flag, in: verb) }
                all = true
            }
            // With --all a path is left over, which `CLIArguments.parse` refuses by name.
            return .lock(.release(paths: all ? [] : try paths(&c, verb), all: all))
        case "wait":
            var timeout = defaultWait
            while let flag = c.nextFlag() {
                guard flag == "--timeout" else { throw CLIArguments.Cursor.unknownFlag(flag, in: verb) }
                timeout = try c.seconds(after: flag)
            }
            guard (0...longestWait).contains(timeout) else {
                throw CLIUsageError("lock wait: --timeout is at most \(longestWait) seconds, got \(timeout)")
            }
            return .lock(.wait(path: try path(&c, verb), timeout: TimeInterval(timeout)))
        case "check":
            guard c.nextFlag() == "--staged" else { throw CLIUsageError("lock check: missing --staged") }
            return .lock(.check)
        case "edit-hook":
            guard c.nextFlag() == "--agent", let agent = EditHook.Agent(rawValue: try c.require(after: "--agent")) else {
                throw CLIUsageError("lock edit-hook: missing --agent claude|codex|grok|gemini")
            }
            return .lock(.editHook(agent))
        default:
            throw CLIUsageError("lock: unknown subcommand \"\(sub)\"")
        }
    }

    private static func path(_ c: inout CLIArguments.Cursor, _ verb: String) throws -> String {
        let path = try c.requirePositional("\(verb): missing path")
        guard !path.isEmpty else { throw CLIUsageError("\(verb): the path is empty") }
        return path
    }

    private static func paths(_ c: inout CLIArguments.Cursor, _ verb: String) throws -> [String] {
        var paths = [try path(&c, verb)]
        while let next = c.optionalPositional() {
            guard !next.isEmpty else { throw CLIUsageError("\(verb): the path is empty") }
            paths.append(next)
        }
        return paths
    }
}

/// A PATH as typed, as the app must be asked about it. A token such as `stack:db` names no file and
/// is sent as it is.
enum LockPath {
    static func isToken(_ path: String) -> Bool {
        path.firstIndex(of: ":").map { !path[..<$0].contains("/") } ?? false
    }

    static func absolute(_ path: String, cwd: String) -> String {
        path.hasPrefix("/") || isToken(path) ? path : cwd + "/" + path
    }

    /// A refused agent is shown a path from the top of its checkout, and may type that in any folder:
    /// a path with nothing here by that name is taken from the top.
    static func shown(_ path: String, cwd: String, checkout: String?) -> String {
        let here = absolute(path, cwd: cwd)
        guard let checkout, here != path, !path.hasPrefix("./"), !path.hasPrefix("../") else { return here }
        var info = stat()
        return lstat(here, &info) == 0 ? here : checkout + "/" + path
    }
}

enum LockStatus { static let ok = "ok", held = "held", deadlock = "deadlock", unmanaged = "unmanaged" }

extension WireLockReply {
    /// What a refused caller reads. Never empty, whatever the app sent.
    var refusal: String {
        if let text, !text.isEmpty { return text }
        return locks.first.map { "\($0.path) is being edited by \($0.agent)." } ?? "Another agent is editing this file."
    }
}

enum LockErrors {
    /// How an app that has no file locks answers: one from before them, or one built without them.
    static let noLocks: Set<String> = ["unsupported", "unhandled", "not_implemented"]
}

enum LockOutput {
    static func table(_ locks: [WireLock], now: Date) -> String {
        guard !locks.isEmpty else { return "No file locks." }
        let several = Set(locks.map(\.project)).count > 1
        var rows = [["PROJECT", "FILE", "AGENT", "TASK", "MODE", "SINCE"]]
        rows += locks.map {
            [($0.project as NSString).lastPathComponent, $0.path, $0.agent, $0.task ?? "-", $0.mode, CLIOutput.relative($0.since, now: now)]
        }
        return CLIOutput.columns(several ? rows : rows.map { Array($0.dropFirst()) })
    }
}

/// What a lock verb needs from the `CLIRunner` around it (`InfraRunnerHooks`' reason).
struct LockRunnerHooks {
    var send: (FleetRequest) -> Int
    var expect: (_ cid: Int, _ handler: @escaping (ServerFrame) -> Void) -> Void
    var out: (String) -> Void
    var err: (String) -> Void
    /// One error line the way every verb prints it, then exit 1.
    var fail: (_ code: String, _ message: String?) -> Void
    var finish: (Int32) -> Void
    var schedule: (TimeInterval, @escaping () -> Void) -> Void
    /// The path of the project `P` names, or nil after the runner has reported why not and finished.
    var resolveProject: (String) -> String?
}

/// One lock verb from request to exit: 0 done or free, 1 held, refused or timed out, 3 when waiting
/// would never end. Prose even to a pipe, because agents read it; `list` is JSON there, like `ls`.
final class LockCommandRunner {
    private static let pollInterval: TimeInterval = 2
    /// An app that has just started has not read the project's checkout yet, and says it keeps no
    /// locks. A wait believes it on the third answer in a row.
    private static let patience = 3

    private let command: LockCommand
    private let cwd: String
    private let wantsJSON: Bool
    private let askedJSON: Bool
    private let hooks: LockRunnerHooks

    private var waiting: WireLockRequest?
    private var connected = true
    /// The poll in flight or scheduled; one from before a reconnect is stale.
    private var poll = 0
    private var refusedPolls = 0
    private var lastHeld: WireLockReply?

    init(command: LockCommand, cwd: String, wantsJSON: Bool, askedJSON: Bool, hooks: LockRunnerHooks) {
        self.command = command
        self.cwd = cwd
        self.wantsJSON = wantsJSON
        self.askedJSON = askedJSON
        self.hooks = hooks
    }

    func start() {
        typealias Op = WireLockRequest.Op
        switch command {
        case .list(let token):
            var paths: [String] = []
            if let token {
                guard let project = hooks.resolveProject(token) else { return }
                paths = [project]
            }
            ask(WireLockRequest(op: Op.list, paths: paths)) { [self] reply in
                guard reply.status == LockStatus.ok else { return refuse(reply) }
                hooks.out(wantsJSON ? CLIOutput.json(reply.locks) : LockOutput.table(reply.locks, now: Date()))
                hooks.finish(0)
            }
        case .why(let path):
            let checkout = checkout()
            // An absolute path says which project it is in; any other is in this one.
            ask(WireLockRequest(op: Op.why, paths: [LockPath.shown(path, cwd: cwd, checkout: checkout)],
                                checkout: path.hasPrefix("/") ? nil : checkout)) { [self] reply in
                guard reply.status == LockStatus.ok || reply.status == LockStatus.held else { return refuse(reply) }
                let held = reply.status == LockStatus.held
                say(reply, [reply.text ?? (held ? reply.refusal : "Flight Deck keeps no file locks for \(path).")])
                hooks.finish(held ? 1 : 0)
            }
        case .add(let paths, let shared):
            ask(WireLockRequest(op: Op.add, paths: paths.map { LockPath.absolute($0, cwd: cwd) }, shared: shared ? true : nil)) { [self] reply in
                guard reply.status == LockStatus.ok else { return refuse(reply) }
                say(reply, reply.text.map { [$0] } ?? reply.locks.map { "Locked \($0.path)." })
                hooks.finish(0)
            }
        case .release(let paths, let all):
            let checkout = checkout()
            ask(WireLockRequest(op: Op.release, paths: paths.map { LockPath.shown($0, cwd: cwd, checkout: checkout) },
                                checkout: checkout, all: all ? true : nil)) { [self] reply in
                guard reply.status == LockStatus.ok else { return refuse(reply) }
                say(reply, reply.locks.isEmpty ? ["There was nothing to release."] : reply.locks.map { "Released \($0.path)." })
                hooks.finish(0)
            }
        case .wait(let path, _):
            waiting = WireLockRequest(op: Op.wait, paths: [LockPath.shown(path, cwd: cwd, checkout: checkout())])
            pollNow()
        case .check, .editHook:
            break // `LockHookEntry`'s: main.swift runs them before there is a runner
        }
    }

    // MARK: wait

    /// The connection is gone. Nothing may be sent until the next one is ready: it would go out ahead
    /// of that connection's hello, and the app hangs up on that.
    func disconnected() {
        connected = false
        poll += 1
    }

    /// Connected, for the first time or again.
    func ready() {
        guard waiting != nil, !connected else { return }
        connected = true
        pollNow()
    }

    /// The wait's time is up.
    func expired() {
        guard case .wait(_, let timeout) = command else { return }
        let waited = "Waited \(Int(timeout)) s."
        guard let lastHeld else {
            hooks.err("\(waited) Flight Deck did not answer.")
            return hooks.finish(1)
        }
        hooks.err("\(waited) The file is not free yet.")
        refuse(lastHeld)
    }

    private func pollNow() {
        guard let waiting, connected else { return }
        poll += 1
        let mine = poll
        ask(waiting) { [self] reply in
            guard mine == poll else { return }
            switch reply.status {
            case LockStatus.ok:
                guard case .wait(let path, _) = command else { return }
                // A pattern is only waited for, never taken.
                say(reply, [reply.locks.isEmpty ? "\(path) is free." : "\(path) is yours to edit."])
                return hooks.finish(0)
            case LockStatus.held:
                lastHeld = reply
                refusedPolls = 0
            case LockStatus.deadlock:
                return refuse(reply, exit: 3)
            default:
                refusedPolls += 1
                if refusedPolls >= Self.patience { return refuse(reply) }
            }
            hooks.schedule(Self.pollInterval) { [self] in if mine == poll { pollNow() } }
        }
    }

    // MARK: Plumbing

    private func checkout() -> String? { StagedPaths.checkout(of: URL(fileURLWithPath: cwd, isDirectory: true)) }

    private func ask(_ request: WireLockRequest, _ answered: @escaping (WireLockReply) -> Void) {
        let cid = hooks.send(.lock(request))
        hooks.expect(cid) { [self] frame in
            switch frame {
            case .lock(_, let reply): answered(reply)
            case .err(_, let code, _) where LockErrors.noLocks.contains(code): hooks.fail(code, "this Flight Deck has no file locks. Update it.")
            case .err(_, let code, let message): hooks.fail(code, message)
            default: hooks.fail("unexpected_reply", nil)
            }
        }
    }

    private func say(_ reply: WireLockReply, _ lines: [String]) {
        if askedJSON { hooks.out(CLIOutput.json(reply)) } else { lines.forEach(hooks.out) }
    }

    private func refuse(_ reply: WireLockReply, exit code: Int32 = 1) {
        if askedJSON { hooks.out(CLIOutput.json(reply)) }
        let unmanaged = reply.status == LockStatus.unmanaged && (reply.text ?? "").isEmpty
        hooks.err(unmanaged ? "Flight Deck keeps no file locks for this tab." : reply.refusal)
        hooks.finish(code)
    }
}
