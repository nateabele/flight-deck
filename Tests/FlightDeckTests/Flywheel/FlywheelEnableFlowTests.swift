import IntakeKit
import XCTest
@testable import FlightDeck

/// Task 8: the opt-in flow — `SessionStore.enableFlywheel(for:)`, the
/// `flywheelSuggestion(for:)` cache it and the context-menu item read, and the probe-on-add
/// choke point (`insertSession`'s new-repo branch) that populates it. The SwiftUI menu item
/// and confirmation dialog themselves are exercised by the Task 9 smoke test, not here.
@MainActor
final class FlywheelEnableFlowTests: XCTestCase {
    private struct FakeRunner: FlywheelProcessRunner {
        func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) { ("", 0) }
    }

    /// `setupFlywheel`'s bootstrap (`FlywheelSetup.initialize`) shells out to real `br`
    /// commands that create `.beads/` and `AGENTS.md` — this fake simulates just enough of
    /// that so `testSetupFlywheelOnPlainRepo...` below can assert on the filesystem the way
    /// `FlywheelInitializeTests` does.
    private struct BootstrappingFakeRunner: FlywheelProcessRunner {
        var failingArgv: [String]?

        func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
            if let failingArgv, ([exe] + args).starts(with: failingArgv) { return ("boom", 1) }
            if args.first == "init", let cwd {
                try? FileManager.default.createDirectory(
                    at: URL(fileURLWithPath: cwd).appendingPathComponent(".beads"), withIntermediateDirectories: true
                )
            }
            return ("", 0)
        }
    }

    private final class SpyReporter: AgentLaunchFailureReporting {
        var reported: [AgentLaunchError] = []
        func report(_ error: AgentLaunchError) { reported.append(error) }
    }

    private final class StubProvider: SurfaceProvider {
        func makeSurface(_ config: Ghostty.SurfaceConfiguration) -> Ghostty.SurfaceView? { nil }
        func tick() {}
        var defaultFontSize: Float { 12 }
    }

    private var reporter = SpyReporter()
    private var retainedProviders: [StubProvider] = []
    private var rigs: [HookRig] = []

    override func tearDownWithError() throws { rigs.forEach { $0.cleanUp() } }

    /// A real repository; with `.beads/`, so it reads as a flywheel project, unless `tasks` is false.
    private func rig(tasks: Bool = true) throws -> HookRig {
        let rig = try HookRig()
        rigs.append(rig)
        if tasks { try FileManager.default.createDirectory(at: rig.repo.appendingPathComponent(".beads"), withIntermediateDirectories: true) }
        return rig
    }

    private func makeStore(_ rig: HookRig, runner: FlywheelProcessRunner = FakeRunner()) -> SessionStore {
        let provider = StubProvider()
        retainedProviders.append(provider)
        let store = SessionStore(
            provider: provider, persistence: nil, preferences: PreferencesStore(persistence: nil),
            flywheelSetup: rig.setup(runner), flywheelObserveReads: FlywheelReadCommands(runner: FakeRunner())
        )
        store.launchFailureReporter = reporter
        store.transcriptsRootOverride = rig.root.appendingPathComponent("transcripts")
        store.codexIndexURLOverride = rig.root.appendingPathComponent("session_index.jsonl")
        return store
    }

    private func isOn(_ store: SessionStore, _ rig: HookRig) -> Bool {
        store.preferences?.projectSettings(rig.repo.path).flywheelEnabled == true
    }

    func testEnableFlywheelSetsFlagOnSuccess() async throws {
        let rig = try rig()
        let store = makeStore(rig)
        let failure = await store.enableFlywheel(for: rig.repo)
        XCTAssertNil(failure)
        XCTAssertTrue(isOn(store, rig))
        XCTAssertTrue(rig.hooks().status().guardInstalled)
        XCTAssertTrue(reporter.reported.isEmpty)
    }

    func testARefusalIsShownInWordsAndLeavesFlagUnset() async throws {
        let rig = try rig()
        try rig.refuseHooks()
        let store = makeStore(rig)
        let failure = await store.enableFlywheel(for: rig.repo)
        XCTAssertEqual(failure, HookRig.refusal)
        XCTAssertFalse(isOn(store, rig))
        XCTAssertEqual(reporter.reported, [.flightControl(what: "Could not turn on Flight Control.", why: HookRig.refusal)])
        XCTAssertEqual(reporter.reported.first?.errorDescription, HookRig.refusal)
    }

    func testProbeOnAddPopulatesSuggestionForFlywheelProject() throws {
        let flywheel = try rig(), plain = try rig(tasks: false)
        let store = makeStore(flywheel)

        _ = store.addProject(at: flywheel.repo)
        _ = store.addProject(at: plain.repo)

        XCTAssertNotNil(store.flywheelSuggestion(for: flywheel.repo))
        XCTAssertNil(store.flywheelSuggestion(for: plain.repo))
    }

    /// `setupFlywheel` — the "Set Up Flight Control…" menu item's target for a plain repo.
    /// Bootstraps it via `FlywheelSetup.initialize`, then runs the same guard/hook install
    /// `enableFlywheel` does, then flips the flag — all three should be visible afterward.
    func testSetupFlywheelOnPlainRepoBootstrapsAndEnables() async throws {
        let rig = try rig(tasks: false)
        let store = makeStore(rig, runner: BootstrappingFakeRunner())

        await store.setupFlywheel(for: rig.repo)

        XCTAssertTrue(rig.exists(rig.repo.appendingPathComponent(".beads")))
        XCTAssertTrue(rig.hooks().status().guardInstalled)
        XCTAssertTrue(rig.exists(rig.taskSync))
        XCTAssertTrue(isOn(store, rig))
        XCTAssertTrue(reporter.reported.isEmpty)
    }

    func testSetupFlywheelFailureLeavesFlagUnsetAndUninitialized() async throws {
        let rig = try rig(tasks: false)
        let store = makeStore(rig, runner: BootstrappingFakeRunner(failingArgv: ["br", "init"]))

        await store.setupFlywheel(for: rig.repo)

        XCTAssertFalse(rig.exists(rig.repo.appendingPathComponent(".beads")))
        XCTAssertFalse(isOn(store, rig))
        XCTAssertEqual(reporter.reported.count, 1)
    }

    func testARefusedSetupIsShownInWords() async throws {
        let rig = try rig(tasks: false)
        try rig.refuseHooks()
        let store = makeStore(rig, runner: BootstrappingFakeRunner())
        await store.setupFlywheel(for: rig.repo)
        XCTAssertFalse(rig.exists(rig.repo.appendingPathComponent(".beads")))
        XCTAssertEqual(reporter.reported, [.flightControl(what: "Could not set up Flight Control.", why: HookRig.refusal)])
    }

    func testRemoveTakesTheHooksOut() async throws {
        let rig = try rig()
        let before = rig.tree(rig.gitHooks)
        let store = makeStore(rig)
        await store.enableFlywheel(for: rig.repo)
        XCTAssertNotEqual(rig.tree(rig.gitHooks), before)
        _ = await store.turnOffFlightControl(project: rig.repo.path)
        await store.removeFlightControl(from: rig.repo)
        XCTAssertEqual(rig.tree(rig.gitHooks), before)
        XCTAssertTrue(reporter.reported.isEmpty)
    }

    func testARemoveThatFailsIsShown() async throws {
        let rig = try rig()
        let store = makeStore(rig)
        try FileManager.default.removeItem(at: rig.repo.appendingPathComponent(".git"))
        await store.removeFlightControl(from: rig.repo)
        XCTAssertEqual(reporter.reported, [.flightControl(what: "Could not remove Flight Control.",
                                                          why: "This folder is not in a git repository.")])
    }

    // MARK: Projects that share a repository, and so its hooks

    private let section = "\(FlightControlRepoRemoval.agentsSectionStart)\nUse br.\n\(FlightControlRepoRemoval.agentsSectionEnd ?? "")\n"

    /// A linked worktree of `rig`'s repository, as a project with Flight Control's section in AGENTS.md.
    private func worktree(_ rig: HookRig) throws -> URL {
        let tree = rig.root.appendingPathComponent("side tree")
        try rig.git("worktree", "add", "-q", "-b", "side", tree.path)
        try FileManager.default.createDirectory(at: tree.appendingPathComponent(".beads"), withIntermediateDirectories: true)
        try section.write(to: tree.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        return tree
    }
    private func hasSection(_ project: URL) -> Bool {
        (try? String(contentsOf: project.appendingPathComponent("AGENTS.md"), encoding: .utf8))?.contains(FlightControlRepoRemoval.agentsSectionStart) == true
    }
    private let kept = "Keep the commit hooks: they are shared with my repo, where Flight Control is on"

    func testRemoveInAWorktreeKeepsTheHooksOfAMainCheckoutThatIsOn() async throws {
        let rig = try rig(), store = makeStore(rig)
        let tree = try worktree(rig)
        await store.enableFlywheel(for: rig.repo)
        let before = rig.tree(rig.gitHooks)

        let planned = await store.flightControlRemoval.plannedChanges(repo: tree)
        XCTAssertEqual(planned, [kept, "Remove the task-tracker section from AGENTS.md", "Keep the task data in the repo"])
        await store.removeFlightControl(from: tree, confirmed: planned)

        XCTAssertEqual(rig.tree(rig.gitHooks), before)
        XCTAssertFalse(hasSection(tree), "the rest is done")
        XCTAssertEqual(reporter.reported, [], "the dialog said so already")

        // Once it is off there too, they go.
        _ = await store.turnOffFlightControl(project: rig.repo.path)
        await store.removeFlightControl(from: tree)
        XCTAssertFalse(rig.hooks().status().guardInstalled)
    }

    func testRemoveInTheMainCheckoutKeepsTheHooksOfAFolderInItThatIsOn() async throws {
        let rig = try rig(), store = makeStore(rig)
        let part = rig.repo.appendingPathComponent("part")
        try FileManager.default.createDirectory(at: part.appendingPathComponent(".beads"), withIntermediateDirectories: true)
        await store.enableFlywheel(for: part)
        let planned = await store.flightControlRemoval.plannedChanges(repo: rig.repo)
        XCTAssertEqual(planned, ["Keep the commit hooks: they are shared with part, where Flight Control is on", "Keep the task data in the repo"])
        await store.removeFlightControl(from: rig.repo, confirmed: planned)
        XCTAssertTrue(rig.hooks().status().guardInstalled)
    }

    func testAProjectInAnotherRepositoryIsNoReasonToKeepTheHooks() async throws {
        let rig = try rig(), other = try self.rig(), store = makeStore(rig)
        await store.enableFlywheel(for: other.repo)
        await store.enableFlywheel(for: rig.repo)
        _ = await store.turnOffFlightControl(project: rig.repo.path)
        await store.removeFlightControl(from: rig.repo)
        XCTAssertFalse(rig.hooks().status().guardInstalled)
        XCTAssertTrue(other.hooks().status().guardInstalled)
    }

    /// Starts `first`, starts `second` while `first` waits for git, and lets both finish.
    private func at(_ rig: HookRig, _ first: @escaping @MainActor () async -> Void, then second: @escaping @MainActor () async -> Void) async throws {
        var other: Task<Void, Never>?
        try rig.closeGate()
        let task = Task { @MainActor in await first() }
        let end = Date().addingTimeInterval(20)
        while !rig.isAtGate, Date() < end { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(rig.isAtGate, "it never read the hooks")
        other = Task { @MainActor in await second() }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(rig.atTheGate, 1, "the second waits its turn")
        rig.openGate()
        await task.value
        await other?.value
    }

    /// Turned on while Remove, elsewhere in the same repository, is still at work: on must mean guarded.
    func testTurningOnWhileASlowRemoveWaits() async throws {
        let rig = try rig(), store = makeStore(rig)
        let tree = try worktree(rig)
        _ = try await rig.setup(FakeRunner()).enable(repo: rig.repo)
        try await at(rig, { await store.removeFlightControl(from: tree) }, then: { await store.enableFlywheel(for: rig.repo) })
        XCTAssertTrue(isOn(store, rig))
        XCTAssertTrue(rig.hooks().status().guardInstalled)
        XCTAssertEqual(reporter.reported, [])
    }

    /// Asked to remove while it is being turned on elsewhere: the dialog could not have said so.
    func testRemoveWhileASlowEnableWaitsKeepsTheHooksAndSaysSo() async throws {
        let rig = try rig(), store = makeStore(rig)
        let tree = try worktree(rig)
        try await at(rig, { await store.enableFlywheel(for: rig.repo) },
                     then: { await store.removeFlightControl(from: tree, confirmed: ["Uninstall the commit guard"]) })
        XCTAssertTrue(isOn(store, rig))
        XCTAssertTrue(rig.hooks().status().guardInstalled)
        XCTAssertEqual(reporter.reported, [.flightControl(what: "Flight Control was removed, but not its hooks.", why: kept + ".")])
    }

    func testRemoveOfAProjectThatHasJustBeenTurnedOnRemovesNothing() async throws {
        let rig = try rig(), store = makeStore(rig)
        try section.write(to: rig.repo.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        try await at(rig, { await store.enableFlywheel(for: rig.repo) }, then: { await store.removeFlightControl(from: rig.repo) })
        XCTAssertTrue(isOn(store, rig))
        XCTAssertTrue(rig.hooks().status().guardInstalled)
        XCTAssertTrue(hasSection(rig.repo))
        XCTAssertEqual(reporter.reported, [.flightControl(what: "Could not remove Flight Control.",
                                                          why: "Flight Control is on in this project. Turn it off, then try again. Nothing was changed.")])
    }

    func testEnablePressedTwice() async throws {
        let rig = try rig(), store = makeStore(rig)
        var failures: [String?] = []
        try await at(rig, { failures.append(await store.enableFlywheel(for: rig.repo)) },
                     then: { failures.append(await store.enableFlywheel(for: rig.repo)) })
        XCTAssertEqual(failures, [nil, nil])
        XCTAssertEqual(reporter.reported, [])
        XCTAssertTrue(isOn(store, rig))
        XCTAssertTrue(rig.hooks().status().guardInstalled)
    }

    func testSetUpPressedTwice() async throws {
        let rig = try rig(tasks: false), store = makeStore(rig, runner: BootstrappingFakeRunner())
        var failures: [String?] = []
        try await at(rig, { failures.append(await store.setupFlywheel(for: rig.repo)) },
                     then: { failures.append(await store.setupFlywheel(for: rig.repo)) })
        XCTAssertEqual(failures, [nil, nil])
        XCTAssertEqual(reporter.reported, [])
        XCTAssertTrue(rig.hooks().status().guardInstalled)
    }

    func testRemovePressedTwice() async throws {
        let rig = try rig(), store = makeStore(rig)
        _ = try await rig.setup(FakeRunner()).enable(repo: rig.repo)
        try await at(rig, { await store.removeFlightControl(from: rig.repo) }, then: { await store.removeFlightControl(from: rig.repo) })
        XCTAssertEqual(reporter.reported, [])
        XCTAssertFalse(rig.hooks().status().guardInstalled)
    }

    // MARK: The window stays usable

    /// Runs `work` while git waits for the main actor to do something else. If `work` held the main
    /// actor, that git would be stopped after 2 seconds, and `work` would fail.
    private func whileGitWaits(_ rig: HookRig, _ work: @escaping @MainActor () async -> Void) async throws {
        try rig.closeGate()
        let task = Task { @MainActor in await work() }
        let end = Date().addingTimeInterval(20)
        while !rig.isAtGate, Date() < end { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(rig.isAtGate, "it never ran git")
        rig.openGate()
        await task.value
    }

    func testEnableDoesNotHoldTheMainActor() async throws {
        let rig = try rig()
        let store = makeStore(rig)
        try await whileGitWaits(rig) { await store.enableFlywheel(for: rig.repo) }
        XCTAssertTrue(isOn(store, rig))
        XCTAssertTrue(reporter.reported.isEmpty, "\(reporter.reported)")
    }

    func testSetUpDoesNotHoldTheMainActor() async throws {
        let rig = try rig(tasks: false)
        let store = makeStore(rig, runner: BootstrappingFakeRunner())
        try await whileGitWaits(rig) { await store.setupFlywheel(for: rig.repo) }
        XCTAssertTrue(isOn(store, rig))
        XCTAssertTrue(reporter.reported.isEmpty, "\(reporter.reported)")
    }

    func testRemoveDoesNotHoldTheMainActor() async throws {
        let rig = try rig()
        let store = makeStore(rig)
        await store.enableFlywheel(for: rig.repo)
        _ = await store.turnOffFlightControl(project: rig.repo.path)
        try await whileGitWaits(rig) { await store.removeFlightControl(from: rig.repo) }
        XCTAssertFalse(rig.hooks().status().guardInstalled)
        XCTAssertTrue(reporter.reported.isEmpty, "\(reporter.reported)")
    }

    func testListingWhatRemoveDoesDoesNotHoldTheMainActor() async throws {
        let rig = try rig()
        _ = try await rig.setup(FakeRunner()).enable(repo: rig.repo)
        var lines: [String] = []
        try await whileGitWaits(rig) {
            lines = await FlightControlRepoRemoval(runner: FakeRunner(), hooks: { rig.hooks(at: $0) }).plannedChanges(repo: rig.repo)
        }
        XCTAssertEqual(lines.first, "Uninstall the commit guard")
    }

    func testTheProbeDoesNotHoldTheMainActor() async throws {
        let rig = try rig()
        _ = try await rig.setup(FakeRunner()).enable(repo: rig.repo)
        var status: FlywheelStatus?
        try await whileGitWaits(rig) { status = await FlywheelProjectProbe.status(of: rig.repo, hooks: { rig.hooks(at: $0) }) }
        XCTAssertEqual(status?.guardInstalled, true)
    }
}
