import Foundation
import IntakeKit

/// The shape of one of an agent's own built-in tools: which input keys it takes, of which type, and
/// which of them say what the call does.
///
/// **The only calls `CommandPolicy` may approve.** The policy is a list of what to refuse, so its
/// silence means yes only where everything that matters was put in front of it. Two attempts at
/// recognising a safe call by its looks each approved something they had not read: a command one
/// level down, a path under a key nobody had thought of. So a call is approved when it is exactly a
/// shape below, and anything else, however harmless it looks, is the person's.
///
/// **A row needs evidence, named beside it.** A tool remembered from documentation or from another
/// agent does not go in: agy's `replace_file_content` is missing because its binary carries several
/// variants of that tool's keys and nothing says which one a tab is offered.
struct KnownTool: Sendable {
    indirect enum Field: Sendable {
        /// A command line. Judged.
        case command
        /// One path, or a list of them. Judged.
        case path, paths
        /// What is written, looked for or said about the call. Not judged: a page about
        /// force-pushing is only a page.
        case text, texts
        case number, flag
        /// A field whose schema allows null, which agents do send for an argument left out.
        case nullable(Field)
    }

    /// Present, and not blank where it is text.
    let required: [String: Field]
    let optional: [String: Field]

    static func shell(_ key: String, _ optional: [String: Field] = [:]) -> KnownTool {
        KnownTool(required: [key: .command], optional: optional)
    }
    static func file(_ key: String, _ optional: [String: Field] = [:]) -> KnownTool {
        KnownTool(required: [key: .path], optional: optional)
    }
    static func lookup(_ key: String, _ optional: [String: Field] = [:]) -> KnownTool {
        KnownTool(required: [key: .text], optional: optional)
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
    private static let grok: [String: KnownTool] = [
        "run_terminal_command": .shell("command", ["description": .text, "timeout": .nullable(.number), "background": .flag]),
        "write": .file("file_path", ["content": .text]),
        "search_replace": .file("file_path", ["old_string": .text, "new_string": .text, "replace_all": .flag]),
        "read_file": .file("target_file", ["offset": .number, "limit": .number, "pages": .nullable(.text), "format": .nullable(.text)]),
        "list_dir": .file("target_directory"),
        "grep": .lookup("pattern", [
            "path": .nullable(.path), "glob": .nullable(.text), "type": .nullable(.text), "head_limit": .number,
            "-A": .number, "-B": .number, "-C": .number, "-i": .flag, "multiline": .flag]),
    ]

    /// agy: the calls of a captured run (`Fixtures/Intake/gemini-stream-schema.jsonl`) and of its
    /// approval dialogs (`GeminiAdapterTests`), and for the optional keys agy 1.5.31's binary: the
    /// worked examples in its system prompt, its `json:"…"` field tags, and the four arguments its
    /// changelog says every tool takes. Its MCP tools are `mcp_…` or go through `call_mcp_tool`.
    ///
    /// Not among `run_command`'s keys: `BypassSandbox`, which asks for more than the command says, and
    /// `RunPersistent` with its terminal id, which types into a shell that is already running.
    private static let gemini: [String: KnownTool] = {
        let everyTool: [String: Field] = ["explanation": .text, "toolAction": .text, "toolSummary": .text, "waitForPreviousTools": .flag]
        func with(_ own: [String: Field]) -> [String: Field] { own.merging(everyTool) { $1 } }
        return [
            "run_command": .shell("CommandLine", with(["Cwd": .path, "Blocking": .flag, "WaitMsBeforeAsync": .number])),
            "write_to_file": .file("TargetFile", with(["CodeContent": .text, "Overwrite": .flag, "Append": .flag])),
            "view_file": .file("AbsolutePath", with(["StartLine": .number, "EndLine": .number])),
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
        "external_directory": [
            .shell("command", ["directories": .paths, "patterns": .texts]),
            .file("filepath", ["parentDir": .path]),
        ],
        "edit": [.file("filepath", ["diff": .text])],
        "glob": [.lookup("pattern", ["path": .path])],
        "grep": [.lookup("pattern", ["path": .path, "include": .text])],
        "webfetch": [.lookup("url", ["format": .text, "timeout": .number])],
        "websearch": [.lookup("query", [
            "numResults": .number, "livecrawl": .text, "type": .text, "contextMaxCharacters": .number, "provider": .text])],
    ]

    /// The text to judge in `input`, or nil when it is not exactly this shape: a key missing, a key
    /// too many, or a value of another type.
    func judged(_ input: [String: Any]) -> (commands: [String], paths: [String])? {
        guard required.keys.allSatisfy({ input[$0] != nil }) else { return nil }
        var commands: [String] = [], paths: [String] = []
        for (key, value) in input {
            guard let field = required[key] ?? optional[key], Self.value(value, is: field) else { return nil }
            if required[key] != nil, (value as? String)?.isBlank ?? false { return nil }
            switch field {
            case .command: commands.append(value as? String ?? "")
            case .path, .nullable(.path): paths += [value as? String].compactMap { $0 }
            case .paths: paths += value as? [String] ?? []
            default: break
            }
        }
        return (commands, paths)
    }

    private static func value(_ value: Any, is field: Field) -> Bool {
        switch field {
        case .command: return !((value as? String)?.isBlank ?? true)
        case .path: return (value as? String).map(isOnePath) ?? false
        case .paths: return (value as? [String]).map { !$0.isEmpty && $0.allSatisfy(isOnePath) } ?? false
        case .text: return value is String
        case .texts: return value is [String]
        case .number: return (value as? NSNumber).map { !isFlag($0) } ?? false
        case .flag: return (value as? NSNumber).map(isFlag) ?? false
        case .nullable(let field): return value is NSNull || Self.value(value, is: field)
        }
    }

    /// Not two in one string, which would be judged as a file that does not exist.
    private static func isOnePath(_ text: String) -> Bool {
        !text.isBlank && text.utf8.count <= 4096 && !text.contains(where: \.isNewline)
    }

    /// JSON's `true` and `1` both arrive as `NSNumber`, and `as? Bool` takes either.
    private static func isFlag(_ number: NSNumber) -> Bool { CFGetTypeID(number) == CFBooleanGetTypeID() }
}

extension String {
    /// Nothing but whitespace, or nothing at all.
    fileprivate var isBlank: Bool { allSatisfy(\.isWhitespace) }
}
