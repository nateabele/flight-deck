import Foundation
import IntakeKit

/// The command line for a worker that is an agent's own CLI, for `--launcher cli`. Planning's profiles
/// (`HeadlessCommand.build`) only read or edit single files; building a task needs a shell too, so this takes their
/// shared parts and allows one. Nothing confines it, which is why the caller must say `--unconfined`.
enum FactoryAgent {
    static func command(for job: Mailbox.Job) throws -> (executable: String, arguments: [String], environment: [String: String]) {
        let model = job.model.flatMap { ["", "default", "auto"].contains($0) ? nil : $0 }, effort = job.knobs?["effort"]
        let command: (executable: String, arguments: [String], unsetEnvironment: [String])
        switch AgentID(rawValue: job.agent ?? "claude") {
        case .claude:
            command = ("claude", ["-p", job.prompt] + (model.map { ["--model", $0] } ?? []) + (effort.map { ["--effort", $0] } ?? [])
                       + HeadlessCommand.claudeStreaming + ["--permission-mode", "acceptEdits", "--allowedTools", "Bash Read Edit Write Glob Grep", "--strict-mcp-config"],
                       ClaudeProfile.childSessionVariables)
        case .codex:
            // Its sandbox refuses a commit in a worktree, whose repository is elsewhere: `worker` commits for it.
            command = ("codex", ["exec", "--json"] + (model.map { ["-m", $0] } ?? []) + (effort.map { ["-c", "model_reasoning_effort=\($0)"] } ?? [])
                       + HeadlessCommand.codexIsolation + ["-s", "workspace-write", "--skip-git-repo-check", job.prompt], [])
        default: throw Factory.Failure("--launcher cli knows claude and codex, not \(job.agent ?? "?")")
        }
        return (command.executable, command.arguments,
                HeadlessCommand.environment(for: command, base: ProcessInfo.processInfo.environment, home: FileManager.default.homeDirectoryForCurrentUser,
                                            account: nil, namedPaths: []))
    }

    /// What the CLI said that it used.
    static func said(_ output: Data) -> (tokens: Int?, dollars: Double?, summary: String?) {
        var tokens: Int?, dollars: Double?, summary: String?
        for line in output.split(separator: UInt8(ascii: "\n")) {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            if let n = o["tokens"] as? Int { tokens = n }
            if let usage = o["usage"] as? [String: Any], ["result", "turn.completed"].contains(o["type"] as? String) {
                // The cached part is in codex's input tokens, and beside them in claude's.
                let parts = ["input_tokens", "output_tokens"] + (o["type"] as? String == "result" ? ["cache_creation_input_tokens", "cache_read_input_tokens"] : [])
                tokens = parts.compactMap { usage[$0] as? Int }.reduce(0, +)
            }
            if let d = o["total_cost_usd"] as? Double ?? o["dollars"] as? Double { dollars = d }
            if let s = o["result"] as? String ?? o["summary"] as? String { summary = String(s.prefix(400)) }
        }
        return (tokens, dollars, summary)
    }
}
