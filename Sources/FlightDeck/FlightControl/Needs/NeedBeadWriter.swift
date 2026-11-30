import Foundation
import IntakeKit

struct NeedWriteError: Error, Equatable {
    let message: String
}

/// The `br` writes a released need's actions make. Each throws on the first command that fails,
/// with the reason `br` gave, so a caller never reports a close that did not happen.
@MainActor
final class NeedBeadWriter {
    private let runner: FlywheelProcessRunner
    private let project: String
    private let brPath: String
    private let actor: String

    init(runner: FlywheelProcessRunner, project: String, brPath: String = "br", actor: String = "flightdeck-needs") {
        self.runner = runner; self.project = project; self.brPath = brPath; self.actor = actor
    }

    func close(_ id: String, reason: String) async throws {
        try await run(["close", id, "--reason", reason, "--actor", actor])
    }

    func comment(_ id: String, _ text: String) async throws {
        try await run(["comments", "add", id, text, "--actor", actor])
    }

    /// Hands each dependent from `from` to `to`, then closes `from`. The new edge goes in before the
    /// old one comes out, so a failure part-way never leaves a dependent unblocked.
    func moveEdges(from: String, to: String, dependents: [String]) async throws {
        for dependent in dependents {
            try await run(["dep", "add", dependent, to, "--type", EdgeKind.blocks.rawValue, "--actor", actor])
            try await run(["dep", "remove", dependent, from, "--actor", actor])
        }
        try await close(from, reason: "merged into \(to)")
    }

    private func run(_ args: [String]) async throws {
        let result: (stdout: String, stderr: String, exitCode: Int32)
        do { result = try await runner.runCapturingStderr(brPath, args, cwd: project) }
        catch { throw NeedWriteError(message: "br could not be started: \(error.localizedDescription)") }
        guard result.exitCode == 0 else {
            let said = [result.stderr, result.stdout].lazy
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
            throw NeedWriteError(message: "br \(args[0]) exited \(result.exitCode)" + (said.map { ": \($0)" } ?? ""))
        }
    }
}
