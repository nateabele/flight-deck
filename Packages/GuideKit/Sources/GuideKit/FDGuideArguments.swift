import Foundation

/// What `fd-guide` was asked to do. Parsed apart from `main` so the grammar is testable without
/// spawning the binary.
public enum FDGuideCommand: Equatable, Sendable {
    case briefStatus, briefShow
    case briefConfirm(via: String)                 // "plan-approval" | "card"
    case briefRequestConfirm                       // asks Flight Deck for the card (Task 15)
    case decide(what: String, why: String, instead: String?, undo: String)
    case gateJudge(raisedNeed: Bool)               // final text on stdin
    case hook(HookName, agent: HookAgent)          // payload on stdin
    case help
}

public struct FDGuideInvocation: Equatable, Sendable {
    public var command: FDGuideCommand
    public var project: URL?
}

public struct FDGuideUsageError: Error, Equatable { public let message: String }

public enum FDGuideArguments {
    public static let usage = """
        usage: fd-guide [--project DIR] <command>
          brief status | show | request-confirm
          brief confirm --via plan-approval|card
          decide --what W --why Y --undo U [--instead I]
          gate judge [--raised-need]        (final text on stdin)
          hook ask-gate|stop-gate --agent claude|codex|grok|gemini|opencode   (payload on stdin)
        """

    private static let vias: Set<String> = ["plan-approval", "card"]

    public static func parse(_ argv: [String]) throws -> FDGuideInvocation {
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
        if wantsHelp || words.isEmpty { return FDGuideInvocation(command: .help, project: project) }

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
            guard vias.contains(via) else { throw FDGuideUsageError(message: "--via must be plan-approval or card") }
            command = .briefConfirm(via: via)
        case ["decide"]:
            try only(["--what", "--why", "--undo", "--instead"])
            command = .decide(what: try require("--what"), why: try require("--why"),
                              instead: options["--instead"], undo: try require("--undo"))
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
