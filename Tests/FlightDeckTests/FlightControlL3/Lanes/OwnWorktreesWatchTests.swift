import IntakeKit
import XCTest
@testable import FlightDeck

/// A project whose agents already use worktrees of their own: how that is found out, on real repositories, and
/// what it changes for a second intake, for one that has its branch, and for what an agent is told.
@MainActor
final class OwnWorktreesWatchTests: XCTestCase {
    private var r: LaneRig!

    override func setUp() async throws {
        r = try LaneRig()
        try await r.start()
    }
    override func tearDown() async throws {
        await r.settle()
        r.remove()
    }

    private func look() async -> Bool? {
        let environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        return await OwnWorktreesLook(runner: r.runner, environment: { environment }).run(r.project)
    }

    // MARK: B1, the detection

    func testRecentWorktreesThatNameTasksAreDetected() async throws {
        try await r.giveWorktrees(["fd-1", "fd-2"])
        r.runner.forget()
        let found = await look()
        XCTAssertEqual(found, true)
        XCTAssertEqual(r.runner.calls.map { $0.prefix(2).joined(separator: " ") }, ["worktree list", "rev-list --no-walk"], "however many worktrees there are")
    }

    func testOldWorktreesAreLeftovers() async throws {
        try await r.giveWorktrees(["fd-1", "fd-2"], days: 8)
        let old = await look()
        XCTAssertEqual(old, false)
        // What git's housekeeping does to all of them at once.
        for task in ["fd-1", "fd-2"] {
            let notes = URL(fileURLWithPath: r.project + "/.git/worktrees/\(task)")
            for file in ["logs/HEAD", "index", "HEAD"] {
                try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: notes.appendingPathComponent(file).path)
            }
        }
        let touched = await look()
        XCTAssertEqual(touched, false)
        try r.writeStore(["fd-1", "fd-2"])
        try await r.commit("again", in: r.project + "/.worktrees/fd-1")
        let one = await look()
        XCTAssertEqual(one, false, "one of them is in use")
        try await r.commit("again", in: r.project + "/.worktrees/fd-2")
        let both = await look()
        XCTAssertEqual(both, true)
    }

    func testFlightDecksOwnWorktreesDoNotCount() async throws {
        for (index, name) in ["fix-fd-1", "fix-fd-2"].enumerated() {
            try await r.git("worktree", "add", "-q", r.project + ".fc/\(name)", "-b", "fc/\(name)", in: r.project)
            try await r.commit("c\(index)", in: r.project + ".fc/\(name)")
        }
        try await r.git("worktree", "add", "-q", "--detach", r.project + ".fc/_landing", in: r.project)
        try r.writeStore(["fd-1", "fd-2"])
        let found = await look()
        XCTAssertEqual(found, false)
    }

    func testWorktreesThatNameNoTaskDoNotCount() async throws {
        try await r.giveWorktrees(["spike", "review"])
        try r.writeStore(["fd-1", "fd-2"])
        let found = await look()
        XCTAssertEqual(found, false)
        try FileManager.default.removeItem(atPath: r.project + "/.beads")
        let without = await look()
        XCTAssertEqual(without, false, "no task store")
    }

    func testAProjectWithoutWorktreesAsksNoGit() async throws {
        try r.writeStore(["fd-1", "fd-2"])
        r.runner.forget()
        let found = await look()
        XCTAssertEqual(found, false)
        XCTAssertEqual(r.runner.calls, [])
    }

    func testALookChangesNothing() async throws {
        try await r.giveWorktrees(["fd-1", "fd-2"])
        func state() throws -> [String: Date] {
            var state: [String: Date] = [:]
            let files = try XCTUnwrap(FileManager.default.enumerator(at: URL(fileURLWithPath: r.project), includingPropertiesForKeys: [.contentModificationDateKey]))
            for case let file as URL in files { state[file.path] = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
            return state
        }
        let before = try state()
        _ = await look()
        XCTAssertEqual(try state(), before)
    }

    func testWhatIsNoRepositoryIsNotKnown() async {
        let environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        let found = await OwnWorktreesLook(runner: r.runner, environment: { environment }).run(r.root.path + "/home")
        XCTAssertNil(found)
    }

    // MARK: The answers in memory

    private final class Git: @unchecked Sendable {
        private let lock = NSLock()
        private var answer: Bool?, isHeld = false, count = 0
        var asked: Int { lock.withLock { count } }
        func says(_ answer: Bool?) { lock.withLock { self.answer = answer } }
        func hold(_ isHeld: Bool) { lock.withLock { self.isHeld = isHeld } }
        func ask() async -> Bool? {
            lock.withLock { count += 1 }
            while lock.withLock({ isHeld }) { try? await Task.sleep(nanoseconds: 2_000_000) }
            return lock.withLock { answer }
        }
    }

    func testGitIsAskedSeldom() async {
        let git = Git(), clock = SwarmRig()
        git.says(true)
        let watch = OwnWorktreesWatch(look: { _ in await git.ask() }, now: { clock.now })
        XCTAssertNil(watch.isDetected("/p"))
        XCTAssertEqual(git.asked, 0, "a question from memory asks nobody")
        async let first = watch.look("/p"), second = watch.look("/p/")
        let both = await [first, second]
        XCTAssertEqual(both, [true, true])
        XCTAssertEqual(git.asked, 1, "two that ask at once, by two spellings")
        XCTAssertEqual(watch.isDetected("/p"), true)
        git.says(false)
        clock.now += OwnWorktreesWatch.keeps - 1
        let same = await watch.look("/p")
        XCTAssertTrue(same)
        clock.now += 2
        let now = await watch.look("/p")
        XCTAssertFalse(now)
        XCTAssertEqual(git.asked, 2)
        // Git fails: what was known stands.
        git.says(nil)
        clock.now += OwnWorktreesWatch.keeps
        await watch.look("/p")
        XCTAssertEqual(watch.isDetected("/p"), false)
        let unknown = await watch.look("/other")
        XCTAssertFalse(unknown, "not detected is the safe side")
        XCTAssertNil(watch.isDetected("/other"))
    }

    /// An agent's prompt waits for this.
    func testAGitThatHangsIsWaitedForOnce() async {
        let git = Git(), clock = SwarmRig()
        git.says(true)
        git.hold(true)
        let watch = OwnWorktreesWatch(look: { _ in await git.ask() }, patience: .milliseconds(50), now: { clock.now })
        let late = await watch.look("/p")
        XCTAssertFalse(late)
        let start = ContinuousClock.now
        for _ in 0..<100 { await watch.look("/p") }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
        XCTAssertEqual(git.asked, 1)
        git.hold(false)
        for _ in 0..<2_000 where watch.isDetected("/p") != true { try? await Task.sleep(nanoseconds: 2_000_000) }
        let there = await watch.look("/p")
        XCTAssertTrue(there)
    }

    /// A window that changes its state cancels what its views ask. Nobody has waited in vain then.
    func testALookThatWasCancelledIsNotAnAnswer() async throws {
        let git = Git(), clock = SwarmRig()
        git.says(true)
        git.hold(true)
        let watch = OwnWorktreesWatch(look: { _ in await git.ask() }, now: { clock.now })
        let view = Task { await watch.look("/p") }
        while git.asked == 0 { try await Task.sleep(nanoseconds: 2_000_000) }
        view.cancel()
        _ = await view.value
        XCTAssertNil(watch.isDetected("/p"))
        let launch = Task { await watch.look("/p") }
        try await Task.sleep(nanoseconds: 50_000_000)
        git.hold(false)
        let found = await launch.value
        XCTAssertTrue(found, "it waited for the same git")
        XCTAssertEqual(git.asked, 1)
    }

    // MARK: B2 to B4, the intakes

    private let note = "this project's agents already use their own worktrees"

    /// Set up and approved for branches: only the detection stands in the way.
    func testASecondIntakeSharesMainAndSaysWhy() async throws {
        try await r.giveWorktrees(["fd-1", "fd-2"])
        let (a, b) = try await r.two()
        XCTAssertNil(try r.swarm(a).laneNote)
        XCTAssertEqual(try r.swarm(b).lane, .main)
        XCTAssertEqual(try r.swarm(b).laneNote, note)
        XCTAssertEqual(r.claimed, ["a1", "b1"], "it works beside the first one")
        XCTAssertEqual(LaneCard(.init(record: try r.swarm(b)), now: r.rig.now).lines.map(\.text), ["Shares main: \(note)"])
        XCTAssertEqual(r.service.laneChoice(project: r.project, intake: UUID()), .main(note: note), "what the release bar says of a third one")
        XCTAssertFalse(r.exists(r.project + ".fc"))
        let branches = try await r.git("branch", "--list", "fc/*", in: r.project)
        XCTAssertEqual(branches, "")
    }

    func testSetUpAnywayGivesTheSecondIntakeItsBranchAlsoAfterARestart() async throws {
        try await r.giveWorktrees(["fd-1", "fd-2"])
        r.usesBranchesAnyway = true
        let (_, b) = try await r.two()
        XCTAssertNotNil(try r.swarm(b).laneRef)
        XCTAssertTrue(r.exists(try r.swarm(b).checkout))
        r.relaunch()
        await r.pass()
        let c = r.release(["c1"], title: "Third")
        await r.pass()
        await r.pass()
        XCTAssertNotNil(try r.swarm(c).laneRef)
        XCTAssertEqual(r.service.ownWorktrees?.isDetected(r.project), true)
    }

    func testABranchThatExistsGoesOnAndLandsInAProjectThatBecomesDetected() async throws {
        let (_, b) = try await r.two(["a1"], ["b1", "b2"])
        let lane = try r.swarm(b)
        XCTAssertNotNil(lane.laneRef)
        try await r.giveWorktrees(["fd-1", "fd-2"])
        r.rig.now += OwnWorktreesWatch.keeps
        let c = r.release(["c1"], title: "Third")
        await r.pass()
        await r.pass()
        XCTAssertEqual(try r.swarm(c).laneNote, note, "new ones share main")

        XCTAssertEqual(try r.swarm(b).laneRef, lane.laneRef)
        XCTAssertEqual(try r.swarm(b).state, .running)
        let git = LandingGit(runner: r.runner, environment: { ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") } })
        try await r.commit("b1", in: lane.checkout)
        try await r.commit("b2", in: lane.checkout)
        r.close("b1"); r.close("b2")
        await r.observe()
        await r.pass()
        XCTAssertEqual(try r.swarm(b).hold, .lastWave, "it waits for its landing")
        let landed = await git.land(lane.laneRef!.branch, branch: "main", checkout: r.project)
        XCTAssertEqual(landed, .landed)
        r.rig.now += 60
        await r.tick()
        XCTAssertEqual(try r.swarm(b).stopCause, .finished)
        XCTAssertTrue(r.exists(r.project + "/b2.swift"))
        XCTAssertFalse(r.exists(lane.checkout), "its folder is removed as ever")
        XCTAssertTrue(r.exists(r.project + "/.worktrees/fd-1"), "and the agents' own are nobody's business")
    }

    // MARK: B5, what the agents are told

    private let mainOnly = "Flight Deck's file locks cover the main checkout only"
    private let everyFile = "Flight Deck locks each file when you first edit it"

    /// The first intake too: what it is told has to be true without a second one.
    func testTheAgentsOfADetectedProjectAreToldWhatTheLocksCover() async throws {
        try await r.giveWorktrees(["fd-1", "fd-2"])
        _ = r.release(["a1"], title: "Search")
        await r.pass()
        let prompt = try XCTUnwrap(r.rig.launcher.delivered.first?.prompt)
        XCTAssertTrue(prompt.contains(mainOnly), prompt)
        XCTAssertFalse(prompt.contains(everyFile), prompt)
    }

    func testTheAgentsOfALaneAreToldWhatIsTrueThere() async throws {
        try await r.giveWorktrees(["fd-1", "fd-2"])
        r.usesBranchesAnyway = true
        _ = try await r.two()
        XCTAssertEqual(r.rig.launcher.delivered.map { $0.prompt.contains(mainOnly) }, [true, false])
        XCTAssertEqual(r.rig.launcher.delivered.map { $0.prompt.contains(everyFile) }, [false, true])
    }

    func testOthersAreToldWhatTheyWereToldBefore() async throws {
        _ = try await r.two()
        XCTAssertEqual(r.rig.launcher.delivered.map { $0.prompt.contains(everyFile) }, [true, true])
    }

    // MARK: A hand-off

    func testAHandOffFindsTheOldAgentsWorktree() async throws {
        try await r.giveWorktrees(["fd-1", "fd-2", "fd-2.1"])
        try await r.git("worktree", "add", "-q", "--detach", r.project + "/.worktrees/review-fd-1", in: r.project)
        let watch = try XCTUnwrap(r.service.ownWorktrees), folder = try XCTUnwrap(CheckoutPath.real(r.project)) + "/.worktrees/" // as git spells it
        let one = await watch.folders(of: "fd-1", in: r.project)
        XCTAssertEqual(one, [folder + "fd-1", folder + "review-fd-1"])
        try await r.git("worktree", "add", "-q", "--detach", folder + "try-fd-1", in: r.project)
        let late = try await SystemCommandRunner().run(
            executable: "git", arguments: ["commit", "-q", "--allow-empty", "-m", "later"], cwd: URL(fileURLWithPath: folder + "try-fd-1"),
            environment: ["PATH": "/usr/bin:/bin", "HOME": r.root.path + "/home", "GIT_CONFIG_NOSYSTEM": "1",
                          "GIT_COMMITTER_DATE": "\(Int(Date().timeIntervalSince1970) + 60) +0000"], processGroup: false, onSpawn: nil)
        XCTAssertEqual(late.exitCode, 0, late.stderr)
        let newest = await watch.folders(of: "fd-1", in: r.project)
        XCTAssertEqual(newest, [folder + "fd-1", folder + "try-fd-1", folder + "review-fd-1"])
        let two = await watch.folders(of: "fd-2", in: r.project)
        XCTAssertEqual(two, [folder + "fd-2"], "not that of its part")
        let none = await watch.folders(of: "fd-3", in: r.project)
        XCTAssertEqual(none, [])
        // Made since the answer about the project, which is ten minutes old at most.
        try await r.git("worktree", "add", "-q", folder + "fd-3", "-b", "task/fd-3", in: r.project)
        let new = await watch.folders(of: "fd-3", in: r.project)
        XCTAssertEqual(new, [folder + "fd-3"])
    }

    func testAHandOffElsewhereAsksForNoWorktree() async throws {
        try await r.git("worktree", "add", "-q", r.project + "/.worktrees/fd-1", "-b", "task/fd-1", in: r.project)
        let watch = try XCTUnwrap(r.service.ownWorktrees)
        let found = await watch.folders(of: "fd-1", in: r.project)
        XCTAssertNil(found, "one worktree is no habit")
    }

    // MARK: The app's own way to a launch

#if canImport(AppKit)
    /// Every launch goes through the sheet's model, also the reconciler's and the phone's.
    func testALaunchLooksFirstAndOnlyBesideAnotherSwarm() async throws {
        let git = Git(), rig = SwarmRig()
        git.says(true)
        let service = SwarmService(store: rig.store, backend: rig.backend, launcher: rig.launcher, spawner: nil, host: rig.host,
                                   registry: RoutingCapabilityRegistry([]), clock: nil, now: { rig.now })
        service.dependencies = SwarmDependencies(makeRouter: { [router = rig.router] in router }, kinds: rig.kinds, allocator: rig.allocator, capacity: rig.capacity)
        let watch = OwnWorktreesWatch(look: { _ in await git.ask() }, now: { rig.now })
        service.ownWorktrees = watch
        service.laneKeeper = LaneKeeper(worktrees: LaneWorktree(), git: LandingGit(), settings: { _ in .ready(LaneSettings(gate: "true")) },
                                        setup: FakeLaneSetup().setup, laneStarted: { _ in }, hasOwnWorktrees: { watch.holdsBack($0, nil) })
        rig.backend.statuses["t"] = TaskStatusReading(status: "open", assignee: nil)
        func launch(_ tasks: [String]) async throws -> SwarmRecord {
            let model = LaunchSheetModel(request: SwarmLaunchRequest(project: SwarmFixtures.project, filter: .intake(id: UUID(), tasks: tasks), title: "p"),
                                         backend: rig.backend, service: service, registry: RoutingCapabilityRegistry([]), now: { rig.now })
            let record = await model.launch()
            return try XCTUnwrap(record)
        }
        let first = try await launch(["t"])
        XCTAssertNil(first.laneNote)
        XCTAssertEqual(git.asked, 0)
        let second = try await launch(["t"])
        XCTAssertEqual(second.laneNote, note)
        XCTAssertEqual(git.asked, 1)
        await service.settle()
        XCTAssertNotEqual(service.record(id: first.id)?.state, .stopped, "it was there to share main with")

        // The others end while git is asked: then this one has main to itself, and there is nothing to explain.
        rig.now += OwnWorktreesWatch.keeps
        git.hold(true)
        async let third = launch(["t"])
        while git.asked < 2 { try await Task.sleep(nanoseconds: 2_000_000) }
        for swarm in [first, second] { service.stop(swarm: swarm.id) }
        git.hold(false)
        let alone = try await third
        XCTAssertEqual(alone.lane, .main)
        XCTAssertNil(alone.laneNote)
        await service.settle()
    }
#endif
}
