import FleetKit
import Foundation
import Network

/// What the process around the runner knows that the command line does not.
struct CLIContext {
    /// `FLIGHT_DECK_SESSION_ID`, the tab this CLI is running inside, which `self` names.
    var selfID: UUID?
    /// For `.`/`here` project resolution.
    var cwd: String
    var json: Bool
    /// Only a terminal gets human output (`ls`'s table, `prompt`'s numbered list, `new`'s bare
    /// id): a pipe gets JSON even without `--json`, so a script that forgot the flag still
    /// reads something parseable.
    var isTTY: Bool
    /// The CLI's terminal size, for `run --pty` (nil without a terminal).
    var columns: Int? = nil
    var rows: Int? = nil
    /// For `route-exec`'s `FLIGHTDECK_NO_ROUTE` bypass.
    var environment: [String: String] = [:]
    /// The control socket, for the one-line "cannot reach Flight Deck at …" a run verb prints.
    var socketPath: String? = nil
}

/// One `flightdeck` invocation, as a state machine over frames: connect, take the fleet
/// snapshot, execute the command, finish exactly once.
///
/// Transport-agnostic and clock-agnostic — `schedule` is the only timer — so every path,
/// reconnect and timeout included, is driven synchronously by a test.
///
/// **Keeps itself alive on purpose.** The transport's callbacks capture the runner strongly,
/// so the runner lives as long as its connection does without the caller holding it; a weak
/// capture would let `_ = CLIRunner(…).run()` deallocate before the first frame arrived and
/// the command would silently never happen. A CLI process exits on `finish`, which is what
/// ends the cycle.
final class CLIRunner {
    /// Between a dropped `tail`/`wait` and its reconnect. Long enough not to spin against a Flight
    /// Deck that is still relaunching, short enough that a restart loses no visible time.
    private static let reconnectDelay: TimeInterval = 1
    /// How long `new` waits for its tab to appear after asking. `ack` means dispatched, not
    /// done, so without a bound a launch the Mac never completes would hang a script forever.
    private static let launchTimeout: TimeInterval = 30

    private let invocation: CLIInvocation
    private let transport: CLITransport
    private var context: CLIContext
    private let out: (String) -> Void
    private let err: (String) -> Void
    private let onFinish: (Int32) -> Void
    private let schedule: (TimeInterval, @escaping () -> Void) -> Void

    private var fleet = FleetSnapshot.empty
    /// `flightdeck open --project`'s path, absolute, for `openedElsewhereNote`.
    private var openedInto: String?
    private var lastSeq = 0
    /// The socket reached `.ready`, or any frame arrived. Before that, a disconnect is an
    /// unreachable Mac (69) — unless the agent's sandbox refused the `connect()` itself, which
    /// `disconnected` checks first and reports as 77 whatever this says, because "start Flight
    /// Deck" is the wrong advice for a tab that cannot reach a running one. After it, a dropped
    /// connection. `onReady` is needed as well as frames: a caught-up `tail --since` resume is
    /// answered with an empty replay, so a quiet fleet sends nothing at all, and judging by
    /// frames alone turned an app restart into 69.
    private(set) var reachedMac = false
    private var dispatched = false
    /// Every exit path goes through `finish`, and this makes a second one a no-op — a late
    /// reply, a timeout racing an ack, or a disconnect after the answer must never print a
    /// second verdict or overwrite the exit code.
    private var finished = false

    /// Handlers for the replies this runner is waiting on, keyed by the `cid` each went out on.
    private var replies: [Int: (ServerFrame) -> Void] = [:]
    private var onEvent: ((FleetEvent) -> Void)?
    /// A snapshot after the first: a mid-connection reset, which `wait` re-evaluates against
    /// and `raw hello` is waiting to print.
    private var onSnapshot: ((ServerFrame) -> Void)?

    /// The delegation verb in flight (`run`, `wait r7`, …), whose streams outlive one frame.
    private var delegateRunner: DelegateCommandRunner?
    /// The `infra` verb in flight, whose `up` and `down` stream progress.
    private var infraRunner: InfraCommandRunner?
    private var canvasRunner: CanvasCommandRunner?
    /// The Flight Control verb in flight, which `wait` keeps alive across frames.
    private var intakeRunner: IntakeCommandRunner?
    private var intakeEditRunner: IntakeEditRunner?
    /// The lock verb in flight, which `lock wait` keeps alive across polls and an app restart.
    private var lockRunner: LockCommandRunner?
    /// The landing verb in flight, which says what a dropped socket means for it.
    private var landingRunner: LandingCommandRunner?
    /// Raw run output to the CLI's own stdout/stderr, and `route-exec`'s exec of the real binary.
    private let write: (String, Data) throws -> Void
    private let execReal: (String, [String]) -> Void

    private var tailTarget: UUID?
    private var tailSawSnapshot = false
    private var rawFrame: ClientFrame?

    private var wantsJSON: Bool { context.json || invocation.json || !context.isTTY }
    /// `--json` asked for by name. The `account` verbs print prose, not JSON, to a pipe: the
    /// `/switch-account` mod reads their stdout as the sentence to show, and asks for JSON by flag.
    private var askedForJSON: Bool { context.json || invocation.json }

    init(invocation: CLIInvocation, transport: CLITransport, context: CLIContext,
         out: @escaping (String) -> Void, err: @escaping (String) -> Void,
         finish: @escaping (Int32) -> Void,
         schedule: @escaping (TimeInterval, @escaping () -> Void) -> Void,
         write: ((String, Data) throws -> Void)? = nil,
         execReal: ((String, [String]) -> Void)? = nil) {
        self.invocation = invocation
        self.transport = transport
        self.context = context
        self.out = out
        self.err = err
        self.onFinish = finish
        self.schedule = schedule
        // A test that passes neither still sees run output, as text, beside everything else.
        self.write = write ?? { _, data in out(String(decoding: data, as: UTF8.self)) }
        self.execReal = execReal ?? { argv0, _ in err("exec \(argv0)"); finish(0) }
    }

    /// `run()` with `self` resolved by the app, for a caller that cannot know its own tab.
    func run(selfID: UUID?) {
        if let selfID { context.selfID = selfID }
        run()
    }

    func run() {
        // Checks that need no fleet run before connecting: a typo is a usage error whether or
        // not Flight Deck is up, and reporting it as "cannot reach" (69) would send someone
        // debugging the socket instead of their command line.
        switch invocation.command {
        case .help:
            return finish(0)
        case .canvas(let command) where command.operation == "help":
            out(CanvasArguments.help); return finish(0)
        case .raw(let text):
            guard let frame = try? JSONDecoder().decode(ClientFrame.self, from: Data(text.utf8)) else {
                return usage("raw: not a client frame: \(text)")
            }
            rawFrame = frame
        case .tail(let token, let since, _):
            lastSeq = since ?? 0
            if let token {
                // A resume (`--since`) is answered with replayed events and no snapshot, so a
                // title has nothing to be resolved against before the events it filters
                // arrive. `self` and a full id need no fleet, so only those are allowed there.
                if token == "self" {
                    guard let selfID = context.selfID else { return resolveFailed(.noSelf, "session") }
                    tailTarget = selfID
                } else if let id = UUID(uuidString: token) {
                    tailTarget = id
                } else if since != nil {
                    return usage("tail: --since with --session needs a full session id or self")
                }
            }
        case .wait(_, _, let timeout?), .send(_, _, true, let timeout?):
            schedule(timeout) { self.fail("timed_out") }
        case .lock(.wait(_, let timeout)):
            schedule(timeout) {
                guard !self.finished else { return }
                guard let lockRunner = self.lockRunner else { return self.fail("timed_out", "Flight Deck did not answer.") }
                lockRunner.expired()
            }
        case .delegate(.routeExec(let argv0, let args)) where Self.bypassesRouting(context.environment):
            // The bypass needs no app at all: not even a connect, which would cost a routed
            // command its latency for nothing.
            return execReal(argv0, args)
        default:
            break
        }
        transport.onReady = {
            self.reachedMac = true
            self.lockRunner?.ready()
        }
        transport.onFrame = { self.handle($0) }
        transport.onDisconnect = { self.disconnected($0) }
        transport.connect(lastSeq: lastSeq)
    }

