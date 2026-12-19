import FleetKit
import Foundation

/// A `flightdeck` invocation could not be parsed. The message names the specific problem
/// (an unknown verb, a missing operand, an unrecognised flag, a malformed number) so the CLI
/// can print it verbatim rather than a generic "bad arguments".
public struct CLIUsageError: Error, Equatable {
    public let message: String

    public init(_ message: String) { self.message = message }
}

/// What `answer` is telling the Mac to do with an open permission dialog.
public enum CLIAnswerChoice: Equatable {
    /// The parsed `[[Int]]` a multi-select dialog's answer channel takes — one array of
    /// chosen indices per question.
    case selections([[Int]])
    case allow
    case deny
}

/// Every shape a `flightdeck` invocation can take, already validated — a `CLICommand` is
/// always ready to execute, never a partial parse that still needs checking.
public enum CLICommand: Equatable {
    /// `--help`, `-h` or `help [VERB]`: the overview when `topic` is nil, else that verb's page
    /// (`CLIHelp.topic(for:)` has already checked it names one).
    case help(topic: String? = nil)
    case canvas(CanvasCommand)
    case ls(project: String?)
    case tail(session: String?, since: Int?, noSnapshot: Bool)
    case wait(session: String, condition: String, timeout: TimeInterval?)
    /// `wait`: after the ack, block until the turn this text started has ended — see
    /// `CLIRunner.sendAndWait` for why a bare `wait` after `send` cannot do that.
    case send(session: String, text: String, wait: Bool = false, timeout: TimeInterval? = nil)
    /// `worktree`: open the tab in a new git worktree on a new branch of that name, from `base`.
    case new(project: String, agent: String?, account: Int?, model: String? = nil, effort: String? = nil,
             worktree: String? = nil, base: String? = nil)
    case close(String)
    case reopen(UUID)
    /// `flightdeck move S P`: P as typed, resolved by the runner against the fleet's projects.
    case move(session: String, project: String)
    case rename(String, title: String)
    case read(String)
    case unread(String)
    case collapse(project: String, collapsed: Bool)
    case prompt(session: String)
    case answer(session: String, choice: CLIAnswerChoice, call: String?)
    case abort(session: String)
    case interrupt(session: String)
    case planResolve(session: String, approve: Bool, feedback: String?)
    case planAnnotate(session: String, text: String, block: Int?)
    case timeline(session: String, anchor: TimelineAnchor, limit: Int)
    case search(query: String, limit: Int)
    case open(conversation: String, projectPath: String?)
    case closed
    case options(project: String)
    case raw(String)
    /// `main.swift` intercepts this before the runner even exists — see its comment — so
    /// `CLIRunner` never sees one dispatched. Parsed here anyway because argument validation
    /// (a real UUID, `--root` present) belongs with every other verb's, not duplicated in main.
    case intakeRun(id: UUID, root: String)
    /// `provider check DIR`: validates a visual provider's folder. Local like `intakeRun`:
    /// `main.swift` runs it before any transport exists, since it reads files and never asks
    /// Flight Deck anything.
    /// `sample`: make one sample visual per kind with a cheap model (`--sample`, spends tokens).
    case providerCheck(dir: String, runSamples: Bool, sample: Bool = false)
    /// `intake threads`: the detached ThreadRunner for one intake's ask threads, intercepted in
    /// `main.swift` exactly as `intakeRun` is.
    case intakeThreads(id: UUID, root: String)
    /// `intake tasks ID [--fresh]`: the Tasks view for an intake in review or released.
    /// `fresh` asks the Mac for current live status (`IntakeTasksCommand.swift`).
    case intakeTasks(intake: String, fresh: Bool)
    case hostList
    /// `name` is passed through unresolved: only the Mac's registry knows which hosts exist.
    case hostInfo(name: String)
    /// `account list`: what tab `session`'s agent could move to. `session` is a token like any
    /// other verb's, defaulting to `self`.
    case accountList(session: String)
    /// `account switch TARGET`: moves tab `session`'s conversation to another account.
    case accountSwitch(session: String, target: String)
    /// `account pick`: asks the app to show its account picker over tab `session`.
    case accountPick(session: String)
    /// `account prompt-hook --agent codex|grok`: the agent's own UserPromptSubmit hook, which
    /// reads the hook payload on stdin and answers `/switch-account` itself (`AccountPromptHook`).
    /// Hidden from help: no person runs it. `main.swift` runs it before the generic setup.
    case accountPromptHook(agent: AccountPromptHook.Agent)
    /// Every delegated-execution verb (spec §5): `run`, `exec`, `up`, `ps`, `wait <run>`, …
    /// One case rather than fifteen so the verbs' parsing and output live together in
    /// `DelegateArguments.swift`/`DelegateCommands.swift`.
    case delegate(DelegateCommand)
    /// `infra up|down|ls|doctor|extend`: cloud machines (`InfraCommands.swift`).
    case infra(InfraCommand)
    /// `swarm ls|why|start|stop|options` (`SwarmStartCommand.swift`).
    case swarm(SwarmStartCommand)
    /// `intake discard|archive|unarchive` and `project flight-control` (`IntakeLifecycleCommands.swift`).
    case lifecycle(LifecycleCommand)
    /// `lock list|why|add|release|wait|cutover`, and the two that hooks run (`LockCommand.swift`).
    case lock(LockCommand)
    /// `landing status|log|retry`, and the Integrator's `resolved|blame|file|not-ours` (`LandingCommand.swift`).
    case landing(LandingCommand)
    /// `bug-report open|status` (`BugReportCommand.swift`).
    case bugReport(BugReportCommand)
    /// `bookmark add|list|remove` (`BookmarkCommands.swift`).
    case bookmark(BookmarkCommand)
    /// `index ARGS…`: everything after `index`, for `fdindex` (`IndexCommand`). Local: `main.swift`
    /// runs it before any transport exists.
    case index([String])
    /// `intake ls|show|create|wait|…` over the wire ops the phone sends (`IntakeArguments.swift`).
    /// `intake run` and `intake threads` stay `intakeRun` and `intakeThreads` above.
    case intake(IntakeCommand)
    /// `swarm pause|resume P [--intake I]`: `project` and `intake` as typed, resolved by the
    /// runner against the fleet. No intake is every swarm in the project.
    case swarmControl(project: String, intake: String?, pause: Bool)
    /// `intake edit|link|unlink|undo|redo`: a review edit (`IntakeEditCommands.swift`).
    case intakeEdit(IntakeEditCommand)
    /// `guide confirm-brief --project P [--wait]`: P as typed. A path, not a project token: the app
    /// finds the brief at or above it, and a tab's worktree is in no project list.
    case guideConfirmBrief(project: String, wait: Bool)
    /// `guide stage CHANGE`: what `fd-guide keys|show|building` hands on, already checked there.
    case guideStage(change: String)
    /// `tower [--session S] -- WORDS` asks the control tower to do what WORDS say; `tower --yes`
    /// says yes to what its last reply held back. `session` as typed, resolved by the runner;
    /// nil leaves it to the session on the Mac's screen.
    case tower(text: String?, session: String?, yes: Bool)
}

