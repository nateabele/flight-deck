import Foundation
import GuideKit
import IntakeKit

/// The shape of one of an agent's own built-in tools: which input keys it takes, of which type, and
/// which of them say what the call does.
///
/// **The only calls `GuideGate` may approve**, and then only if `AutoApproval` allows every part of one.
/// Two attempts at recognising a safe call by its looks each approved something they had not read: a
/// command one level down, a path under a key nobody had thought of. So a call has to be exactly a shape
/// below, and anything else, however harmless it looks, is the person's.
///
/// **A row needs evidence, named beside it.** A tool remembered from documentation or from another
/// agent does not go in: agy's `replace_file_content` is missing because its binary carries several
/// variants of that tool's keys and nothing says which one a tab is offered.
struct KnownTool: Sendable {
    indirect enum Field: Sendable {
        /// A command line. Judged.
        case command
        /// Judged.
        case path
        /// A pattern for paths. Judged: `/Users/x/.ssh/*` is as good as a path.
        case pattern
        /// Where the call starts. Judged, and what its relative paths are relative to.
        case directory
        /// A page on the public web (`AutoApproval.isPublic`): not `file:`, this Mac or the router.
        case address
        /// What is written, looked for or said about the call. Not judged: a page about
        /// force-pushing is only a page.
        case text
        case number, flag
        /// A field whose schema allows null, which agents do send for an argument left out.
        case nullable(Field)
    }

    /// What the tool does with its paths.
    enum Use: Sendable {
        case command, write, read
        /// Finds files by name.
        case list
        /// Prints what is in them, from a whole folder at once.
        case search
        case web
    }

    let use: Use
    /// Present, and not blank where it is text.
    let required: [String: Field]
    let optional: [String: Field]

    static func shell(_ key: String, _ optional: [String: Field] = [:]) -> KnownTool {
        KnownTool(use: .command, required: [key: .command], optional: optional)
    }
    static func writes(_ key: String, _ optional: [String: Field] = [:]) -> KnownTool {
        KnownTool(use: .write, required: [key: .path], optional: optional)
    }
    static func reads(_ key: String, _ optional: [String: Field] = [:]) -> KnownTool {
        KnownTool(use: .read, required: [key: .path], optional: optional)
    }

    /// The shapes a tool of this name takes in `agent`; more than one where the agent asks about two
    /// different things under one name.
    static func shapes(of tool: String, in agent: AgentID) -> [KnownTool] {
        switch agent {
        case .grok: grok[tool].map { [$0] } ?? []
        case .gemini: gemini[tool].map { [$0] } ?? []
        case .opencode: opencode[tool] ?? []
        case .claude, .codex: []
        }
    }

    /// grok 1.0.30's `tools` array, read from its requests to a scripted model, and one recorded call
    /// of each (`Fixtures/Grok/tool-calls.captured.jsonl` and its provenance). Its MCP tools are
    /// `server__tool` and are reached through `use_tool`. `monitor`, `workflow`, `scheduler_*` and
    /// `spawn_subagent` start work that goes on by itself, so they are left out.
    ///
    /// **`run_terminal_command` starts every command in the session's own folder**, whatever the last one
    /// did with `cd`: probed in the TUI on 1.0.30 and 1.0.106 with the agent type xAI's models have, and headless
    /// with six more (the fixture's provenance). The shell that keeps its folder is the `cursor` type's, and
    /// its tool is called `Shell`. It must not be added here: `mkdir -p x` would be judged in one folder and run in another.
    private static let grok: [String: KnownTool] = [
        "run_terminal_command": .shell("command", ["description": .text, "timeout": .nullable(.number), "background": .flag]),
        "write": .writes("file_path", ["content": .text]),
        "search_replace": .writes("file_path", ["old_string": .text, "new_string": .text, "replace_all": .flag]),
        "read_file": .reads("target_file", ["offset": .number, "limit": .number, "pages": .nullable(.text), "format": .nullable(.text)]),
        "list_dir": .reads("target_directory"),
        "grep": KnownTool(use: .search, required: ["pattern": .text], optional: [
            "path": .nullable(.path), "glob": .nullable(.pattern), "type": .nullable(.text), "head_limit": .number,
            "-A": .number, "-B": .number, "-C": .number, "-i": .flag, "multiline": .flag]),
    ]