    /// `FLIGHTDECK_NO_ROUTE` set to anything but empty or `0`: the shim's own rule
    /// (`flightdeck-route-shim.sh`), so `=true` or `=yes` never bypasses in one and routes in
    /// the other. Before, only `1` bypassed here, and the shim's other values reached a CLI
    /// that routed them anyway.
    static func bypassesRouting(_ environment: [String: String]) -> Bool {
        guard let value = environment["FLIGHTDECK_NO_ROUTE"] else { return false }
        return !value.isEmpty && value != "0"
    }

    // MARK: Frames

    private func handle(_ frame: ServerFrame) {
        guard !finished else { return }
        reachedMac = true
        switch frame {
        case .snapshot(let seq, let snapshot, _, _):
            lastSeq = seq
            fleet = snapshot
        case .event(let seq, let event):
            lastSeq = seq
            fleet = fleet.applying([event])
        default:
            break
        }

        if case .tail(let token, _, let noSnapshot) = invocation.command {
            return tail(frame, token: token, noSnapshot: noSnapshot)
        }
        guard dispatched else {
            // At `lastSeq: 0` the snapshot is always the first frame, so nothing is skipped here.
            guard case .snapshot = frame else { return }
            dispatched = true
            return dispatch()
        }
        switch frame {
        case .snapshot: onSnapshot?(frame)
        case .event(_, let event): onEvent?(event)
        default:
            if let cid = frame.correlationID, let reply = replies[cid] { reply(frame) }
        }
    }

    private func disconnected(_ error: Error?) {
        guard !finished else { return }
        // Checked before `reachedMac`: the sandbox refuses the `connect()` syscall itself, so
        // this fires on the very first attempt, and it means something a retry cannot fix —
        // unlike an ordinary drop, `tail`/`wait` must not schedule a reconnect against it either.
        if case .delegate(.routeExec(let argv0, let args)) = invocation.command, delegateRunner?.isDelegating != true {
            // No app to ask, or it went away before routing was decided: the shim's command
            // still runs, locally, exactly as it would have without the shim.
            return execReal(argv0, args)
        }
        if case .guideConfirmBrief = invocation.command {
            // Every way of losing the app is one answer to `guide-start`: the person was not asked.
            if Self.isSandboxRefusal(error) {
                err("flightdeck: the agent's sandbox blocked Flight Deck's control socket.")
            } else if reachedMac {
                err("flightdeck: Flight Deck quit before the brief was confirmed.")
            }
            return finish(69)
        }
        if case .guideStage = invocation.command {
            if Self.isSandboxRefusal(error) { err("flightdeck: the agent's sandbox blocked Flight Deck's control socket.") }
            return finish(69)
        }
        if Self.isSandboxRefusal(error) { return finish(77) }
        if delegateRunner == nil, case .delegate(let command) = invocation.command,
           DelegateCommandRunner.isRunVerb(command) {
            // `run`, `exec` and `wait` report a missing app the way they report any failure to
            // delegate (§5): 125 and one line with the next step, so an agent reading `$?`
            // need not know a second code means the same thing.
            err(reachedMac ? "flightdeck: lost Flight Deck before the run started — check flightdeck ps, then rerun"
                           : "flightdeck: cannot reach Flight Deck\(context.socketPath.map { " at \($0)" } ?? "") — start it, then rerun")
            return finish(125)
        }
        // The 69 message names the socket path, which only the main program knows.
        if !reachedMac, case .canvas(let command) = invocation.command, command.operation != "help" { err("flightdeck: \(CanvasArguments.appAbsent)") }
        guard reachedMac else { return finish(69) }
        if let delegateRunner {
            guard delegateRunner.disconnected() else { return fail("disconnected") }
            return
        }
        if case .landing = invocation.command, landingRunner?.disconnected() == true { return }
        switch invocation.command {
        case .tail, .wait, .lock(.wait):
            lockRunner?.disconnected()
            // All outlive an app restart: resume from the last sequence seen, so `tail`'s
            // consumer sees either the missed events or an explicit re-snapshot, never a gap,
            // and `wait` re-evaluates against them rather than dying on the very restart an
            // orchestrator may be waiting out. `dispatched` stays set, so the replay reaches
            // `wait`'s own `onEvent`/`onSnapshot` rather than dispatching it a second time.
            // `lock wait` asks again once connected.
            schedule(Self.reconnectDelay) {
                guard !self.finished else { return }
                self.transport.connect(lastSeq: self.lastSeq)
            }
        case .intake(let command) where command.survivesReconnect:
            // `intake wait`, for `wait`'s reason: it re-evaluates against the replay.
            schedule(Self.reconnectDelay) {
                guard !self.finished else { return }
                self.transport.connect(lastSeq: self.lastSeq)
            }
        default:
            fail("disconnected")
        }
    }

    /// EPERM/EACCES on the control socket's `connect()` is the agent's own sandbox denying the
    /// syscall, not Flight Deck being unreachable — the two are indistinguishable by symptom
    /// (both surface as a disconnect with no frame ever received) but need different advice, so
    /// this is the one place both possible shapes of "it's the sandbox" are recognized: the
    /// `NWError` `FleetClient` hands back from `NWConnection`'s own state, and a `POSIXError`
    /// in case a future transport surfaces the raw syscall error instead.
    static func isSandboxRefusal(_ error: Error?) -> Bool {
        if case .posix(let code)? = error as? NWError { return code == .EPERM || code == .EACCES }
        if let posixError = error as? POSIXError { return posixError.code == .EPERM || posixError.code == .EACCES }
        return false
    }

