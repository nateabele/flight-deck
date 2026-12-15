import FleetKit
import Foundation
import IntakeKit

/// `flightdeck lock`: which agent is editing which file. The last three are never run by `CLIRunner`:
/// `check` and `editHook` are hidden, and hooks run them (`LockHookEntry`).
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
    /// `lock cutover --dry-run`: `CutoverDryRun`, which needs no app.
    case cutover(paths: [String])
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
            guard (1...longestWait).contains(timeout) else {
                throw CLIUsageError("lock wait: --timeout is from 1 to \(longestWait) seconds, got \(timeout)")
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
        case "cutover":
            guard c.nextFlag() == "--dry-run" else { throw CLIUsageError(CutoverDryRun.wrongUse) }
            var projects: [String] = []
            while let next = c.optionalPositional() { projects.append(try named(next, verb)) }
            return .lock(.cutover(paths: projects))
        default:
            throw CLIUsageError("lock: unknown subcommand \"\(sub)\"")
        }
    }

    private static func path(_ c: inout CLIArguments.Cursor, _ verb: String) throws -> String {
        try named(try c.requirePositional("\(verb): missing path"), verb)
    }

    private static func paths(_ c: inout CLIArguments.Cursor, _ verb: String) throws -> [String] {
        var paths = [try path(&c, verb)]
        while let next = c.optionalPositional() { paths.append(try named(next, verb)) }
        return paths
    }

    private static func named(_ path: String, _ verb: String) throws -> String {
        guard !path.isEmpty, path != LockPath.top else { throw CLIUsageError("\(verb): the path names no file") }
        return path
    }
}

/// A PATH as typed, as the app must be asked about it. A token such as `stack:db` names no file and
/// is sent as it is. Nil for `:/PATH`, from the top of the checkout, where there is no checkout.
enum LockPath {
    static let top = ":/"

    static func isToken(_ path: String) -> Bool {
        path.firstIndex(of: ":").map { !path[..<$0].contains("/") } ?? false
    }

    static func absolute(_ path: String, cwd: String, checkout: String?) -> String? {
        if path.hasPrefix(top) { return checkout.map { $0 + "/" + path.dropFirst(top.count) } }
        return path.hasPrefix("/") || isToken(path) ? path : cwd + "/" + path
    }

    /// A path as messages and `lock list` show it, from the top of the checkout, may be typed in any
    /// folder: one with nothing here by that name is taken from the top.
    static func shown(_ path: String, cwd: String, checkout: String?) -> String? {
        let here = absolute(path, cwd: cwd, checkout: checkout)
        guard let here, let checkout, here != path, ![top, "./", "../"].contains(where: path.hasPrefix) else { return here }
        var info = stat()
        return lstat(here, &info) == 0 ? here : checkout + "/" + path
    }

    /// The checkout an absolute path is in, which may name files and folders that are gone.
    static func checkout(of path: String) -> String? {
        var folder = (path as NSString).deletingLastPathComponent, isFolder: ObjCBool = false
        while folder != "/", !(FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder) && isFolder.boolValue) {
            folder = (folder as NSString).deletingLastPathComponent
        }
        return StagedPaths.checkout(of: URL(fileURLWithPath: folder, isDirectory: true))
    }
}

enum LockStatus { static let ok = "ok", held = "held", deadlock = "deadlock", unmanaged = "unmanaged" }

extension WireLockReply {
    /// What a refused caller reads. Never empty, whatever the app sent.
    var refusal: String {
        if let text, !text.isEmpty { return text }
        return locks.first.map { "\(EditHook.mark)\($0.shownPath) is being edited by \(LockText.shownName($0.agent))." } ?? EditHook.unexplained
    }
}

extension WireLock {
    var shownPath: String { LockText.shown(path) }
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
            [LockText.shown(($0.project as NSString).lastPathComponent), $0.shownPath, LockText.shownName($0.agent),
             $0.task.map(LockText.shownName) ?? "-", LockText.shown($0.mode), CLIOutput.relative($0.since, now: now)]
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
    /// The same for a command line that cannot mean anything here, then exit 2.
    var usage: (String) -> Void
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

    private lazy var checkout = StagedPaths.checkout(of: URL(fileURLWithPath: cwd, isDirectory: true))

