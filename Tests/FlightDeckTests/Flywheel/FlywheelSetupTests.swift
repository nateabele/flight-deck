import IntakeKit
import XCTest
@testable import FlightDeck

extension HookRig {
    /// Flight Control setup whose git reads only this rig's config.
    func setup(_ runner: FlywheelProcessRunner) -> FlywheelSetup {
        FlywheelSetup(runner: runner, hooks: { self.hooks(at: $0) }, knownRunners: runners)
    }
    var taskSync: URL { FlywheelSetup.taskSyncHook(in: gitHooks) }

    /// Makes this a repository whose hooks Flight Deck must not change.
    func refuseHooks() throws {
        try git("config", "extensions.worktreeConfig", "true")
        try git("config", "--worktree", "core.hooksPath", treeHooks.path)
    }
    static let refusal = "This worktree sets its own core.hooksPath. Unset it there, then try again. Nothing was changed."

    /// Holds each git that reads the hooks until `openGate()`. That git is stopped after 2 seconds, and
    /// reading the hooks fails.
    func closeGate() throws {
        func quoted(_ url: URL) -> String { "'" + url.path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        try script(bin.appendingPathComponent("git"), """
        #!/bin/sh
        case "$*" in
        *core.hooksPath*)
          echo x >>\(quoted(atGate))
          while [ ! -e \(quoted(gate)) ]; do sleep 0.02; done
          ;;
        esac
        exec /usr/bin/git "$@"

        """)
    }
    func openGate() { FileManager.default.createFile(atPath: gate.path, contents: nil) }
    var isAtGate: Bool { atTheGate > 0 }
    /// How many have come to the gate.
    var atTheGate: Int { (text(atGate) ?? "").split(separator: "\n").count }
    private var gate: URL { root.appendingPathComponent("gate") }
    private var atGate: URL { root.appendingPathComponent("at-gate") }
}

private final class FakeRunner: FlywheelProcessRunner, @unchecked Sendable {
    private(set) var argv: [[String]] = []
    func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
        argv.append([exe] + args); return ("", 0)
    }
}

/// Turning Flight Control on in real temp repositories.
final class FlywheelSetupTests: XCTestCase {
    private var made: [HookRig] = []
    override func tearDown() { made.forEach { $0.cleanUp() }; made = [] }
    private func rig() throws -> HookRig {
        let r = try HookRig()
        made.append(r)
        try FileManager.default.createDirectory(at: r.repo.appendingPathComponent(".beads"), withIntermediateDirectories: true)
        return r
    }
    private let agent = ["FLIGHT_DECK_SESSION_ID": "x"]
    private let checked = "flightdeck [lock] [check] [--staged]"

    func testEnableInstallsTheGuardWithoutRunningAnything() async throws {
        let r = try rig(), fake = FakeRunner()
        let steps = try await r.setup(fake).enable(repo: r.repo)
        XCTAssertEqual(steps, ["commit guard", "task sync hook"])
        XCTAssertEqual(fake.argv, [])
        XCTAssertEqual(try r.commit(env: agent).status, 0)
        XCTAssertEqual(r.log, [checked, "br [sync] [--flush-only]"])
        XCTAssertNotEqual(try r.commit(env: agent.merging(["GUARD_STATUS": "1"]) { $1 }).status, 0, "the guard can refuse a commit")
    }

    /// The cutover may have been and gone while the project was off.
    func testEnableTakesOutTheOldTool() async throws {
        for shape in HookRig.Shape.allCases {
            let r = try rig()
            try r.make(shape)
            _ = try await r.setup(FakeRunner()).enable(repo: r.repo)
            let status = r.hooks().status()
            XCTAssertTrue(status.guardInstalled, shape.rawValue)
            XCTAssertFalse(status.agentMailInstalled, shape.rawValue)
            XCTAssertEqual(try r.commit(env: agent).status, 0, shape.rawValue)
            XCTAssertEqual(r.logged("gitleaks"), shape == .a ? 1 : 0, shape.rawValue)
            XCTAssertEqual(r.logged("am-pre-commit"), 0, shape.rawValue)
        }
    }

