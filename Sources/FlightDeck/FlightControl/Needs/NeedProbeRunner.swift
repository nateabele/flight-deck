import Foundation
import IntakeKit

struct ProbeAccountResult: Equatable {
    let account: String
    let passed: Bool
    /// Redacted and capped at `NeedProbeRunner.outputCap` bytes.
    let output: String
}

struct ProbeOutcome: Equatable {
    let passed: Bool
    let results: [ProbeAccountResult]
    let at: Date

    var failingAccounts: [String] { results.filter { !$0.passed }.map(\.account) }
}

/// Runs a need's probe under each account's session environment. It runs only when called:
/// the maintainer's click, never a timer.
@MainActor
final class NeedProbeRunner {
    static let outputCap = 4096
    private static let variableName = try! NSRegularExpression(pattern: "^[A-Za-z_][A-Za-z0-9_]*$")

    private let runner: any CommandRunner
    private let environment: (AgentAccount) -> [String: String]
    private let now: () -> Date
    private let killGrace: TimeInterval

    /// `environment` is the account's shell-pane overlay (`PreferencesStore.sessionEnvironment`);
    /// it is laid over this process's environment to make the child's complete one.
    init(runner: any CommandRunner, environment: @escaping (AgentAccount) -> [String: String],
         now: @escaping () -> Date, killGrace: TimeInterval = 2) {
        self.runner = runner; self.environment = environment; self.now = now; self.killGrace = killGrace
    }

    /// Nil when the need has no probe to run. `any_of` passes when some alternative passes on
    /// every account; otherwise the outcome shows the alternative that came closest.
    func run(_ need: Need, accounts: [AgentAccount], cwd: URL) async -> ProbeOutcome? {
        let probes: [NeedProbe]
        if let alternatives = need.anyOf?.compactMap(\.probe), !alternatives.isEmpty {
            probes = alternatives
        } else if let probe = need.probe {
            probes = [probe]
        } else {
            return nil
        }
        guard !accounts.isEmpty else {
            return ProbeOutcome(passed: false,
                                results: [ProbeAccountResult(account: "no account", passed: false, output: "no account can run these tasks")],
                                at: now())
        }
        var best: [ProbeAccountResult] = []
        for probe in probes {
            var results: [ProbeAccountResult] = []
            for account in accounts { results.append(await run(probe, as: account, cwd: cwd)) }
            if results.allSatisfy(\.passed) { return ProbeOutcome(passed: true, results: results, at: now()) }
            if best.isEmpty || results.filter({ !$0.passed }).count < best.filter({ !$0.passed }).count { best = results }
        }
        return ProbeOutcome(passed: false, results: best, at: now())
    }

    private func run(_ probe: NeedProbe, as account: AgentAccount, cwd: URL) async -> ProbeAccountResult {
        let script: String
        let timeout: Int
        switch probe {
        case .env(let name):
            let range = NSRange(name.startIndex..., in: name)
            guard Self.variableName.firstMatch(in: name, range: range) != nil else {
                return ProbeAccountResult(account: account.displayName, passed: false, output: "invalid variable name")
            }
            // Only the exit status crosses back: the value is never read, returned or logged.
            script = "test -n \"$\(name)\""
            timeout = NeedProbe.defaultTimeoutSeconds
        case .command(let command, let seconds):
            script = command
            timeout = seconds
        }
        let env = ProcessInfo.processInfo.environment.merging(environment(account)) { _, overlay in overlay }
        let shell = ShellResolver.resolve(environment: env)
        let (passed, output) = await execute(shell: shell, script: script, timeout: timeout, cwd: cwd, environment: env,
                                             failure: probe.isEnv ? "not set or empty" : nil)
        return ProbeAccountResult(account: account.displayName, passed: passed, output: Self.capped(SecretRedaction.redact(output)))
    }

    /// The script is one argv element of `<shell> -lc`, never spliced into another string. A
    /// timeout sends SIGTERM to the process group, SIGKILL after `killGrace`, then cancels.
    private func execute(shell: String, script: String, timeout: Int, cwd: URL, environment: [String: String],
                         failure: String?) async -> (Bool, String) {
        let child = ProbeChild()
        let runner = runner
        let work = Task {
            try await runner.run(executable: shell, arguments: ["-lc", script], cwd: cwd, environment: environment,
                                 processGroup: true, onSpawn: { child.pid = $0 })
        }
        let grace = killGrace
        let watchdog = Task {
            try await Task.sleep(nanoseconds: UInt64(timeout) * 1_000_000_000)
            child.timedOut = true
            child.signal(SIGTERM)
            try await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000))
            child.signal(SIGKILL)
            work.cancel()
        }
        let outcome = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
        watchdog.cancel()
        if child.timedOut { return (false, "timed out after \(timeout)s") }
        switch outcome {
        case .failure(let error):
            return (false, "could not run: \(error.localizedDescription)")
        case .success(let result) where result.exitCode == 0:
            return (true, failure == nil ? Self.text(of: result) : "")
        case .success(let result):
            let text = Self.text(of: result)
            return (false, text.isEmpty ? (failure ?? "exit \(result.exitCode)") : text)
        }
    }

    private static func text(of result: CommandResult) -> String {
        [String(decoding: result.stdout, as: UTF8.self), result.stderr]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    private static func capped(_ text: String) -> String {
        guard text.utf8.count > outputCap else { return text }
        var end = text.utf8.index(text.utf8.startIndex, offsetBy: outputCap)
        while end > text.utf8.startIndex, end.samePosition(in: text) == nil { end = text.utf8.index(before: end) }
        return String(text[..<end])
    }
}

private extension NeedProbe {
    var isEnv: Bool { if case .env = self { true } else { false } }
}

/// The child's pid and whether the watchdog fired, shared between the run and its watchdog.
private final class ProbeChild: @unchecked Sendable {
    private let lock = NSLock()
    private var _pid: Int32?
    private var _timedOut = false

    var pid: Int32? {
        get { lock.withLock { _pid } }
        set { lock.withLock { _pid = newValue } }
    }
    var timedOut: Bool {
        get { lock.withLock { _timedOut } }
        set { lock.withLock { _timedOut = newValue } }
    }

    /// `pid` leads its own group (`processGroup: true`); 0 and 1 would be a broadcast.
    func signal(_ signal: Int32) {
        if let pid, pid > 1 { killpg(pid, signal) }
    }
}