    private func dispatch() {
        switch invocation.command {
        case .help, .tail:
            break
        case .ls(let project):
            ls(project)
        case .wait(let token, let condition, _):
            wait(token, condition)
        case .send(let token, let text, let wait, _):
            if wait { return sendAndWait(token, text) }
            command(on: token) { .prompt(id: $0, token: UUID(), text: text) }
        case .close(let token):
            command(on: token) { .closeSession(id: $0) }
        case .read(let token):
            command(on: token) { .markRead(id: $0) }
        case .unread(let token):
            command(on: token) { .markUnread(id: $0) }
        case .rename(let token, let title):
            command(on: token) { .renameSession(id: $0, title: title) }
        case .abort(let token):
            command(on: token) { .abortPrompt(id: $0, token: UUID()) }
        case .interrupt(let token):
            command(on: token) { .interruptSession(id: $0) }
        case .move(let token, let projectToken):
            guard let id = sessionID(token), let path = moveDestination(projectToken) else { return }
            request(.sessionMove(session: id, projectPath: path))
        case .reopen(let id):
            // Not resolved: a closed tab is by definition absent from the fleet.
            send(.reopenClosed(session: id))
        case .collapse(let token, let collapsed):
            guard let id = project(token) else { return }
            send(.setProjectCollapsed(id: id, isCollapsed: collapsed))
        case .new(let token, let agent, let account, let model, let effort, let worktree, let base):
            new(token, agent: agent, account: account, model: model, effort: effort, worktree: worktree, base: base)
        case .prompt(let token):
            derivePrompt(token) { _, prompt in
                self.out(self.wantsJSON ? CLIOutput.promptJSON(prompt) : CLIOutput.prompt(prompt))
                self.finish(0)
            }
        case .answer(let token, let choice, let call):
            derivePrompt(token) { session, prompt in
                self.answer(prompt, session: session.id, choice: choice, call: call,
                            agent: session.openPromptAgent)
            }
        case .planResolve(let token, let approve, let feedback):
            plan(token) { .resolvePlan(id: $0, token: UUID(), call: $1, approve: approve, feedback: feedback) }
        case .planAnnotate(let token, let text, let block):
            plan(token) { .annotatePlan(id: $0, token: UUID(), call: $1, text: text, block: block) }
        case .timeline(let token, let anchor, let limit):
            guard let id = sessionID(token) else { return }
            request(.timeline(session: id, anchor: anchor, limit: limit))
        case .search(let query, let limit):
            request(.search(query: query, limit: limit))
        case .closed:
            request(.recentlyClosed)
        case .options(let token):
            guard let id = project(token) else { return }
            request(.newSessionOptions(project: id))
        case .open(let conversation, let path):
            openedInto = path.map { Self.absolutePath(($0 as NSString).expandingTildeInPath, cwd: context.cwd) }
            request(openRequest(conversation: conversation, projectPath: path))
        case .hostList:
            request(.hostList)
        case .hostInfo(let name):
            request(.hostInfo(name: name))
        case .intakeTasks(let name, let fresh):
            // Named the way every Flight Control verb names an intake (`CLIIntakeResolver`).
            guard let id = intakeID(name) else { return }
            // Its own reply handler rather than `request`: a refusal is a sentence here, and
            // `--json` carries the code.
            let cid = transport.send(.intakeTasks(id: id, fresh: fresh))
            replies[cid] = { frame in
                switch frame {
                case .intakeTasks(_, let tasks):
                    self.out(self.wantsJSON ? CLIOutput.json(tasks) : IntakeTasksOutput.text(tasks))
                    // Its own handler, so `request`'s closing `finish(0)` is not here to end the run.
                    self.finish(0)
                case .err(_, let code, let message):
                    let sentence = IntakeRefusal.sentence(code: code, message: message)
                    if self.askedForJSON { self.out(IntakeTasksOutput.refusalJSON(code, sentence)) }
                    self.fail(code, sentence)
                default: self.fail("unexpected_reply", "The Mac answered with something other than tasks.")
                }
            }
        case .accountList(let token):
            guard let id = sessionID(token) else { return }
            request(.accountList(session: id))
        case .accountSwitch(let token, let target):
            guard let id = sessionID(token) else { return }
            request(.accountSwitch(session: id, target: target))
        case .guideConfirmBrief(let path, let wait):
            confirmBrief(Self.absolutePath((path as NSString).expandingTildeInPath, cwd: context.cwd), wait: wait)
        case .guideStage(let change):
            changeStage(change)
        case .accountPick(let token):
            guard let id = sessionID(token) else { return }
            request(.accountPick(session: id))
        case .bugReport(let command):
            bugReport(command)
        case .bookmark(let command):
            bookmark(command)
        case .tower(let text, let session, let yes):
            tower(text: text, session: session, yes: yes)
        case .raw:
            raw()
        case .delegate(let command):
            delegate(command)
        case .canvas(let command):
            var origin: UUID? = context.selfID
            if let token = command.session { guard let id = sessionID(token) else { return }; origin = id }
            // The app's working directory is not the caller's: a relative --out becomes absolute here.
            var resolved = command
            if let out = command.out, !out.hasPrefix("/") { resolved.out = URL(fileURLWithPath: out, relativeTo: URL(fileURLWithPath: context.cwd, isDirectory: true)).standardizedFileURL.path }
            let runner = CanvasCommandRunner(command: resolved, session: origin, hooks: CanvasRunnerHooks(
                send: { self.transport.send($0) }, expect: { cid, handler in self.replies[cid] = handler },
                out: out, err: err, finish: { self.finish($0) }, schedule: schedule))
            canvasRunner = runner; runner.start()
        case .infra(let command):
            // `seed-key` prints the steps it is about to take on GitHub and asks before each:
            // JSON only when asked for, never just because stdout is not a terminal, or an
            // agent's `register` would print the key's JSON and skip the GitHub step silently.
            let json: Bool = if case .seedKey = command { context.json || invocation.json } else { wantsJSON }
            let runner = InfraCommandRunner(
                command: command, cwd: context.cwd, wantsJSON: json,
                hooks: InfraRunnerHooks(send: { self.transport.send($0) },
                                        expect: { cid, handler in self.replies[cid] = handler },
                                        out: out, err: err, finish: { self.finish($0) },
                                        confirm: SeedKeySteps.confirmOnTerminal, exec: SeedKeySteps.execute))
            infraRunner = runner
            runner.start()
        case .intake(let command):
            let runner = flightControlRunner()
            runner.start(command)
        case .swarmControl(let project, let intake, let pause):
            let runner = flightControlRunner()
            runner.swarm(project: project, intake: intake, pause: pause)
        case .swarm(let command):
            if case .ls(let project) = command { return flightControlRunner().swarmList(project: project) }
            guard let token = command.project, let id = project(token) else { return }
            var intake: UUID?
            if let name = command.intake {
                guard let resolved = intakeID(name) else { return }
                intake = resolved
            }
            // `stop --intake` names the intake's swarm, which the snapshot carries; with none
            // there is nothing to stop, and the Mac is not asked.
            var swarmID: UUID?
            if case .stop = command, let intake {
                guard let live = fleet.projects.first(where: { $0.id == id })?.liveSwarm(of: intake)?.id else {
                    let title = fleet.projects.lazy.flatMap { $0.intakes ?? [] }.first { $0.id == intake }?.title
                    return fail("no_swarm", askedForJSON ? nil : "\(title ?? command.intake ?? "") has no swarm.")
                }
                swarmID = live
            }
            guard let wire = command.wire(project: id, intake: intake, swarm: swarmID) else { return }
            swarm(wire)
        case .intakeEdit(let command):
            guard let id = intakeID(command.intake) else { return }
            let runner = IntakeEditRunner(
                command: command, id: id, wantsJSON: wantsJSON,
                hooks: IntakeEditRunnerHooks(send: { self.transport.send($0) }, request: { self.transport.send($0) },
                                             expect: { cid, handler in self.replies[cid] = handler },
                                             out: out, err: err, finish: { self.finish($0) }))
            intakeEditRunner = runner
            runner.start()
        case .lifecycle(.archived(let token)):
            guard let id = project(token) else { return }
            request(.intakeArchived(project: id))
        case .lifecycle(let command):
            // The question only goes to a person at a terminal, never to a script's stdin.
            let runner = LifecycleCommandRunner(
                command: command, wantsJSON: askedForJSON,
                hooks: LifecycleRunnerHooks(
                    send: { self.transport.send($0) }, expect: { cid, handler in self.replies[cid] = handler },
                    out: out, err: err, finish: { self.finish($0) },
                    resolveProject: { self.project($0) }, resolveIntake: { self.intakeID($0) }, confirm: SeedKeySteps.confirmOnTerminal))
            runner.start()
        case .lock(let command):
            let runner = LockCommandRunner(
                command: command, cwd: context.cwd, wantsJSON: wantsJSON, askedJSON: askedForJSON,
                hooks: LockRunnerHooks(
                    send: { self.transport.send($0) }, expect: { cid, handler in self.replies[cid] = handler },
                    out: out, err: err, fail: { self.fail($0, $1) }, usage: { self.usage($0) }, finish: { self.finish($0) }, schedule: schedule,
                    resolveProject: { token in
                        self.project(token).flatMap { id in self.fleet.projects.first { $0.id == id }?.path }
                    }))
            lockRunner = runner
            runner.start()
        case .landing(let command):
            let runner = LandingCommandRunner(
                command: command, wantsJSON: wantsJSON, askedJSON: askedForJSON,
                hooks: LandingRunnerHooks(
                    send: { self.transport.send($0) }, expect: { cid, handler in self.replies[cid] = handler },
                    out: out, err: err, fail: { self.fail($0, $1) }, finish: { self.finish($0) },
                    resolveProject: { self.project($0) }, resolveIntake: { self.intakeID($0) }))
            landingRunner = runner
            runner.start()
        case .providerCheck, .index, .accountPromptHook:
            // Local, like `intakeRun`: main.swift runs them before a transport exists (the hook
            // builds its own runner, for `account pick`/`switch`, once it knows the tab).
            break
        case .intakeRun, .intakeThreads:
            // main.swift intercepts `intake run` and `intake threads` right after the usage check, before a
            // transport or this runner exists at all — the detached process has no fleet to
            // reach and no reply to wait on. `dispatch()` is only reached once `run()` has
            // already connected, so this arm is unreachable in practice and exists only to
            // keep the switch exhaustive.
            break
        }
    }

