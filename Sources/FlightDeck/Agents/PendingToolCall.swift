import Foundation
import HostKit

/// A tool call an agent is holding for approval, with its input whole.
///
/// `OpenPrompt.permission`'s `summary` cannot be judged: it is one row's preview, the first line
/// cut at 200 bytes, and agy's is a description the model wrote. `npm test` on the first line and
/// `rm -rf ~` on the second reads as `npm test` there.
struct PendingToolCall: Equatable, Sendable {
    let tool: String
    /// Every command line the input holds, at any depth.
    let commands: [String]
    /// Every path the input names, at any depth.
    let paths: [String]
    /// The input's other text. Empty for a tool in `judgedByPaths`, whose text is what it writes or
    /// looks for and not what it does.
    let others: [String]

    init(tool: String, command: String? = nil, paths: [String] = []) {
        self.tool = tool
        commands = [command].compactMap { $0 }.filter(Self.isNotBlank)
        self.paths = paths
        others = []
    }

    /// From a tool's own input object.
    init(tool: String, input: [String: Any]) {
        let judgedByPaths = Self.judgedByPaths.contains(tool.lowercased())
        var reading = Reading(expandsText: !judgedByPaths)
        reading.read(input)
        self.tool = tool
        // What is typed into a running shell is a command, whatever the key is called.
        commands = reading.commands + (Self.sendsInput(tool) ? reading.others : [])
        paths = reading.paths
        others = judgedByPaths ? [] : reading.others
    }

    /// From each call's input as JSON text. Empty when any of them is not an object: a path that was
    /// never read cannot be judged either.
    static func reading(_ calls: [(tool: String, json: String)]) -> [PendingToolCall] {
        let read = calls.compactMap { call in
            ((try? JSONSerialization.jsonObject(with: Data(call.json.utf8))) as? [String: Any])
                .map { PendingToolCall(tool: call.tool, input: $0) }
        }
        return read.count == calls.count ? read : []
    }

    /// Whether `commands` and `paths` say what this call does, so that nothing against them means
    /// yes. True for a command that was found, and for the tools known to only read, write or look up.
    ///
    /// A list of what may be approved, not of what may not: a tool nobody has named (grok's
    /// `use_tool`, agy's `call_mcp_tool`, any MCP server's) can do anything, and OpenCode asks for an
    /// MCP tool with no input at all. Never for text sent to a running shell, which may be half of
    /// a line whose other half was sent before.
    var isExplained: Bool {
        !Self.sendsInput(tool) && (!commands.isEmpty || Self.judgedByPaths.contains(tool.lowercased()))
    }

    private static func sendsInput(_ tool: String) -> Bool {
        let name = tool.lowercased()
        return ["input", "stdin"].contains { name.contains($0) }
    }

    /// By the names the three agents use: grok's, agy's, then OpenCode's permission names.
    private static let judgedByPaths: Set<String> = [
        "read_file", "list_dir", "grep", "glob", "write", "search_replace", "web_fetch", "web_search", "todo_write", "search_tool",
        "view_file", "find_by_name", "grep_search", "write_to_file", "replace_file_content", "multi_replace_file_content",
        "read_url_content", "search_web",
        "read", "edit", "list", "webfetch", "websearch", "codesearch", "external_directory", "skill", "todowrite", "todoread", "lsp", "task",
    ]

    fileprivate static func isNotBlank(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// One walk over an input object. Recursive because a wrapper tool carries the real call inside its
/// own: `{"tool_name":"desktop__run","tool_input":{"command":"git push --force"}}`.
private struct Reading {
    /// Whether text holding a JSON object is read as one, as an MCP wrapper's `arguments` is. Not for
    /// a file tool: a `package.json` it writes is not something it runs.
    let expandsText: Bool
    var commands: [String] = []
    var paths: [String] = []
    var others: [String] = []

    init(expandsText: Bool) { self.expandsText = expandsText }

    private static let commandKeys: Set<String> = ["command", "commands", "commandline", "cmd", "script", "shellcommand", "bashcommand"]
    private static let argumentKeys: Set<String> = ["args", "arguments", "argv"]

    mutating func read(_ value: Any) {
        switch value {
        case let object as [String: Any]:
            // Sorted, so one input always reads the same.
            let members = object.sorted { $0.key < $1.key }
            let arguments = members.first { Self.argumentKeys.contains(Self.plain($0.key)) }.flatMap { Self.words($0.value) }
            for (key, value) in members {
                if Self.commandKeys.contains(Self.plain(key)), let words = Self.words(value) {
                    // Alone, as one command split into words, and with the arguments kept beside it:
                    // `{"command":"git","args":["push","--force"]}` hides a force-push from each half.
                    let line = value is String ? words[0] : words.map(ShellQuote.quoted).joined(separator: " ")
                    commands += words
                    if words.count > 1 { commands.append(line) }
                    if let arguments { commands.append(([line] + arguments.map(ShellQuote.quoted)).joined(separator: " ")) }
                } else {
                    read(value)
                }
            }
        case let list as [Any]:
            for item in list { read(item) }
        case let text as String where PendingToolCall.isNotBlank(text):
            if let path = Self.path(text) {
                paths.append(path)
            } else if expandsText, let first = text.first(where: { !$0.isWhitespace }), first == "{" || first == "[",
                      let inner = try? JSONSerialization.jsonObject(with: Data(text.utf8)) {
                read(inner)
            } else {
                others.append(text)
            }
        default:
            break
        }
    }

    /// Text, or a list of nothing but text; nil for anything else, and for nothing at all.
    private static func words(_ value: Any) -> [String]? {
        let words = (value as? String).map { [$0] } ?? value as? [String] ?? []
        let kept = words.filter(PendingToolCall.isNotBlank)
        return kept.isEmpty ? nil : kept
    }

    /// `CommandLine`, `command_line` and `command-line` are one key.
    private static func plain(_ key: String) -> String {
        key.lowercased().filter { $0.isLetter }
    }

    /// `text` as the path it names, or nil. By the value and not the key: each agent names its path
    /// argument differently (`file_path`, `TargetFile`, `AbsolutePath`), and a name missed is a path
    /// never judged.
    private static func path(_ text: String) -> String? {
        var path = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.utf8.count <= 4096, !path.contains(where: \.isNewline) else { return nil }
        if path.lowercased().hasPrefix("file:") {
            // `file:///Users/x/%2Essh/id` is the same file as the plain path, and has to read as it.
            path = URL(string: path)?.path ?? String(path.dropFirst(5)).removingPercentEncoding ?? path
        } else if path.contains("://") {
            return nil
        }
        let spaced = path.contains(where: \.isWhitespace)
        guard ["/", "~"].contains(where: path.hasPrefix) || (!spaced && (path.contains("/") || path.hasPrefix("."))) else { return nil }
        // The policy looks for `/.ssh/`, which neither the folder itself nor a path from home has.
        if path.lowercased().hasPrefix(".ssh") { path = "/" + path }
        if path.lowercased().hasSuffix("/.ssh") { path += "/" }
        return path
    }
}
