import Foundation
import HostKit
import IntakeKit

/// A tool call an agent is holding for approval, with its input whole.
///
/// `OpenPrompt.permission`'s `summary` cannot be judged: it is one row's preview, the first line
/// cut at 200 bytes, and agy's is a description the model wrote. `npm test` on the first line and
/// `rm -rf ~` on the second reads as `npm test` there.
struct PendingToolCall: Equatable, Sendable {
    let tool: String
    /// The command lines in the input: all of them for a known tool, whatever was found for another.
    let commands: [String]
    /// The paths, likewise.
    let paths: [String]
    /// The patterns for paths in a known tool's input.
    let patterns: [String]
    /// Where the call starts, when that is not where the tab does.
    let directory: String?
    /// What this does, when it is exactly a call of one of the agent's own tools (`KnownTool`). Then the
    /// fields above are all there is to judge; when nil they can only count against the call.
    let use: KnownTool.Use?

    var isKnown: Bool { use != nil }

    /// `isBuiltIn` is false when the agent's own record says the tool is somebody else's, whatever
    /// its name. `directory` and `onlyReads` are what the record says beside the input.
    init(agent: AgentID, tool: String, input: [String: Any], isBuiltIn: Bool = true, directory: String? = nil, onlyReads: Bool = false) {
        self.tool = tool
        let shapes = isBuiltIn ? KnownTool.shapes(of: tool, in: agent) : []
        if let (shape, judged) = shapes.lazy.compactMap({ shape in shape.judged(input).map { (shape, $0) } }).first {
            commands = judged.commands
            paths = judged.paths.map(InputSearch.readable)
            patterns = judged.patterns
            self.directory = judged.directory ?? directory
            use = onlyReads && shape.use == .write ? .read : shape.use
        } else {
            var search = InputSearch()
            search.read(input)
            commands = search.commands
            paths = search.paths
            patterns = []
            self.directory = directory
            use = nil
        }
    }
}

/// What can be found in an input of unknown shape. It only ever counts against a call, so it looks
/// everywhere and may miss: what it misses is still not approved.
private struct InputSearch {
    private(set) var commands: [String] = []
    private(set) var paths: [String] = []

    /// `input` and `chars` are what the tools that type into a running shell call it.
    private static let commandKeys: Set<String> = ["command", "commands", "commandline", "cmd", "script", "input", "chars"]
    private static let argumentKeys: Set<String> = ["args", "arguments", "argv", "options", "flags"]

    /// Into objects, lists and JSON held in text, because a wrapper tool carries the real call inside
    /// its own: `{"tool_name":"desktop__run","tool_input":{"command":"git push --force"}}`.
    mutating func read(_ value: Any) {
        switch value {
        case let object as [String: Any]:
            // Sorted, so one input always reads the same.
            let members = object.sorted { $0.key < $1.key }
            // `{"command":"git","args":"push --force"}` hides a force-push from each half.
            let arguments = members.filter { Self.argumentKeys.contains(Self.plain($0.key)) }.compactMap { Self.line($0.value) }
            for (key, value) in members {
                // `{"files":{"/Users/x/.ssh/config":"…"}}`
                find(key)
                if Self.commandKeys.contains(Self.plain(key)), let line = Self.line(value) {
                    commands.append(line)
                    commands += value as? [String] ?? []
                    commands += arguments.map { "\(line) \($0)" }
                }
                read(value)
            }
        case let list as [Any]:
            for item in list { read(item) }
        case let text as String:
            find(text)
            if let first = text.first(where: { !$0.isWhitespace }), first == "{" || first == "[",
               let inner = try? JSONSerialization.jsonObject(with: Data(text.utf8)) { read(inner) }
        default:
            break
        }
    }

    private mutating func find(_ text: String) {
        guard text.utf8.count <= 4096, !text.contains(where: \.isNewline) else { return }
        let path = Self.readable(text)
        if ["/", "~"].contains(where: path.hasPrefix) || path.lowercased().contains("/.ssh") { paths.append(path) }
    }

    /// Text as it stands, or a list of words quoted into one line.
    private static func line(_ value: Any) -> String? {
        value as? String ?? (value as? [String]).map { $0.map(ShellQuote.quoted).joined(separator: " ") }
    }

    /// `CommandLine`, `command_line` and `command-line` are one key.
    private static func plain(_ key: String) -> String { key.lowercased().filter(\.isLetter) }

    /// `text` as the policy reads a path. It looks for `/.ssh/`, which a `file:` URL can spell
    /// `/%2Essh/`, and which neither the folder itself nor a path from home has.
    static func readable(_ text: String) -> String {
        var path = text.trimmingCharacters(in: .whitespaces)
        if path.lowercased().hasPrefix("file:") {
            path = URL(string: path)?.path ?? String(path.dropFirst(5)).removingPercentEncoding ?? path
        }
        if path.lowercased().hasPrefix(".ssh") { path = "/" + path }
        if path.lowercased().hasSuffix("/.ssh") { path += "/" }
        return path
    }
}
