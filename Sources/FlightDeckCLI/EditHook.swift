import Foundation

/// The hook each agent runs before it edits a file (`flightdeck lock edit-hook`): which files a
/// payload is about to change, and how to tell that agent no. Pure; `LockHookEntry` asks the app.
///
/// What each agent sends and accepts was probed: docs/superpowers/notes/2026-12-07-lock-hook-probes.md.
public enum EditHook {
    /// `gemini` is agy.
    public enum Agent: String, Sendable { case claude, codex, grok, gemini }

    /// `paths` are absolute. `threadID` is codex's, which is how its tab is found.
    public struct Plan: Equatable {
        public var paths: [String]
        public var threadID: String?

        public init(paths: [String], threadID: String?) {
            self.paths = paths
            self.threadID = threadID
        }
    }

    /// What the hook prints, each part less its last line break, and exits with. An allowed edit has
    /// no `Output`: nothing is printed and the exit is 0. (agy reads `{}` as a denial.)
    public struct Output: Equatable {
        public var stdout: String
        public var stderr: String
        public var exitCode: Int32

        public init(stdout: String, stderr: String, exitCode: Int32) {
            self.stdout = stdout
            self.stderr = stderr
            self.exitCode = exitCode
        }
    }

    private static let claudeTools: Set<String> = ["Edit", "Write", "MultiEdit", "NotebookEdit"]
    private static let grokTools: Set<String> = ["search_replace"]
    private static let agyTools: Set<String> = ["write_file", "edit_file", "write_to_file", "replace_file_content", "multi_replace_file_content"]
    private static let patchHeaders = ["*** Add File: ", "*** Update File: ", "*** Delete File: ", "*** Move to: "]
    private static let longestPath = 4096

    /// Nil for a tool that edits no file and for anything that cannot be read: the edit is allowed.
    public static func plan(agent: Agent, stdin: Data) -> Plan? {
        guard let payload = (try? JSONSerialization.jsonObject(with: stdin)) as? [String: Any] else { return nil }
        let named: [String]
        var thread: String?
        switch agent {
        case .claude:
            guard let input = input(of: payload, name: "tool_name", in: claudeTools, input: "tool_input") else { return nil }
            named = first(["file_path", "notebook_path"], in: input)
        case .codex:
            // `command` is also where codex puts a shell command, so the tool's name decides.
            guard let input = input(of: payload, name: "tool_name", in: ["apply_patch"], input: "tool_input") else { return nil }
            named = (input["command"] as? String).map(files(inPatch:)) ?? []
            thread = payload["session_id"] as? String
        case .grok:
            guard let input = input(of: payload, name: "toolName", in: grokTools, input: "toolInput") else { return nil }
            named = first(["file_path"], in: input)
        case .gemini:
            guard let call = payload["toolCall"] as? [String: Any],
                  let input = input(of: call, name: "name", in: agyTools, input: "args") else { return nil }
            named = first(["Path", "TargetFile"], in: input)
        }
        var paths: [String] = []
        for path in named.compactMap({ absolute($0, cwd: payload["cwd"] as? String) }) where !paths.contains(path) { paths.append(path) }
        return paths.isEmpty ? nil : Plan(paths: paths, threadID: thread)
    }

    public static func deny(agent: Agent, reason: String) -> Output {
        // Never empty: codex reads exit 2 with nothing on stderr as a hook that failed.
        let reason = reason.allSatisfy(\.isWhitespace) ? "Another agent is editing this file." : reason
        switch agent {
        case .claude:
            return Output(stdout: #"{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":\#(json(reason))}}"#,
                          stderr: "", exitCode: 0)
        case .grok, .gemini:
            return Output(stdout: #"{"decision":"deny","reason":\#(json(reason))}"#, stderr: "", exitCode: 0)
        case .codex:
            return Output(stdout: "", stderr: reason, exitCode: 2)
        }
    }

    // MARK: Reading

    private static func input(of call: [String: Any], name: String, in tools: Set<String>, input: String) -> [String: Any]? {
        guard let tool = call[name] as? String, tools.contains(tool) else { return nil }
        return call[input] as? [String: Any]
    }

    private static func first(_ keys: [String], in input: [String: Any]) -> [String] {
        keys.lazy.compactMap { input[$0] as? String }.first.map { [$0] } ?? []
    }

    /// The files a patch's headers name. A line of the files' own text always starts with a space, `+`
    /// or `-`, so it is never taken for a header. Split by byte: Swift reads `\r\n` as one character.
    private static func files(inPatch patch: String) -> [String] {
        patch.utf8.split(separator: 10).compactMap { bytes in
            let line = String(Substring(bytes))
            guard let header = patchHeaders.first(where: line.hasPrefix) else { return nil }
            return line.dropFirst(header.count).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func absolute(_ path: String, cwd: String?) -> String? {
        guard !path.isEmpty else { return nil }
        let full = path.hasPrefix("/") ? path : (cwd ?? "") + "/" + path
        guard path.hasPrefix("/") || cwd?.hasPrefix("/") == true,
              full.utf8.count <= longestPath, !full.utf8.contains(0) else { return nil }
        return full
    }

    private static func json(_ text: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return (try? encoder.encode(text)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
    }
}