/// A fully parsed command line: the command itself, plus the two globals (`--json`,
/// `--socket`) that may appear anywhere among the verb's own arguments — anywhere before a
/// `--`, past which every argument is an operand.
public struct CLIInvocation: Equatable {
    public var command: CLICommand
    public var json: Bool
    public var socket: String?

    public init(command: CLICommand, json: Bool = false, socket: String? = nil) {
        self.command = command
        self.json = json
        self.socket = socket
    }
}

/// Hand-rolled on purpose — see the brief: no package dependency for a parser this small.
public enum CLIArguments {
    /// `timeline`'s default page size absent `--limit`.
    private static let defaultTimelineLimit = 40
    /// `search`'s default hit count absent `--limit`.
    private static let defaultSearchLimit = 20
    /// What `wait --for` can wait on: `SessionActivity`'s raw values, plus `gone`. Anything
    /// else can never hold, so a typo like `idel` would wait silently until its timeout.
    private static let waitConditions: Set<String> = ["idle", "busy", "waiting", "gone"]

    /// A Claude Code Web session id, which `open` accepts without `--project`. By prefix, not
    /// "not a UUID": any other id still names a local conversation, and that needs a project.
    static func isCloudSessionID(_ id: String) -> Bool { id.hasPrefix("cse_") }

    /// - Parameter args: argv with argv[0] already stripped.
    public static func parse(_ args: [String]) throws -> CLIInvocation {
        try parse(args, input: .live)
    }

