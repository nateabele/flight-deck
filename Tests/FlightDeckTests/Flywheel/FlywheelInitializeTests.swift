import XCTest
@testable import FlightDeck

/// `FlywheelSetup.initialize` — the "Setup Flywheel…" menu item's target for a plain repo
/// the probe found no `.beads/` in. Unlike `FlywheelSetupTests`' `FakeRunner`, this one
/// simulates the filesystem side effects the real `br` has (creating `.beads/` and
/// AGENTS.md), so the gating — and `enable`'s own steps running afterward — can be exercised
/// without a real `br` on `PATH`.
private final class SimulatingFakeRunner: FlywheelProcessRunner, @unchecked Sendable {
    var exitCode: Int32 = 0
    /// Which step (by argv prefix) should fail, if any — lets a test point the failure at a
    /// specific step and confirm nothing after it ran.
    var failingArgv: [String]?
    private(set) var argv: [[String]] = []

    func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
        let full = [exe] + args
        argv.append(full)

        if let failingArgv, full.starts(with: failingArgv) {
            return ("boom", 1)
        }

        guard let cwd else { return ("", exitCode) }
        if args.first == "init" {
            try? FileManager.default.createDirectory(
                at: URL(fileURLWithPath: cwd).appendingPathComponent(".beads"), withIntermediateDirectories: true
            )
        }
        if args.first == "agents" {
            try? Data().write(to: URL(fileURLWithPath: cwd).appendingPathComponent("AGENTS.md"))
        }
        return ("", exitCode)
    }
}

final class FlywheelInitializeTests: XCTestCase {
    private var rig: HookRig!
    /// A real git repository with no `.beads/`: the state that routes the menu to "Set Up Flight
    /// Control…".
    private var repo: URL { rig.repo }
    override func setUpWithError() throws { rig = try HookRig() }
    override func tearDown() { rig.cleanUp() }

    func testBootstrapsPlainRepoThenRunsEnable() async throws {
        let fake = SimulatingFakeRunner()
        let setup = rig.setup(fake)

        let steps = try await setup.initialize(repo: repo)

        XCTAssertTrue(fake.argv.contains { $0.first == "br" && $0.dropFirst().first == "init" })
        XCTAssertTrue(fake.argv.contains { $0.first == "br" && $0.dropFirst().first == "agents" })
        XCTAssertTrue(fake.argv.allSatisfy { $0.first == "br" }, "\(fake.argv)")

        XCTAssertTrue(FileManager.default.fileExists(atPath: repo.appendingPathComponent(".beads").path))
        XCTAssertTrue(rig.hooks().status().guardInstalled)
        XCTAssertTrue(rig.exists(rig.taskSync))

        XCTAssertEqual(steps, ["task workspace (br init)", "AGENTS.md (br agents --add)", "commit guard", "task sync hook"])
    }

    func testSkipsBootstrapWhenMarkersAlreadyPresent() async throws {
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".beads"), withIntermediateDirectories: true)
        // `br agents --add` is gated on its own marker (AGENTS.md's fence), not on `.beads/` —
        // without this the agents step would still fire even though the "already present" case
        // this test means to cover is everything present.
        try "before\n<!-- br-agent-instructions-v1 -->\nfenced\n<!-- end-br-agent-instructions -->\n"
            .write(to: repo.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        let fake = SimulatingFakeRunner()
        let setup = rig.setup(fake)

        let steps = try await setup.initialize(repo: repo)

        XCTAssertFalse(fake.argv.contains { $0.first == "br" })
        // `enable`'s own steps still ran — bootstrap being done doesn't mean guard/hook are.
        XCTAssertEqual(steps, ["commit guard", "task sync hook"])
    }

    /// A repo whose `.beads/` already exists (so `br init` is skipped) but whose `AGENTS.md`
    /// has no fenced section yet — the resume case Fix 1 exists for: `br agents --add` used to
    /// be gated on the same `!status.hasBeads` as `br init`, so once `.beads/` existed the
    /// agents step never ran again even if it had previously failed. It is gated on its own
    /// marker now, so it still fires here.
    func testAgentsStepRunsWhenBeadsExistsButAgentsSectionDoesNot() async throws {
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".beads"), withIntermediateDirectories: true)
        let fake = SimulatingFakeRunner()
        let setup = rig.setup(fake)

        let steps = try await setup.initialize(repo: repo)

        XCTAssertTrue(fake.argv.contains { $0.first == "br" && $0.dropFirst().first == "agents" })
        XCTAssertTrue(steps.contains("AGENTS.md (br agents --add)"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo.appendingPathComponent("AGENTS.md").path))
    }

    /// The full resume scenario: `br init` succeeds, `br agents --add` fails (so `initialize`
    /// throws and `.beads/` is left behind), then a second `initialize` call — with a runner
    /// that now succeeds — must still invoke `br agents --add` rather than treating `.beads/`
    /// existing as proof the agents step already ran.
    func testReRunAfterAgentsStepFailureStillInvokesAgentsAdd() async throws {
        let firstRun = SimulatingFakeRunner()
        firstRun.failingArgv = ["br", "agents"]
        let firstSetup = rig.setup(firstRun)

        do {
            _ = try await firstSetup.initialize(repo: repo)
            XCTFail("expected the first run to throw")
        } catch let error as FlywheelError {
            guard case .initializeStep(let step, _, _) = error else {
                XCTFail("expected .initializeStep, got \(error)")
                return
            }
            XCTAssertEqual(step, "br agents --add")
        }

        // `.beads/` is on disk (br init succeeded) but AGENTS.md never got written, and
        // `enable`'s own steps never ran — the failure happened before `initialize` reached them.
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo.appendingPathComponent(".beads").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.appendingPathComponent("AGENTS.md").path))
        XCTAssertFalse(rig.hooks().status().guardInstalled)
        XCTAssertFalse(rig.exists(rig.taskSync))

        let secondRun = SimulatingFakeRunner()
        let secondSetup = rig.setup(secondRun)

        _ = try await secondSetup.initialize(repo: repo)

        XCTAssertTrue(secondRun.argv.contains { $0.first == "br" && $0.dropFirst().first == "agents" })
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo.appendingPathComponent("AGENTS.md").path))
    }

    func testBrInitFailureThrowsAndSkipsLaterSteps() async {
        let fake = SimulatingFakeRunner()
        fake.failingArgv = ["br", "init"]
        let setup = rig.setup(fake)

        do {
            _ = try await setup.initialize(repo: repo)
            XCTFail("expected initialize to throw")
        } catch let error as FlywheelError {
            guard case .initializeStep(let step, _, _) = error else {
                XCTFail("expected .initializeStep, got \(error)")
                return
            }
            XCTAssertEqual(step, "br init")
        } catch {
            XCTFail("expected FlywheelError, got \(error)")
        }

        XCTAssertFalse(rig.hooks().status().guardInstalled)
        XCTAssertFalse(rig.exists(rig.taskSync))
    }

    /// It is refused before `br` writes anything, not after.
    func testARepositoryThatMustNotBeChangedGetsNoTaskWorkspace() async throws {
        try rig.refuseHooks()
        let before = rig.tree(repo)
        let fake = SimulatingFakeRunner()
        do {
            _ = try await rig.setup(fake).initialize(repo: repo)
            XCTFail("expected a refusal")
        } catch { XCTAssertEqual(error.localizedDescription, HookRig.refusal) }
        XCTAssertEqual(fake.argv, [])
        XCTAssertEqual(rig.tree(repo), before)
    }
}
