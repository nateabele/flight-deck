import Foundation
import IntakeKit

/// Errors `FlywheelCoordinator.boot` can throw.
enum FlywheelError: Error, LocalizedError {
    /// `am macros start-session` exited non-zero. `output` is its stderr, where `am` puts the
    /// reason, or its stdout if stderr was empty, for surfacing to the user/logs.
    case startSession(exitCode: Int32, output: String)
    /// `am macros start-session` exited zero but its stdout wasn't the JSON shape
    /// `boot` expects.
    case unparseable(String)
    /// `am guard install` (part of `FlywheelSetup.enable`) exited non-zero. `output`
    /// is its stdout, for surfacing to the user/logs.
    case guardInstall(exitCode: Int32, output: String)
    /// One of `FlywheelSetup.initialize`'s bootstrap steps (`br init`, `br agents --add`,
    /// `am projects discovery-init`) exited non-zero before `enable` ever ran. `step` names
    /// which one, so a plain-repo "Set Up Flight Control…" failure reads as specifically as an
    /// already-flywheel project's `enable` failure does.
    case initializeStep(step: String, exitCode: Int32, output: String)

    /// Read by `SessionStore.launchError(from:agent:)`'s generic `default` branch — the one path
    /// that surfaces this to the user — so a boot failure reads as one clean sentence rather
    /// than `String(describing:)`'s `startSession(exitCode: 1, output: "...")`.
    var errorDescription: String? {
        switch self {
        case .startSession(let exitCode, let output):
            "Agent Mail start-session failed (exit \(exitCode)): \(Self.firstLine(of: output))"
        case .unparseable(let output):
            "Agent Mail start-session returned something unparseable: \(Self.firstLine(of: output))"
        case .guardInstall(let exitCode, let output):
            "Agent Mail guard install failed (exit \(exitCode)): \(Self.firstLine(of: output))"
        case .initializeStep(let step, let exitCode, let output):
            "Flight Control setup step `\(step)` failed (exit \(exitCode)): \(Self.firstLine(of: output))"
        }
    }

    /// `output` is a whole process's stdout — often several lines of Agent-Mail's own
    /// logging — and the alert/log line this feeds wants one sentence, not a dump.
    private static func firstLine(of output: String) -> String {
        output.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true)
            .first.map(String.init) ?? "(no output)"
    }
}

/// Maps a Flight Deck `AgentID` to the `--program` value Agent-Mail's CLI expects.
enum FlywheelProgram {
    static func rawValue(for agent: AgentID) -> String {
        switch agent {
        case .claude: "claude-code"
        case .codex: "codex-cli"
        // Verified 2026-10-09 against am 0.3.35 (source 0.3.38) and ntm 9d5ed97: `--program` is
        // free text that `am` stores and displays but never validates, and neither the guard
        // nor reservations read it. These are the spellings ntm registers for the same CLIs
        // (`agentTypeToProgram` passes `grok`/`agy` through), and `agy` is in Agent Mail's own
        // known-program list as Antigravity. The one thing keyed on it, ATC's liveness prior,
        // files both under "unknown" (300s silence), exactly as it does ntm's agents; using
        // `gemini-cli` (120s) would claim the retired Gemini CLI and split us from ntm.
        case .grok: "grok"
        case .gemini: "agy"
        case .opencode: "opencode"
        }
    }
}

/// Boots of Agent-Mail identities, one at a time, across every project in this process.
///
/// `am` holds an exclusive lock on its whole storage root for each write (about 2.5s for a
/// `start-session`) and a second writer fails instead of waiting. The swarm starts its launches
/// together, so without this all but one of them failed.
///
/// Callers take a turn OUTSIDE any timeout on the boot itself: time spent queueing says nothing
/// about whether `am` is healthy, and a long queue must not read as a hung one. Turns are first
/// come, first served. A cancelled waiter keeps its place and gives it up at once on arrival.
actor AgentMailBootQueue {
    static let shared = AgentMailBootQueue()

    private var isHeld = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func inTurn<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
        await acquire()
        defer { release() }
        try Task.checkCancellation()
        return try await work()
    }

    private func acquire() async {
        guard isHeld else { isHeld = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// Hands the turn straight to the next waiter, so `isHeld` stays true and nothing can slip in.
    private func release() {
        if waiters.isEmpty { isHeld = false } else { waiters.removeFirst().resume() }
    }
}

/// Boots an Agent-Mail identity for a spawned agent by shelling out to
/// `am macros start-session`, and hands back the `FlywheelIdentity` later tasks use
/// to build that agent's environment.
struct FlywheelCoordinator {
    let runner: FlywheelProcessRunner
    let amPath: String
    /// The waits between tries when `am` reports its lock busy. `AgentMailBootQueue` keeps Flight
    /// Deck's own boots apart; these are for writers it cannot see, such as another agent's `am`.
    /// A busy `am` takes about 3s to say so, so these four tries fit inside
    /// `SessionStore.flywheelBootTimeout` and the failure that ends them still names the lock.
    let busyRetryDelays: [Duration]

    init(
        runner: FlywheelProcessRunner = SystemFlywheelProcessRunner(), amPath: String = "am",
        busyRetryDelays: [Duration] = [.milliseconds(500), .seconds(1), .seconds(2)]
    ) {
        self.runner = runner
        self.amPath = amPath
        self.busyRetryDelays = busyRetryDelays
    }

    /// Minimal decode target for `am macros start-session --json`'s stdout — only the
    /// field this coordinator needs, not a full mirror of Agent-Mail's response shape.
    private struct StartSessionResponse: Decodable {
        struct Agent: Decodable {
            let name: String
        }
        let agent: Agent
    }

    func boot(project: String, program: String, model: String, name: String?) async throws -> FlywheelIdentity {
        let argv = ["macros", "start-session", "--project", project, "--program", program, "--model", model]
            + (name.map { ["-n", $0] } ?? [])
            + ["--json"]

        let (stdout, stderr, exitCode) = try await startSession(argv, cwd: project)
        guard exitCode == 0 else {
            let reason = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw FlywheelError.startSession(exitCode: exitCode, output: reason.isEmpty ? stdout : stderr)
        }

        guard let data = stdout.data(using: .utf8),
              let response = try? JSONDecoder().decode(StartSessionResponse.self, from: data)
        else {
            throw FlywheelError.unparseable(stdout)
        }

        return FlywheelIdentity(agentName: response.agent.name, project: project)
    }

    /// One `start-session`, tried again while another writer has `am`'s lock. A busy `am` has
    /// changed nothing, so trying again cannot register anything twice.
    private func startSession(
        _ argv: [String], cwd: String
    ) async throws -> (stdout: String, stderr: String, exitCode: Int32) {
        var delays = busyRetryDelays[...]
        while true {
            let result = try await runner.runCapturingStderr(amPath, argv, cwd: cwd)
            guard result.exitCode != 0, Self.isMailboxBusy(result.stderr),
                  let delay = delays.popFirst() else { return result }
            try await Task.sleep(for: delay)
        }
    }

    /// `am` words one condition two ways, depending on which of its checks loses the race. The
    /// second opens by blaming a daemon, which need not exist: with none listening, a loser
    /// reports a refused connection before it gets to the real reason.
    private static func isMailboxBusy(_ stderr: String) -> Bool {
        stderr.contains("mailbox activity lock is busy")
            || stderr.contains("another Agent Mail process already owns the mailbox")
    }
}