    /// `input` is where `send --file` and a `-` text read from; injectable for tests.
    static func parse(_ args: [String], input: CLIInputs.MessageSource) throws -> CLIInvocation {
        if args.isEmpty { return CLIInvocation(command: .help()) }

        // `index` hands every argument to `fdindex`, so it is decided before the globals pass
        // below could take `--json`, `--socket` or `--help` for flightdeck's own. Bare `index`
        // and `index --help` fall through to the help page.
        if args[0] == "index", args.count > 1, !["--help", "-h", "help"].contains(args[1]) {
            return CLIInvocation(command: .index(Array(args.dropFirst())))
        }

        // Globals may appear anywhere, so they're stripped in a first pass rather than
        // threaded through every verb's own cursor — each verb below sees only its operands.
        // Stripping from every position is also what would eat `send S --json` as a flag, so
        // `--` ends it: everything after is kept verbatim and never read as a flag.
        var json = false
        var socket: String?
        var rest: [String] = []
        var literalFrom: Int?
        var wantsHelp = false
        var cursor = args.makeIterator()
        while let token = cursor.next() {
            switch token {
            case "--help", "-h": wantsHelp = true
            case "--":
                literalFrom = rest.count
                while let literal = cursor.next() { rest.append(literal) }
            case "--json": json = true
            case "--socket":
                guard let value = cursor.next() else {
                    throw CLIUsageError("--socket requires a value")
                }
                socket = value
            default: rest.append(token)
            }
        }

        // `help VERB`, or `--help` anywhere before `--` (`send S --help`, `plan approve --help`):
        // the page for the verb the leading words name. Past `--` it is the command's own flag.
        let helpVerb = rest.first == "help" && literalFrom != 0
        if rest.isEmpty || helpVerb || wantsHelp {
            // Only words before `--` name the topic: after it they are a command's argv.
            let words = Array(rest.prefix(literalFrom ?? rest.count).dropFirst(helpVerb ? 1 : 0))
            guard let first = words.first else { return CLIInvocation(command: .help(), json: json, socket: socket) }
            guard let topic = CLIHelp.topic(for: words) else {
                throw CLIUsageError("help: unknown command \"\(first)\"")
            }
            // Canvas keeps its own, longer help text (the one a bare `flightdeck canvas` prints).
            if topic == "canvas" { return CLIInvocation(command: .canvas(CanvasCommand(operation: "help", canvasId: nil, session: nil, json: nil)), json: json, socket: socket) }
            return CLIInvocation(command: .help(topic: topic), json: json, socket: socket)
        }

        let verb = rest[0]
        var body = Cursor(Array(rest.dropFirst()), literalFrom: literalFrom.map { max(0, $0 - 1) })
        let command = try parseVerb(verb, &body, input: input)
        // One check for every verb: an operand nothing consumed is refused by name. Dropping
        // it is how `open CONVO --project PATH` once sent the literal "--project" as a path.
        try body.end(verb: verb)
        return CLIInvocation(command: command, json: json, socket: socket)
    }