    // MARK: Commands

    /// Hands a delegation verb to its own state machine (`DelegateCommands.swift`), wired to
    /// this runner's socket and outputs.
    private func delegate(_ command: DelegateCommand) {
        let runner = DelegateCommandRunner(
            command: command, cwd: context.cwd, columns: context.columns, rows: context.rows,
            wantsJSON: wantsJSON,
            hooks: DelegateRunnerHooks(
                send: { self.transport.send($0) },
                expect: { cid, handler in self.replies[cid] = handler },
                out: out, err: err, write: write,
                finish: { self.finish($0) },
                execReal: execReal,
                reconnect: {
                    // Resumes once the fresh connection's snapshot lands; `reattach` then asks
                    // for the output from the first byte this CLI has not printed.
                    self.onSnapshot = { _ in self.onSnapshot = nil; self.delegateRunner?.reattach() }
                    self.schedule(Self.reconnectDelay) {
                        guard !self.finished else { return }
                        self.transport.connect(lastSeq: 0)
                    }
                },
                schedule: schedule))
        delegateRunner = runner
        runner.start()
    }

    /// The Flight Control verbs' state machine (`IntakeCommands.swift`), wired to this runner's
    /// socket, fleet and outputs.
    private func flightControlRunner() -> IntakeCommandRunner {
        let runner = IntakeCommandRunner(
            wantsJSON: wantsJSON, askedJSON: askedForJSON, cwd: context.cwd,
            hooks: IntakeRunnerHooks(
                send: { self.transport.send($0) }, request: { self.transport.send($0) },
                expect: { cid, handler in self.replies[cid] = handler },
                watch: { changed in
                    self.onEvent = { _ in changed() }
                    self.onSnapshot = { _ in changed() }
                },
                fleet: { self.fleet }, out: out, err: err, finish: { self.finish($0) }, schedule: schedule))
        intakeRunner = runner
        return runner
    }

    /// Ctrl-C, forwarded to the attached run (§6.1) or the `infra up` in flight. Anything
    /// else just ends.
    func interrupt() {
        guard !finished else { return }
        if let infraRunner { return infraRunner.interrupt() }
        guard let delegateRunner else { return finish(130) }
        delegateRunner.interrupt()
    }

    private func ls(_ token: String?) {
        var shown = fleet
        if let token {
            guard let id = project(token) else { return }
            shown.projects = shown.projects.filter { $0.id == id }
        }
        out(!wantsJSON && context.isTTY ? CLIOutput.table(shown) : CLIOutput.json(shown))
        finish(0)
    }

    private func tail(_ frame: ServerFrame, token: String?, noSnapshot: Bool) {
        switch frame {
        case .snapshot(_, _, let reason, _):
            let first = !tailSawSnapshot
            tailSawSnapshot = true
            if first, tailTarget == nil, let token {
                guard let id = sessionID(token) else { return }
                tailTarget = id
            }
            // `--no-snapshot` suppresses only the opening state. Any later snapshot, and one
            // answering a `--since` that is too old, is a reset the consumer must see — its
            // held state is no longer the fleet's.
            if noSnapshot, first, reason == .initial { return }
            out(CLIOutput.line(frame))
        case .event(_, let event):
            if let tailTarget, CLIOutput.eventSession(event) != tailTarget { return }
            out(CLIOutput.line(frame))
        default:
            break // `tail` sends nothing, so no reply is its own.
        }
    }

    private func wait(_ token: String, _ condition: String) {
        let id: UUID
        switch CLISessionResolver.session(token, in: fleet, selfID: context.selfID) {
        case .success(let found):
            id = found
        case .failure(.notFound) where condition == "gone" && UUID(uuidString: token) != nil:
            // Only a full id may be already gone: a mistyped title would otherwise "succeed".
            out("{}")
            return finish(0)
        case .failure(let error):
            return resolveFailed(error, "session")
        }
        let evaluate = {
            let current = self.session(id)
            if condition == "gone" {
                if current == nil { self.out("{}"); self.finish(0) }
                return
            }
            // A closed tab can never reach any activity, so waiting on would hang to the timeout.
            guard let current else { return self.fail("gone") }
            if current.activity == condition { self.out(CLIOutput.json(current)); self.finish(0) }
        }
        onEvent = { _ in evaluate() }
        onSnapshot = { _ in evaluate() }
        evaluate()
    }

