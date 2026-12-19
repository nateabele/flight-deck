import Dispatch
import FleetKit
import Foundation
import IntakeKit

// `flightdeck tail | head` must end quietly, not crash the process on the write that finds
// the reader gone.
signal(SIGPIPE, SIG_IGN)

func writeStderr(_ line: String) {
    // The call that throws. The other raises an exception when stderr is closed, and the abort would
    // lose the exit status that a git hook reads.
    try? FileHandle.standardError.write(contentsOf: Data((line + "\n").utf8))
}

let env = ProcessInfo.processInfo.environment

// Claude's hook plugin (`scripts/record.sh`) pipes every lifecycle payload here. Hidden from
// help: no person runs it. It pares the payload to what Flight Deck reads (`HookEventLine`)
// and appends that one line, touching no socket. Exits 0 on every path, because a hook that
// fails blocks the agent, and reads stdin to its end so claude never meets a closed pipe.
if CommandLine.arguments.dropFirst().first == "hook-record" {
    let payload = FileHandle.standardInput.readDataToEndOfFile()
    if let dir = env["FLIGHT_DECK_EVENT_DIR"], !dir.isEmpty, let line = HookEventLine.pare(payload) {
        HookEventLine.append(line, toDirectory: URL(fileURLWithPath: dir, isDirectory: true))
    }
    exit(0)
}

// `scripts/voice-turn.sh` pipes the hook payload here. Hidden from help: no person runs it.
// It asks `VoiceTurnMarkers.consume` whether a voice marker waits for this event on this tab
// and, only if so, prints the voice text. The tab is `FLIGHT_DECK_SESSION_ID`, never the
// payload's `session_id`, which is claude's own id. Prints nothing and exits 0 on every other
// path (a hook that fails blocks the agent), and reads stdin to its end.
if CommandLine.arguments.dropFirst().first == "voice-turn" {
    let payload = FileHandle.standardInput.readDataToEndOfFile()
    let args = Array(CommandLine.arguments.dropFirst(2))
    if let flag = args.firstIndex(of: "--text-file"), args.indices.contains(flag + 1),
       let dir = env["FLIGHT_DECK_EVENT_DIR"], !dir.isEmpty,
       let tab = env["FLIGHT_DECK_SESSION_ID"], !tab.isEmpty,
       let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
       let event = object["hook_event_name"] as? String,
       VoiceTurnMarkers.consume(
           hookEvent: event, toolUseID: object["tool_use_id"] as? String, tab: tab,
           eventDirectory: URL(fileURLWithPath: dir, isDirectory: true)),
       let text = try? String(contentsOfFile: args[flag + 1], encoding: .utf8) {
        if event == "PostToolUse" {
            let output: [String: Any] = ["hookSpecificOutput": [
                "hookEventName": "PostToolUse", "additionalContext": text,
            ]]
            if let data = try? JSONSerialization.data(withJSONObject: output) {
                FileHandle.standardOutput.write(data)
                FileHandle.standardOutput.write(Data("\n".utf8))
            }
        } else {
            FileHandle.standardOutput.write(Data(text.utf8))
        }
    }
    exit(0)
}

// What each agent runs before every edit (`LockHookEntry`). Hidden from help, and before anything
// that could fail: for codex, a usage error's exit 2 would refuse the edit.
if Array(CommandLine.arguments.dropFirst().prefix(2)) == ["lock", "edit-hook"] {
    LockHookEntry.edit(Array(CommandLine.arguments.dropFirst()), environment: env)
}

if CommandLine.arguments.dropFirst().first == "peer" {
    PeerToolEntry.run(Array(CommandLine.arguments.dropFirst(2)), environment: env)
}

let invocation: CLIInvocation
do {
    invocation = try CLIArguments.parse(Array(CommandLine.arguments.dropFirst()))
} catch let error as CLIUsageError {
    // The failing verb's usage, not every verb's: the full help is one --help away.
    writeStderr("flightdeck: \(error.message)")
    CLIHelp.hint(for: Array(CommandLine.arguments.dropFirst())).forEach(writeStderr)
    exit(2)
}

if case .help(let topic) = invocation.command {
    print(CLIHelp.text(for: topic))
    exit(0)
}

