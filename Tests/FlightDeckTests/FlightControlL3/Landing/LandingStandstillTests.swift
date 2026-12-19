import FleetKit
import IntakeKit
import XCTest
@testable import FlightDeck

/// A draining landing waits for the agents of its lane, and an agent that stopped to wait for other work is one
/// of them. The task prompt tells agents to stop that way, so the two must never wait for each other for ever
/// without a word: main comes in, or the landing steps back, or the person is told. Real git, as in
/// `LandingServiceTests`.
@MainActor
final class LandingStandstillTests: XCTestCase {
    private var r: LandingServiceRig!

    override func setUp() async throws {
        r = try LandingServiceRig()
        try await r.start()
    }
    override func tearDown() async throws { await r.remove() }

    private func landed(_ intake: ReleasedIntakeRef, _ file: String, line: UInt = #line) async throws {
        try await r.passes(until: "\(file) is on main", line: line) { try r.read(file) != nil && r.view(intake) == nil }
    }

    /// B with wave 1 = b1, and b3 and b4 of the same intake open. Two agents fit: b1's and b3's, b4 waits.
    private func lane(open tasks: [String] = ["b3"]) async throws -> (b: ReleasedIntakeRef, checkout: String) {
        let (_, b) = try await r.two(b: ["b1"], waves: [1: ["b1"]])
        for task in tasks { r.lane.open(task); r.lane.intakes[1].idMap["n-\(task)"] = task }
        await r.pass()
        return (b, try r.lane.swarm(b).checkout)
    }

    private func agent(_ task: String, in b: ReleasedIntakeRef) throws -> SwarmAgentRecord {
        try XCTUnwrap(try r.lane.swarm(b).agents.first { $0.task == task })
    }

    private func begun(_ b: ReleasedIntakeRef) throws -> Int { try r.lane.log(try r.lane.swarm(b)).filter { $0 == "Landing wave 1" }.count }
    private func takenBack(_ b: ReleasedIntakeRef) throws -> Int {
        try r.lane.log(try r.lane.swarm(b)).filter { $0.hasPrefix("Landing wave 1 was taken back") }.count
    }

    // MARK: Failure A: the code is on main

    /// The agent of b3 waits for a1, which closes on main while wave 1 drains. Main comes into the lane for it, and
    /// the agent is woken.
    func testMainComesIntoADrainingLaneForAStoppedAgent() async throws {
        var sent: [String] = []
        r.lane.service.sendText = { text, _ in sent.append(text); return nil }
        let (b, checkout) = try await lane()
        let waiting = try agent("b3", in: b)
        r.lane.rig.backend.dependsOn["b3"] = ["a1"]
        r.lane.service.recordSignals([.waiting("needs what a1 builds")], session: waiting.session)
        try await r.finish("b1", in: b)
        await r.pass()
        XCTAssertEqual(try r.stage(b), "draining")
        try await r.commitOnMain("a1.swift", "a1")
        await r.close("a1")
        for _ in 0..<5 {
            await r.pass()
            await r.lane.service.waker.pass()
            await r.settle()
        }
        XCTAssertEqual(r.read("a1.swift", in: checkout), "a1", "main is in the lane")
        XCTAssertEqual(sent, [WorkWait.text(.landed(["a1"]), task: "b3", isForWork: true)])
        XCTAssertEqual(try r.stage(b), "draining", "its agent has not ended yet")
        // The agent goes on and ends its task: the landing is no longer held up.
        r.lane.service.recordSignals([.spoke], session: waiting.session)
        try await r.finish("b3", in: b)
        try await landed(b, "b3.swift")
        XCTAssertNotNil(r.read("b1.swift"))
    }

    // MARK: Failure B: a task of the same lane