    /// `send --wait`. A bare `wait --for idle` straight after `send` returns at once: the ack
    /// means the Mac took the text, not that the agent has started, so the tab is still idle.
    /// This waits for three things in order instead, each keyed so nothing earlier or
    /// unrelated can satisfy it:
    ///
    /// 1. `promptTyped` with **our** token — the Mac actually typed the text (it may queue it
    ///    behind a busy composer first). Registered before the send, because the Mac can type
    ///    and emit before the ack is written.
    /// 2. A non-idle `activityChanged` after that — the turn began. An idle arriving before it
    ///    is the old state still settling, not the turn's end.
    /// 3. The next `idle` or `waiting` — the turn ended, or it needs a human.
    private func sendAndWait(_ token: String, _ text: String) {
        guard let id = sessionID(token) else { return }
        let promptToken = UUID()
        var typed = false
        var started = false
        onEvent = { event in
            switch event {
            case .promptTyped(id, promptToken):
                typed = true
            case .promptExpired(id, promptToken):
                // Dropped from the Mac's bounded queue: the text will never be typed.
                self.fail("prompt_expired")
            case .sessionRemoved(id):
                self.fail("gone")
            case .activityChanged(id, let activity, _, _, _, _, _, _, _, _) where typed:
                guard started else { started = activity != nil && activity != "idle"; return }
                guard activity == "idle" || activity == "waiting", let current = self.session(id) else { return }
                self.out(CLIOutput.json(current))
                self.finish(0)
            default:
                break
            }
        }
        // A reset snapshot carries no removal event; a tab absent from it is gone all the same.
        onSnapshot = { _ in if self.session(id) == nil { self.fail("gone") } }
        let cid = transport.send(.prompt(id: id, token: promptToken, text: text))
        replies[cid] = { frame in
            if case .err(_, let code, let message) = frame { self.fail(code, message) }
        }
    }

    /// With `--agent`, the row is checked against the project's own menu first: FleetService
    /// reads an agent/account it cannot match as a plain `+`, so an unchecked typo would open
    /// the project's default agent and exit 0 as if it had worked.
    private func new(_ token: String, agent: String?, account: Int?, model: String? = nil, effort: String? = nil,
                     worktree: String? = nil, base: String? = nil) {
        guard let projectID = project(token) else { return }
        guard let agent, let account else {
            return launch(projectID, agent: nil, account: nil, worktree: worktree, base: base)
        }
        let cid = transport.send(.newSessionOptions(project: projectID))
        replies[cid] = { frame in
            guard case .newSessionOptions(_, let menu) = frame else {
                if case .err(_, let code, let message) = frame { return self.fail(code, message) }
                return self.fail("unexpected_reply")
            }
            guard menu.options.contains(where: { $0.agent == agent && $0.index == account }) else {
                let rows = menu.options.map { "  \($0.agent) \($0.index)" + ($0.accountName.map { "  \($0)" } ?? "") }
                return self.usage((["no such agent/account for this project: \(agent) \(account); available:"]
                                   + (rows.isEmpty ? ["  (none)"] : rows)).joined(separator: "\n"))
            }
            self.launch(projectID, agent: agent, account: account, model: model, effort: effort,
                        worktree: worktree, base: base)
        }
    }

    /// `ServerFrame.sessionWorktree` is how a Mac says it made the worktree. Its absence after
    /// `worktree` was sent means an older Mac, which ignored the key and opened the tab in the
    /// project itself.
    private func launch(_ projectID: UUID, agent: String?, account: Int?, model: String? = nil, effort: String? = nil,
                        worktree: String? = nil, base: String? = nil) {
        // The Mac names the tab it made (`.session`, spec §5). Its row arrives as `sessionAdded`,
        // possibly before the reply; only `--json` needs the row. An older Mac acks before it
        // creates and names nothing: then the first tab in this project is the best answer left,
        // which is what this command always printed.
        var created: UUID?
        var createdPath: String?
        var legacyAcked = false
        var firstAdded: WireSession?
        var added: [UUID: WireSession] = [:]
        let settle = {
            guard let id = created ?? (legacyAcked ? firstAdded?.id : nil) else { return }
            if !self.wantsJSON {
                self.out(createdPath.map { "\(id.uuidString)  \($0)" } ?? id.uuidString)
                return self.finish(0)
            }
            guard let session = added[id] ?? self.session(id) else { return }
            self.out(createdPath.map { CLIOutput.json(WorktreeSessionRow(session: session, worktree: $0)) }
                     ?? CLIOutput.json(session))
            self.finish(0)
        }
        onEvent = { event in
            guard case .sessionAdded(let session, projectID, _) = event else { return }
            added[session.id] = session
            if firstAdded == nil { firstAdded = session }
            settle()
        }
        let cid = transport.send(.newSession(project: projectID, agent: agent, accountIndex: account,
                                             model: model, effort: effort, worktree: worktree, base: base))
        replies[cid] = { frame in
            switch frame {
            // A refusal the caller can fix is a usage error (exit 2); git failing is not.
            case .err(_, let code, let message) where code.hasPrefix("worktree_") && code != "worktree_failed":
                self.usage(message ?? code)
            case .err(_, let code, let message): self.fail(code, message)
            case .sessionWorktree(_, let id, let path): created = id; createdPath = path; settle()
            case .session where worktree != nil, .ack where worktree != nil:
                self.fail("worktree_unsupported", "this Flight Deck predates --worktree: it opened the tab in the project, not a worktree")
            case .session(_, let id): created = id; settle()
            default: legacyAcked = true; settle()
            }
        }
        schedule(Self.launchTimeout) { self.fail("launch_unconfirmed") }
    }

    /// Fetches the latest page and derives the open prompt from it exactly as the phone does
    /// (`SessionTimelineModel.blocked`): the transcript first, then the Mac's own words
    /// (`WireSession.openPrompt`) for a dialog no transcript records — codex's native
    /// approvals, gemini's — and those words first when the Mac read the dialog off its screen.
    /// Either way only while `openPromptCall` names that very call.
    ///
    /// **A subagent's dialog is read from that subagent's page** (`openPromptAgent`), as the
    /// phone reads it: claude draws a background subagent's dialog in the parent's TUI but
    /// writes the `tool_use` to `subagents/agent-<id>.jsonl`, so the parent's page holds no
    /// open call and this said `no_prompt` over a dialog the Mac was naming ("Skills",
    /// 2026-11-02).
    private func derivePrompt(_ token: String, then: @escaping (WireSession, OpenPrompt) -> Void) {
        guard let resolved = session(token) else { return }
        // A dialog the Mac read off the screen is in no transcript, and its tab may have none at
        // all yet (an agent on its folder-trust screen has written no session file), so the
        // fetch below would answer "unreadable" and end the command. The Mac's own words are the
        // whole answer, so there is nothing to fetch.
        if let screen = offeredPrompt(resolved), ScreenPromptID.isScreenDerived(screen.callID) {
            return then(resolved, screen)
        }
        let cid = transport.send(.timeline(session: resolved.id, anchor: .latest,
                                           limit: TimelineLimits.maxLimit,
                                           agent: resolved.openPromptAgent))
        replies[cid] = { frame in
            guard case .page(_, let page) = frame else {
                if case .err(_, let code, let message) = frame { return self.fail(code, message) }
                return self.fail("unexpected_reply")
            }
            // The fleet as of the page, not the request: the session may have left `waiting`.
            let current = self.session(resolved.id) ?? resolved
            let offered = self.offeredPrompt(current)
            let derived = offered.map { ScreenPromptID.isScreenDerived($0.callID) } == true
                ? offered
                : OpenPrompt.find(in: page.items, agent: current.agent, activity: current.activity,
                                  named: current.openPromptCall.callID) ?? offered
            guard let prompt = derived else { return self.fail("no_prompt") }
            then(current, prompt)
        }
    }

