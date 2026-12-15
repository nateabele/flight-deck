import IntakeKit
import XCTest
@testable import FlightDeck

/// A second intake works on a branch of its own. Two promises: a project with one intake, or one that is
/// not set up for branches, is as it was; and no lane's work is lost or left waiting for nobody.
@MainActor
final class SwarmLaneTests: XCTestCase {
    private var r: LaneRig!

    override func setUp() async throws {
        r = try LaneRig()
        try await r.start()
    }
    override func tearDown() async throws {
        await r.settle()
        r.remove()
    }

    private func stop(_ swarm: SwarmRecord) async {
        r.service.stop(swarm: swarm.id)
        await r.settle()
    }

    /// The person's Run Tasks.
    private func run(_ intake: ReleasedIntakeRef, _ tasks: [String]) async throws -> SwarmRecord {
        let record = try XCTUnwrap(r.service.launch(project: r.project, cap: 2, poolCaps: [:], filter: .intake(id: intake.id, tasks: tasks)))
        await r.settle()
        return try XCTUnwrap(r.service.record(id: record.id))
    }

    /// Ends a task as its agent does: it commits, then closes, and Observe sees it.
    private func finish(_ task: String, in swarm: SwarmRecord) async throws {
        try await r.commit(task, in: swarm.checkout)
        r.close(task)
        await r.observe()
    }

    // MARK: As before