    /// The agent of b3 waits for b4, which is ready and which the landing's hold stops from being claimed. The
    /// landing steps back so that claims go on, and begins again once an agent works.
    func testALandingStepsBackForAnAgentThatWaitsForATaskOfItsOwnLane() async throws {
        let (b, _) = try await lane(open: ["b3", "b4"])
        XCTAssertFalse(r.lane.claimed.contains("b4"), "no room for it yet")
        try await r.finish("b1", in: b)
        await r.pass()
        XCTAssertEqual(try r.stage(b), "draining")
        XCTAssertEqual(try begun(b), 1)
        let waiting = try agent("b3", in: b)
        r.lane.service.recordSignals([.waiting("b4 must come first")], session: waiting.session)
        for _ in 0..<2 { await r.pass() }
        XCTAssertTrue(r.lane.claimed.contains("b4"), "claims went on: \(r.lane.claimed)")
        XCTAssertEqual(try takenBack(b), 1)
        // b4 is worked on, so the wave lands once b4 and then b3 are done: nothing is taken back again.
        for _ in 0..<10 { await r.pass() }
        XCTAssertEqual(try takenBack(b), 1)
        XCTAssertEqual(try r.stage(b), "draining")
        XCTAssertEqual(try begun(b), 2)
        r.lane.service.recordSignals([.spoke], session: waiting.session)
        try await r.finish("b4", in: b)
        try await r.finish("b3", in: b)
        try await landed(b, "b4.swift")
        XCTAssertNotNil(r.read("b3.swift"))
    }

    /// While nothing can claim b4, the landing does not begin again, and nothing flaps: one begin, one step back.
    func testItDoesNotBeginAgainWhileTheAgentWaitsForATaskNobodyCanTake() async throws {
        let (b, _) = try await lane(open: ["b3", "b4"])
        try await r.finish("b1", in: b)
        await r.pass()
        XCTAssertEqual(try r.stage(b), "draining")
        let waiting = try agent("b3", in: b)
        r.lane.service.recordSignals([.waiting("b4 must come first")], session: waiting.session)
        // br lists nothing as ready, so b4 stays open and unclaimed.
        r.lane.rig.backend.ready.removeAll { $0.id == "b4" }
        for _ in 0..<30 {
            await r.pass()
            // The card of a branch with no landing reads "queued"; what it says is that its agents wait.
            let card = try XCTUnwrap(try r.line(b))
            XCTAssertTrue(card.contains("every agent left has stopped"), card)
            XCTAssertNil(try r.lane.swarm(b).hold, "no landing while it would wait for itself")
            XCTAssertEqual(try begun(b), 1)
        }
        XCTAssertEqual(try begun(b), 1)
        XCTAssertEqual(try takenBack(b), 1)
        XCTAssertEqual(r.alerts.count, 0)
        // The card says why, and for whom.
        let line = try XCTUnwrap(try r.line(b))
        XCTAssertTrue(line.contains("every agent left has stopped") && line.contains("waits for “Task b4”"), line)
        r.lane.brReady("b4")
        for _ in 0..<12 {
            await r.pass()
            await r.lane.tick()  // the clock's beat, which a test has none of
            XCTAssertLessThanOrEqual(try takenBack(b), 1)
            XCTAssertLessThanOrEqual(try begun(b), 2)
        }
        XCTAssertTrue(r.lane.claimed.contains("b4"), r.lane.why("b4"))
        XCTAssertEqual(try r.stage(b), "draining", "an agent works on b4 now")
        XCTAssertEqual(try begun(b), 2)
        XCTAssertEqual(try takenBack(b), 1)
    }

    // MARK: A landing still waits for an agent that works

    func testALandingStillWaitsForAnAgentThatReallyWorks() async throws {
        let (b, checkout) = try await lane(open: ["b3", "b4"])
        try await r.finish("b1", in: b)
        await r.pass()
        let working = try agent("b3", in: b)
        // It wrote WAITING:, and its tab is busy again: that is work, and its build must not meet a new state.
        r.lane.rig.backend.dependsOn["b3"] = ["a1"]
        r.lane.service.recordSignals([.waiting("b4 must come first, and a1")], session: working.session)
        r.lane.rig.host.busy = [working.session]
        try await r.commitOnMain("a1.swift", "a1")
        await r.close("a1")
        for _ in 0..<12 { await r.pass(after: 600) }
        XCTAssertEqual(try r.stage(b), "draining")
        XCTAssertEqual(try takenBack(b), 0)
        XCTAssertFalse(r.lane.claimed.contains("b4"))
        XCTAssertTrue(try XCTUnwrap(try r.line(b)).hasSuffix("to finish"), "it waits for \(working.agentName)")
        XCTAssertEqual(r.alerts.count, 0, "an agent with a task has its lease's alarm")
        XCTAssertNil(r.read("a1.swift", in: checkout), "main stays out while an agent works")
    }