    /// agy: the calls of a captured run (`Fixtures/Intake/gemini-stream-schema.jsonl`) and of its
    /// approval dialogs (`GeminiAdapterTests`), and for the optional keys agy 1.5.31's binary: the
    /// worked examples in its system prompt, its `json:"…"` field tags, and the four arguments its
    /// changelog says every tool takes. Its MCP tools are `mcp_…` or go through `call_mcp_tool`.
    ///
    /// `Cwd` is required because agy's own schema requires it, and a call without one does not say where it runs.
    /// Not among `run_command`'s keys: `BypassSandbox`, which asks for more than the command says, and
    /// `RunPersistent` with its terminal id, which types into a shell that is already running.
    private static let gemini: [String: KnownTool] = {
        let everyTool: [String: Field] = ["explanation": .text, "toolAction": .text, "toolSummary": .text, "waitForPreviousTools": .flag]
        func with(_ own: [String: Field]) -> [String: Field] { own.merging(everyTool) { $1 } }
        return [
            "run_command": KnownTool(use: .command, required: ["CommandLine": .command, "Cwd": .directory],
                                     optional: with(["Blocking": .flag, "WaitMsBeforeAsync": .number])),
            "write_to_file": .writes("TargetFile", with(["CodeContent": .text, "Overwrite": .flag, "Append": .flag])),
            "view_file": .reads("AbsolutePath", with(["StartLine": .number, "EndLine": .number])),
        ]
    }()

    /// OpenCode, by permission name and the `metadata` sent with it: the literal `ask({…})` calls in
    /// the 1.18.34 binary, and for `bash` a captured event (`Fixtures/OpenCode/global-events.captured.jsonl`).
    ///
    /// The metadata is what tells a built-in from an MCP tool. Both MCP call sites ask with the tool's
    /// name as the permission and `metadata: {}`, so a server's `websearch` has nothing in it, and
    /// every shape here needs something. For the same reason `read`, `skill` and `todowrite`, which
    /// also send nothing, are not here. `edit` with `files`, a patch to several, is left out.
    private static let opencode: [String: [KnownTool]] = [
        "bash": [.shell("command")],
        // Raised by the tools that write as well, and nothing in it says which. The reader does. A shell raises
        // it too, for a command that names a place outside the project, and no such command is approved.
        "external_directory": [.writes("filepath", ["parentDir": .path])],
        "edit": [.writes("filepath", ["diff": .text])],
        "glob": [KnownTool(use: .list, required: ["pattern": .pattern], optional: ["path": .path])],
        "grep": [KnownTool(use: .search, required: ["pattern": .text], optional: ["path": .path, "include": .pattern])],
        "webfetch": [KnownTool(use: .web, required: ["url": .address], optional: ["format": .text, "timeout": .number])],
        "websearch": [KnownTool(use: .web, required: ["query": .text], optional: [
            "numResults": .number, "livecrawl": .text, "type": .text, "contextMaxCharacters": .number, "provider": .text])],
    ]

    struct Judged {
        var commands: [String] = [], paths: [String] = [], patterns: [String] = []
        var directory: String?
    }

    /// The text to judge in `input`, or nil when it is not exactly this shape: a key missing, a key
    /// too many, or a value of another type.
    func judged(_ input: [String: Any]) -> Judged? {
        guard required.keys.allSatisfy({ input[$0] != nil }) else { return nil }
        var found = Judged()
        for (key, value) in input {
            guard let field = required[key] ?? optional[key], Self.value(value, is: field) else { return nil }
            if required[key] != nil, (value as? String)?.isBlank ?? false { return nil }
            guard let text = value as? String else { continue }
            switch field {
            case .command: found.commands.append(text)
            case .path, .nullable(.path): found.paths.append(text)
            case .pattern, .nullable(.pattern): found.patterns.append(text)
            case .directory: found.directory = text
            default: break
            }
        }
        return found
    }

    private static func value(_ value: Any, is field: Field) -> Bool {
        switch field {
        case .command: return !((value as? String)?.isBlank ?? true)
        case .path, .directory, .pattern: return (value as? String).map(isOnePath) ?? false
        case .text: return value is String
        case .address: return (value as? String).map(AutoApproval.isPublic) ?? false
        case .number: return (value as? NSNumber).map { !isFlag($0) } ?? false
        case .flag: return (value as? NSNumber).map(isFlag) ?? false
        case .nullable(let field): return value is NSNull || Self.value(value, is: field)
        }
    }

    /// Not two in one string, which would be judged as a file that does not exist, and not one with
    /// blanks around it, which one program trims and the next takes as they are.
    private static func isOnePath(_ text: String) -> Bool {
        !text.isBlank && text == text.trimmingCharacters(in: .whitespacesAndNewlines) && text.utf8.count <= 4096 && !text.contains(where: \.isNewline)
    }

    /// JSON's `true` and `1` both arrive as `NSNumber`, and `as? Bool` takes either.
    private static func isFlag(_ number: NSNumber) -> Bool { CFGetTypeID(number) == CFBooleanGetTypeID() }
}

extension String {
    /// Nothing but whitespace, or nothing at all.
    fileprivate var isBlank: Bool { allSatisfy(\.isWhitespace) }
}