    /// The Mac's own words for the dialog `session` is blocked on, while `openPromptCall` names
    /// that very call.
    private func offeredPrompt(_ session: WireSession) -> OpenPrompt? {
        guard session.activity == "waiting", let open = session.openPrompt?.prompt,
              case .call(let id) = session.openPromptCall, open.callID == id
        else { return nil }
        return open
    }

    private func answer(_ prompt: OpenPrompt, session: UUID, choice: CLIAnswerChoice, call: String?,
                        agent: String? = nil) {
        let answer: PromptAnswer
        switch (choice, prompt) {
        case (.allow, .permission): answer = .allow
        case (.deny, .permission): answer = .deny
        case (.allow, .question), (.deny, .question):
            return usage("answer: this is a question — answer with [[index…]] (see flightdeck prompt)")
        case (.selections, .permission):
            return usage("answer: this is a permission prompt — answer with allow or deny")
        case (_, .signIn):
            return usage("answer: this is a sign-in — finish it on your Mac or phone")
        case (.selections(let selections), .question(_, let questions)):
            // Checked here, before anything is sent: the Mac would refuse a bad index too, but
            // only after a round trip, and a set is answered as a unit so a short one is never
            // a partial answer worth sending.
            guard selections.count == questions.count else {
                return usage("answer: the prompt asks \(questions.count) question(s), got \(selections.count)")
            }
            for (q, picks) in selections.enumerated() {
                let options = questions[q].options
                for pick in picks where !options.indices.contains(pick) {
                    return usage("answer: question \(q) has no option \(pick) (0–\(options.count - 1))")
                }
            }
            answer = .answers(selections.enumerated().map { q, picks in
                picks.map { AnswerSelection(index: $0, label: questions[q].options[$0].label) }
            })
        }
        // `agent` names the subagent whose file holds the call; the Mac refuses a subagent's
        // call answered as the conversation's own.
        send(.answerPrompt(id: session, token: UUID(), call: call ?? prompt.callID, answer: answer,
                           agent: agent))
    }

    private func plan(_ token: String, _ make: (UUID, String) -> FleetCommand) {
        guard let resolved = session(token) else { return }
        guard let call = resolved.planGate?.callID else { return fail("no_plan_gate") }
        send(make(resolved.id, call))
    }

    private func raw() {
        guard let frame = rawFrame else { return }
        transport.send(raw: frame)
        switch frame {
        case .hello:
            onSnapshot = { snapshot in self.out(CLIOutput.line(snapshot)); self.finish(0) }
        case .cmd(let cid, _), .req(let cid, _):
            replies[cid] = { reply in
                self.out(CLIOutput.line(reply))
                if case .err = reply { return self.finish(1) }
                self.finish(0)
            }
        case .logs, .refused:
            // Answers to a question the Mac asked; nothing comes back for them.
            finish(0)
        }
    }

    // MARK: Plumbing

    private func command(on token: String, _ make: (UUID) -> FleetCommand) {
        guard let id = sessionID(token) else { return }
        send(make(id))
    }

    /// `ack` means dispatched, not done — the effect arrives later as an event — so exit 0 says
    /// only that the Mac accepted the command.
    private func send(_ command: FleetCommand) {
        let cid = transport.send(command)
        replies[cid] = { frame in
            if case .err(_, let code, let message) = frame { return self.fail(code, message) }
            self.finish(0)
        }
    }

    /// `swarm start|stop|options|why`: the Mac's refusal in a sentence for a person, and the bare
    /// code for `--json` (like `open`'s). `start` answers once the swarm has started, so exit 0
    /// means it runs.
    private func swarm(_ wire: SwarmStartCommand.Wire) {
        let cid: Int
        switch wire {
        case .command(let command): cid = transport.send(command)
        case .request(let request): cid = transport.send(request)
        }
        replies[cid] = { frame in
            switch frame {
            case .err(_, let code, let message):
                self.fail(code, self.askedForJSON ? message : IntakeRefusal.sentence(code: code, message: message))
            case .swarmOptions(_, let options):
                self.out(self.askedForJSON ? CLIOutput.json(options) : SwarmStartOutput.options(options))
                self.finish(0)
            case .swarmWhy(_, let why):
                self.out(self.askedForJSON ? CLIOutput.json(why) : why.reason)
                self.finish(0)
            default: self.finish(0)
            }
        }
    }

    /// `bug-report open` prints the id alone, so `$(…)` captures it, and says the rest on stderr.
    private func bugReport(_ command: BugReportCommand) {
        let wire: FleetRequest
        switch command {
        case .status(let id): wire = .bugReportStatus(id: id)
        case .open(let kind, let area, let title, let description, let intake, let session):
            var tab: UUID?, intakeRow: UUID?
            // A full id is taken as it is: what has gone missing from the fleet is worth a report.
            if let session {
                guard let id = UUID(uuidString: session) ?? sessionID(session) else { return }
                tab = id
            }
            if let intake {
                guard let id = UUID(uuidString: intake) ?? intakeID(intake) else { return }
                intakeRow = id
            }
            wire = .bugReportOpen(WireBugReportDraft(kind: kind, area: area, title: title, description: description,
                                                     session: tab, intake: intakeRow?.uuidString))
        }
        let cid = transport.send(wire)
        replies[cid] = { frame in
            switch frame {
            // The sentence is for a person; the skill and `help` say what to do by the code.
            case .err(_, let code, let message): return self.fail(code, message.map { "\($0) (\(code))" })
            case .bugReport(_, let report):
                if self.askedForJSON {
                    self.out(CLIOutput.json(report))
                } else if case .status = command {
                    self.out(BugReportOutput.state(report))
                } else {
                    self.out(report.id.uuidString)
                    self.err("flightdeck: \(BugReportOutput.note)")
                }
                self.finish(0)
            default: self.fail("unexpected_reply", "Flight Deck answered with something other than a report.")
            }
        }
    }

    /// `bookmark add` prints the id alone, like `bug-report open`; "already bookmarked" goes to stderr
    /// and still exits 0, since the document is on the list, which is what was asked for.
    private func bookmark(_ command: BookmarkCommand) {
        func absolute(_ path: String) -> String {
            Self.absolutePath((path as NSString).expandingTildeInPath, cwd: context.cwd)
        }
        switch command {
        case .list:
            guard let rows = fleet.bookmarks else { return fail("bookmarks_unavailable", "Flight Deck has no bookmarks to list yet.") }
            out(wantsJSON ? CLIOutput.json(rows) : BookmarkOutput.table(rows))
            finish(0)
        case .remove(let token):
            let found = BookmarkOutput.matches(token, path: absolute(token), in: fleet.bookmarks ?? [])
            guard let row = found.first else { return usage("no bookmark matches \"\(token)\"") }
            guard found.count == 1 else {
                return usage((["\"\(token)\" matches \(found.count) bookmarks:"] + found.map { "  \($0.id.uuidString)  \($0.title)" }).joined(separator: "\n"))
            }
            send(.bookmark(id: row.id, action: .remove))
        case .add(let path, let title, let session, let keep):
            var tab = context.selfID
            if let session {
                guard let id = sessionID(session) else { return }
                tab = id
            }
            let cid = transport.send(.bookmarkAdd(WireBookmarkRequest(path: absolute(path), title: title, session: tab, keep: keep)))
            replies[cid] = { frame in
                switch frame {
                case .err(_, let code, let message): return self.fail(code, message)
                case .bookmarked(_, let reply):
                    self.out(self.askedForJSON ? CLIOutput.json(reply) : reply.bookmark.id.uuidString)
                    if !reply.added { self.err("flightdeck: already bookmarked as \"\(reply.bookmark.title)\"; nothing changed") }
                    self.finish(0)
                default: self.fail("unexpected_reply", "Flight Deck answered with something other than a bookmark.")
                }
            }
        }
    }

