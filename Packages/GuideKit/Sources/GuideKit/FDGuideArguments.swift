import Foundation

/// What `fd-guide` was asked to do. Parsed apart from `main` so the grammar is testable without
/// spawning the binary.
public enum FDGuideCommand: Equatable, Sendable {
    case briefStatus, briefShow
    case briefConfirm(via: String)                 // "plan-approval"
    case briefRequestConfirm                       // asks Flight Deck for the card (Task 15)
    case decide(what: String, why: String, instead: String?, undo: String)
    case gateJudge(raisedNeed: Bool)               // final text on stdin
    case hook(HookName, agent: HookAgent)          // payload on stdin
    case stage(StageChange)                        // the stage beside the terminal
    case plan(name: String, ready: Bool)           // the plan and the reply's keys on stdin (PlanInput)
    case keysFromInput                             // the reply's keys on stdin
    case help
}

public struct FDGuideInvocation: Equatable, Sendable {
    public var command: FDGuideCommand
    public var project: URL?
}

public struct FDGuideUsageError: Error, Equatable {
    public let message: String
    /// The verb was `hook`. A hook that exits 2 BLOCKS in claude, so `main` fails open (exit 0,
    /// no output) on these instead of wedging the tab over a malformed hook line.
    public var isHook = false
    public init(message: String, isHook: Bool = false) { self.message = message; self.isHook = isHook }
}

public enum FDGuideArguments {
    public static let usage = """
        usage: fd-guide [--project DIR] <command>
          brief status | show | request-confirm
          brief confirm --via plan-approval
          decide --what W --why Y --undo U [--instead I]
          plan "NAME" [--ready]              (stdin: the plan, a line ---, then one key a line as LABEL | SAYS | NOTE;
                                             --ready then waits for the person's approval, as brief request-confirm does)
          keys                              (stdin: one key a line; what the person could say next)
          keys '[{"label":L,"says":S,"note":N}]' | keys --clear
          show http://localhost:PORT | show FILE.html | show FILE.md
          building "TEXT" | building --clear
          gate judge [--raised-need]        (final text on stdin)
          hook ask-gate|stop-gate --agent claude|codex|grok|gemini|opencode   (payload on stdin)
        """

    public static func parse(_ argv: [String]) throws -> FDGuideInvocation {
        do {
            return try parseVerb(argv)
        } catch var error as FDGuideUsageError {
            error.isHook = firstWord(of: argv) == "hook"
            throw error
        }
    }

    /// The verb, found without trusting the rest of the line to be well formed: `--project DIR`
    /// (and every other option's value) may precede it.
    private static func firstWord(of argv: [String]) -> String? {
        var i = 0
        while i < argv.count {
            switch argv[i] {
            case "--project", "--via", "--agent", "--what", "--why", "--undo", "--instead": i += 2
            case let arg where arg.hasPrefix("-"): i += 1
            default: return argv[i]
            }
        }
        return nil
    }

    /// The stage's commands, whose every mistake is a `StageRefusal`: one sentence to the agent, and no usage text.
    private static let stageVerbs: Set<String> = ["keys", "show", "building"]

    private static func parseStage(_ argv: [String]) throws -> StageChange {
        let verb = argv[0], rest = Array(argv.dropFirst())
        if verb != "show", rest == ["--clear"] { return verb == "keys" ? .keys([]) : .building(nil) }
        guard rest.count == 1, let value = rest.first, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw StageRefusal(verb == "show" ? "Run `fd-guide show` with one address." : "Run `fd-guide \(verb)` with one quoted argument, or with --clear.")
        }
        switch verb {
        case "keys":
            guard let keys = try? JSONDecoder().decode([GuideKey].self, from: Data(value.utf8)), !keys.isEmpty else {
                throw StageRefusal(#"The keys must be JSON like [{"label":"My regulars","says":"My regulars."}]."#)
            }
            return try StageRules.check(.keys(keys))
        case "show":
            // "notes/menu.md" is a file, and so is whatever has the ending of one and no scheme.
            let isFile = !value.contains("://") && StageRules.documents.contains((value as NSString).pathExtension.lowercased())
            guard let url = isFile ? URL(fileURLWithPath: value) : URL(string: value) else { throw StageRefusal("That is no web address.") }
            return try StageRules.check(.show(url))
        default: return try StageRules.check(.building(value))
        }
    }