    private static func parseVerb(_ verb: String, _ c: inout Cursor, input: CLIInputs.MessageSource) throws -> CLICommand {
        switch verb {
        case "canvas": return .canvas(try CanvasArguments.parse(&c))
        case "ls":
            // `ls P` and `ls --project P` both name the project; giving it twice is an error.
            var project = c.optionalPositional()
            while let flag = c.nextFlag() {
                switch flag {
                case "--project":
                    guard project == nil else { throw CLIUsageError("ls: project given twice") }
                    project = try c.require(after: flag)
                default: throw Cursor.unknownFlag(flag, in: "ls")
                }
            }
            return .ls(project: project)

        case "tail":
            var session: String?
            var since: Int?
            var noSnapshot = false
            while let flag = c.nextFlag() {
                switch flag {
                case "--session": session = try c.require(after: flag)
                case "--since": since = try c.int(after: flag)
                case "--no-snapshot": noSnapshot = true
                default: throw Cursor.unknownFlag(flag, in: "tail")
                }
            }
            return .tail(session: session, since: since, noSnapshot: noSnapshot)

        case "wait":
            let session = try c.requirePositional("wait: missing session")
            var condition: String?
            var timeout: TimeInterval?
            var from: Int64?
            while let flag = c.nextFlag() {
                switch flag {
                case "--for": condition = try c.require(after: flag)
                case "--timeout": timeout = TimeInterval(try c.seconds(after: flag))
                case "--from" where DelegateArguments.isRunID(session): from = Int64(try c.int(after: flag))
                default: throw Cursor.unknownFlag(flag, in: "wait")
                }
            }
            // `wait r7` is a delegated run's (§6.1). Told apart from a session by the run id's
            // shape alone, and only without `--for`, so every existing `wait S --for …` reads
            // exactly as it did, and a session titled "r7" is still reachable with `--for`.
            if condition == nil, DelegateArguments.isRunID(session) {
                return .delegate(.wait(run: session, timeout: timeout.map { Int($0) }, from: from))
            }
            guard let condition else { throw CLIUsageError("wait: --for is required") }
            if from != nil { throw Cursor.unknownFlag("--from", in: "wait") }
            guard waitConditions.contains(condition) else {
                throw CLIUsageError("wait: --for must be idle, busy, waiting or gone, got \"\(condition)\"")
            }
            return .wait(session: session, condition: condition, timeout: timeout)

        case "send":
            let session = try c.requirePositional("send: missing session")
            // With `--file` the text operand is absent (or an error, if both are given).
            let inline = c.hasFlag("--file") ? c.optionalPositional() : try c.requirePositional("send: missing text")
            let literalText = c.lastOperandWasLiteral
            var file: String?
            var wait = false
            var timeout: TimeInterval?
            while let flag = c.nextFlag() {
                switch flag {
                case "--wait": wait = true
                case "--file": file = try c.require(after: flag)
                case "--timeout": timeout = TimeInterval(try c.seconds(after: flag))
                default: throw Cursor.unknownFlag(flag, in: "send")
                }
            }
            // Refused rather than ignored: without `--wait` there is nothing for it to bound,
            // and a script that set it believes it is waiting.
            if timeout != nil, !wait { throw CLIUsageError("send: --timeout needs --wait") }
            let text = try input.resolve(inline: inline, literal: literalText, file: file, verb: "send")
            return .send(session: session, text: text, wait: wait, timeout: timeout)

        case "new":
            let project = try c.requirePositional("new: missing project")
            var agent: String?
            var account: Int?
            var model: String?
            var effort: String?
            var worktree: String?
            var base: String?
            while let flag = c.nextFlag() {
                switch flag {
                case "--agent": agent = try c.require(after: flag)
                case "--account": account = try c.int(after: flag)
                case "--model": model = try c.require(after: flag)
                case "--effort": effort = try c.require(after: flag)
                case "--worktree": worktree = try c.require(after: flag)
                case "--base": base = try c.require(after: flag)
                default: throw Cursor.unknownFlag(flag, in: "new")
                }
            }
            // Refused rather than ignored, like `send --timeout` without `--wait`: the caller
            // would believe the branch started where they said.
            if base != nil, worktree == nil { throw CLIUsageError("new: --base needs --worktree") }
            // FleetService reads a nil on either side as a plain `+`, so an account with no
            // agent would silently open the project's default agent instead.
            if account != nil, agent == nil { throw CLIUsageError("new: --account needs --agent") }
            // A model is one agent's, so it is never applied to whichever agent the project defaults to.
            if model != nil || effort != nil, agent == nil {
                throw CLIUsageError("new: --model and --effort need --agent")
            }
            // An agent alone means its first account — the row a flat menu entry stands for.
            return .new(project: project, agent: agent, account: agent == nil ? nil : account ?? 0,
                        model: model, effort: effort, worktree: worktree, base: base)

        case "close":
            return .close(try c.requirePositional("close: missing session"))

        case "move":
            let session = try c.requirePositional("move: missing session")
            let project = try c.requirePositional("move: missing project")
            return .move(session: session, project: project)

        case "reopen":
            let token = try c.requirePositional("reopen: missing session")
            guard let id = UUID(uuidString: token) else {
                throw CLIUsageError("reopen: requires a full UUID, got \"\(token)\"")
            }
            return .reopen(id)

        case "rename":
            let session = try c.requirePositional("rename: missing session")
            let title = try c.requirePositional("rename: missing title")
            return .rename(session, title: title)

        case "read":
            return .read(try c.requirePositional("read: missing session"))

        case "unread":
            return .unread(try c.requirePositional("unread: missing session"))

        case "collapse":
            let project = try c.requirePositional("collapse: missing project")
            var collapsed = true
            while let flag = c.nextFlag() {
                switch flag {
                case "--off": collapsed = false
                default: throw Cursor.unknownFlag(flag, in: "collapse")
                }
            }
            return .collapse(project: project, collapsed: collapsed)

        case "prompt":
            return .prompt(session: try c.requirePositional("prompt: missing session"))

        case "answer":
            let session = try c.requirePositional("answer: missing session")
            let token = try c.requirePositional("answer: missing choice")
            let choice = try parseAnswerChoice(token)
            var call: String?
            while let flag = c.nextFlag() {
                switch flag {
                case "--call": call = try c.require(after: flag)
                default: throw Cursor.unknownFlag(flag, in: "answer")
                }
            }
            return .answer(session: session, choice: choice, call: call)

        case "abort":
            return .abort(session: try c.requirePositional("abort: missing session"))

        case "interrupt":
            return .interrupt(session: try c.requirePositional("interrupt: missing session"))

        case "plan":
            return try parsePlan(&c)

        case "timeline":
            let session = try c.requirePositional("timeline: missing session")
            var anchor = TimelineAnchor.latest
            var limit = defaultTimelineLimit
            while let flag = c.nextFlag() {
                switch flag {
                case "--before": anchor = .before(try c.int(after: flag))
                case "--after": anchor = .after(try c.int(after: flag))
                case "--around": anchor = .around(try c.int(after: flag))
                case "--limit": limit = try c.int(after: flag)
                default: throw Cursor.unknownFlag(flag, in: "timeline")
                }
            }
            return .timeline(session: session, anchor: anchor, limit: limit)

        case "search":
            let query = try c.requirePositional("search: missing query")
            var limit = defaultSearchLimit
            while let flag = c.nextFlag() {
                switch flag {
                case "--limit": limit = try c.int(after: flag)
                default: throw Cursor.unknownFlag(flag, in: "search")
                }
            }
            return .search(query: query, limit: limit)

        case "open":
            let conversation = try c.requirePositional("open: missing conversation")
            var projectPath: String?
            while let flag = c.nextFlag() {
                switch flag {
                case "--project": projectPath = try c.require(after: flag)
                default: throw Cursor.unknownFlag(flag, in: "open")
                }
            }
            // A local conversation resumes inside a project. A cloud session's id (`cse_...`)
            // may leave the checkout to the Mac to find.
            if projectPath == nil, !CLIArguments.isCloudSessionID(conversation) {
                throw CLIUsageError("open: --project PATH is required")
            }
            return .open(conversation: conversation, projectPath: projectPath)

        case "closed":
            return .closed

        case "options":
            return .options(project: try c.requirePositional("options: missing project"))

        case "raw":
            return .raw(try c.requirePositional("raw: missing command"))

        case "intake":
            return try parseIntake(&c)

        case "provider":
            return try parseProvider(&c)

        case "host":
            return try parseHost(&c)

        case "infra":
            return try InfraArguments.parse(&c)
        case "swarm":
            return try SwarmStartArguments.parse(&c)
        case "lock":
            return try LockArguments.parse(&c)
        case "landing":
            return try LandingArguments.parse(&c, input: input)
        case "bug-report":
            return try BugReportArguments.parse(&c, input: input)
        case "bookmark":
            return try BookmarkArguments.parse(&c)
        case "project":
            return try LifecycleArguments.parseProject(&c)
        case "index":
            // Only the bare word gets here (see `parse`): its page.
            return .help(topic: "index")
        case "account":
            return try parseAccount(&c)
        case "guide":
            return try parseGuide(&c)
        case "tower":
            return try parseTower(&c)

        case "run", "exec", "up", "down", "restart", "sync", "ps", "logs", "stop", "diff", "apply",
             "recipe", "route-exec":
            return .delegate(try DelegateArguments.parse(verb, &c))

        default:
            throw CLIUsageError("unknown command \"\(verb)\"")
        }
    }

