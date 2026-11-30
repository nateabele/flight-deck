import XCTest
import IntakeKit
@testable import FlightDeck

@MainActor
final class NeedProbeRunnerTests: XCTestCase {
    /// Answers each call from `respond`, keyed by the account home the runner passed in the environment.
    private final class FakeRunner: CommandRunner, @unchecked Sendable {
        struct Call { let executable: String; let arguments: [String]; let home: String? }
        private let lock = NSLock()
        private var recorded: [Call] = []
        let respond: @Sendable (Call) async throws -> CommandResult
        init(respond: @escaping @Sendable (Call) async throws -> CommandResult) { self.respond = respond }
        var calls: [Call] { lock.withLock { recorded } }

        func run(executable: String, arguments: [String], cwd: URL, environment: [String: String],
                 processGroup: Bool, onSpawn: (@Sendable (Int32) -> Void)?) async throws -> CommandResult {
            let call = Call(executable: executable, arguments: arguments, home: environment["FAKE_HOME"])
            lock.withLock { recorded.append(call) }
            return try await respond(call)
        }
    }

    private let work = AgentAccount(agent: .claude, displayName: "Work", home: URL(fileURLWithPath: "/tmp/work"))
    private let team = AgentAccount(agent: .claude, displayName: "Field Team", home: URL(fileURLWithPath: "/tmp/team"))
    private let cwd = URL(fileURLWithPath: "/tmp")

    private func result(_ code: Int32, out: String = "", err: String = "") -> CommandResult {
        CommandResult(stdout: Data(out.utf8), stderr: err, exitCode: code)
    }

    private func makeRunner(_ fake: FakeRunner) -> NeedProbeRunner {
        NeedProbeRunner(runner: fake, environment: { ["FAKE_HOME": $0.home.path, "SHELL": "/bin/fakesh"] },
                        now: { Date(timeIntervalSince1970: 100) })
    }

    func testEnvProbeNamesMissingAccount() async throws {
        let fake = FakeRunner { call in
            call.home == "/tmp/team" ? CommandResult(stdout: Data(), stderr: "", exitCode: 1) : CommandResult(stdout: Data(), stderr: "", exitCode: 0)
        }
        let outcome = try unwrap(await makeRunner(fake).run(
            Need(kind: .credential, source: .declared, probe: .env("API_KEY")), accounts: [work, team], cwd: cwd))
        XCTAssertFalse(outcome.passed)
        XCTAssertEqual(outcome.failingAccounts, ["Field Team"])
        XCTAssertEqual(fake.calls.first?.executable, "/bin/zsh", "never $SHELL: fish rejects POSIX probes")
        XCTAssertEqual(fake.calls.first?.arguments, ["-lc", "test -n \"$API_KEY\""])
        XCTAssertEqual(outcome.at, Date(timeIntervalSince1970: 100))
    }

    func testEnvProbeRejectsInvalidName() async throws {
        let fake = FakeRunner { _ in CommandResult(stdout: Data(), stderr: "", exitCode: 0) }
        let outcome = try unwrap(await makeRunner(fake).run(
            Need(kind: .credential, source: .declared, probe: .env("A\";rm -rf ~;\"")), accounts: [work], cwd: cwd))
        XCTAssertFalse(outcome.passed)
        XCTAssertEqual(outcome.results.first?.output, "invalid variable name")
        XCTAssertTrue(fake.calls.isEmpty)
    }

    func testCommandIsOneArgvElement() async throws {
        let fake = FakeRunner { _ in CommandResult(stdout: Data(), stderr: "", exitCode: 0) }
        let command = "gh auth status; echo 'x' && true"
        let outcome = try unwrap(await makeRunner(fake).run(
            Need(kind: .access, source: .declared, probe: .command(command, timeoutSeconds: 5)), accounts: [work], cwd: cwd))
        XCTAssertTrue(outcome.passed)
        XCTAssertEqual(fake.calls.first?.arguments, ["-lc", command])
    }

    /// Spies the process-group leader's pid, then delegates to the real runner.
    private final class SpawnSpy: CommandRunner, @unchecked Sendable {
        private let lock = NSLock()
        private var _pid: Int32?
        var pid: Int32? { lock.withLock { _pid } }

        func run(executable: String, arguments: [String], cwd: URL, environment: [String: String],
                 processGroup: Bool, onSpawn: (@Sendable (Int32) -> Void)?) async throws -> CommandResult {
            try await SystemCommandRunner().run(executable: executable, arguments: arguments, cwd: cwd, environment: environment,
                                                processGroup: processGroup, onSpawn: { [self] pid in
                lock.withLock { _pid = pid }
                onSpawn?(pid)
            })
        }
    }