    // MARK: Nobody can go on, and the person hears

    /// The agent of b3 waits for a1, which stays open for ever: nothing here can end that, so after `long` the person
    /// is told once, who waits for what.
    func testTheAlarmRingsOnceWhenEveryAgentLeftHasStopped() async throws {
        let (b, _) = try await lane()
        let waiting = try agent("b3", in: b)
        r.lane.rig.backend.dependsOn["b3"] = ["a1"]
        r.lane.service.recordSignals([.waiting("needs what a1 builds")], session: waiting.session)
        try await r.finish("b1", in: b)
        await r.pass()
        XCTAssertEqual(try r.stage(b), "draining")
        let line = try XCTUnwrap(try r.line(b))
        XCTAssertEqual(line, "Landing wave 1 · every agent left has stopped, and none can go on: \(waiting.agentName) waits for “Task a1”, of Search")
        for _ in 0..<2 { await r.pass(after: 600) }
        XCTAssertEqual(r.alerts.count, 0, "not yet")
        await r.pass(after: LandingWait.long)
        XCTAssertEqual(r.alerts.count, 1)
        XCTAssertEqual(r.alerts.first?.title, "A landing is taking long")
        XCTAssertEqual(r.alerts.first?.body, "History: " + line)
        for _ in 0..<3 { await r.pass(after: 600) }
        XCTAssertEqual(r.alerts.count, 1, "once")
        XCTAssertEqual(try r.view(b)?.needsYou, true)
    }

    /// An agent of B waits for a task of C, and one of C for a closed task of B that has not landed: that landing
    /// waits for the first, and nothing can end it. The alarm names both.
    func testTheAlarmNamesBothSidesOfACircleAcrossTwoLanes() async throws {
        let (b, _) = try await lane()
        let waitingB = try agent("b3", in: b)
        // C: one agent on c3, and c2 can only start after c3.
        let c = r.lane.release(["c3"], title: "Tools")
        r.lane.open("c2", after: ["c3"])
        r.lane.intakes[r.lane.intakes.count - 1].idMap["n-c2"] = "c2"
        await r.pass()
        await r.pass()
        let waitingC = try agent("c3", in: c)
        XCTAssertNotNil(try r.lane.swarm(c).laneRef, "C has a branch of its own")
        r.lane.rig.backend.dependsOn["b3"] = ["c2"]
        r.lane.rig.backend.dependsOn["c3"] = ["b1"]
        r.lane.service.recordSignals([.waiting("needs c2")], session: waitingB.session)
        r.lane.service.recordSignals([.waiting("needs b1 on my branch")], session: waitingC.session)
        try await r.finish("b1", in: b)
        for _ in 0..<2 { await r.pass() }
        XCTAssertEqual(try r.stage(b), "draining", "main cannot help, and c2 is not of this branch")
        await r.pass(after: LandingWait.long)
        XCTAssertEqual(r.alerts.count, 1, "\(r.alerts)")
        let body = try XCTUnwrap(r.alerts.first?.body)
        XCTAssertTrue(body.contains("\(waitingB.agentName) waits for “Task c2”, of Tools"), body)
        XCTAssertTrue(body.contains("\(waitingC.agentName)") && body.contains("waits for “Task b1”"), body)
    }

    // MARK: Round 2

    /// A finished task of the same branch is in its checkout: the sentence must not say that the agent waits for it.
    private func sentence(_ stop: AgentOutputSignal) async throws -> String {
        let (b, _) = try await lane()
        let waiting = try agent("b3", in: b)
        r.lane.rig.backend.dependsOn["b3"] = ["b1"]
        r.lane.service.recordSignals([stop], session: waiting.session)
        try await r.finish("b1", in: b)
        await r.pass()
        let card = try XCTUnwrap(try r.line(b))
        let start = "Landing wave 1 · every agent left has stopped, and none can go on: \(waiting.agentName) "
        XCTAssertTrue(card.hasPrefix(start), card)
        return String(card.dropFirst(start.count))
    }

    func testABlockedAgentIsNotSaidToWaitForAFinishedTaskOfItsBranch() async throws {
        let said = try await sentence(.blocked("which colour do you want?"))
        XCTAssertEqual(said, "has stopped and waits for an answer")
    }