    private static func parsePlan(_ c: inout Cursor) throws -> CLICommand {
        let sub = try c.requirePositional("plan: missing subcommand")
        switch sub {
        case "approve", "reject":
            let session = try c.requirePositional("plan \(sub): missing session")
            var feedback: String?
            while let flag = c.nextFlag() {
                switch flag {
                case "--feedback": feedback = try c.require(after: flag)
                default: throw Cursor.unknownFlag(flag, in: "plan \(sub)")
                }
            }
            return .planResolve(session: session, approve: sub == "approve", feedback: feedback)

        case "annotate":
            let session = try c.requirePositional("plan annotate: missing session")
            let text = try c.requirePositional("plan annotate: missing text")
            var block: Int?
            while let flag = c.nextFlag() {
                switch flag {
                case "--block": block = try c.int(after: flag)
                default: throw Cursor.unknownFlag(flag, in: "plan annotate")
                }
            }
            return .planAnnotate(session: session, text: text, block: block)

        default:
            throw CLIUsageError("plan: unknown subcommand \"\(sub)\"")
        }
    }

    private static func parseHost(_ c: inout Cursor) throws -> CLICommand {
        let sub = try c.requirePositional("host: missing subcommand")
        switch sub {
        case "ls":
            var disk = false
            while let flag = c.nextFlag() {
                switch flag {
                case "--disk": disk = true
                default: throw Cursor.unknownFlag(flag, in: "host ls")
                }
            }
            return disk ? .delegate(.hostDisk(host: c.optionalPositional())) : .hostList
        case "prune":
            let host = try c.requirePositional("host prune: missing host")
            var repo: String?
            while let flag = c.nextFlag() {
                switch flag {
                case "--repo": repo = try c.require(after: flag)
                default: throw Cursor.unknownFlag(flag, in: "host prune")
                }
            }
            return .delegate(.hostPrune(host: host, repo: repo))
        case "info":
            return .hostInfo(name: try c.requirePositional("host info: missing host"))
        default:
            throw CLIUsageError("host: unknown subcommand \"\(sub)\"")
        }
    }