// The codex and grok UserPromptSubmit hook that answers `/switch-account` (see `AccountPromptHook`).
// Hidden from help, and handled before the generic setup below: it reads its tab from the hook
// payload, not from `self`, and must exit 0 and print nothing whenever it is not our prompt.
if case .accountPromptHook(let agent) = invocation.command {
    AccountPromptHookEntry.run(agent: agent, socket: invocation.socket, environment: env)
}

// The other spelling of the edit hook (a global flag first), and git's commit guard.
if case .lock(.editHook) = invocation.command {
    LockHookEntry.edit(Array(CommandLine.arguments.dropFirst()), environment: env)
}
if case .lock(.check) = invocation.command {
    LockHookEntry.check(socket: invocation.socket, environment: env)
}

// What Flight Deck will change in the projects' git hooks. It reads the repositories and the app's
// preferences itself, so it works with the app closed, or with an older one running.
if case .lock(.cutover(let paths)) = invocation.command {
    exit(CutoverDryRun.run(paths, cwd: FileManager.default.currentDirectoryPath, out: { print($0) }, err: writeStderr))
}

// `index` is `fdindex` under flightdeck's name: the code index is its own daemon with its own
// socket, so this runs before any control-socket setup and works with Flight Deck closed.
// `exec` replaces this process; it comes back only when there is no `fdindex` to run.
if case .index(let args) = invocation.command {
    exit(IndexCommand.run(args, environment: env, executable: Bundle.main.executableURL?.resolvingSymlinksInPath(), report: writeStderr))
}