    func testAnAgentThatWaitsIsNotSaidToWaitForAFinishedTaskOfItsBranchEither() async throws {
        let said = try await sentence(.waiting("needs what a1 builds"))
        XCTAssertEqual(said, "waits for “Task a1”, of Search", "a1 is open on main; b1 is closed and in the checkout")
    }

    /// No answer from br is kept for the minute too, as "not known": not asked for every call of every pass.
    func testNoAnswerFromBrIsKeptForAMinuteAsUnknown() async throws {
        let (b, _) = try await lane()
        let waiting = try agent("b3", in: b)
        r.lane.rig.backend.dependencyFails = true
        r.lane.service.recordSignals([.waiting("needs what a1 builds")], session: waiting.session)
        try await r.finish("b1", in: b)
        for _ in 0..<2 { await r.pass(after: 21) }
        XCTAssertLessThanOrEqual(r.lane.rig.backend.dependencyAsks, 1, "asked once, and the answer 'none' is kept")
        XCTAssertEqual(try r.stage(b), "draining")
        XCTAssertTrue(try XCTUnwrap(try r.line(b)).hasSuffix("to finish"), "unknown is not a standstill, and not 'no dependencies'")
        await r.pass(after: 61)
        XCTAssertEqual(r.lane.rig.backend.dependencyAsks, 2, "asked again after the minute")
    }

    /// A step back must not make the rounds of fixes start again, or a branch that stays red and steps back once
    /// after each fix never reaches the limit.
    func testAStepBackKeepsTheRoundsOfFixes() async throws {
        let (b, _) = try await lane(open: ["b3", "b4"])
        try await r.finish("b1", in: b)
        await r.pass()
        let project = try XCTUnwrap(r.landing.projects.values.first)
        XCTAssertEqual(project.book.runs.count, 1)
        project.book.runs[0].fixRounds = 4
        r.lane.service.recordSignals([.waiting("b4 must come first")], session: try agent("b3", in: b).session)
        for _ in 0..<3 { await r.pass() }
        XCTAssertEqual(try takenBack(b), 1)
        XCTAssertEqual(try begun(b), 2)
        XCTAssertEqual(project.book.runs.first?.fixRounds, 4, "the landing that began again has them")
    }

    /// The second time every agent left waits for each other, on a branch with no landing, the person hears again.
    func testASecondStandstillOnABranchWithNoLandingRingsAgain() async throws {
        let (b, _) = try await lane(open: ["b3", "b4"])
        try await r.finish("b1", in: b)
        await r.pass()
        let waiting = try agent("b3", in: b)
        r.lane.rig.backend.ready.removeAll { $0.id == "b4" }
        for round in 1...2 {
            r.lane.service.recordSignals([.waiting("b4 must come first")], session: waiting.session)
            for _ in 0..<2 { await r.pass() }
            XCTAssertNil(try r.lane.swarm(b).hold, "stepped back: \(round)")
            await r.pass(after: LandingWait.long + 60)
            await r.pass()
            XCTAssertEqual(r.alerts.count, round, "the person is told once for each standstill (\(round)): \(r.alerts)")
            // It ends: the agent goes on, and a landing begins again, held up by that agent.
            r.lane.service.recordSignals([.spoke], session: waiting.session)
            for _ in 0..<3 { await r.pass() }
            XCTAssertEqual(try r.stage(b), "draining", "round \(round)")
        }
    }

    /// While the landing drains, main and the branch meet in a file: the agent is told another sentence, because the
    /// landing waits for it, and the alarm names the conflict.
    func testAConflictWhileDrainingIsToldToTheAgentAndNamedInTheAlert() async throws {
        var sent: [String] = []
        r.lane.service.sendText = { text, _ in sent.append(text); return nil }
        let (b, checkout) = try await lane()
        let waiting = try agent("b3", in: b)
        r.lane.rig.backend.dependsOn["b3"] = ["a1"]
        r.lane.service.recordSignals([.waiting("needs what a1 builds")], session: waiting.session)
        try r.write("mine", to: "a1.swift", in: checkout)
        try await r.lane.git("add", "a1.swift", in: checkout)
        try await r.lane.git("commit", "-q", "-m", "mine", in: checkout)
        try await r.finish("b1", in: b)
        await r.pass()
        try await r.commitOnMain("a1.swift", "theirs")
        await r.close("a1")
        for _ in 0..<5 { await r.pass() }
        XCTAssertEqual(sent, [LandingText.mainDidNotCome(.conflictsHoldingLanding(["a1.swift"]))])
        XCTAssertNotEqual(sent.first, LandingText.mainDidNotCome(.conflicts(["a1.swift"])), "it does not say that the landing settles it")
        await r.pass(after: LandingWait.long)
        let alert = try XCTUnwrap(r.alerts.first)
        XCTAssertTrue(alert.body.contains("main and the branch changed a1.swift in different ways"), alert.body)
    }