    private static func parseAccount(_ c: inout Cursor) throws -> CLICommand {
        let sub = try c.requirePositional("account: missing subcommand")
        switch sub {
        case "prompt-hook":
            var agent: AccountPromptHook.Agent?
            while let flag = c.nextFlag() {
                switch flag {
                case "--agent":
                    let name = try c.require(after: flag)
                    guard let known = AccountPromptHook.Agent(rawValue: name) else {
                        throw CLIUsageError("account prompt-hook: --agent must be codex or grok, not \"\(name)\"")
                    }
                    agent = known
                default: throw Cursor.unknownFlag(flag, in: "account prompt-hook")
                }
            }
            guard let agent else { throw CLIUsageError("account prompt-hook: missing --agent codex|grok") }
            return .accountPromptHook(agent: agent)
        case "list", "ls", "switch", "pick":
            var session = "self"
            while let flag = c.nextFlag() {
                switch flag {
                case "--session": session = try c.require(after: flag)
                default: throw Cursor.unknownFlag(flag, in: "account \(sub)")
                }
            }
            if sub == "pick" { return .accountPick(session: session) }
            if sub != "switch" { return .accountList(session: session) }
            // Every remaining word is the target, so `account switch My Work` needs no quotes.
            var words: [String] = []
            while let word = c.optionalPositional() { words.append(word) }
            guard !words.isEmpty else { throw CLIUsageError("account switch: missing account or pool") }
            return .accountSwitch(session: session, target: words.joined(separator: " "))
        default:
            throw CLIUsageError("account: unknown subcommand \"\(sub)\"")
        }
    }

    private static func parseGuide(_ c: inout Cursor) throws -> CLICommand {
        let sub = try c.requirePositional("guide: missing subcommand")
        if sub == "stage" {
            let change = try c.requirePositional("guide stage: missing change")
            if let extra = c.nextFlag() { throw Cursor.unknownFlag(extra, in: "guide stage") }
            return .guideStage(change: change)
        }
        guard sub == "confirm-brief" else { throw CLIUsageError("guide: unknown subcommand \"\(sub)\"") }
        var project: String?
        var wait = false
        while let flag = c.nextFlag() {
            switch flag {
            case "--project": project = try c.require(after: flag)
            case "--wait": wait = true
            default: throw Cursor.unknownFlag(flag, in: "guide confirm-brief")
            }
        }
        guard let project else { throw CLIUsageError("guide confirm-brief: --project is required") }
        return .guideConfirmBrief(project: project, wait: wait)
    }

    private static func parseProvider(_ c: inout Cursor) throws -> CLICommand {
        let sub = try c.requirePositional("provider: missing subcommand")
        switch sub {
        case "check":
            let dir = try c.requirePositional("provider check: missing the provider folder")
            var runSamples = false
            var sample = false
            while let flag = c.nextFlag() {
                switch flag {
                case "--run-samples": runSamples = true
                case "--sample": sample = true
                default: throw Cursor.unknownFlag(flag, in: "provider check")
                }
            }
            try c.end(verb: "provider check")
            return .providerCheck(dir: dir, runSamples: runSamples, sample: sample)
        default:
            throw CLIUsageError("provider: unknown subcommand \"\(sub)\"")
        }
    }

    private static func parseIntake(_ c: inout Cursor) throws -> CLICommand {
        let sub = try c.requirePositional("intake: missing subcommand")
        switch sub {
        case "tasks":
            return try IntakeTasksArguments.parse(&c)
        case "run", "threads":
            // Both detached runners take the same arguments: the intake's id and its root.
            let token = try c.requirePositional("intake \(sub): missing id")
            guard let id = UUID(uuidString: token) else {
                throw CLIUsageError("intake \(sub): requires a full UUID, got \"\(token)\"")
            }
            var root: String?
            while let flag = c.nextFlag() {
                switch flag {
                case "--root": root = try c.require(after: flag)
                default: throw Cursor.unknownFlag(flag, in: "intake \(sub)")
                }
            }
            guard let root else { throw CLIUsageError("intake \(sub): --root DIR is required") }
            return sub == "run" ? .intakeRun(id: id, root: root) : .intakeThreads(id: id, root: root)

        case "edit", "link", "unlink", "undo", "redo":
            return try IntakeEditArguments.parse(sub, &c)
        case "discard", "archive", "unarchive", "archived":
            return try LifecycleArguments.parseIntake(sub, &c)

        default:
            return try IntakeArguments.parse(sub, &c)
        }
    }