    /// Git runs other hooks in the user's shell, and Flight Deck's path would replace them.
    func testEnableIsRefusedWhereTheShellSeesOtherHooks() async throws {
        let r = try rig()
        try r.script(r.gitHooks.appendingPathComponent("pre-commit"), HookRig.log("mine"))
        for answer in [["/else/where"], nil] {
            r.asking = { _ in answer }
            let before = r.tree(r.repo)
            do {
                _ = try await r.setup(FakeRunner()).enable(repo: r.repo)
                XCTFail("it was not refused")
            } catch FlywheelError.hooksRefused(let why) {
                XCTAssertTrue(why.contains("your shell"), why)
            }
            XCTAssertEqual(r.tree(r.repo), before)
        }
    }

    /// A test must not start the user's own shell.
    func testNoTestAsksTheUsersShell() { XCTAssertNil(LoginShellHooks.ask(FileManager.default.temporaryDirectory)) }

    func testEnableAgainDoesNothing() async throws {
        let r = try rig()
        _ = try await r.setup(FakeRunner()).enable(repo: r.repo)
        let before = r.tree(r.repo)
        let again = try await r.setup(FakeRunner()).enable(repo: r.repo)
        XCTAssertEqual(again, [])
        XCTAssertEqual(r.tree(r.repo), before)
    }

    /// The dispatcher's job: the user's hook stays where it is, and task sync is left out.
    func testEnableKeepsAnExistingHook() async throws {
        let r = try rig()
        try r.script(r.gitHooks.appendingPathComponent("pre-commit"), HookRig.log("mine"))
        let before = r.tree(r.gitHooks)
        let steps = try await r.setup(FakeRunner()).enable(repo: r.repo)
        XCTAssertEqual(steps, ["commit guard"])
        XCTAssertEqual(r.tree(r.gitHooks), before)
        XCTAssertEqual(try r.commit(env: agent).status, 0)
        XCTAssertEqual(r.log, [checked, "mine"])
        let again = try await r.setup(FakeRunner()).enable(repo: r.repo)
        XCTAssertEqual(again, [], "and it does not ask for task sync again")
    }

    /// `.git` is a file in a linked worktree.
    func testEnableInALinkedWorktree() async throws {
        let r = try rig()
        let tree = r.root.appendingPathComponent("tree")
        try r.git("worktree", "add", "-q", "-b", "side", tree.path)
        let steps = try await r.setup(FakeRunner()).enable(repo: tree)
        XCTAssertEqual(steps, ["commit guard", "task sync hook"])
        XCTAssertEqual(try r.commit(env: agent).status, 0)
        XCTAssertEqual(r.log, [checked, "br [sync] [--flush-only]"])
        r.clearLog()
        XCTAssertEqual(try r.commit(at: tree, env: agent).status, 0)
        XCTAssertEqual(r.log, [checked], "this checkout has no tasks to sync")
    }

    func testAScriptOfTheUsersWhereTaskSyncGoesIsKept() async throws {
        let r = try rig()
        try r.script(r.taskSync, HookRig.log("mine"))
        let steps = try await r.setup(FakeRunner()).enable(repo: r.repo)
        XCTAssertEqual(steps, ["commit guard"])
        XCTAssertEqual(r.text(r.taskSync), HookRig.log("mine"))
    }

    func testARepositoryThatMustNotBeChangedIsLeftAsItWas() async throws {
        let r = try rig()
        try r.refuseHooks()
        let before = r.tree(r.repo)
        do {
            _ = try await r.setup(FakeRunner()).enable(repo: r.repo)
            XCTFail("expected a refusal")
        } catch { XCTAssertEqual(error.localizedDescription, HookRig.refusal) }
        XCTAssertEqual(r.tree(r.repo), before)
    }

    func testAFolderThatIsNotARepositoryIsRefused() async throws {
        let r = try rig()
        do {
            _ = try await r.setup(FakeRunner()).enable(repo: r.bin)
            XCTFail("expected a refusal")
        } catch { XCTAssertEqual(error.localizedDescription, "This folder is not in a git repository. Nothing was changed.") }
    }
}
