import Foundation
import IntakeKit

/// Runs one headless agent turn (`codex exec` / `claude -p`) as built by
/// `HeadlessCommand.build`. A protocol so `IntakeService`'s tests can hand back canned harness
/// output without spawning a model.
///
/// Separate from `FlywheelProcessRunner` because a harness turn needs three things that
/// runner deliberately doesn't do: stdout as raw `Data` (codex's JSONL is parsed byte-wise),
/// stderr kept rather than discarded (a harness that dies before its first JSON line says why
/// only there), and environment variables removed (see `HeadlessCommand.build`'s claude arm).
protocol HeadlessRunner: Sendable {
    func run(
        _ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
        cwd: URL
    ) async throws -> (stdout: Data, stderr: String, exitCode: Int32)

    /// The same, with `onStdout` called with each stdout chunk as the harness writes it (see
    /// `CommandRunner`'s sink) — what triage's live `activity.json` is folded from.
    func run(
        _ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
        cwd: URL, onStdout: (@Sendable (Data) -> Void)?
    ) async throws -> (stdout: Data, stderr: String, exitCode: Int32)

    /// The same, bound to `account`'s home (nil: the built-in home) — triage bills the
    /// project's account like every round seat (unify brief R9).
    func run(
        _ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
        cwd: URL, account: AgentAccountRef?, onStdout: (@Sendable (Data) -> Void)?
    ) async throws -> (stdout: Data, stderr: String, exitCode: Int32)

    /// The same, for a planning agent (triage): run inside the agent sandbox with `confinement`
    /// (stream C), carrying the fail-closed control-socket caller thread agents carry.
    func run(
        _ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
        cwd: URL, account: AgentAccountRef?, confinement: AgentSandboxPolicy, onStdout: (@Sendable (Data) -> Void)?
    ) async throws -> (stdout: Data, stderr: String, exitCode: Int32)
}

extension HeadlessRunner {
    /// A runner that can't stream (every test fake) hands the sink the whole stdout at exit.
    func run(
        _ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
        cwd: URL, onStdout: (@Sendable (Data) -> Void)?
    ) async throws -> (stdout: Data, stderr: String, exitCode: Int32) {
        let result = try await run(command, cwd: cwd)
        if let onStdout, !result.stdout.isEmpty { onStdout(result.stdout) }
        return result
    }

    /// A runner with no environment of its own (every test fake) has no home to bind.
    func run(
        _ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
        cwd: URL, account: AgentAccountRef?, onStdout: (@Sendable (Data) -> Void)?
    ) async throws -> (stdout: Data, stderr: String, exitCode: Int32) {
        try await run(command, cwd: cwd, onStdout: onStdout)
    }

    /// A runner that spawns nothing (every test fake) has nothing to confine.
    func run(
        _ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
        cwd: URL, account: AgentAccountRef?, confinement: AgentSandboxPolicy, onStdout: (@Sendable (Data) -> Void)?
    ) async throws -> (stdout: Data, stderr: String, exitCode: Int32) {
        try await run(command, cwd: cwd, account: account, onStdout: onStdout)
    }
}

/// A thin adapter over `IntakeKit.SystemCommandRunner`, which carries the actual process
/// logic (moved there so the CLI runner process can use it too — see IntakeKit/
/// CommandRunner.swift). All this does is compute the environment `SystemHeadlessRunner`
/// always used and unwrap `CommandResult` back into the tuple shape `HeadlessRunner` promises.
struct SystemHeadlessRunner: HeadlessRunner {
    private let runner = SystemCommandRunner()
    var sandbox: AgentSandbox = .system

    /// Many tests build a service that has one of these, and it ran the user's own agents.
    private func checkMayRun() throws {
        if CodexTestGuard.isBlocking { throw AgentLaunchError.prepareFailed("a test may not start a real agent") }
    }

    func run(
        _ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
        cwd: URL
    ) async throws -> (stdout: Data, stderr: String, exitCode: Int32) {
        try await run(command, cwd: cwd, onStdout: nil)
    }

    func run(
        _ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
        cwd: URL, onStdout: (@Sendable (Data) -> Void)?
    ) async throws -> (stdout: Data, stderr: String, exitCode: Int32) {
        try await run(command, cwd: cwd, account: nil, onStdout: onStdout)
    }

    func run(
        _ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
        cwd: URL, account: AgentAccountRef?, onStdout: (@Sendable (Data) -> Void)?
    ) async throws -> (stdout: Data, stderr: String, exitCode: Int32) {
        try checkMayRun()
        // The login shell's PATH, appended: a Finder-launched app has launchd's bare PATH,
        // which contains neither `~/.local/bin` (codex, claude) nor `/opt/homebrew/bin` — see
        // `LoginShellPath`. `/usr/bin/env` alone would report "no such file" for both.
        let environment = HeadlessCommand.environment(for: command, base: LoginShellPath.repairing(ProcessInfo.processInfo.environment),
                                                     account: account)
        let result = try await runner.run(executable: command.executable, arguments: command.arguments,
                                          cwd: cwd, environment: environment, processGroup: false,
                                          onSpawn: nil, onStdout: onStdout)
        return (result.stdout, result.stderr, result.exitCode)
    }

    func run(
        _ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
        cwd: URL, account: AgentAccountRef?, confinement: AgentSandboxPolicy, onStdout: (@Sendable (Data) -> Void)?
    ) async throws -> (stdout: Data, stderr: String, exitCode: Int32) {
        try checkMayRun()
        // With no caller value the control socket reads a process as the unscoped human; a
        // triage agent gets the value it refuses as invalid, as round seats and thread agents do.
        var base = LoginShellPath.repairing(ProcessInfo.processInfo.environment)
        base[ThreadTurnExecutor.callerVariable] = ThreadTurnExecutor.agentCaller
        // What the sandbox lets the agent read is what opencode's own permission must allow too.
        let environment = HeadlessCommand.environment(for: command, base: base, account: account,
                                                     namedPaths: confinement.readable + confinement.readableFiles)
        let launch = try await sandbox.confine(command, environment: environment, cwd: cwd, policy: confinement)
        defer { launch.cleanup() }
        // Its own process group, as a round seat's: whatever the sandboxed CLI forks is reached
        // by cancellation, and the scratch is not removed under a child still writing it.
        let result = try await runner.run(executable: launch.executable, arguments: launch.arguments,
                                          cwd: cwd, environment: launch.environment, processGroup: true,
                                          onSpawn: nil, onStdout: onStdout)
        return (result.stdout, result.stderr, result.exitCode)
    }
}
