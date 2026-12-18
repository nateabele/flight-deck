import Foundation
import FleetKit
import IntakeKit

/// The tower's model through the `claude` CLI, so it bills the account the person is already
/// signed in with and needs no key of its own.
struct ClaudeTowerModel: TowerModel {
    let model: String
    let effort: String?
    let runner: HeadlessRunner
    let account: AgentAccountRef?

    init(model: String = "claude-haiku-5-5", effort: String? = nil, runner: HeadlessRunner, account: AgentAccountRef? = nil) {
        self.model = model; self.effort = effort; self.runner = runner; self.account = account
    }

    func complete(system: String, user: String, schema: String) async throws -> Data {
        // Built here, not by `HeadlessCommand`, whose every access mode turns tools on.
        let command = (executable: "claude",
                       arguments: TowerClaudeArguments.build(model: model, effort: effort, system: system, user: user, schema: schema),
                       unsetEnvironment: ClaudeProfile.childSessionVariables)
        // A neutral cwd: the turn reads no files, and a project folder would offer its CLAUDE.md.
        let out = try await runner.run(command, cwd: FileManager.default.temporaryDirectory, account: account, onStdout: nil)
        // claude reports most failures as an `is_error` result on stdout with a non-zero exit, so
        // read stdout first and fall back to stderr only when it has nothing to say.
        guard out.exitCode == 0 else {
            if let message = Self.errorText(out.stdout) { throw TowerModelError.failed(message) }
            throw TowerModelError.failed(out.stderr.isEmpty ? "claude exited \(out.exitCode)" : out.stderr)
        }
        do { return try TowerClaudeOutput.parse(out.stdout) } catch let e as TowerClaudeOutputError {
            switch e {
            case .failed(let why): throw TowerModelError.failed(why)
            case .noResult: throw TowerModelError.failed("claude gave no result")
            case .notJSON(let text): throw TowerModelError.failed("claude's answer was not JSON: \(text.prefix(120))")
            }
        }
    }

    private static func errorText(_ stdout: Data) -> String? {
        do { _ = try TowerClaudeOutput.parse(stdout); return nil } catch TowerClaudeOutputError.failed(let why) { return why } catch { return nil }
    }
}