// `provider check` reads a folder and runs a sandboxed sample; it asks Flight Deck nothing, so it
// is intercepted here, before the socket setup, and works with the app closed. Exit 0 valid,
// 1 problems, 2 usage error (above).
if case .providerCheck(let dir, let runSamples, let sample) = invocation.command {
    let folder = URL(fileURLWithPath: dir, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
    Task {
        let report = await ProviderCheck.run(folder: folder.standardizedFileURL, runSamples: runSamples)
        print(report.text)
        var code = report.exitCode
        // `--sample` (spends tokens): one visual per kind, made and checked as planning does.
        // Only for a provider that passed; a broken one is never partly sampled.
        if sample, code == 0 {
            let made = await ProviderSample.run(folder: folder.standardizedFileURL,
                                                executor: ThreadTurnExecutor(runner: SystemCommandRunner(), environment: env))
            made.lines.forEach { print($0) }
            print("samples: \(made.passed) made, \(made.failed) failed")
            if made.failed > 0 { code = 1 }
        }
        fflush(stdout)
        exit(code)
    }
    dispatchMain()
}

// The detached round runner Flight Deck launches under fd-abduco (Task 10). It has no fleet
// to reach and needs no socket, so it is intercepted here, before any of the transport setup
// below runs — that setup would be dead weight, and worse, a socket connect attempt this
// process has no reason to make. Environment is inherited as-is: the app builds it before
// launching this process (Task 10's job, not this one's).
if case .intakeRun(let id, let root) = invocation.command {
    let environment = ProcessInfo.processInfo.environment
    // Seats on Auto pick from the model lists the app keeps under the intakes root.
    AutoModel.use(.forIntakes(root: URL(fileURLWithPath: root)))
    // Rounds read the visual kinds the providers offer (wave 2), to ask for visuals.
    let providers = ProviderHost.live()
    let runner = IntakeRunner(
        root: URL(fileURLWithPath: root),
        intakeID: id,
        executor: RoundExecutor(
            runner: SystemCommandRunner(),
            graphReader: GraphReader(runner: SystemCommandRunner(), environment: environment),
            visualKinds: { providers.kinds(repo: $0) }
        ),
        environment: environment
    )
    // A semaphore `wait()` here would block the main thread the `Task` needs scheduled onto —
    // this binary has no main actor of its own, only Foundation's runloop-backed executor, so
    // blocking that thread deadlocks forever rather than letting the Task ever run. `exit(_:)`
    // never returns, so nothing after `dispatchMain()` executes and there is no fall-through
    // into the socket/transport code below.
    //
    // `runTask` is boxed in a class rather than a plain local `var` so `RunnerSignals.install`'s
    // closure can be handed a stable reference before the Task it cancels exists yet — the
    // closure only runs later, once a real signal arrives, by which point `box.task` is set.
    final class TaskBox { var task: Task<Void, Never>? }
    let box = TaskBox()
    // Logout, reboot or a daemon reap ends this process with one of these. Ignored and rewired
    // to cancellation rather than left at their default action, so `RoundExecutor`'s children
    // — each its own process-group leader — get `killpg`'d by the same cancellation path ⏹
    // uses, instead of being orphaned to keep spending tokens with nothing left alive to reap
    // them. Unlike ⏹ (a command in `commands.jsonl`), a signal writes nothing terminal: the
    // tape stays mid-round with its heartbeat cleared, so the app respawns a runner and the
    // round reruns (`IntakeRunner.run`).
    let signalSources = RunnerSignals.install { box.task?.cancel() }
    box.task = Task {
        let status = await runner.run()
        exit(status == .failed ? 1 : 0)
    }
    // `withExtendedLifetime` rather than a bare unused `let`: `signalSources` is never read
    // again, only held — a `DispatchSourceSignal` with nothing retaining it is released, and
    // its handler stops firing, before it ever gets the chance to.
    withExtendedLifetime(signalSources) {
        dispatchMain()
    }
}

// The detached ask-thread runner (planning v2 §5), mirroring `intake run` above: no fleet, no
// socket, the environment inherited as the app built it. The app's spawn is what injects
// anything the runner must carry (PATH, the intake's runner token in `FLIGHT_DECK_CALLER`);
// the turns' CLIs get it through `ThreadTurnExecutor`'s base environment. A signal cancels the
// task, which cancels the running turns: they stay queued for the next runner.
if case .intakeThreads(let id, let root) = invocation.command {
    let environment = ProcessInfo.processInfo.environment
    // A thread or visual on an Auto seat's choice picks from the app's stored model lists.
    AutoModel.use(.forIntakes(root: URL(fileURLWithPath: root)))
    // The visual providers (wave 2): this process links ProviderKit, so ThreadRunner gets the
    // registry, the trust store and the sandbox through `ProviderHost`. Comps (P2b) are made by
    // the app's canvas, reached through this same binary's `canvas` verbs over the control socket,
    // as this intake's runner (its token is in `environment`): for a canvas kind's job and for a
    // saved comp edit alike.
    let compMaker = Bundle.main.executableURL.map {
        CanvasCompMaker(cli: FlightdeckCanvasCLI(executable: $0.resolvingSymlinksInPath(), environment: environment))
    }
    let runner = ThreadRunner(
        root: URL(fileURLWithPath: root),
        intakeID: id,
        executor: ThreadTurnExecutor(runner: SystemCommandRunner(), environment: environment),
        visualHost: ProviderHost.live(canvas: compMaker),
        compMaker: compMaker
    )
    final class TaskBox { var task: Task<Void, Never>? }
    let box = TaskBox()
    let signalSources = RunnerSignals.install { box.task?.cancel() }
    box.task = Task {
        await runner.run()
        exit(0)
    }
    withExtendedLifetime(signalSources) {
        dispatchMain()
    }
}

// `--socket` → `$FLIGHT_DECK_CONTROL_SOCKET` → `$FLIGHT_DECK_STATE_DIR/control.sock` → the
// default state dir, mirroring scripts/answer-trigger.sh's own fallback.
let stateDir = env["FLIGHT_DECK_STATE_DIR"] ?? (NSHomeDirectory() + "/Library/Application Support/Flight Deck")
let socketPath = invocation.socket
    ?? env["FLIGHT_DECK_CONTROL_SOCKET"]
    ?? (stateDir + "/control.sock")

// The terminal's size, for `run --pty` (§6.1): the host's pty is sized once from it.
var window = winsize()
let hasTerminal = ioctl(1, TIOCGWINSZ, &window) == 0 && window.ws_col > 0

let context = CLIContext(
    selfID: UUID(uuidString: env["FLIGHT_DECK_SESSION_ID"] ?? ""),
    cwd: FileManager.default.currentDirectoryPath,
    json: invocation.json,
    isTTY: isatty(1) == 1,
    columns: hasTerminal ? Int(window.ws_col) : nil,
    rows: hasTerminal ? Int(window.ws_row) : nil,
    environment: env,
    socketPath: socketPath
)

let transport = LocalFleetTransport(path: socketPath, caller: ControlCallerHello.compose(environment: env),
                                    caps: invocation.command.advertisedCaps)

let runner = CLIRunner(
    invocation: invocation,
    transport: transport,
    context: context,
    out: { line in
        print(line)
        fflush(stdout)
    },
    err: { line in writeStderr(line) },
    finish: { code in
        // CLIRunner itself never prints the path — the comment on `disconnected(_:)` says it is
        // main's to supply, so this is the only place either message is printed. Not for a 69 that
        // came after the app was reached (`guide confirm-brief`'s), which has already said why.
        if code == 69, runner.reachedMac { exit(code) }
        if code == 69, socketPath.utf8.count > FleetSocketError.maxLocalPathBytes {
            writeStderr("flightdeck: the control socket path is \(socketPath.utf8.count) bytes; macOS allows at most \(FleetSocketError.maxLocalPathBytes)")
        } else if code == 69 {
            writeStderr("flightdeck: cannot reach Flight Deck at \(socketPath)")
        } else if code == 77 {
            writeStderr("flightdeck: the agent's sandbox blocked the control socket at \(socketPath)")
            writeStderr("flightdeck: codex tabs opened by Flight Deck are granted it; reopen a tab that predates this, or one run with an explicit sandbox mode")
        }
        exit(code)
    },
    schedule: { delay, action in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action)
    },
    // A delegated run's bytes, as they came: no newline added, stderr kept apart from stdout,
    // so `flightdeck run -- make` reads exactly like `make`.
    // `write(contentsOf:)`, which throws, never the legacy `write(_:)`, which raises an
    // Objective-C exception on EPIPE and crashes `flightdeck run … | head`.
    write: { stream, data in
        try (stream == "stderr" ? FileHandle.standardError : FileHandle.standardOutput).write(contentsOf: data)
    },
    execReal: { argv0, args in exit(DelegateRouting.execReal(argv0, args, environment: env)) }
)

