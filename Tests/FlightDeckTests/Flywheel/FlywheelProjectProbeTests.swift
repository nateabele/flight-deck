import IntakeKit
import XCTest
@testable import FlightDeck

final class FlywheelProjectProbeTests: XCTestCase {
    private struct NoRunner: FlywheelProcessRunner {
        func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) { ("", 0) }
    }
    private var made: [HookRig] = []
    override func tearDown() { made.forEach { $0.cleanUp() }; made = [] }

    private func rig(tasks: Bool = true) throws -> HookRig {
        let r = try HookRig()
        made.append(r)
        if tasks { try FileManager.default.createDirectory(at: r.repo.appendingPathComponent(".beads"), withIntermediateDirectories: true) }
        return r
    }
    private func status(_ r: HookRig) async -> FlywheelStatus {
        await FlywheelProjectProbe.status(of: r.repo, hooks: { r.hooks(at: $0) })
    }
    private func enable(_ r: HookRig) async throws {
        _ = try await r.setup(NoRunner()).enable(repo: r.repo)
    }

    func testAPlainProjectRunsNoGit() async throws {
        let r = try rig(tasks: false)
        var asked = 0
        let s = await FlywheelProjectProbe.status(of: r.repo, hooks: { asked += 1; return r.hooks(at: $0) })
        XCTAssertFalse(s.isFlywheelProject)
        XCTAssertFalse(s.needsSetup)
        XCTAssertEqual(asked, 0)
    }

    func testAYamlAloneIsNotAFlightControlProject() async throws {
        let r = try rig(tasks: false)
        try r.write(".agent-mail.yaml", "project: x\n")
        let s = await status(r)
        XCTAssertFalse(s.isFlywheelProject)
        XCTAssertFalse(FlywheelProjectProbe.withoutHooks(of: r.repo).isFlywheelProject)
    }

    func testAProjectWithTasksNeedsSetup() async throws {
        let s = await status(try rig())
        XCTAssertEqual(s, FlywheelStatus(hasBeads: true, guardInstalled: false, beadsSyncHooksInstalled: false))
        XCTAssertTrue(s.needsSetup)
        XCTAssertEqual(s.missing, ["commit guard", "task sync hook"])
    }

    func testAProjectThatIsSetUp() async throws {
        let r = try rig()
        try await enable(r)
        let s = await status(r)
        XCTAssertEqual(s, FlywheelStatus(hasBeads: true, guardInstalled: true, beadsSyncHooksInstalled: true))
        XCTAssertFalse(s.needsSetup)
    }

    /// Its own hooks keep their folder, so task sync is left out: it must not be asked for.
    func testADispatchedProjectIsSetUpWithoutTaskSync() async throws {
        let r = try rig()
        try r.script(r.gitHooks.appendingPathComponent("pre-commit"), HookRig.log("mine"))
        let before = await status(r)
        XCTAssertEqual(before.missing, ["commit guard"])
        XCTAssertTrue(before.needsSetup)
        try await enable(r)
        let s = await status(r)
        XCTAssertTrue(s.guardInstalled)
        XCTAssertFalse(s.beadsSyncHooksInstalled)
        XCTAssertEqual(s.missing, [])
        XCTAssertFalse(s.needsSetup)
    }

    /// What counts is what git runs, not what is in `.git/hooks`.
    func testTheProbeFollowsHooksPath() async throws {
        let r = try rig()
        try await enable(r)
        try r.script(r.treeHooks.appendingPathComponent("pre-commit"), HookRig.scan)
        try r.git("config", "core.hooksPath", ".githooks")
        let elsewhere = await status(r)
        XCTAssertFalse(elsewhere.guardInstalled)
        XCTAssertTrue(elsewhere.needsSetup)
        try await enable(r)
        let dispatched = await status(r)
        XCTAssertTrue(dispatched.guardInstalled)
    }

    /// The project is a folder inside the repository.
    func testAProjectBelowTheTopOfItsRepository() async throws {
        let r = try rig(tasks: false)
        let project = r.repo.appendingPathComponent("part")
        try FileManager.default.createDirectory(at: project.appendingPathComponent(".beads"), withIntermediateDirectories: true)
        try await enable(r)
        let s = await FlywheelProjectProbe.status(of: project, hooks: { r.hooks(at: $0) })
        XCTAssertTrue(s.guardInstalled)
    }

    func testATasksFileIsNotATaskWorkspace() async throws {
        let r = try rig(tasks: false)
        try r.write(".beads", "")
        let s = await status(r)
        XCTAssertFalse(s.hasBeads)
    }

    func testWithoutItsHooksAProjectReadsAsNotSetUp() async throws {
        let r = try rig()
        try await enable(r)
        XCTAssertEqual(FlywheelProjectProbe.withoutHooks(of: r.repo),
                       FlywheelStatus(hasBeads: true, guardInstalled: false, beadsSyncHooksInstalled: false))
    }
}