    private var waiting: WireLockRequest?
    private var connected = true
    /// The poll in flight or scheduled; one from before a reconnect is stale.
    private var poll = 0
    /// The app has been asked and has not answered, so whether the file is ours is not known.
    private var unanswered = false
    /// The wait's time is up, and the answer to the question in flight ends it.
    private var isLastPoll = false
    private var refusedPolls = 0
    private var lastReply: WireLockReply?
    private var ended = false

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
                finish(0)
            }
        case .why(let path):
            guard let paths = resolved([path], LockPath.shown) else { return }
            // An absolute path says which project it is in; any other is in this one.
            ask(WireLockRequest(op: Op.why, paths: paths, checkout: path.hasPrefix("/") ? nil : checkout)) { [self] reply in
                guard reply.status == LockStatus.ok || reply.status == LockStatus.held else { return refuse(reply) }
                let held = reply.status == LockStatus.held
                say(reply, [reply.text ?? (held ? reply.refusal : "Flight Deck keeps no file locks for \(path).")])
                finish(held ? 1 : 0)
            }
        case .add(let typed, let shared):
            guard let paths = resolved(typed, LockPath.absolute) else { return }
            ask(WireLockRequest(op: Op.add, paths: paths, shared: shared ? true : nil)) { [self] reply in
                guard reply.status == LockStatus.ok else { return refuse(reply) }
                say(reply, reply.text.map { [$0] } ?? reply.locks.map { "Locked \($0.shownPath)." })
                finish(0)
            }
        case .release(let typed, let all):
            guard let paths = resolved(typed, LockPath.shown) else { return }
            let named = typed.first { $0.hasPrefix("/") }.flatMap(LockPath.checkout(of:))
            ask(WireLockRequest(op: Op.release, paths: paths, checkout: named ?? checkout, all: all ? true : nil)) { [self] reply in
                guard reply.status == LockStatus.ok else { return refuse(reply) }
                say(reply, reply.locks.isEmpty ? ["There was nothing to release."] : reply.locks.map { "Released \($0.shownPath)." })
                finish(0)
            }
        case .wait(let path, _):
            guard let paths = resolved([path], LockPath.shown) else { return }
            waiting = WireLockRequest(op: Op.wait, paths: paths)
            pollNow()
        case .check, .editHook, .cutover:
            break // main.swift runs them before there is a runner
        }
    }

    // MARK: wait

    /// The connection is gone. Nothing may be sent until the next one is ready: it would go out ahead
    /// of that connection's hello, and the app hangs up on that.
    func disconnected() {
        connected = false
        unanswered = false
        poll += 1
    }

    /// Connected, for the first time or again.
    func ready() {
        guard waiting != nil, !connected else { return }
        connected = true
        pollNow()
    }

    /// The wait's time is up. A question in flight may already have locked the file for us, so its
    /// answer is waited for a moment longer.
    func expired() {
        guard unanswered else { return ranOut() }
        isLastPoll = true
        hooks.schedule(Self.pollInterval) { [self] in ranOut() }
    }

    private func ranOut() {
        guard !ended, case .wait(_, let timeout) = command else { return }
        let waited = "Waited \(Int(timeout)) s."
        guard connected, !unanswered, let lastReply else {
            hooks.err("\(waited) Flight Deck \(connected ? "did not answer" : "is not running").")
            return finish(1)
        }
        if lastReply.status == LockStatus.held { hooks.err("\(waited) The file is not free yet.") }
        refuse(lastReply)
    }

    private func pollNow() {
        guard !ended, let waiting, connected else { return }
        poll += 1
        let mine = poll
        unanswered = true
        ask(waiting) { [self] reply in
            guard mine == poll, !ended else { return }
            unanswered = false
            lastReply = reply
            switch reply.status {
            case LockStatus.ok:
                // A pattern is only waited for, never taken.
                say(reply, reply.locks.isEmpty ? waiting.paths.map { "\(fromTheTop($0)) is free." }
                                               : reply.locks.map { "\($0.shownPath) is yours to edit." })
                return finish(0)
            case LockStatus.held:
                refusedPolls = 0
            case LockStatus.deadlock:
                return refuse(reply, exit: 3)
            default:
                refusedPolls += 1
                if refusedPolls >= Self.patience { return refuse(reply) }
            }
            if isLastPoll { return ranOut() }
            hooks.schedule(Self.pollInterval) { [self] in if mine == poll { pollNow() } }
        }
    }

    private func fromTheTop(_ path: String) -> String {
        guard let checkout, path.hasPrefix(checkout + "/") else { return path }
        return String(path.dropFirst(checkout.count + 1))
    }

    // MARK: Plumbing

    /// The paths to ask about, or nil after saying which one means nothing here.
    private func resolved(_ typed: [String], _ rule: (_ path: String, _ cwd: String, _ checkout: String?) -> String?) -> [String]? {
        var paths: [String] = []
        for path in typed {
            guard let full = rule(path, cwd, checkout) else {
                hooks.usage("\(path) is from the top of a checkout, and this folder is not in one")
                return nil
            }
            paths.append(full)
        }
        return paths
    }

    private func finish(_ code: Int32) {
        ended = true
        hooks.finish(code)
    }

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
        finish(code)
    }
}

