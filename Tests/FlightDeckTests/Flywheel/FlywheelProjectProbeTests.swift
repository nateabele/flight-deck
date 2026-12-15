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
        XCTAssertEqual(s, FlywheelStatus(hasBeads: true, guardInstalled: true, beadsSyncHooksInstalled: true, removable: true))
        XCTAssertFalse(s.needsSetup)
    }

    // MARK: What is left to remove

    func testNothingIsLeftToRemoveFromAProjectThatWasNeverSetUp() async throws {
        let s = await status(try rig())
        XCTAssertFalse(s.removable)
    }

    /// Stopped after any step, Remove is still offered, until it has done them all.
    func testAnInterruptedRemoveIsStillOffered() async throws {
        for own in [false, true] {
            let r = try rig()
            if own { try r.script(r.gitHooks.appendingPathComponent("pre-commit"), HookRig.log("mine")) }
            try await enable(r)
            var runs = 0
            while await status(r).removable, runs < 20 {
                runs += 1
                // What Remove does, one change at a time.
                let removal = HookRemoval(try r.hooks().facts())
                let change = try XCTUnwrap(removal.plan.steps.firstIndex { if case .leave = $0 { false } else { true } }, "own hook: \(own)")
                _ = try r.hooks().apply(removal.plan, backup: r.backup, stopAfter: change + 1)
            }
            XCTAssertGreaterThan(runs, 1, "own hook: \(own)")
            XCTAssertTrue(HookRemoval(try r.hooks().facts()).plan.changesNothing, "own hook: \(own): \(runs) runs left something")
        }
    }

    func testRemoveIsOfferedWhileItsSectionIsInAgentsMd() async throws {
        let r = try rig()
        try r.write("AGENTS.md", "\(FlightControlRepoRemoval.agentsSectionStart)\nUse br.\n\(FlightControlRepoRemoval.agentsSectionEnd ?? "")\n")
        let s = await status(r)
        XCTAssertTrue(s.removable)
    }

    /// Remove would leave it, so it is no reason to offer Remove.
    func testTaskSyncOfTheUsersOwnIsNotLeftToRemove() async throws {
        let r = try rig()
        try await enable(r)
        _ = try await FlightControlRepoRemoval(runner: NoRunner(), hooks: { r.hooks(at: $0) }).remove(repo: r.repo)
        try r.script(r.gitHooks.appendingPathComponent("hooks.d/pre-commit/10-mine"), "#!/bin/sh\nbr sync\n")
        let s = await status(r)
        XCTAssertFalse(s.removable)
    }

    // MARK: What Set Up says it will install

    func testSetUpPromisesTaskSyncOnlyWhereItWillBeInstalled() async throws {
        let plain = try rig(tasks: false), own = try rig(tasks: false)
        try own.script(own.gitHooks.appendingPathComponent("pre-commit"), HookRig.log("mine"))
        func text(_ r: HookRig) async -> String {
            FlywheelEnableDialogs.setUpText(await FlywheelProjectProbe.status(of: r.repo, evenWithoutTasks: true, hooks: { r.hooks(at: $0) }))
        }
        let inPlace = await text(plain), dispatched = await text(own)
        XCTAssertEqual(inPlace, "Will initialize: task workspace, AGENTS.md. Will install: commit guard, task sync hook.")
        XCTAssertEqual(dispatched, "Will initialize: task workspace, AGENTS.md. Will install: commit guard.")
        // Another worktree already has them.
        try await enable(plain)
        let installed = await text(plain)
        XCTAssertEqual(installed, "Will initialize: task workspace, AGENTS.md.")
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
