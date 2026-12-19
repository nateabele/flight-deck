import Foundation

/// The `claude -p` argument list for one tower turn. Pure so the "loads nothing" promise is a
/// unit test, and so the live check runs exactly the arguments the app does.
///
/// `HeadlessCommand` is not used because every one of its access modes turns tools on; the tower
/// only reads a prompt and writes JSON, and a tool-capable turn is slower and could act.
public enum TowerClaudeArguments {
    public static func build(model: String, effort: String?, system: String, user: String, schema: String) -> [String] {
        var args = ["-p", user, "--model", model]
        if let effort, !effort.isEmpty { args += ["--effort", effort] }
        args += [
            "--output-format", "json",
            "--json-schema", schema,
            "--system-prompt", system,
            // Empty values, not omitted flags: omitted means "the defaults", which is every tool,
            // the user's settings and hooks, and every configured MCP server, all startup time.
            "--tools", "",
            "--setting-sources", "",
            "--strict-mcp-config",
            // A turn per spoken request would otherwise litter the user's session history.
            "--no-session-persistence",
        ]
        return args
    }
}

public enum TowerClaudeOutputError: Error, Equatable {
    // No payloads: the text is the model's, which can echo the person's request, and errors get
    // logged. Conversation text must never travel in one.
    case reportedError, noResult, notJSON
}

/// Reads claude's `--output-format json` result object (or, tolerated, a stream-json log whose
/// last `result` event is the same object) down to the model's JSON bytes.
public enum TowerClaudeOutput {
    public static func parse(_ stdout: Data) throws -> Data {
        var result = (try? JSONSerialization.jsonObject(with: stdout)) as? [String: Any]
        if result == nil {
            for line in stdout.split(separator: UInt8(ascii: "\n")) {
                if let obj = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                   obj["type"] as? String == "result" { result = obj }
            }
        }
        guard let result else { throw TowerClaudeOutputError.noResult }
        if result["is_error"] as? Bool == true {
            throw TowerClaudeOutputError.reportedError
        }
        if let structured = result["structured_output"], !(structured is NSNull) {
            return try JSONSerialization.data(withJSONObject: structured)
        }
        guard let text = result["result"] as? String else { throw TowerClaudeOutputError.noResult }
        let data = Data(text.utf8)
        guard (try? JSONSerialization.jsonObject(with: data)) != nil else { throw TowerClaudeOutputError.notJSON }
        return data
    }
}