    func testTimeoutKillsTheWholeProcessGroup() async throws {
        let spy = SpawnSpy()
        let runner = NeedProbeRunner(runner: spy, environment: { _ in ["SHELL": "/bin/sh"] }, now: Date.init)
        let started = Date()
        let outcome = try unwrap(await runner.run(
            Need(kind: .infra, source: .declared, probe: .command("sleep 60 & sleep 60; wait", timeoutSeconds: 1)),
            accounts: [work], cwd: cwd))
        XCTAssertFalse(outcome.passed)
        XCTAssertEqual(outcome.results.first?.output, "timed out after 1s")
        // Generous: a loaded machine can take seconds to spawn and reap; the bound only proves the
        // run did not wait out the 60 s sleep.
        XCTAssertLessThan(Date().timeIntervalSince(started), 30)
        let pgid = try unwrap(spy.pid)
        XCTAssertEqual(killpg(pgid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    func testCommandTimesOut() async throws {
        let fake = FakeRunner { _ in
            try await Task.sleep(nanoseconds: 60_000_000_000)
            return CommandResult(stdout: Data(), stderr: "", exitCode: 0)
        }
        let started = Date()
        let outcome = try unwrap(await makeRunner(fake).run(
            Need(kind: .infra, source: .declared, probe: .command("sleep 60", timeoutSeconds: 1)), accounts: [work], cwd: cwd))
        XCTAssertFalse(outcome.passed)
        XCTAssertEqual(outcome.results.first?.output, "timed out after 1s")
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    func testOutputRedactedAndCapped() async throws {
        let secrets = "sk-ant-api03-\(String(repeating: "a", count: 30)) and sk-proj-\(String(repeating: "B", count: 30))"
        let fake = FakeRunner { _ in CommandResult(stdout: Data(secrets.utf8), stderr: String(repeating: "x", count: 10_000), exitCode: 1) }
        let outcome = try unwrap(await makeRunner(fake).run(
            Need(kind: .infra, source: .declared, probe: .command("check", timeoutSeconds: 5)), accounts: [work], cwd: cwd))
        let output = try XCTUnwrap(outcome.results.first?.output)
        XCTAssertTrue(output.hasPrefix("[redacted] and [redacted]"))
        XCTAssertFalse(output.contains("sk-"))
        XCTAssertLessThanOrEqual(output.utf8.count, 4096)
        XCTAssertGreaterThan(output.utf8.count, 4000)
    }

    func testAnyOfPassesOnOneAlternative() async throws {
        let fake = FakeRunner { call in
            call.arguments.last == "test -n \"$B\"" ? CommandResult(stdout: Data(), stderr: "", exitCode: 0) : CommandResult(stdout: Data(), stderr: "", exitCode: 1)
        }
        let need = Need(kind: .credential, source: .declared,
                        anyOf: [NeedAlternative(label: "A", probe: .env("A")), NeedAlternative(label: "B", probe: .env("B"))])
        let outcome = try unwrap(await makeRunner(fake).run(need, accounts: [work, team], cwd: cwd))
        XCTAssertTrue(outcome.passed)
        XCTAssertEqual(outcome.failingAccounts, [])
    }

    func testAnyOfFailsWhenNoAlternativePassesEverywhere() async throws {
        let fake = FakeRunner { call in
            // A passes only on work, B only on team: neither covers every account.
            let ok = (call.arguments.last == "test -n \"$A\"") == (call.home == "/tmp/work")
            return CommandResult(stdout: Data(), stderr: "", exitCode: ok ? 0 : 1)
        }
        let need = Need(kind: .credential, source: .declared,
                        anyOf: [NeedAlternative(label: "A", probe: .env("A")), NeedAlternative(label: "B", probe: .env("B"))])
        let outcome = try unwrap(await makeRunner(fake).run(need, accounts: [work, team], cwd: cwd))
        XCTAssertFalse(outcome.passed)
    }

    /// Final review M13: an `any_of` alternative with no probe is met by the person's word, so
    /// the whole need is settled by a click and nothing runs.
    func testAnyOfWithAProbelessAlternativeRunsNothing() async {
        let fake = FakeRunner { _ in CommandResult(stdout: Data(), stderr: "", exitCode: 1) }
        let need = Need(kind: .access, source: .declared,
                        anyOf: [NeedAlternative(label: "Token", probe: .env("TOKEN")), NeedAlternative(label: "Ask Sam")])
        let outcome = await makeRunner(fake).run(need, accounts: [work], cwd: cwd)
        XCTAssertNil(outcome)
        XCTAssertTrue(fake.calls.isEmpty)
    }

    private func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("NeedProbeRunnerTests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    /// Final review F2(b): a probe runs under zsh, not the login shell. Here `$SHELL` is a stand-in
    /// for fish that rejects everything, so the test does not depend on fish being installed.
    func testCommandProbeRunsUnderZshWhenTheLoginShellIsFish() async throws {
        let dir = try scratch()
        let fish = dir.appendingPathComponent("fish")
        try "#!/bin/sh\necho \"fish: Unknown command: [\" >&2\nexit 127\n".write(to: fish, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fish.path)
        let runner = NeedProbeRunner(runner: SystemCommandRunner(),
                                     environment: { _ in ["SHELL": fish.path, "FD_PROBE_FISH_X": "1"] }, now: Date.init)
        let probe = NeedProbe.command("if [ -n \"$FD_PROBE_FISH_X\" ]; then exit 0; fi; exit 1", timeoutSeconds: 20)
        let outcome = try unwrap(await runner.run(Need(kind: .infra, source: .declared, probe: probe), accounts: [work], cwd: dir))
        XCTAssertTrue(outcome.passed, "\(outcome.results.map(\.output))")
    }

    /// Final review F2(a): a probe sees what the account's agent sees. A Claude account's
    /// `settings.json` `env` is part of its sessions' environment, so it satisfies an env probe.
    func testClaudeSettingsEnvSatisfiesAnEnvProbe() async throws {
        let home = try scratch()
        try #"{"env":{"FD_PROBE_SETTINGS_KEY":"from-settings"}}"#.write(to: home.appendingPathComponent("settings.json"),
                                                                          atomically: true, encoding: .utf8)
        let account = AgentAccount(agent: .claude, displayName: "Settings", home: home)
        let bare = AgentAccount(agent: .claude, displayName: "Bare", home: try scratch())
        let runner = NeedProbeRunner(runner: SystemCommandRunner(), environment: { _ in [:] }, now: Date.init)
        let need = Need(kind: .credential, source: .declared, probe: .env("FD_PROBE_SETTINGS_KEY"))
        let outcome = try unwrap(await runner.run(need, accounts: [account, bare], cwd: home))
        XCTAssertEqual(outcome.results.map(\.passed), [true, false], "\(outcome.results.map(\.output))")
    }

    /// The agent kind's own variables come too: a Codex account's probe sees its `CODEX_HOME`.
    func testCodexAccountSeesItsHome() async throws {
        let codex = AgentAccount(agent: .codex, displayName: "Codex", home: URL(fileURLWithPath: "/tmp/codex-home"))
        let seen = EnvSpy()
        let runner = NeedProbeRunner(runner: seen, environment: { _ in [:] }, now: Date.init)
        _ = await runner.run(Need(kind: .credential, source: .declared, probe: .env("X")), accounts: [codex], cwd: cwd)
        XCTAssertEqual(seen.last?["CODEX_HOME"], "/tmp/codex-home")
    }

    private final class EnvSpy: CommandRunner, @unchecked Sendable {
        private let lock = NSLock()
        private var _last: [String: String]?
        var last: [String: String]? { lock.withLock { _last } }
        func run(executable: String, arguments: [String], cwd: URL, environment: [String: String],
                 processGroup: Bool, onSpawn: (@Sendable (Int32) -> Void)?) async throws -> CommandResult {
            lock.withLock { _last = environment }
            return CommandResult(stdout: Data(), stderr: "", exitCode: 0)
        }
    }

    func testNoProbeReturnsNil() async {
        let fake = FakeRunner { _ in CommandResult(stdout: Data(), stderr: "", exitCode: 0) }
        let outcome = await makeRunner(fake).run(Need(kind: .approval, source: .declared), accounts: [work], cwd: cwd)
        XCTAssertNil(outcome)
        XCTAssertTrue(fake.calls.isEmpty)
    }

    func testNoAccountsFails() async throws {
        let fake = FakeRunner { _ in CommandResult(stdout: Data(), stderr: "", exitCode: 0) }
        let outcome = try unwrap(await makeRunner(fake).run(
            Need(kind: .credential, source: .declared, probe: .env("X")), accounts: [], cwd: cwd))
        XCTAssertFalse(outcome.passed)
        XCTAssertEqual(outcome.results.map(\.output), ["no account can run these tasks"])
        XCTAssertTrue(fake.calls.isEmpty)
    }

    private func unwrap<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) throws -> T {
        try XCTUnwrap(value, file: file, line: line)
    }
}
