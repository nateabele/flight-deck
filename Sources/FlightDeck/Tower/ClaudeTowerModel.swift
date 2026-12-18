import Foundation
import FleetKit
import IntakeKit

/// The tower's model through the `claude` CLI, so it bills the account the person is already
/// signed in with and needs no key of its own.
///
/// Every `TowerModelError.failed` here is a short reason with no model text and no stderr: both
/// can quote the person's request, and errors get logged.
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
        guard out.exitCode == 0 else { throw TowerModelError.failed("claude exited \(out.exitCode)") }
        do { return try TowerClaudeOutput.parse(out.stdout) } catch let e as TowerClaudeOutputError {
            switch e {
            case .reportedError: throw TowerModelError.failed("claude reported an error")
            case .noResult: throw TowerModelError.failed("claude gave no result")
            case .notJSON: throw TowerModelError.failed("claude's answer was bad JSON")
            }
        }
    }
}