// A delegated run forwards Ctrl-C to the host (§6.1) rather than dying and leaving the run
// going there unwatched. Only for the verbs attached to a run, and `infra up`; every other
// verb keeps the default disposition.
var interruptSources: [DispatchSourceSignal] = []
switch invocation.command {
// `infra up` keeps going in the app on Ctrl-C (a half-created machine must not be abandoned);
// the CLI says so, and how to cancel it, rather than dying silently mid-create.
case .delegate(.run), .delegate(.exec), .delegate(.wait), .delegate(.logs), .delegate(.routeExec), .infra(.up):
    interruptSources = RunnerSignals.install(signals: [SIGINT]) {
        DispatchQueue.main.async { runner.interrupt() }
    }
default:
    break
}

// `fd-guide` runs `guide confirm-brief --wait` as its child, and an agent's time limit may kill only
// `fd-guide`. Left behind, this would still count as someone waiting, and Flight Deck would not tell
// the tab the person's answer.
var parentWatch: DispatchSourceProcess?
if case .guideConfirmBrief(_, wait: true) = invocation.command, getppid() > 1 {
    let parent = getppid()
    let watch = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .main)
    watch.setEventHandler { exit(69) }
    watch.resume()
    parentWatch = watch
    // Gone before the watch was set, so it will never fire.
    if getppid() != parent { exit(69) }
}

// A codex command runs in the account's shared daemon, so it has no FLIGHT_DECK_SESSION_ID
// of its own; the app knows its tab from the CODEX_THREAD_ID in the hello. Asked only when
// `self` is named, so no other verb pays the round trip.
let namesSelf: Bool = {
    switch invocation.command {
    case .accountList(session: "self"), .accountSwitch(session: "self", _), .accountPick(session: "self"): return true
    default: return CommandLine.arguments.dropFirst().contains("self")
    }
}()
if context.selfID == nil, namesSelf, env["CODEX_THREAD_ID"].flatMap(UUID.init(uuidString:)) != nil {
    PeerToolEntry.whoami(environment: env) { result in
        switch result {
        case .success(let id): runner.run(selfID: id)
        case .failure(let error):
            // Said before the runner's own "self" refusal, which names only the variable.
            writeStderr("flightdeck: could not ask Flight Deck which tab this codex thread is in: \(error)")
            runner.run(selfID: nil)
        }
    }
} else {
    runner.run()
}
withExtendedLifetime((interruptSources, parentWatch)) {
    dispatchMain()
}