    private func assertNothingNew(_ swarms: Int, notes: Bool = false, line: UInt = #line) throws {
        XCTAssertEqual(r.runner.calls, [], "no git call", line: line)
        XCTAssertFalse(r.exists(r.project + ".fc"), line: line)
        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: r.rig.store.root.path)).subtracting(["reconciler.json"]),
                       ["swarms.json", "swarm-log"], "no new file", line: line)
        let saved = try String(contentsOf: r.rig.store.fileURL, encoding: .utf8)
        for field in ["laneIndex", "laneMade", "setupRun", "\"hold\"", "conversations"] + (notes ? [] : ["laneNote"]) {
            XCTAssertFalse(saved.contains(field), "\(field) in \(saved)", line: line)
        }
        XCTAssertEqual(r.service.allRecords.count, swarms, line: line)
        XCTAssertTrue(r.rig.launcher.created.allSatisfy { $0.lane == nil }, line: line)
    }

    func testAProjectWithOneIntakeIsAsItWas() async throws {
        r.open("a1"); r.open("a2", after: ["a1"])
        r.intakes = [ReleasedIntakeRef(id: UUID(), project: SwarmService.key(r.project), releasedAt: r.rig.now, idMap: ["1": "a1", "2": "a2"])]
        await r.pass()
        XCTAssertEqual(r.claimed, ["a1"])
        XCTAssertFalse(r.rig.launcher.delivered[0].prompt.contains("branch"))
        // br lists a2 before the graph has it, which holds nothing up here.
        r.rig.backend.statuses["a1"] = TaskStatusReading(status: "closed", assignee: nil)
        r.brReady("a2")
        await r.observe()
        XCTAssertEqual(r.claimed, ["a1", "a2"])
        r.close("a1"); r.close("a2")
        await r.pass()
        await r.observe()
        XCTAssertEqual(try r.swarm(r.intakes[0]).stopCause, .finished)
        await r.pass()
        XCTAssertEqual(r.settingsAsked, 0)
        try assertNothingNew(1)
    }

    func testAProjectThatIsNotSetUpSharesMainAndSaysSo() async throws {
        r.readiness = .notSetUp
        let (a, b) = try await r.two()
        XCTAssertEqual(r.claimed, ["a1", "b1"])
        XCTAssertNil(try r.swarm(a).laneNote)
        XCTAssertEqual(try r.swarm(b).lane, .main)
        XCTAssertEqual(try r.swarm(b).laneNote, "separate branches are not set up for this project")
        r.close("a1"); r.close("b1")
        await r.observe()
        await r.pass()
        XCTAssertEqual(try r.swarm(b).stopCause, .finished)
        try assertNothingNew(2, notes: true)
    }

    // MARK: A branch

    func testTheSecondIntakeGetsABranchAndTheFirstIsUntouched() async throws {
        r.readiness = .ready(LaneSettings(setup: "make deps", gate: "true", stackName: "web"))
        let (a, b) = try await r.two()
        let first = try r.swarm(a), second = try r.swarm(b)
        XCTAssertEqual([first.lane], [.main])
        XCTAssertEqual([first.laneIndex, first.laneMade.map { $0 ? 1 : 0 }], [nil, nil])
        let branch = LaneNames.branch(title: "Über History!", intake: b.id)
        XCTAssertTrue(branch.hasPrefix("fc/uber-history-"))
        XCTAssertEqual(second.laneRef, LaneRef(branch: branch, worktree: LaneNames.worktree(checkout: r.project, title: "Über History!", intake: b.id), index: 1))
        XCTAssertNil(second.hold)
        let checkedOut = try await r.git("symbolic-ref", "--short", "HEAD", in: second.checkout)
        XCTAssertEqual(checkedOut, branch)
        XCTAssertEqual(r.setup.started.map(\.command), ["make deps"])
        XCTAssertEqual(r.claimed, ["a1", "b1"])
        XCTAssertEqual(r.rig.launcher.created.map(\.lane), [nil, second.laneRef])
        XCTAssertEqual(r.rig.launcher.delivered.map { $0.prompt.contains("branch \(branch) in \(second.checkout)") }, [false, true])
        XCTAssertTrue(r.rig.launcher.delivered[1].prompt.contains("flightdeck lock add stack:web"))
        XCTAssertEqual(r.ready, [second.checkout], "its first edits must find the checkout read")
        XCTAssertEqual(r.service.lanes(project: r.project), [LaneRoot(lane: branch, root: second.checkout)])
        XCTAssertEqual(r.service.agentSnapshots(project: r.project).map(\.task?.lane), [nil, second.laneRef], "a hand-off stays in the lane")
        XCTAssertTrue(r.log(second).contains("works on \(branch) in \(second.checkout)"))
        let agent = try XCTUnwrap(second.agents.first)
        XCTAssertEqual(agent.conversations, [agent.session])
        let former = r.service.formerAgent(agent.session)
        XCTAssertNil(former, "it holds a task")
    }

    /// A task may be closed on main while the branch is cut.
    func testMainsClosesAreRecordedFromBeforeTheBranchIsCut() async throws {
        let a = r.release(["a1"], title: "Search")
        await r.pass()
        XCTAssertFalse(r.exists(r.rig.store.root.path + "/closes"))
        r.runner.hold { _ in true }
        _ = r.release(["b1"], title: "History")
        r.rig.now += 21
        await r.reconciler.pass()
        while r.runner.calls.isEmpty { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertTrue(r.exists(r.rig.store.root.path + "/closes"))
        XCTAssertEqual(try r.swarm(a).state, .running)
        r.runner.hold { _ in false }
        await r.settle()
    }

    func testNothingIsClaimedWhileAWorktreeIsMade() async throws {
        r.readiness = .ready(LaneSettings(setup: "make deps", gate: "true"))
        r.setup.outcome = .running
        _ = r.release(["a1"], title: "Search")
        await r.pass()
        let b = r.release(["b1"], title: "History")
        r.rig.now += 21
        await r.reconciler.pass()
        while r.setup.runs.isEmpty { try await Task.sleep(nanoseconds: 2_000_000) }
        let swarm = try r.swarm(b)
        for _ in 0..<3 { await r.service.controller(id: swarm.id)?.tick() }
        r.rig.now += 21
        await r.reconciler.pass()
        XCTAssertEqual(r.claimed, ["a1"])
        XCTAssertEqual(try r.swarm(b).hold, .preparing)
        XCTAssertEqual(r.why("b1"), "waiting: making its worktree")
        XCTAssertEqual(r.reconciler.plans.values.first?.unstaffed[b.id], [])
        XCTAssertEqual(r.service.lanes(project: r.project), [])
        XCTAssertTrue(r.service.summary(swarm: swarm.id)?.text.contains("making its worktree") == true)
        r.setup.states[r.setup.runs[0]] = .finished(0)
        await r.settle()
        await r.pass()
        XCTAssertEqual(r.claimed, ["a1", "b1"])
        XCTAssertEqual(r.setup.runs.count, 1)
    }

    /// The setup command goes on while the app restarts. A second one beside it would break both.
    func testARestartWaitsForTheSameSetupCommand() async throws {
        r.readiness = .ready(LaneSettings(setup: "make deps", gate: "true"))
        r.setup.outcome = .running
        _ = r.release(["a1"], title: "Search")
        await r.pass()
        let b = r.release(["b1"], title: "History")
        r.rig.now += 21
        await r.reconciler.pass()
        while try r.swarm(b).setupRun == nil { try await Task.sleep(nanoseconds: 2_000_000) }
        let old = r.service!
        r.relaunch()
        XCTAssertEqual(try r.swarm(b).state, .paused)
        XCTAssertEqual(try r.swarm(b).hold, .preparing)
        r.rig.now += 21
        await r.reconciler.pass()
        for _ in 0..<20 { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertFalse(r.claimed.contains("b1"))
        r.setup.states[r.setup.runs[0]] = .finished(0)
        await old.settle()
        await r.settle()
        await r.pass()
        XCTAssertEqual(r.setup.runs.count, 1)
        XCTAssertTrue(r.claimed.contains("b1"))
        XCTAssertNil(try r.swarm(b).hold)
    }

    func testAFailedWorktreePausesWithItsReason() async throws {
        r.readiness = .ready(LaneSettings(setup: "make deps", gate: "true"))
        r.setup.outcome = .finished(3)
        let (_, b) = try await r.two()
        let swarm = try r.swarm(b)
        XCTAssertEqual(swarm.state, .paused)
        XCTAssertEqual(swarm.banner, "Its worktree could not be made: its setup command failed with exit code 3. Its log: /runs/\(r.setup.runs[0].uuidString)/log")
        XCTAssertEqual(r.claimed, ["a1"])
        r.relaunch()
        await r.pass()
        XCTAssertEqual(try r.swarm(b).state, .paused, "a restart does not try again by itself")
        XCTAssertEqual(r.setup.runs.count, 1)
    }

    func testResumeTriesTheWorktreeAgain() async throws {
        // Somebody's folder is in the way.
        let intake = UUID()
        let worktree = LaneNames.worktree(checkout: r.project, title: "", intake: intake)
        try FileManager.default.createDirectory(atPath: worktree, withIntermediateDirectories: true)
        try Data().write(to: URL(fileURLWithPath: worktree + "/mine"))
        _ = r.release(["a1"], title: "Search")
        await r.pass()
        r.open("b1")
        r.intakes.append(ReleasedIntakeRef(id: intake, project: SwarmService.key(r.project), releasedAt: r.rig.now, idMap: ["1": "b1"]))
        await r.pass()
        let swarm = try r.swarm(r.intakes[1])
        XCTAssertEqual(swarm.banner, "Its worktree could not be made: \(worktree) is there already, and is not this branch's worktree")
        try FileManager.default.removeItem(atPath: worktree)
        r.service.resume(swarm: swarm.id)
        await r.settle()
        await r.pass()
        XCTAssertEqual(try r.swarm(r.intakes[1]).state, .running)
        XCTAssertNil(try r.swarm(r.intakes[1]).banner)
        XCTAssertEqual(r.claimed, ["a1", "b1"])
    }

    // MARK: Stopped, turned off, deleted

    func testAStoppedLaneIsKept() async throws {
        let (_, b) = try await r.two()
        let swarm = try r.swarm(b)
        try await r.commit("half", in: swarm.checkout)
        await stop(swarm)
        await r.pass()
        XCTAssertTrue(r.exists(swarm.checkout))
        XCTAssertTrue(r.log(swarm).contains("its work stays on \(swarm.laneRef!.branch) in \(swarm.checkout)"))
        XCTAssertEqual(r.service.lanes(project: r.project), [])
    }

    func testARelaunchKeepsItsBranch() async throws {
        r.readiness = .ready(LaneSettings(setup: "make deps", gate: "true"))
        let (_, b) = try await r.two()
        let before = try r.swarm(b)
        await stop(before)
        r.titles[b.id] = "Another name"
        let after = try await run(b, ["b1"])
        XCTAssertNotEqual(after.id, before.id)
        XCTAssertEqual(after.laneRef, before.laneRef)
        XCTAssertEqual(after.agents.map(\.task), ["b1"], "its agent kept the task")
        XCTAssertEqual(r.setup.runs.count, 1, "the worktree is ready as it is")
        XCTAssertNil(after.hold)
    }

    func testAStopWhileTheSetupRunsEndsIt() async throws {
        r.readiness = .ready(LaneSettings(setup: "make deps", gate: "true"))
        r.setup.outcome = .running
        _ = r.release(["a1"], title: "Search")
        await r.pass()
        let b = r.release(["b1"], title: "History")
        r.rig.now += 21
        await r.reconciler.pass()
        while try r.swarm(b).setupRun == nil { try await Task.sleep(nanoseconds: 2_000_000) }
        let swarm = try r.swarm(b)
        await stop(swarm)
        XCTAssertEqual(r.setup.cancelled, r.setup.runs)
        XCTAssertNil(try r.swarm(b).banner)
        XCTAssertNil(try r.swarm(b).hold)
        r.setup.outcome = .finished(0)
        let again = try await run(b, ["b1"])
        XCTAssertEqual(again.laneRef, swarm.laneRef)
        XCTAssertEqual(r.setup.runs.count, 2)
        XCTAssertNil(again.hold)
    }

    /// Off and on again, the lane goes on where it was.
    func testTurnOffKeepsTheLaneAndTurnOnGoesOnInIt() async throws {
        let (_, b) = try await r.two()
        let before = try r.swarm(b)
        _ = await r.service.turnOff(project: r.project)
        r.open("a1"); r.open("b1")
        await r.pass()
        XCTAssertEqual(try r.swarm(b).stopCause, .turnedOff)
        XCTAssertTrue(r.log(before).contains("its work stays on \(before.laneRef!.branch) in \(before.checkout)"))
        r.service.flightControlTurnedOn(project: r.project)
        // Observe starts again, and reads the tasks.
        await r.observe()
        await r.pass()
        await r.pass()
        let after = try r.swarm(b)
        XCTAssertEqual(after.state, .running)
        XCTAssertEqual(after.laneRef, before.laneRef)
        XCTAssertEqual(r.claimed.filter { $0 == "b1" }.count, 2)
    }

    func testADeletedWorktreeIsMadeAgainFromItsBranch() async throws {
        r.readiness = .ready(LaneSettings(setup: "make deps", gate: "true"))
        let (_, b) = try await r.two(["a1"], ["b1", "b2", "b3"])
        let swarm = try r.swarm(b)
        try await r.commit("half", in: swarm.checkout)
        try FileManager.default.removeItem(atPath: swarm.checkout)
        await r.tick()
        XCTAssertTrue(r.exists(swarm.checkout + "/half.swift"))
        XCTAssertEqual(r.setup.runs.count, 2)
        XCTAssertNil(try r.swarm(b).hold)
        XCTAssertEqual(try r.swarm(b).state, .running)
    }

    func testAWorktreeDeletedWhileItsSwarmIsStoppedIsMadeAgain() async throws {
        let (_, b) = try await r.two(["a1"], ["b1", "b2"])
        let swarm = try r.swarm(b)
        try await finish("b1", in: swarm)
        await stop(swarm)
        try FileManager.default.removeItem(atPath: swarm.checkout)
        r.relaunch()
        await r.pass()
        let again = try await run(b, ["b1", "b2"])
        XCTAssertEqual(again.laneRef, swarm.laneRef)
        XCTAssertTrue(r.exists(swarm.checkout + "/b1.swift"))
    }

    /// An older build ran for a while. It saves a swarm's lane and nothing else about it.
    func testALaneSavedByAnOlderBuildGoesOn() async throws {
        let (_, b) = try await r.two()
        let before = try r.swarm(b)
        try await r.commit("half", in: before.checkout)
        var saved = r.rig.store.load()
        for i in saved.indices { saved[i].laneIndex = nil; saved[i].laneMade = nil; saved[i].hold = nil }
        r.rig.store.save(saved)
        r.relaunch()
        XCTAssertEqual(try r.swarm(b).lane, before.lane)
        XCTAssertEqual(try r.swarm(b).laneIndex, 1, "or the next lane would get its number")
        XCTAssertEqual(r.service.lanes(project: r.project).map(\.root), [before.checkout])
        await r.pass()
        await stop(before)
        let after = try await run(b, ["b1"])
        XCTAssertEqual(after.laneRef, before.laneRef)
    }

    // MARK: Waiting for code

    func testALaneTaskWaitsForCode() async throws {
        r.open("a1"); r.open("b1"); r.open("b2", after: ["a1"])
        let key = SwarmService.key(r.project)
        r.intakes = [ReleasedIntakeRef(id: UUID(), project: key, releasedAt: r.rig.now, idMap: ["1": "a1"])]
        await r.pass()
        let b = ReleasedIntakeRef(id: UUID(), project: key, releasedAt: r.rig.now, idMap: ["1": "b1", "2": "b2"])
        r.intakes.append(b)
        await r.pass()
        await r.pass()
        XCTAssertEqual(r.claimed, ["a1", "b1"])

        // Closed on main, after the branch was cut. br is ahead of the graph.
        let commit = try await r.commit("a1", in: r.project)
        r.rig.backend.statuses["a1"] = TaskStatusReading(status: "closed", assignee: nil)
        r.brReady("b2")
        await r.observe()
        await r.tick()
        XCTAssertEqual(r.claimed, ["a1", "b1"], "nobody has looked yet where the code is")
        XCTAssertEqual(try r.swarm(b).waiting, [WaitingTask(task: "b2", reason: SwarmService.codeUnread)])

        r.close("a1")
        await r.pass()
        XCTAssertEqual(r.claimed, ["a1", "b1"])
        XCTAssertEqual(r.why("b2"), "waiting for Task a1 to reach this branch")
        XCTAssertEqual(try r.swarm(b).waiting, [WaitingTask(task: "b2", reason: "waiting for Task a1 to reach this branch")])
        XCTAssertEqual(r.reconciler.plans[key]?.unstaffed[b.id], [])

        try await r.git("merge", "-q", commit, in: r.swarm(b).checkout)
        await r.pass()
        XCTAssertEqual(r.claimed, ["a1", "b1", "b2"])
    }

    /// The other way round: main waits until the branch has landed.
    func testAMainTaskWaitsForALanesCode() async throws {
        let (a, b) = try await r.two()
        try await finish("b1", in: r.swarm(b))
        r.open("a2", after: ["b1"])
        r.intakes[0].idMap["2"] = "a2"
        await r.pass()
        XCTAssertEqual(r.claimed, ["a1", "b1"])
        XCTAssertEqual(r.why("a2"), "waiting for Task b1 to reach this branch")
        XCTAssertEqual(try r.swarm(a).state, .running)
        try await r.git("merge", "-q", r.swarm(b).laneRef!.branch, in: r.project)
        await r.pass()
        XCTAssertEqual(r.claimed, ["a1", "b1", "a2"])
    }

    /// A lane was stopped by hand, its agent went on and closed the task.
    func testACloseNobodyConfirmedIsTheLanesOwn() async throws {
        let (_, b) = try await r.two()
        let swarm = try r.swarm(b)
        await stop(swarm)
        let commit = try await r.commit("b1", in: swarm.checkout)
        r.close("b1")
        r.open("a2", after: ["b1"])
        r.intakes[0].idMap["2"] = "a2"
        await r.pass()
        XCTAssertFalse(r.claimed.contains("a2"))
        XCTAssertEqual(r.why("a2"), "waiting for Task b1 to reach this branch")
        try await r.git("merge", "-q", commit, in: r.project)
        await r.pass()
        XCTAssertTrue(r.claimed.contains("a2"))
    }

    /// The app was not running when the task was closed, so no earlier graph shows it open.
    func testACloseFromBeforeTheAppStartedIsRecorded() async throws {
        let (_, b) = try await r.two()
        let swarm = try r.swarm(b)
        try await r.commit("b1", in: swarm.checkout)
        r.close("b1")
        r.open("a2", after: ["b1"])
        r.intakes[0].idMap["2"] = "a2"
        r.relaunch()
        await r.pass()
        XCTAssertTrue(r.visibility.isNoted("b1", project: r.project))
        XCTAssertFalse(r.claimed.contains("a2"))
        XCTAssertEqual(r.why("a2"), "waiting for Task b1 to reach this branch")
    }

    func testAReopenedTaskHoldsNothingByItsCode() async throws {
        let (_, b) = try await r.two()
        try await finish("b1", in: r.swarm(b))
        await r.pass()
        XCTAssertTrue(r.visibility.isNoted("b1", project: r.project))
        r.open("b1")
        await r.pass()
        XCTAssertFalse(r.visibility.isNoted("b1", project: r.project))
    }

    func testAHangingGitHoldsUpItsOwnProjectOnly() async throws {
        r.patience = .milliseconds(50)
        r.relaunch()
        let (_, b) = try await r.two()
        let other = r.root.path + "/other"
        r.otherGraphs[SwarmService.key(other)] = GraphSnapshot(beads: ["o1": BeadSnapshot(id: "o1", title: "Other", status: "open")])
        try await finish("b1", in: r.swarm(b))
        r.open("a2", after: ["b1"])
        r.intakes[0].idMap["2"] = "a2"
        r.intakes.append(ReleasedIntakeRef(id: UUID(), project: SwarmService.key(other), releasedAt: r.rig.now, idMap: ["1": "o1"]))
        let project = r.project
        r.runner.hold { $0.hasPrefix(project) }
        r.rig.now += 21
        await r.reconciler.pass()
        XCTAssertEqual(r.launches.last, r.intakes[2].id, "the other project is planned")
        XCTAssertFalse(r.claimed.contains("a2"))
        r.runner.hold { _ in false }
        await r.settle()
        await r.pass()
        XCTAssertEqual(r.why("a2"), "waiting for Task b1 to reach this branch")
    }

    // MARK: Landing and the end

    func testASwarmWithUnlandedWorkDoesNotFinish() async throws {
        let (_, b) = try await r.two()
        let swarm = try r.swarm(b), branch = swarm.laneRef!.branch
        try await finish("b1", in: swarm)
        XCTAssertEqual(try r.swarm(b).state, .running)
        XCTAssertEqual(try r.swarm(b).hold, .lastWave)
        await r.pass()
        XCTAssertEqual(try r.swarm(b).hold, .lastWave)
        r.relaunch()
        await r.pass()
        XCTAssertEqual(try r.swarm(b).hold, .lastWave, "a restart keeps it")
        XCTAssertEqual(try r.swarm(b).state, .running)

        try await r.git("merge", "-q", branch, in: r.project)
        r.rig.now += SwarmController.landedPoll
        await r.tick()
        XCTAssertEqual(try r.swarm(b).stopCause, .finished)
        XCTAssertFalse(r.exists(swarm.checkout))
        XCTAssertTrue(r.exists(r.root.path + "/trash"), "never deleted")
        let branches = try await r.git("branch", "--list", branch, in: r.project)
        XCTAssertEqual(branches, "")
        XCTAssertEqual(try r.swarm(b).laneMade, false)
        XCTAssertTrue(r.log(swarm).contains("\(branch) is on main, so its worktree is in the Trash and its branch is gone"))

        // With the lane gone the project is as it was before it.
        r.runner.forget()
        await r.pass()
        XCTAssertEqual(r.runner.calls, [])
    }

    /// A blamed task is reopened, or the intake gets more: that work is the lane's to do.
    func testNewWorkLiftsTheHoldOfTheLastWave() async throws {
        let (_, b) = try await r.two()
        try await finish("b1", in: r.swarm(b))
        XCTAssertEqual(try r.swarm(b).hold, .lastWave)
        r.open("b1")
        await r.pass()
        await r.tick()
        XCTAssertNil(try r.swarm(b).hold)
        XCTAssertEqual(r.claimed, ["a1", "b1", "b1"])
    }

    func testALandingHoldsClaimsAndLetsThemGo() async throws {
        let (_, b) = try await r.two(["a1"], ["b1"])
        let id = try r.swarm(b).id
        r.service.setHold(SwarmHold(kind: .landing, reason: "landing wave 1"), swarm: id)
        r.open("b2")
        r.intakes[1].idMap["2"] = "b2"
        await r.pass()
        XCTAssertEqual(r.claimed, ["a1", "b1"])
        XCTAssertEqual(r.why("b2"), "waiting: landing wave 1")
        XCTAssertEqual(try r.swarm(b).agents.map(\.state), [.working], "who is at work goes on")
        r.relaunch()
        await r.pass()
        XCTAssertEqual(r.claimed, ["a1", "b1"])
        r.service.setHold(nil, swarm: id)
        await r.settle()
        XCTAssertEqual(r.claimed, ["a1", "b1", "b2"])
    }

    /// A landing that holds a swarm with nothing left must not be taken for its end.
    func testAHeldSwarmNeitherFinishesNorParks() async throws {
        let (_, b) = try await r.two()
        let id = try r.swarm(b).id
        r.service.setHold(SwarmHold(kind: .landing, reason: "landing wave 1"), swarm: id)
        r.service.hasUnlandedWork = { _ in false }
        r.close("b1")
        await r.observe()
        await r.pass()
        XCTAssertEqual(try r.swarm(b).state, .running)
        r.service.setHold(nil, swarm: id)
        await r.settle()
        XCTAssertEqual(try r.swarm(b).stopCause, .finished)
    }

    /// The app was quit between the end and the removal, or an agent was still at work in the folder.
    func testAFinishedLaneIsRemovedLater() async throws {
        let (_, b) = try await r.two()
        let swarm = try r.swarm(b), agent = swarm.agents[0].session
        r.rig.host.busy.insert(agent)
        r.close("b1")
        await r.observe()
        XCTAssertEqual(try r.swarm(b).stopCause, .finished)
        XCTAssertTrue(r.exists(swarm.checkout), "its agent works there")
        r.rig.host.busy = []
        r.relaunch()
        r.service.retireFinishedLanes()
        await r.settle()
        XCTAssertFalse(r.exists(swarm.checkout))
    }

    func testALaneWithUncommittedWorkIsKeptAndSaysWhyOnce() async throws {
        let (_, b) = try await r.two()
        let swarm = try r.swarm(b)
        try Data("x".utf8).write(to: URL(fileURLWithPath: swarm.checkout + "/loose.swift"))
        r.close("b1")
        await r.observe()
        for _ in 0..<2 {
            r.relaunch()
            r.service.retireFinishedLanes()
            await r.settle()
        }
        let text = "\(swarm.laneRef!.branch) is kept in \(swarm.checkout): it has uncommitted changes"
        XCTAssertEqual(r.log(swarm).filter { $0 == text }.count, 1)
        XCTAssertTrue(r.exists(swarm.checkout + "/loose.swift"))
    }

    // MARK: What others are told

    /// br keeps comments in `.beads`, which a project may publish.
    func testACommentNeverHoldsAnAbsolutePath() async throws {
        let (a, b) = try await r.two()
        let main = try r.swarm(a), lane = try r.swarm(b)
        r.rig.now += 1
        let locks = r.rig.locks
        r.service.locks = locks
        let agent = lane.agents[0]
        locks.held[agent.session] = ["Own.swift", r.project + "/src/Main.swift", "/elsewhere/Secret.swift"]
        await r.service.controller(id: lane.id)?.reclaim(session: agent.session, reason: "silent for 60 minutes")
        let comment = try XCTUnwrap(r.rig.backend.comments.last?.text)
        XCTAssertTrue(comment.hasSuffix("- Own.swift\n- src/Main.swift (on main)\n- Secret.swift (in another folder)"), comment)
        XCTAssertFalse(comment.contains(r.root.path))
        XCTAssertTrue(r.rig.host.told.last?.text.contains(r.project + "/src/Main.swift") == true, "the agent needs the whole path")

        let other = main.agents[0]
        locks.held[other.session] = [lane.checkout + "/src/Router.swift"]
        await r.service.controller(id: main.id)?.reclaim(session: other.session, reason: "silent for 60 minutes")
        XCTAssertTrue(r.rig.backend.comments.last?.text.hasSuffix("- src/Router.swift (on \(lane.laneRef!.branch))") == true)
        XCTAssertEqual(r.service.formerAgent(agent.session)?.root, lane.checkout)
        XCTAssertEqual(r.service.formerAgent(agent.session)?.holder.lane, lane.laneRef!.branch)
        XCTAssertEqual(r.service.formerAgent(other.session)?.holder.lane, "main")
    }

    func testANeedListsTheLanesOwnFiles() async throws {
        let (_, b) = try await r.two()
        let lane = try r.swarm(b)
        r.rig.backend.dirty = ["src/a.swift"]
        await r.service.controller(id: lane.id)?.releaseForNeed(session: lane.agents[0].session,
                                                                signal: NeedSignal(kind: .infra, what: "Staging"), summary: "need infra: Staging")
        XCTAssertEqual(r.rig.backend.dirtyAsked, [lane.checkout])
        XCTAssertTrue(r.rig.backend.comments.last?.text.contains("Uncommitted in the worktree of \(lane.laneRef!.branch)") == true)
    }

    func testAnOldConversationGoesBackToItsLane() async throws {
        let (a, b) = try await r.two()
        let lane = try r.swarm(b), agent = lane.agents[0].session, first = UUID()
        XCTAssertEqual(r.service.lane(conversation: agent, folder: r.project), lane.laneRef, "whatever folder it was last in")
        XCTAssertNil(r.service.lane(conversation: first, folder: r.project))
        XCTAssertEqual(r.service.lane(conversation: first, folder: lane.checkout), lane.laneRef)
        XCTAssertNil(r.service.lane(conversation: first, folder: lane.checkout + "-more"))
        XCTAssertNil(r.service.lane(conversation: try r.swarm(a).agents[0].session, folder: lane.checkout), "an agent of main")
        await stop(lane)
        XCTAssertEqual(r.service.lane(conversation: agent, folder: r.project), lane.laneRef)
        try FileManager.default.removeItem(atPath: lane.checkout)
        XCTAssertNil(r.service.lane(conversation: agent, folder: r.project))
    }

    /// agy asks for every new worktree, and the launch gives up after two minutes.
    func testTheBannerSaysThatTabsWaitedForFolderTrust() async throws {
        r.rig.launcher.onCreate = { [host = r.rig.host, launcher = r.rig.launcher] ref in
            host.existing.insert(ref.id)
            guard launcher.created.last?.lane != nil else { return }
            host.askTrust.insert(ref.id)
            launcher.deliverFailures[ref.id] = .composerTimeout
        }
        let (_, b) = try await r.two(["a1"], ["b1", "b2", "b3"])
        for _ in 0..<3 { r.open("b1"); r.open("b2"); r.open("b3"); await r.pass(); await r.tick() }
        let banner = try XCTUnwrap(r.swarm(b).banner)
        XCTAssertTrue(banner.contains("its tab waited for you to trust the folder"), banner)
    }
}