    /// `tower`: one request, a fresh token each run. `--yes` sends `TowerRequest.latestPending`,
    /// because this process cannot know the id an earlier one was given: the Mac holds one
    /// pending at a time, drops it at any other request, and honours the sentinel for two
    /// minutes after it was held. So `--yes` confirms only a hold from the request just before.
    ///
    /// Prints the line to speak (with any notices not yet heard in front), then each thing done,
    /// then what waits for a yes. Exit 0, or 3 when the tower's model could not be reached or the
    /// request ran past its deadline, or 1 for any other refusal (`busy`, `bad_reply`).
    private func tower(text: String?, session: String?, yes: Bool) {
        var selected: UUID?
        if let session {
            guard let id = sessionID(session) else { return }
            selected = id
        }
        let request = TowerRequest(text: text ?? "", token: UUID(), selected: selected,
                                   confirm: yes ? TowerRequest.latestPending : nil)
        let cid = transport.send(.tower(request))
        replies[cid] = { frame in
            switch frame {
            case .err(_, let code, let message): return self.fail(code, message)
            case .towerReply(_, let reply):
                if self.wantsJSON {
                    self.out(CLIOutput.json(reply))
                } else {
                    self.out(reply.say)
                    for done in reply.done { self.out("done: \(done.line)") }
                    if let pending = reply.pending { self.out("waiting for a yes: \(pending.line) (flightdeck tower --yes)") }
                }
                switch reply.errorCode {
                case nil: self.finish(0)
                case "model_unavailable": self.finish(3)
                default: self.finish(1)
                }
            default: self.fail("unexpected_reply", "Flight Deck answered with something other than a tower reply.")
            }
        }
    }

    private func request(_ request: FleetRequest) {
        let cid = transport.send(request)
        replies[cid] = { frame in
            // No `default`: a new reply case must be given an output before this compiles.
            switch frame {
            case .canvas(_, let json): self.out(json)
            case .peer(_, let json): self.out(json)
            case .err(_, let code, let message):
                // Prose for a person at a terminal; a script or `--json` gets the bare code,
                // as for every other refusal. `needs_checkout`'s message is the repo, not prose.
                let repo = code == "needs_checkout" ? message : nil
                if !self.wantsJSON, let friendly = CLIOutput.openFailure(code: code, repo: repo) {
                    return self.fail(code, friendly)
                }
                return self.fail(code, repo == nil ? message : nil)
            case .swarmOptions(_, let options): self.out(CLIOutput.json(options))
            case .swarmWhy(_, let why): self.out(CLIOutput.json(why))
            case .lock(_, let reply): self.out(CLIOutput.json(reply))
            case .landing(_, let reply): self.out(CLIOutput.json(reply))
            case .bugReport(_, let report): self.out(CLIOutput.json(report))
            case .bookmarked(_, let added): self.out(CLIOutput.json(added))
            case .slashCommands(_, let commands): self.out(CLIOutput.json(commands))
            case .towerReply(_, let reply): self.out(CLIOutput.json(reply))
            case .imageSaved(_, let path): self.out(path)
            // `confirmBrief` reads its own reply, for the exit status; here only to be complete.
            case .briefConfirmed, .briefWaiting: self.out(CLIOutput.line(frame))
            case .page(_, let page): self.out(CLIOutput.json(page))
            case .newSessionOptions(_, let options): self.out(CLIOutput.json(options))
            case .intakeDetail(_, let detail): self.out(CLIOutput.json(detail))
            case .intakePlan(_, let plan): self.out(CLIOutput.json(plan))
            case .intakeThread(_, let page): self.out(CLIOutput.json(page))
            case .intakeReview(_, let review): self.out(CLIOutput.json(review))
            case .intakeTasks(_, let tasks): self.out(CLIOutput.json(tasks))
            case .archivedIntakes(_, let archived): self.out(CLIOutput.json(archived))
            case .fileChunk(_, let file): self.out(CLIOutput.json(file))
            case .macEndpoints(_, let endpoints): self.out(CLIOutput.json(endpoints))
            case .recentlyClosed(_, let closed): self.out(CLIOutput.json(closed))
            case .conversations(_, let catalogue): self.out(CLIOutput.json(catalogue))
            case .searchHits(_, let hits):
                self.out(self.wantsJSON ? CLIOutput.json(hits) : CLIOutput.searchHits(hits.hits))
            case .session(_, let id):
                self.out(id.uuidString)
                if let note = self.openedElsewhereNote(id) { self.err("flightdeck: \(note)") }
            case .sessionWorktree(_, let id, let path): self.out("\(id.uuidString)  \(path)")
            case .hostList(_, let hosts):
                self.out(self.wantsJSON ? CLIOutput.json(hosts) : CLIOutput.table(hosts, now: Date()))
            case .hostInfo(_, let info):
                self.out(self.wantsJSON ? CLIOutput.json(info) : CLIOutput.hostInfo(info))
            case .accountChoices(_, let choices):
                self.out(self.askedForJSON ? CLIOutput.json(choices) : CLIOutput.accountChoices(choices))
            case .accountSwitched(_, let result):
                // A refusal is the Mac saying no, like any `err`: message on stderr, exit 1.
                if !result.ok { return self.fail("refused", result.message) }
                self.out(self.askedForJSON ? CLIOutput.json(result) : result.message)
            case .projectMoved(_, let result):
                if !result.ok { return self.fail("refused", result.message) }
                self.out(self.askedForJSON ? CLIOutput.json(result) : result.message)
            case .ack, .snapshot, .event, .caughtUp, .phoneRequest: self.out(CLIOutput.line(frame))
            case .delegateStarted, .delegateNotice, .delegateOutput, .delegateExit, .delegateRuns,
                 .delegatePatch, .delegateApplied, .recipes, .recipeCheck, .hostDisk,
                 .infraProgress, .infraMachine, .infraList, .infraDoctor, .infraDone, .infraBudget, .infraSeedKey:
                // Delegation and infra verbs never come through here — their own runners send
                // and read them, streams included — so no request here draws one; printed raw
                // like the arm above rather than dropped.
                self.out(CLIOutput.line(frame))
            }
            self.finish(0)
        }
    }