    /// The person answers the stopped agent while Flight Deck reads git: main does not come in under its build.
    func testMainDoesNotComeInUnderAnAgentThatWentToWorkWhileGitWasAsked() async throws {
        let (b, checkout) = try await lane()
        let waiting = try agent("b3", in: b)
        r.lane.rig.backend.dependsOn["b3"] = ["a1"]
        r.lane.service.recordSignals([.waiting("needs what a1 builds")], session: waiting.session)
        try await r.finish("b1", in: b)
        await r.pass()
        try await r.commitOnMain("a1.swift", "a1")
        await r.close("a1")
        r.lane.runner.pause { $0.first == "diff-tree" }
        let pass = Task { await r.pass() }
        while !r.lane.runner.calls.contains(where: { $0.first == "diff-tree" }) { try await Task.sleep(nanoseconds: 5_000_000) }
        r.lane.rig.host.busy = [waiting.session]
        r.lane.runner.pause { _ in false }
        await pass.value
        XCTAssertNil(r.read("a1.swift", in: checkout), "its tab works: main waits for the next quiet moment")
        r.lane.rig.host.busy = []
        for _ in 0..<4 { await r.pass() }
        XCTAssertEqual(r.read("a1.swift", in: checkout), "a1")
    }

    /// A launch is under way for the task that the step back freed, and every other agent left is stopped on a task
    /// of the same lane: no landing begins, or it would hold the swarm and stop that launch.
    func testNoLandingBeginsWhileTheLaunchItSteppedBackForIsUnderWay() async throws {
        let (b, _) = try await lane(open: ["b3", "b4"])
        try await r.finish("b1", in: b)
        await r.pass()
        XCTAssertEqual(try begun(b), 1)
        r.lane.service.recordSignals([.waiting("b4 must come first")], session: try agent("b3", in: b).session)
        // The reset of the idle agent that takes b4 does not end until it is let go.
        var release: CheckedContinuation<Void, Never>?
        r.lane.rig.launcher.duringReset = { await withCheckedContinuation { release = $0 } }
        await r.landing.pass()
        for _ in 0..<40 where release == nil { await Task.yield(); try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertNotNil(release, "the launch of b4 is under way")
        XCTAssertEqual(try takenBack(b), 1)
        for _ in 0..<3 {
            r.lane.rig.now += 21
            await r.landing.pass()
            XCTAssertEqual(try begun(b), 1, "no landing begins under it")
            XCTAssertNil(try r.lane.swarm(b).hold)
        }
        release?.resume()
        await r.pass()
        XCTAssertTrue(r.lane.claimed.contains("b4"))
    }

    // MARK: What br is asked

    /// A stopped agent's dependencies are read once a minute, and again when its report changes.
    func testBrIsAskedOncePerStoppedAgentForAMinute() async throws {
        let (b, _) = try await lane()
        let waiting = try agent("b3", in: b)
        r.lane.rig.backend.dependsOn["b3"] = ["a1"]
        r.lane.service.recordSignals([.waiting("needs what a1 builds")], session: waiting.session)
        try await r.finish("b1", in: b)
        await r.pass(after: 21)
        let first = r.lane.rig.backend.dependencyAsks
        XCTAssertGreaterThan(first, 0)
        await r.pass(after: 21)
        XCTAssertEqual(r.lane.rig.backend.dependencyAsks, first, "kept for a minute")
        await r.pass(after: 61)
        XCTAssertGreaterThan(r.lane.rig.backend.dependencyAsks, first, "asked again after a minute")
        let second = r.lane.rig.backend.dependencyAsks
        r.lane.service.recordSignals([.waiting("needs what a1 builds, and more")], session: waiting.session)
        await r.pass(after: 21)
        XCTAssertGreaterThan(r.lane.rig.backend.dependencyAsks, second, "a changed report drops it")
    }
}
