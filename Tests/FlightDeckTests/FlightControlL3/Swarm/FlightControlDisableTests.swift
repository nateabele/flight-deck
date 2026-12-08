import XCTest
import IntakeKit
@testable import FlightDeck

/// Spec §9. Turning Flight Control off stops FD acting on the repo and gives back what FD took;
/// it never edits the repo. Removing it from the repo is separate, shows what it will change, and
/// never touches `.beads`.
@MainActor
final class FlightControlDisableTests: XCTestCase {
    private var rig: HookRig!
    private var repo: URL { rig.repo }
    override func setUpWithError() throws {
        rig = try HookRig()
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".beads"), withIntermediateDirectories: true)
        try Data("db".utf8).write(to: repo.appendingPathComponent(".beads/beads.db"))
    }
    override func tearDownWithError() throws { rig.cleanUp() }

    private func removal(_ runner: FlywheelProcessRunner = MultiRunner()) -> FlightControlRepoRemoval {
        FlightControlRepoRemoval(runner: runner, hooks: { [rig] in rig!.hooks(at: $0) })
    }

    private func service(_ rig: SwarmRig, agents: [SwarmAgentRecord]) async -> SwarmService {
        rig.store.save([rig.record(state: .paused, agents: agents)])
        let service = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: nil,
                                   host: rig.host, registry: RoutingCapabilityRegistry([]), clock: nil, now: { rig.now })
        service.dependencies = SwarmDependencies(makeRouter: { [router = rig.router] in router }, kinds: rig.kinds, allocator: rig.allocator, capacity: rig.capacity)
        await service.settle()
        return service
    }

    /// The closed task belongs to a WORKING agent: reconcile-after-restart clears a pending claim
    /// before turnOff runs, so a pending claim would never reach turnOff's skip-closed branch.
    func testTurnOffStopsTheSwarmAndReturnsOnlyUnclosedClaims() async {
        let rig = SwarmRig()
        let a = rig.agent("BlueLake", state: .working, task: "fx-1")
        let b = rig.agent("RedStone", state: .working, task: "fx-2")
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
        rig.backend.statuses["fx-2"] = TaskStatusReading(status: "closed", assignee: "RedStone")
        let service = await service(rig, agents: [a, b])
        let reopened = await service.turnOff(project: SwarmFixtures.project)
        XCTAssertEqual(reopened, ["fx-1"])
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
        XCTAssertEqual(service.newestRecord(project: SwarmFixtures.project)?.state, .stopped)
    }

    /// An unreadable status is not "not closed": it must never reopen, and a failed reopen is not done.
    func testAnUnreadableStatusNeverReopensAndAFailedReopenIsNotReported() async {
        let rig = SwarmRig()
        let a = rig.agent("BlueLake", state: .working, task: "fx-1")
        let b = rig.agent("RedStone", state: .working, task: "fx-2")
        let c = rig.agent("GreenFox", state: .working, task: "fx-3")
        rig.backend.statuses["fx-2"] = TaskStatusReading(status: "in_progress", assignee: "RedStone")
        rig.backend.statuses["fx-3"] = TaskStatusReading(status: "in_progress", assignee: "GreenFox")
        rig.backend.returnToOpenFails = ["fx-3"]
        let service = await service(rig, agents: [a, b, c])
        let reopened = await service.turnOff(project: SwarmFixtures.project)
        XCTAssertEqual(reopened, ["fx-2"])
        XCTAssertEqual(rig.backend.returned, ["fx-2"])
    }

    func testTurnOffFreesTheProjectsLocks() async {
        var stopped: [String] = []
        var freed: [String] = []
        var flag: [String: Bool] = [:]
        let off = FlightControlOff(swarm: nil,
                                   releaseLocks: { XCTAssertEqual(flag[$0], false, "off first, so none is taken again"); freed.append($0); return 2 },
                                   stopObserving: { stopped.append($0) },
                                   setEnabled: { flag[$0] = $1 })
        let report = await off.run(project: "/tmp/p/")
        XCTAssertEqual(report, FlightControlOff.Report(reopened: [], locksFreed: 2))
        XCTAssertEqual(freed, ["/tmp/p"])
        XCTAssertEqual(stopped, ["/tmp/p"])
        XCTAssertEqual(flag, ["/tmp/p": false])
    }

    /// Reading each claim can take as long as br does, and nobody may be refused meanwhile.
    func testTurnOffFreesTheLocksBeforeItReadsAnyTask() async {
        let rig = SwarmRig()
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
        let service = await service(rig, agents: [rig.agent("BlueLake", state: .working, task: "fx-1")])
        var log: [String] = []
        rig.backend.onStatus = { log.append("read \($0)") }
        let off = FlightControlOff(swarm: service, releaseLocks: { _ in log.append("locks"); return 1 },
                                   stopObserving: { _ in }, setEnabled: { _, on in log.append("on \(on)") })
        let report = await off.run(project: SwarmFixtures.project)
        XCTAssertEqual(log, ["on false", "locks", "read fx-1"])
        XCTAssertEqual(report, FlightControlOff.Report(reopened: ["fx-1"], locksFreed: 1))
    }

    func testTheStoreTurnsTheProjectOff() async {
        let preferences = PreferencesStore(persistence: nil)
        let store = SessionStore(provider: nil, persistence: nil, preferences: preferences,
                                 flywheelObserveReads: FlywheelReadCommands(runner: MultiRunner()))
        var settings = preferences.projectSettings(repo.path); settings.flywheelEnabled = true
        preferences.setProjectSettings(repo.path, settings)
        _ = await store.turnOffFlightControl(project: repo.path)
        XCTAssertNotEqual(preferences.projectSettings(repo.path).flywheelEnabled, true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo.appendingPathComponent(".beads/beads.db").path),
                      "turning off never edits the repo")
    }

    /// Final review C1: a swarm Turn Off stopped holds the reconciler back only until the project
    /// is turned on again.
    func testTurningTheProjectOnAgainLiftsTheTurnOffHold() async throws {
        let setup = self.rig.setup(AlwaysSucceeds())
        let rig = SwarmRig()
        var record = rig.record(state: .stopped)
        record.project = repo.standardizedFileURL.path
        record.stopCause = .turnedOff
        rig.store.save([record])
        let service = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: nil,
                                   host: rig.host, registry: RoutingCapabilityRegistry([]), clock: nil, now: { rig.now })
        let preferences = PreferencesStore(persistence: nil)
        let store = SessionStore(provider: nil, persistence: nil, preferences: preferences,
                                 flywheelSetup: setup)
        store.useSwarmService(service)
        let failure = await store.enableFlywheel(for: repo, reportingFailure: false)
        XCTAssertNil(failure)
        XCTAssertNil(service.record(id: record.id)?.stopCause)
        XCTAssertEqual(service.record(id: record.id)?.state, .stopped)
    }

    func testRemovalListsAndRemovesOnlyWhatFlightDeckWrote() async throws {
        _ = try await rig.setup(AlwaysSucceeds()).enable(repo: repo)
        try writeAgentsSection("# Mine\n\nKeep this.\n\n")
        let fake = MultiRunner()

        let planned = await removal(fake).plannedChanges(repo: repo)
        XCTAssertEqual(planned, ["Uninstall the commit guard", "Delete the task-sync commit hook",
                                 "Remove the task-tracker section from AGENTS.md", "Keep the task data in the repo"])

        let done = try await removal(fake).remove(repo: repo).done
        XCTAssertEqual(done, ["guard", "hook", "agents"])
        XCTAssertTrue(fake.argv.allSatisfy { $0.first == "br" }, "\(fake.argv)")
        let agents = try String(contentsOf: repo.appendingPathComponent("AGENTS.md"), encoding: .utf8)
        XCTAssertTrue(agents.contains("Keep this."))
        XCTAssertFalse(agents.contains(FlightControlRepoRemoval.agentsSectionStart))
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo.appendingPathComponent(".beads/beads.db").path))

        let after = await removal(fake).plannedChanges(repo: repo)
        XCTAssertEqual(after, ["Keep the task data in the repo"])
    }

    func testRemovePutsTheHooksBack() async throws {
        let before = rig.tree(rig.gitHooks), config = rig.text(repo.appendingPathComponent(".git/config"))
        _ = try await rig.setup(AlwaysSucceeds()).enable(repo: repo)
        XCTAssertNotEqual(rig.tree(rig.gitHooks), before)
        try await removal().remove(repo: repo)
        XCTAssertEqual(rig.tree(rig.gitHooks), before)
        XCTAssertEqual(rig.text(repo.appendingPathComponent(".git/config")), config)
    }

    func testRemovePutsAProjectsOwnHooksFolderBack() async throws {
        try rig.script(rig.treeHooks.appendingPathComponent("pre-commit"), HookRig.log("mine"))
        try rig.git("config", "core.hooksPath", ".githooks")
        let before = rig.tree(rig.treeHooks)
        _ = try await rig.setup(AlwaysSucceeds()).enable(repo: repo)
        XCTAssertNotEqual(try rig.git("config", "core.hooksPath"), ".githooks\n")
        let planned = await removal().plannedChanges(repo: repo)
        XCTAssertEqual(planned, ["Uninstall the commit guard", "Keep the task data in the repo"])
        let done = try await removal().remove(repo: repo).done
        XCTAssertEqual(done, ["guard"])
        XCTAssertEqual(try rig.git("config", "core.hooksPath"), ".githooks\n")
        XCTAssertEqual(rig.tree(rig.treeHooks), before)
        XCTAssertEqual(try rig.commit(env: ["FLIGHT_DECK_SESSION_ID": "x"]).status, 0)
        XCTAssertEqual(rig.log, ["mine"], "the guard is gone, and the project's own hook still runs")
    }

    func testAHookSomeoneElseEditedIsLeftAlone() async throws {
        _ = try await rig.setup(AlwaysSucceeds()).enable(repo: repo)
        try rig.script(rig.taskSync, HookRig.log("mine"))
        let planned = await removal().plannedChanges(repo: repo)
        XCTAssertEqual(planned, ["Uninstall the commit guard", "Keep the task data in the repo"])
        try await removal().remove(repo: repo)
        XCTAssertEqual(rig.text(rig.taskSync), HookRig.log("mine"))
        XCTAssertEqual(try rig.commit().status, 0)
        XCTAssertEqual(rig.log, ["mine"], "and it still runs")
    }

    func testTheTaskSyncHookAnEarlierVersionInstalledIsDeleted() async throws {
        try rig.script(rig.taskSync, HookRig.taskSync)
        let done = try await removal().remove(repo: repo).done
        XCTAssertEqual(done, ["hook"])
        XCTAssertFalse(rig.exists(rig.taskSync))
    }

    /// A tracked file is the project's, whatever it holds.
    func testATrackedTaskSyncHookIsLeftAlone() async throws {
        let hook = FlywheelSetup.taskSyncHook(in: rig.treeHooks)
        try rig.script(hook, FlywheelSetup.beadsSyncHookContents)
        try rig.git("add", ".githooks")
        try rig.git("config", "core.hooksPath", ".githooks")
        let planned = await removal().plannedChanges(repo: repo)
        XCTAssertEqual(planned, ["Keep the task data in the repo"])
        try await removal().remove(repo: repo)
        XCTAssertTrue(rig.exists(hook))
    }

    /// Nothing is half removed: the hooks come first, and the rest waits for them.
    func testARemoveThatCannotReadTheHooksChangesNothing() async throws {
        try FileManager.default.removeItem(at: repo.appendingPathComponent(".git"))
        try writeAgentsSection()
        let before = rig.tree(repo)
        let planned = await removal().plannedChanges(repo: repo)
        XCTAssertEqual(planned, ["This folder is not in a git repository."])
        do {
            try await removal().remove(repo: repo)
            XCTFail("expected it to fail")
        } catch { XCTAssertEqual(error as? HookError, .notARepository) }
        XCTAssertEqual(rig.tree(repo), before)
    }

    /// After a relaunch with no routing dependencies there is no controller, but the record still
    /// names the claims; Turn Off must still give them back and end the swarm.
    func testTurnOffWorksWithoutAController() async {
        let rig = SwarmRig()
        let a = rig.agent("BlueLake", state: .working, task: "fx-1")
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
        rig.store.save([rig.record(state: .running, agents: [a])])
        let service = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: nil,
                                   host: rig.host, registry: RoutingCapabilityRegistry([]), clock: nil, now: { rig.now })
        XCTAssertNil(service.newestRecord(project: SwarmFixtures.project).flatMap { service.controller(id: $0.id) })
        let reopened = await service.turnOff(project: SwarmFixtures.project)
        XCTAssertEqual(reopened, ["fx-1"])
        XCTAssertEqual(service.newestRecord(project: SwarmFixtures.project)?.state, .stopped)
        XCTAssertEqual(rig.store.load().first?.state, .stopped, "and a later relaunch does not bring it back")
    }

    /// Probed: `br agents --remove --force` backs AGENTS.md up to AGENTS.md.bak and leaves it in
    /// the user's repo. A backup FD's own removal created is FD's to clean up.
    func testBrAgentsRemovalLeavesNoBackupBehind() async throws {
        try writeAgentsSection()
        let done = try await removal(BrAgentsRemoveStub()).remove(repo: repo).done
        XCTAssertTrue(done.contains("agents"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.appendingPathComponent("AGENTS.md.bak").path))
    }

    func testABackupThatWasAlreadyThereIsLeftAlone() async throws {
        try writeAgentsSection()
        try "mine".write(to: repo.appendingPathComponent("AGENTS.md.bak"), atomically: true, encoding: .utf8)
        let done = try await removal(BrAgentsRemoveStub()).remove(repo: repo).done
        XCTAssertTrue(done.contains("agents"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: repo.appendingPathComponent("AGENTS.md.bak").path))
    }

    private func writeAgentsSection(_ mine: String = "# Mine\n\n") throws {
        let section = FlightControlRepoRemoval.agentsSectionStart + "\nUse br.\n"
            + (FlightControlRepoRemoval.agentsSectionEnd.map { $0 + "\n" } ?? "")
        try (mine + section).write(to: repo.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
    }
}

/// `br agents --remove --force` as probed: AGENTS.md is copied to AGENTS.md.bak, then the section
/// is removed. Every other command is "not found".
private final class BrAgentsRemoveStub: FlywheelProcessRunner, @unchecked Sendable {
    func run(_ executable: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
        guard executable == "br", args == ["agents", "--remove", "--force"], let cwd else { return ("", 127) }
        let agents = URL(fileURLWithPath: cwd).appendingPathComponent("AGENTS.md")
        let text = try String(contentsOf: agents, encoding: .utf8)
        try text.write(to: URL(fileURLWithPath: cwd).appendingPathComponent("AGENTS.md.bak"), atomically: true, encoding: .utf8)
        try "# Mine\n".write(to: agents, atomically: true, encoding: .utf8)
        return ("", 0)
    }
}

/// Every command succeeds with no output.
private final class AlwaysSucceeds: FlywheelProcessRunner, @unchecked Sendable {
    func run(_ executable: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) { ("", 0) }
}
