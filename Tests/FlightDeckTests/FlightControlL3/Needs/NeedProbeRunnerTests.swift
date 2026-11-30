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
        XCTAssertEqual(fake.calls.first?.executable, "/bin/fakesh")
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
        XCTAssertLessThan(Date().timeIntervalSince(started), 8)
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
