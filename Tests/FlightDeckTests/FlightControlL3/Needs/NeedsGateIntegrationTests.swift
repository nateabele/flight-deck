import XCTest
import IntakeKit
@testable import FlightDeck

/// Drives the human-needs gate and probe scope against a REAL `br` and a REAL login shell, which
/// the fake-runner tests cannot: whether `br ready` really hides the tasks behind an unmet need
/// bead, whether closing it really releases exactly those tasks, and whether a probe really runs
/// under each account's own environment.
///
/// Skipped when `br` isn't resolvable. The scratch repo is created under `$HOME` (never `/tmp`)
/// and removed in `tearDown`.
@MainActor
final class NeedsGateIntegrationTests: XCTestCase {
    private var brPath = ""
    private var projectDir = ""
    private let runner = SystemFlywheelProcessRunner()

    private static func resolveBrPath() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let localBin = "\(home)/.local/bin/br"
        if FileManager.default.isExecutableFile(atPath: localBin) { return localBin }
        guard let path = ProcessInfo.processInfo.environment["PATH"] else { return nil }
        for dir in path.split(separator: ":") {
            let candidate = "\(dir)/br"
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    override func setUp() async throws {
        guard let brPath = Self.resolveBrPath() else { throw XCTSkip("br not found at ~/.local/bin/br or on PATH") }
        self.brPath = brPath
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        projectDir = "\(home)/.fd-needs-gate-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: projectDir, withIntermediateDirectories: true)
        let (gitOut, gitCode) = try await runner.run("/usr/bin/git", ["init", "-q"], cwd: projectDir)
        XCTAssertEqual(gitCode, 0, gitOut)
        let (initOut, initCode) = try await runner.run(brPath, ["init"], cwd: projectDir)
        XCTAssertEqual(initCode, 0, "br init failed to set up the scratch repo: \(initOut)")
    }

    override func tearDown() async throws {
        if !projectDir.isEmpty { try? FileManager.default.removeItem(atPath: projectDir) }
    }

    private func account(_ name: String) -> AgentAccount {
        AgentAccount(agent: .claude, displayName: name, home: URL(fileURLWithPath: "\(projectDir)/\(name)"))
    }

    /// The ids `br ready --json` lists.
    private func readyIDs() async throws -> Set<String> {
        let (out, code) = try await runner.run(brPath, ["ready", "--json"], cwd: projectDir)
        XCTAssertEqual(code, 0, out)
        struct Row: Decodable { let id: String }
        return Set(try JSONDecoder().decode([Row].self, from: Data(out.utf8)).map(\.id))
    }

    // MARK: - Gate

    /// Two tasks blocked by one unmet need: `br ready` lists neither task nor the need. After the
    /// post-release Mark met path (passing probe, then close with the probe-passed reason), exactly
    /// those two tasks are ready.
    func testTwoTasksSharingAnUnmetNeedAreGatedUntilItIsMarkedMet() async throws {
        let variable = "NEEDS_GATE_KEY"
        let need = Need(kind: .credential, source: .declared, probe: .env(variable))
        let changeSet = ChangeSet(graphObservedAt: Date(), ops: [
            .createBead(NewBead(tempId: "n1", title: "Provide the key", description: "Set \(variable).", need: need)),
            .createBead(NewBead(tempId: "t1", title: "Task one", description: "Needs the key.")),
            .createBead(NewBead(tempId: "t2", title: "Task two", description: "Needs the key.")),
            .addEdge(from: .new("t1"), to: .new("n1"), kind: .blocks),
            .addEdge(from: .new("t2"), to: .new("n1"), kind: .blocks),
        ])
        let validated = try ChangeSetValidator.validate(changeSet, against: GraphSnapshot()).get()
        let steps = ApplyPlanner.plan(validated, skipping: [])

        let outcome = await BeadWriter(runner: runner, brPath: brPath, actor: "flightdeck-intake:gate-test")
            .apply(steps, project: projectDir)
        XCTAssertNil(outcome.error)
        let needID = try XCTUnwrap(outcome.idMap["n1"])
        let taskIDs: Set<String> = [try XCTUnwrap(outcome.idMap["t1"]), try XCTUnwrap(outcome.idMap["t2"])]

        let before = try await readyIDs()
        XCTAssertTrue(before.isDisjoint(with: taskIDs), "gated tasks listed as ready: \(before)")
        XCTAssertFalse(before.contains(needID), "an unmet need must not be offered as ready work")

        // Mark met, post release: probe on the accounts, then close with the probe-passed reason.
        let account = account("Work")
        let probe = NeedProbeRunner(runner: SystemCommandRunner(), environment: { _ in [variable: "present"] }, now: Date.init)
        let probed = await probe.run(need, accounts: [account], cwd: URL(fileURLWithPath: projectDir, isDirectory: true))
        let result = try XCTUnwrap(probed)
        XCTAssertTrue(result.passed, "\(result.results)")
        try await NeedBeadWriter(runner: runner, project: projectDir, brPath: brPath)
            .close(needID, reason: "probe passed: " + result.results.map(\.account).joined(separator: ", "))

        let after = try await readyIDs()
        XCTAssertEqual(after, taskIDs)
    }

    // MARK: - Probe scope

    /// An env probe passes only if every account has the variable: the account without it fails
    /// and is the only one named, and the value never appears in the outcome.
    func testEnvProbeNamesOnlyTheAccountWithoutTheVariableAndNeverTheValue() async throws {
        let variable = "NEEDS_E2E_KEY"
        let secret = "sekrit-value-7f3a"
        XCTAssertNil(ProcessInfo.processInfo.environment[variable], "\(variable) leaks in from the test process")
        let with = account("HasKey"), without = account("NoKey")
        let probe = NeedProbeRunner(
            runner: SystemCommandRunner(),
            environment: { $0.displayName == with.displayName ? [variable: secret] : [:] },
            now: Date.init)

        let probed = await probe.run(
            Need(kind: .credential, source: .declared, probe: .env(variable)),
            accounts: [with, without], cwd: URL(fileURLWithPath: projectDir, isDirectory: true))
        let outcome = try XCTUnwrap(probed)

        XCTAssertFalse(outcome.passed)
        XCTAssertEqual(outcome.failingAccounts, ["NoKey"])
        XCTAssertEqual(outcome.results.map(\.account), ["HasKey", "NoKey"])
        XCTAssertFalse("\(outcome)".contains(secret), "the value reached the outcome: \(outcome)")
    }
}