    /// `allow`, `deny`, or a JSON `[[Int]]` — the shape a multi-select dialog's answer takes.
    private static func parseAnswerChoice(_ token: String) throws -> CLIAnswerChoice {
        switch token {
        case "allow": return .allow
        case "deny": return .deny
        default:
            guard let data = token.data(using: .utf8),
                  let selections = try? JSONDecoder().decode([[Int]].self, from: data)
            else {
                throw CLIUsageError("answer: choice must be \"allow\", \"deny\" or a JSON [[Int]], got \"\(token)\"")
            }
            return .selections(selections)
        }
    }

    /// `tower`: the words are every operand, joined, so `flightdeck tower -- tell billing to run
    /// the tests` needs no quotes. `--yes` carries no words: it answers the last question, and
    /// words beside it would be a second request riding on a yes.
    private static func parseTower(_ c: inout Cursor) throws -> CLICommand {
        var words: [String] = []
        while let word = c.optionalPositional() { words.append(word) }
        var session: String?
        var yes = false
        while let flag = c.nextFlag() {
            switch flag {
            case "--session": session = try c.require(after: flag)
            case "--yes": yes = true
            default: throw Cursor.unknownFlag(flag, in: "tower")
            }
        }
        let text = words.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if yes {
            guard text.isEmpty else { throw CLIUsageError("tower: --yes takes no words; send them on their own") }
            // A yes answers the hold the tower already made, whose session is fixed; a session
            // given here would be ignored, and the caller would think it chose one.
            guard session == nil else { throw CLIUsageError("tower: --yes takes no --session") }
            return .tower(text: nil, session: session, yes: true)
        }
        guard !text.isEmpty else { throw CLIUsageError("tower: missing words (flightdeck tower -- \"tell Billing to run the tests\")") }
        return .tower(text: text, session: session, yes: false)
    }

    /// Every flag, across all verbs, that takes a value. The partition in `Cursor` needs it to
    /// know that `--before -1`'s `-1` is a value, not a flag of its own; a value flag a verb
    /// does not know still reaches that verb's loop and is refused there by name.
    static let valueFlagList: [String] = [
        "--session", "--since", "--for", "--timeout", "--file", "--agent", "--account", "--call",
        "--before", "--after", "--around", "--limit", "--project", "--feedback", "--block",
        "--root", "--model", "--effort", "--worktree", "--base",
        // Delegation (DelegateArguments).
        "--on", "--include", "--include-repo", "--fetch", "--env", "--port", "--host", "--run", "--down", "--apply",
        "--pool", "--lane", "--repo", "--from",
        // Cloud machines (InfraArguments).
        "--orphan",
        // Swarm start (SwarmStartArguments).
        "--cap", "--pool-cap",
        // Canvas (CanvasArguments): a value flag the partition does not know leaves its value behind as an operand, and `require(after:)` refuses it.
        "--out", "--screen", "--viewport", "--intake", "--visual",
        // Flight Control (IntakeArguments, IntakeEditArguments).
        "--token", "--state", "--note", "--chosen", "--field", "--kind", "--checkpoint", "--quote", "--thread",
        // Landing (LandingArguments).
        "--reason", "--title", "--body", "--about",
        "--answer", "--remove", "--retype", "--config", "--refinement-cap", "--polish-cap", "--fresh-eyes", "--needs",
        // Bug reports (BugReportArguments); --kind, --intake and --session are above. --title is bookmark's too.
        "--area", "--title", "--description-file",
    ]
    private static let valueFlags = Set(valueFlagList)

    /// One verb's tokens, split up front into two streams: operands (session, text, …) and
    /// flags with their values. Split rather than walked left to right so a verb's flags may
    /// sit before or after its operands — `send S --wait -- "- text"` and `send S "text"
    /// --wait` both parse — and every verb reads each stream in whatever order it likes.
    ///
    /// Before a `--`, every dash-led token (other than a bare `-`) is a flag, so an unknown
    /// one is refused by the verb rather than typed into an agent as text. After `--`,
    /// nothing is a flag and nothing is a flag's value.
    struct Cursor {
        private var operands: [String] = []
        /// How many operands came before `--`. `run RECIPE -- extra` and `run -- cmd` differ
        /// only in which side of it their first operand sits.
        private var operandsBeforeLiteral = 0
        private var flags: [String] = []
        private var operandIndex = 0
        private var flagIndex = 0