    /// `guide confirm-brief`: `guide-start` acts on the exit status alone. 0 confirmed (or, without
    /// `wait`, the card is asked for), 2 a project or brief Flight Deck refuses, 3 no brief, 69 the person was not
    /// asked or could not answer. 1 is only ever "Keep editing": a failure sharing it would send the
    /// agent back to a brief the person never turned down.
    private func confirmBrief(_ path: String, wait: Bool) {
        let cid = transport.send(.guideConfirmBrief(project: path, wait: wait))
        replies[cid] = { frame in
            switch frame {
            case .briefConfirmed(_, let confirmed):
                self.out(self.askedForJSON ? "{\"confirmed\":\(confirmed)}"
                         : confirmed ? "The brief is confirmed." : "Not confirmed: the person chose to keep editing.")
                self.finish(confirmed ? 0 : 1)
            case .briefWaiting(_, let tellsTab):
                // Said before anything else, because an agent's time limit may cut this command off.
                self.err("flightdeck: waiting for the person to confirm the direction. It is safe to stop waiting: "
                         + (tellsTab ? "Flight Deck will tell the agent their answer."
                                     : "the card stays up, and running this again waits for the same answer."))
            case .ack: self.finish(0)
            case .err(_, let code, let message):
                let status: Int32 = switch code {
                case "no_brief": 3
                case "unknown_project", "not_guided", "out_of_scope", "brief_too_long", "brief_not_text": 2
                default: 69
                }
                let outOfScope = code == "out_of_scope" ? "Flight Deck’s settings do not let this tab ask about that project." : nil
                self.err("flightdeck: \(message ?? outOfScope ?? code)")
                self.finish(status)
            default:
                self.err("flightdeck: unexpected_reply")
                self.finish(69)
            }
        }
    }

    /// `guide stage`. The skill goes on whatever this says, so it acts on none of these: 0 done, 2 refused
    /// with one sentence, 69 no stage to change.
    private func changeStage(_ change: String) {
        let cid = transport.send(.guideStage(change: change))
        replies[cid] = { frame in
            switch frame {
            case .ack: self.finish(0)
            case .err(_, let code, let message):
                let outOfScope = code == "out_of_scope" ? "Flight Deck’s settings do not let this tab change its stage." : nil
                self.err("flightdeck: \(message ?? outOfScope ?? code)")
                self.finish(code == "stage_refused" || code == "out_of_scope" ? 2 : 69)
            default:
                self.err("flightdeck: unexpected_reply")
                self.finish(69)
            }
        }
    }

    private func sessionID(_ token: String) -> UUID? {
        switch CLISessionResolver.session(token, in: fleet, selfID: context.selfID) {
        case .success(let id): return id
        case .failure(let error): resolveFailed(error, "session"); return nil
        }
    }

    /// A resolved session that must also be in the fleet — for the commands that read its state.
    private func session(_ token: String) -> WireSession? {
        guard let id = sessionID(token) else { return nil }
        guard let found = session(id) else { resolveFailed(.notFound(token), "session"); return nil }
        return found
    }

    private func session(_ id: UUID) -> WireSession? {
        fleet.projects.lazy.flatMap(\.sessions).first { $0.id == id }
    }

    /// `flightdeck move`'s P as the Mac must see it: an open project's own path, or else a
    /// directory to open as one. Ambiguity is still an error; only "no open project matches"
    /// falls through to the path.
    private func moveDestination(_ token: String) -> String? {
        switch CLISessionResolver.project(token, in: fleet, cwd: context.cwd) {
        case .success(let id):
            return fleet.projects.first { $0.id == id }?.path
        case .failure(.notFound):
            let path = Self.absolutePath((token as NSString).expandingTildeInPath, cwd: context.cwd)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
                usage("no project or directory matches \"\(token)\"")
                return nil
            }
            return path
        case .failure(let error):
            resolveFailed(error, "project")
            return nil
        }
    }

    /// For `flightdeck open --project P`: an already-open conversation selects its existing tab
    /// wherever that tab is filed. Said on stderr when that is not P, so the caller does not
    /// take the id it printed for a tab in P.
    private func openedElsewhereNote(_ id: UUID) -> String? {
        guard let requested = openedInto,
              let project = fleet.projects.first(where: { $0.sessions.contains { $0.id == id } }),
              Self.absolutePath(project.path, cwd: "/") != requested
        else { return nil }
        return "this conversation is already open in \(project.name) (\(project.path)); "
            + "flightdeck move \(id.uuidString) \(requested) moves it"
    }

    private func project(_ token: String) -> UUID? {
        switch CLISessionResolver.project(token, in: fleet, cwd: context.cwd) {
        case .success(let id): return id
        case .failure(let error): resolveFailed(error, "project"); return nil
        }
    }

    /// Exit 2, naming every candidate: nothing is acted on by guess, and the full ids are what
    /// the caller needs to retry unambiguously.
    private func resolveFailed(_ error: CLIResolveError, _ kind: String) {
        switch error {
        case .noSelf:
            usage("\"self\" needs FLIGHT_DECK_SESSION_ID — run inside a Flight Deck tab")
        case .notFound(let token):
            usage("no \(kind) matches \"\(token)\"")
        case .ambiguous(let token, let ids):
            let names = Dictionary(
                fleet.projects.map { ($0.id, $0.name) } + fleet.projects.flatMap(\.sessions).map { ($0.id, $0.title) },
                uniquingKeysWith: { first, _ in first })
            let candidates = ids.map { "  \($0.uuidString)  \(names[$0] ?? "")" }
            usage((["\"\(token)\" matches \(ids.count) \(kind)s:"] + candidates).joined(separator: "\n"))
        }
    }

    /// An intake named by id, 4+ leading characters or exact title, against this snapshot.
    private func intakeID(_ name: String) -> UUID? {
        switch CLIIntakeResolver.intake(name, in: fleet) {
        case .success(let id): return id
        case .failure(.notFound(let token)): usage("no intake matches \"\(token)\"")
        case .failure(.ambiguous(let token, let ids)):
            usage((["\"\(token)\" matches \(ids.count) intakes:"] + ids.map { "  \($0.uuidString)" }).joined(separator: "\n"))
        case .failure(.noSelf): usage("an intake is not a tab; name it by id or title")
        }
        return nil
    }

    private func usage(_ message: String) {
        guard !finished else { return }
        err("flightdeck: \(message)")
        finish(2)
    }

    /// The `search.open` request for `flightdeck open`. A cloud id may have no `--project`, in
    /// which case the path is empty and the Mac looks for a checkout itself. `allowPicker:
    /// false` always: nobody at this terminal can answer a folder picker on the Mac's screen,
    /// so a cloud session no checkout matched is refused with `needs_checkout` instead. A local
    /// conversation never consults it.
    private func openRequest(conversation: String, projectPath: String?) -> FleetRequest {
        .openConversation(
            conversationID: conversation,
            projectPath: projectPath.map { Self.absolutePath($0, cwd: context.cwd) } ?? "", allowPicker: false
        )
    }

    /// `path` as the Mac must see it: absolute against the caller's directory (the app's is not
    /// the caller's), standardized, no trailing slash.
    static func absolutePath(_ path: String, cwd: String) -> String {
        URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: cwd, isDirectory: true)).standardizedFileURL.path
    }

    /// A machine-readable code, bare, on stderr — the wire's own `err` code or one of the CLI's
    /// (`no_prompt`, `timed_out`, …), so a script can match on it.
    ///
    /// An `err` that carries a `message` prints that instead, as `flightdeck: <message>`: the
    /// Mac only sends one when the code alone would leave the user guessing (`unknown_host`
    /// without the names that ARE paired). Still exit 1, not `usage`'s 2 — the Mac refused,
    /// the command line was fine.
    private func fail(_ code: String, _ message: String? = nil) {
        // A timeout firing after the answer must not print a stray code.
        guard !finished else { return }
        err(message.map { "flightdeck: \($0)" } ?? code)
        finish(1)
    }

    private func finish(_ code: Int32) {
        guard !finished else { return }
        finished = true
        onFinish(code)
    }
}
