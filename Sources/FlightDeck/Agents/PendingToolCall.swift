import Foundation

/// A tool call an agent is holding for approval, with its input whole.
///
/// `OpenPrompt.permission`'s `summary` cannot be judged: it is one row's preview, the first line
/// cut at 200 bytes, and agy's is a description the model wrote. `npm test` on the first line and
/// `rm -rf ~` on the second reads as `npm test` there.
struct PendingToolCall: Equatable, Sendable {
    let tool: String
    /// The whole command line, for a tool that runs one. Nil when the input names none.
    let command: String?
    /// Every path the input names.
    let paths: [String]

    init(tool: String, command: String? = nil, paths: [String] = []) {
        self.tool = tool
        self.command = command.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        self.paths = paths
    }

    /// From a tool's own input object.
    init(tool: String, input: [String: Any]) {
        self.init(tool: tool, command: Self.commandKeys.lazy.compactMap { input[$0] as? String }.first,
                  paths: input.values.compactMap { $0 as? String }.filter(Self.looksLikeAPath).sorted())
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

    /// Whether this tool runs a command, by its name: `Bash`, grok's `run_terminal_command`, agy's
    /// `run_command`. Broad on purpose. A tool wrongly taken for a shell is left to the person,
    /// while a shell that is missed is approved without its command having been read.
    var runsCommand: Bool {
        let name = tool.lowercased()
        return ["bash", "shell", "terminal", "command", "exec"].contains { name.contains($0) }
    }

    /// grok and OpenCode say `command`; agy says `CommandLine`.
    private static let commandKeys = ["command", "CommandLine", "cmd"]

    /// By the value and not the key, because each agent names its path argument differently
    /// (`file_path`, `TargetFile`, `AbsolutePath`), and a name missed here is a path never judged.
    private static func looksLikeAPath(_ value: String) -> Bool {
        value.utf8.count <= 4096 && !value.contains("\n") && ["/", "~", "./", "../"].contains { value.hasPrefix($0) }
    }
}