        init(_ tokens: [String], literalFrom: Int? = nil) {
            let boundary = literalFrom ?? tokens.count
            var i = 0
            while i < tokens.count {
                let token = tokens[i]
                if i < boundary, token.count > 1, token.hasPrefix("-") {
                    flags.append(token)
                    // A value is taken only from before `--`: `--limit -- 5` has no value.
                    if CLIArguments.valueFlags.contains(token), i + 1 < boundary {
                        flags.append(tokens[i + 1])
                        i += 1
                    }
                } else {
                    operands.append(token)
                    if i < boundary { operandsBeforeLiteral = operands.count }
                }
                i += 1
            }
        }

        /// The next operand only if it was written before `--`.
        mutating func positionalBeforeLiteral() -> String? {
            guard operandIndex < operandsBeforeLiteral else { return nil }
            return optionalPositional()
        }

        /// Every operand written after `--`, verbatim. Refuses an unconsumed operand before it,
        /// which would otherwise be silently folded into the command.
        mutating func literalTail(verb: String) throws -> [String] {
            if operandIndex < operandsBeforeLiteral {
                throw CLIUsageError("\(verb): unexpected argument \"\(operands[operandIndex])\" (the command goes after --)")
            }
            defer { operandIndex = operands.count }
            return Array(operands[operandIndex...])
        }

        /// The error for a flag the verb does not take, naming the form that does work for the
        /// most likely cause: text that starts with a dash, which belongs after `--`.
        static func unknownFlag(_ flag: String, in verb: String) -> CLIUsageError {
            CLIUsageError("\(verb): unknown flag \"\(flag)\" (an operand that starts with - goes after --, e.g. flightdeck send S --wait -- \"- text\")")
        }

        /// The next flag, for a verb's flag loop; its value, if it takes one, is read next
        /// with `require(after:)`/`int(after:)`.
        mutating func nextFlag() -> String? {
            guard flagIndex < flags.count else { return nil }
            defer { flagIndex += 1 }
            return flags[flagIndex]
        }

        /// Every token consumed. Called once, after the verb has read all it takes: a verb with
        /// no flag loop leaves any flag here, and an operand nothing asked for is refused by
        /// name rather than dropped.
        ///
        /// Named for `verb`, like every other usage error: main.swift already prints
        /// "flightdeck: " in front, so naming the program here would print it twice.
        func end(verb: String) throws {
            if flagIndex < flags.count { throw Cursor.unknownFlag(flags[flagIndex], in: verb) }
            guard operandIndex < operands.count else { return }
            throw CLIUsageError("unexpected argument \"\(operands[operandIndex])\"")
        }

        /// A flag's own value — the partition placed it right after the flag. Named after the
        /// flag that demanded it so the error names the actual problem.
        mutating func require(after flag: String) throws -> String {
            // A value flag with no value left nothing behind it; a bare flag never has one.
            guard CLIArguments.valueFlags.contains(flag), let value = nextFlag() else {
                throw CLIUsageError("\(flag) requires a value")
            }
            return value
        }

        /// A duration in whole seconds: `90`, `90s`, `2m`, `1h`, `1m30s`.
        mutating func seconds(after flag: String) throws -> Int {
            let raw = try require(after: flag)
            guard let value = CLIInputs.seconds(raw) else {
                throw CLIUsageError("\(flag) expects \(CLIInputs.durationForms), got \"\(raw)\"")
            }
            return value
        }

        mutating func int(after flag: String) throws -> Int {
            let raw = try require(after: flag)
            guard let value = Int(raw) else { throw CLIUsageError("\(flag) expects a number, got \"\(raw)\"") }
            return value
        }

        /// The next operand, required, with a caller-supplied message. When it is missing but a
        /// flag is still unread, the likeliest cause is text that starts with a dash (`send S
        /// -x`), which was taken as a flag — so the error says where such text goes.
        mutating func requirePositional(_ message: String) throws -> String {
            guard let value = optionalPositional() else {
                guard flagIndex < flags.count else { throw CLIUsageError(message) }
                throw CLIUsageError("\(message) — \"\(flags[flagIndex])\" was read as a flag (an operand that starts with - goes after --, e.g. flightdeck send S --wait -- \"- text\")")
            }
            return value
        }

        /// Whether a flag of this name is among the verb's flags, read or not.
        func hasFlag(_ name: String) -> Bool { flags.contains(name) }

        /// Whether the operand last taken came after `--`, where `-` is text and not stdin.
        var lastOperandWasLiteral: Bool { operandIndex > operandsBeforeLiteral }

        mutating func optionalPositional() -> String? {
            guard operandIndex < operands.count else { return nil }
            defer { operandIndex += 1 }
            return operands[operandIndex]
        }
    }
}