    private static func parsePlan(_ argv: [String]) throws -> FDGuideCommand {
        let names = argv.filter { $0 != "--ready" }
        guard names.count == 1, let name = names.first, !name.hasPrefix("--") else {
            throw StageRefusal("Run `fd-guide plan` with the product’s name in quotes, and --ready when it waits for approval.")
        }
        return .plan(name: name, ready: names.count < argv.count)
    }

    private static func parseVerb(_ argv: [String]) throws -> FDGuideInvocation {
        if argv.first == "plan", !argv.contains("--help"), !argv.contains("-h") {
            return FDGuideInvocation(command: try parsePlan(Array(argv.dropFirst())), project: nil)
        }
        if argv == ["keys"] { return FDGuideInvocation(command: .keysFromInput, project: nil) }
        if let verb = argv.first, stageVerbs.contains(verb), !argv.contains("--help"), !argv.contains("-h") {
            return FDGuideInvocation(command: .stage(try parseStage(argv)), project: nil)
        }
        var words: [String] = []
        var options: [String: String] = [:]
        var flags: Set<String> = []
        var project: URL?
        var wantsHelp = false

        // `--project` may appear anywhere, so every `--name value` pair is pulled out first and
        // each verb then names the options it accepts; an unknown one is a usage error.
        var i = 0
        while i < argv.count {
            let arg = argv[i]
            switch arg {
            case "--help", "-h":
                wantsHelp = true
            case "--raised-need":
                flags.insert(arg)
            case "--project", "--via", "--agent", "--what", "--why", "--undo", "--instead":
                guard i + 1 < argv.count else { throw FDGuideUsageError(message: "\(arg) needs a value") }
                i += 1
                if arg == "--project" { project = URL(fileURLWithPath: argv[i]) } else { options[arg] = argv[i] }
            default:
                if arg.hasPrefix("--") { throw FDGuideUsageError(message: "unknown option \(arg)") }
                words.append(arg)
            }
            i += 1
        }
        if wantsHelp { return FDGuideInvocation(command: .help, project: project) }
        if words.isEmpty { throw FDGuideUsageError(message: "no command given") }

        func require(_ name: String) throws -> String {
            guard let value = options[name], !value.isEmpty else {
                throw FDGuideUsageError(message: "\(name) is required")
            }
            return value
        }
        func only(_ allowed: Set<String>, flagsAllowed: Set<String> = []) throws {
            if let extra = options.keys.first(where: { !allowed.contains($0) }) {
                throw FDGuideUsageError(message: "unexpected option \(extra)")
            }
            if let extra = flags.first(where: { !flagsAllowed.contains($0) }) {
                throw FDGuideUsageError(message: "unexpected option \(extra)")
            }
        }

        let command: FDGuideCommand
        switch words {
        case ["brief", "status"]: try only([]); command = .briefStatus
        case ["brief", "show"]: try only([]); command = .briefShow
        case ["brief", "request-confirm"]: try only([]); command = .briefRequestConfirm
        case ["brief", "confirm"]:
            try only(["--via"])
            let via = try require("--via")
            // "card" is the app's to write, after the person answered its card. Taken from a command line
            // it would let an agent confirm its own brief and say the person had.
            guard via == "plan-approval" else { throw FDGuideUsageError(message: "--via must be plan-approval") }
            command = .briefConfirm(via: via)
        case ["decide"]:
            try only(["--what", "--why", "--undo", "--instead"])
            command = .decide(what: try require("--what"), why: try require("--why"),
                              instead: options["--instead"].flatMap { $0.isEmpty ? nil : $0 }, undo: try require("--undo"))
        case ["gate", "judge"]:
            try only([], flagsAllowed: ["--raised-need"])
            command = .gateJudge(raisedNeed: flags.contains("--raised-need"))
        case _ where words.count == 2 && words[0] == "hook":
            try only(["--agent"])
            guard let hook = HookName(rawValue: words[1]) else {
                throw FDGuideUsageError(message: "unknown hook \(words[1])")
            }
            guard let agent = HookAgent(rawValue: try require("--agent")) else {
                throw FDGuideUsageError(message: "unknown agent \(options["--agent"] ?? "")")
            }
            command = .hook(hook, agent: agent)
        default:
            throw FDGuideUsageError(message: "unknown command \(words.joined(separator: " "))")
        }
        return FDGuideInvocation(command: command, project: project)
    }
}
