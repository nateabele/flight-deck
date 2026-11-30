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

    /// Probes are model-written POSIX shell. The user's login shell may be fish, which rejects
    /// `if [ ]; then; fi`, `[[ ]]` and `for/do/done`, so `$SHELL` is never used.
    static let shell = "/bin/zsh"

    /// `environment` is the account's shell-pane overlay (`PreferencesStore.sessionEnvironment`).
    /// It is laid over this process's environment, then the account's agent kind adds its own
    /// (`AgentProfile.environment(base:account:)`), as a swarm agent's environment is built: for
    /// claude that is the account's `settings.json` `env`; for codex, `CODEX_HOME`.
    init(runner: any CommandRunner, environment: @escaping (AgentAccount) -> [String: String],
         now: @escaping () -> Date) {
        self.runner = runner; self.environment = environment; self.now = now
    }

    /// Nil when the need has no probe to run (`Need.probesToRun`). `any_of` passes when some alternative passes on
    /// every account; otherwise the outcome shows the alternative that came closest.
    func run(_ need: Need, accounts: [AgentAccount], cwd: URL) async -> ProbeOutcome? {
        let probes = need.probesToRun
        guard !probes.isEmpty else { return nil }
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
        let base = ProcessInfo.processInfo.environment.merging(environment(account)) { _, overlay in overlay }
        let env = AgentProfiles.profile(for: account.agent)
            .environment(base: base, account: AgentAccountRef(id: account.id.uuidString, home: account.home))
        let (passed, output) = await execute(shell: Self.shell, script: script, timeout: timeout, cwd: cwd, environment: env,
                                             failure: probe.isEnv ? "not set or empty" : nil)
        return ProbeAccountResult(account: account.displayName, passed: passed, output: Self.capped(SecretRedaction.redact(output)))
    }

    /// The script is one argv element of `zsh -lc`, never spliced into another string. A
    /// timeout cancels the run; the runner's own guarded SIGTERM-then-SIGKILL ladder reaches the
    /// process group, so this class never signals a pid itself.
    private func execute(shell: String, script: String, timeout: Int, cwd: URL, environment: [String: String],
                         failure: String?) async -> (Bool, String) {
        let timedOut = TimeoutFlag()
        let runner = runner
        let work = Task {
            try await runner.run(executable: shell, arguments: ["-lc", script], cwd: cwd, environment: environment,
                                 processGroup: true, onSpawn: nil)
        }
        let watchdog = Task {
            try await Task.sleep(nanoseconds: UInt64(timeout) * 1_000_000_000)
            timedOut.set()
            work.cancel()
        }
        let outcome = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
        watchdog.cancel()
        if timedOut.isSet { return (false, "timed out after \(timeout)s") }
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

/// Whether the watchdog fired, shared between the run and its watchdog.
private final class TimeoutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    var isSet: Bool { lock.withLock { fired } }
    func set() { lock.withLock { fired = true } }
}