// MARK: The dry run

/// `flightdeck lock cutover --dry-run`: what Flight Deck will change in each project's git hooks when
/// it starts. All of it happens here, so it works while another Flight Deck is running, or none is. It
/// changes nothing.
public enum CutoverDryRun {
    static let wrongUse = "lock cutover: Flight Deck does this by itself when it starts. To see what it will change, add --dry-run"

    /// The app's own preferences. A path is a file of them.
    static let domain = "dev.flightdeck.FlightDeck"

    /// What `preferences.v1` holds that is needed here.
    private struct Preferences: Decodable {
        struct Project: Decodable { var flywheelEnabled: Bool? }
        var storedProjectSettings: [String: Project]?
    }

    /// The projects that Flight Control is on in, in the app's order. nil when that cannot be read.
    static func enabledProjects(in domain: String) -> [String]? {
        guard let data = CFPreferencesCopyAppValue("preferences.v1" as CFString, domain as CFString) as? Data,
              let preferences = try? JSONDecoder().decode(Preferences.self, from: data) else { return nil }
        return (preferences.storedProjectSettings ?? [:]).filter { $0.value.flywheelEnabled == true }.keys.sorted()
    }

    /// Why the app will do nothing; nil when it will.
    private static func whyStopped(_ folder: URL, domain: String) -> String? {
        let setting = CFPreferencesCopyAppValue(CutoverRecord.switchKey as CFString, domain as CFString)
        if (setting as? NSNumber)?.boolValue == false || (setting as? NSString)?.boolValue == false {
            return "Its \(CutoverRecord.switchKey) setting is off."
        }
        do { _ = try CutoverRecord.load(from: folder) } catch { return error.localizedDescription }
        return CutoverRecord.whyStopped(in: folder)
    }

    /// Read as the app reads them, which Finder starts with next to no environment. This is the user's own
    /// shell, so the question that the app puts to one is answered here.
    static func hooks(_ environment: [String: String]) -> (URL) -> RepoHooks {
        let app = ["HOME": environment["HOME"] ?? NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        return { project in
            RepoHooks(project: project, environment: app, asking: { try? RepoHooks(project: $0, environment: environment, asking: nil).hooksPathValues() })
        }
    }

    /// Gives the exit status.
    public static func run(_ paths: [String], cwd: String, out: (String) -> Void, err: (String) -> Void) -> Int32 {
        run(paths, cwd: cwd, domain: domain, record: URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/Flight Deck/" + CutoverRecord.folder),
            hooks: hooks(ProcessInfo.processInfo.environment), knownRunners: RetiredHooks.knownRunners, out: out, err: err)
    }

    static func run(_ paths: [String], cwd: String, domain: String, record: URL, hooks: (URL) -> RepoHooks, knownRunners: Set<String>,
                    out: (String) -> Void, err: (String) -> Void) -> Int32 {
        var paths = paths.map { $0.hasPrefix("/") ? $0 : cwd + "/" + $0 }
        if paths.isEmpty {
            guard let enabled = enabledProjects(in: domain) else {
                err("flightdeck: Flight Deck's preferences cannot be read, so its projects are not known. Name them: flightdeck lock cutover --dry-run PATH...")
                return 1
            }
            paths = enabled
        }
        guard !paths.isEmpty else {
            out("Flight Control is on in no project, so there is nothing to change.")
            return 0
        }
        let projects = paths.map { URL(fileURLWithPath: $0, isDirectory: true).standardized }
        CutoverPlan.dryRun(projects, hooks: hooks, knownRunners: knownRunners, stopped: whyStopped(record, domain: domain)).forEach(out)
        return 0
    }
}
