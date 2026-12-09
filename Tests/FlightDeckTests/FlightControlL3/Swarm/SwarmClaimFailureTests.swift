import IntakeKit
import XCTest
@testable import FlightDeck

/// A ready task whose claim br keeps refusing: `br update <id> --status open` leaves its assignee, so
/// `br ready` still lists it and no one else may claim it. It must hold up nothing else.
@MainActor
final class SwarmClaimFailureTests: XCTestCase {
    private static let failures: [ClaimOutcome] = [.conflict, .failed("br is locked")]

    private func swarm(_ outcome: ClaimOutcome = .conflict, ready: [String] = ["fx-1"], cap: Int = 1) -> (SwarmRig, SwarmController) {
        let rig = SwarmRig()
        rig.leases("codex-subs", 9)
        rig.backend.ready = ready.map { task($0) }
        rig.backend.claimResults["fx-1"] = outcome
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "open", assignee: nil)
        return (rig, rig.controller(rig.record(cap: cap)))
    }

    private func task(_ id: String, _ revision: String? = "1") -> ReadyTask {
        var task = SwarmFixtures.task(id, SwarmFixtures.block())
        task.revision = revision
        return task
    }

    /// The app's own ticks for `seconds`; when fx-1 was tried, in seconds from the start.
    private func run(_ seconds: Int, _ rig: SwarmRig, _ c: SwarmController) async -> [Int] {
        let start = rig.now
        var tries: [Int] = []
        rig.backend.during = { [unowned rig] in if $0 == "claim fx-1" { tries.append(Int(rig.now.timeIntervalSince(start))) } }
        for _ in 0..<(seconds / 5) { await rig.run(c); rig.now += 5 }
        rig.backend.during = nil
        return tries
    }

    private func logged(_ rig: SwarmRig, _ c: SwarmController) -> [String] {
        rig.store.log(swarm: c.record.id).filter { [.conflict, .error, .reuse].contains($0.kind) }.map { "\($0.kind.rawValue) \($0.detail)" }
    }

    func testAOneAgentSwarmGoesOnToTheNextTask() async {
        for outcome in Self.failures {
            let (rig, c) = swarm(outcome, ready: ["fx-1", "fx-2"])
            _ = await run(10, rig, c)
            XCTAssertEqual(rig.backend.claims.map(\.task), ["fx-1", "fx-2"], "\(outcome)")
            XCTAssertEqual(c.record.agents.map(\.task), ["fx-2"], "\(outcome)")
            XCTAssertEqual(rig.launcher.created.count, 1, "\(outcome): with the same agent")
        }
    }

    func testTheWaitDoublesToTenMinutes() async {
        for outcome in Self.failures {
            let (rig, c) = swarm(outcome)
            let tries = await run(2_800, rig, c)
            XCTAssertEqual(tries, [0, 60, 180, 420, 900, 1_500, 2_100, 2_700], "\(outcome)")
            XCTAssertEqual(c.record.state, .running, "\(outcome): neither parked nor stopped")
            XCTAssertEqual(c.record.waiting.map(\.task), ["fx-1"], "\(outcome)")
        }
    }

    func testATaskThatChangedIsTriedAtOnce() async {
        let (rig, c) = swarm()
        _ = await run(200, rig, c) // at 0, 60 and 180
        rig.backend.ready = [task("fx-1", "2")]
        let tries = await run(70, rig, c)
        XCTAssertEqual(tries, [0, 60], "and the wait starts again")
    }

    /// It is not ready for a moment, so whatever stopped the claim is over.
    func testATaskThatWasNotReadyForAWhileIsTriedAtOnce() async {
        let (rig, c) = swarm(ready: ["fx-1", "fx-2"], cap: 2)
        _ = await run(200, rig, c)
        rig.backend.ready = []
        await rig.run(c)
        rig.backend.ready = [task("fx-1")]
        let tries = await run(10, rig, c)
        XCTAssertEqual(tries, [0])
    }

    /// It is not this swarm's to run any more, so the swarm is not stalled on it.
    func testATaskTheSwarmNoLongerRunsIsForgotten() async {
        let (rig, _) = swarm()
        let c = rig.controller(rig.record(cap: 1, filter: .intake(id: UUID(), tasks: ["fx-1", "fx-2"])))
        rig.backend.statuses["fx-2"] = TaskStatusReading(status: "open", assignee: nil)
        _ = await run(10, rig, c)
        XCTAssertEqual(c.record.stalledOn, ["fx-1"])
        c.setMembers(["fx-2"], waitingOn: [], autoCap: nil)
        await rig.run(c)
        XCTAssertEqual(c.record.claimFailures, [:])
        XCTAssertEqual(c.record.waiting, [])
    }

    /// A read that failed says nothing about the task.
    func testAFailedReadForgetsNothing() async {
        let (rig, c) = swarm()
        _ = await run(10, rig, c)
        rig.backend.readyFails = true
        await rig.run(c)
        rig.backend.readyFails = false
        let tries = await run(40, rig, c)
        XCTAssertEqual(tries, [])
    }

    func testItIsLoggedOnce() async {
        for (outcome, line) in [(ClaimOutcome.conflict, "conflict it is open but assigned to Someone, so no agent can claim it"),
                                (.failed("br is locked"), "error its claim failed: br is locked")] {
            let (rig, c) = swarm(outcome)
            rig.backend.statuses["fx-1"] = TaskStatusReading(status: "open", assignee: "Someone")
            _ = await run(2_000, rig, c)
            XCTAssertEqual(logged(rig, c), [line])
            XCTAssertEqual(c.record.waiting.map(\.reason), [String(line.drop { $0 != " " }.dropFirst())])
        }
    }

    /// Another reason is news.
    func testANewReasonIsLoggedToo() async {
        let (rig, c) = swarm(.failed("br is locked"))
        _ = await run(10, rig, c)
        rig.backend.claimResults["fx-1"] = .conflict
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "in_progress", assignee: "Someone")
        _ = await run(60, rig, c)
        XCTAssertEqual(logged(rig, c), ["error its claim failed: br is locked", "conflict Someone claimed it first"])
    }

    func testNothingIsLeftOfItOnceItIsClaimed() async {
        for outcome in Self.failures {
            let (rig, c) = swarm(outcome)
            _ = await run(10, rig, c)
            rig.backend.claimResults = [:]
            let tries = await run(60, rig, c)
            XCTAssertEqual(tries, [50])
            XCTAssertEqual(c.record.agents.map(\.state), [.working])
            XCTAssertEqual(c.record.claimFailures, [:])
            XCTAssertEqual(c.record.waiting, [])
        }
    }

    func testTheWaitIsSavedWithTheSwarm() async throws {
        let (rig, c) = swarm()
        _ = await run(70, rig, c) // at 0 and 60, so the next is at 180
        rig.store.save([c.record])
        let again = rig.controller(try XCTUnwrap(rig.store.restore().first))
        await again.resumeAfterRestart()
        let tries = await run(120, rig, again)
        XCTAssertEqual(tries, [110])
    }

    /// The Mac's clock is set back an hour.
    func testAClockSetBackDoesNotStretchTheWait() async {
        let (rig, c) = swarm()
        _ = await run(10, rig, c)
        rig.now -= 3_600
        let tries = await run(5, rig, c)
        XCTAssertEqual(tries, [0])
    }

    /// Stopped while br is asked why: nothing is noted, or revived.
    func testAStopWhileTheReasonIsReadLeavesTheAgentDone() async {
        let (rig, c) = swarm()
        rig.backend.onStatus = { _ in c.stop(reason: "test") }
        _ = await run(5, rig, c)
        XCTAssertEqual(c.record.agents.map(\.state), [.done])
        XCTAssertEqual(c.record.state, .stopped)
    }

    // MARK: An agent that was prompted before

    /// BlueLake finished a task long ago, its tab is frozen, and the swarm wants it for fx-1, whose
    /// claim failed once already.
    private func finished(_ outcome: ClaimOutcome = .conflict) async -> (SwarmRig, SwarmController, UUID, AccountLease) {
        let rig = SwarmRig()
        rig.leases("codex-subs", 9)
        let lease = SwarmFixtures.lease("codex-subs", "Its own")
        let agent = rig.agent("BlueLake", lease: lease)
        rig.backend.ready = [task("fx-1")]
        rig.backend.claimResults["fx-1"] = outcome
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "open", assignee: nil)
        let c = rig.controller(rig.record(cap: 1, agents: [agent]))
        _ = await run(10, rig, c)
        XCTAssertEqual(rig.backend.claims.map(\.actor), ["BlueLake"], "precondition")
        XCTAssertNotNil(c.record.claimFailures["fx-1"], "precondition")
        return (rig, c, agent.session, lease)
    }

    /// Waking a frozen tab lights the display, and `/clear` ends what a person is doing in it.
    func testAFailingClaimNeitherWakesNorResetsTheAgent() async {
        for outcome in Self.failures {
            let (rig, c, session, _) = await finished(outcome)
            let woken = rig.host.woken.count, resets = rig.launcher.resets.count
            let tries = await run(3_000, rig, c)
            XCTAssertEqual(tries.count, 7, "\(outcome)")
            XCTAssertEqual(rig.host.woken.count, woken, "\(outcome)")
            XCTAssertEqual(rig.launcher.resets.count, resets, "\(outcome)")
            XCTAssertEqual(rig.launcher.created.count, 0, "\(outcome)")

            rig.backend.claimResults = [:]
            rig.evidence[session] = .started
            let before = rig.log.entries.count
            _ = await run(700, rig, c)
            let did = rig.log.entries.dropFirst(before).filter { !$0.hasPrefix("free ") }
            XCTAssertEqual(Array(did), ["claim fx-1 BlueLake", "wake", "reset BlueLake", "prompt BlueLake"], "\(outcome)")
            XCTAssertEqual(rig.launcher.delivered.map(\.session), [session], "\(outcome)")
            XCTAssertEqual(c.record.agent(session)?.state, .working, "\(outcome)")
            XCTAssertEqual(c.record.agent(session)?.task, "fx-1", "\(outcome)")
        }
    }

    func testTheRowSaysWhetherTheResetFailedOrTheAgentWasReplaced() async {
        for (marker, returns) in [("reset failed", true), ("reset failed", false), ("replaced", true), ("replaced", false)] {
            let (rig, c, session, _) = await finished()
            rig.backend.claimResults = [:]
            rig.backend.returnToOpenFails = returns ? [] : ["fx-1"]
            if marker == "replaced" { rig.launcher.cannotReset = [session] } else { rig.launcher.resetResults[session] = false }
            _ = await run(60, rig, c)
            XCTAssertEqual(c.record.agent(session)?.marker, marker, "returned: \(returns)")
        }
    }

    func testAResetThatFailsAfterTheClaimReturnsTheTask() async {
        let (rig, c, session, lease) = await finished()
        rig.backend.claimResults = [:]
        rig.launcher.resetResults[session] = false
        _ = await run(60, rig, c)
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
        let agent = c.record.agent(session)
        XCTAssertEqual(agent?.state, .idle)
        XCTAssertNil(agent?.task)
        XCTAssertEqual(agent?.excludedFromReuse, true)
        XCTAssertEqual(agent?.marker, "reset failed")
        XCTAssertEqual(rig.allocator.released, [lease])
        // As when nothing was claimed: a fresh agent takes the task.
        XCTAssertEqual(rig.backend.claims.map(\.actor), ["BlueLake", "BlueLake", "Agent1"])
        XCTAssertEqual(rig.launcher.created.map(\.task), ["fx-1"])
        XCTAssertFalse(rig.launcher.delivered.contains { $0.session == session })
        XCTAssertEqual(rig.launcher.delivered.count, 1)
    }

    func testAResetThatNeverEndsReturnsTheTask() async {
        let (rig, _, session, _) = await finished()
        rig.resetPatience = 0.05
        var record = SwarmRecord(id: UUID(), project: SwarmFixtures.project, cap: 1, poolCaps: [:], filter: .allReady, state: .running,
                                 agents: [rig.agent("GreyOwl")], createdAt: SwarmFixtures.at)
        record.claimFailures["fx-1"] = ClaimFailure(reason: "r", revision: "1", wait: 60, until: rig.now)
        rig.host.existing.remove(session)
        rig.backend.claimResults = [:]
        // Deaf to cancellation, and over long after the patience is.
        rig.launcher.duringReset = { await withCheckedContinuation { done in DispatchQueue.main.asyncAfter(deadline: .now() + 2) { done.resume() } } }
        let c = rig.controller(record)
        await rig.run(c)
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
        XCTAssertEqual(c.record.agents.first?.excludedFromReuse, true)
        XCTAssertEqual(rig.launcher.created.map(\.task), ["fx-1"])
    }

    /// The app quits during the reset.
    func testAQuitDuringTheResetReturnsTheTaskAtTheNextLaunch() async throws {
        let (rig, c, session, _) = await finished()
        rig.backend.claimResults = [:]
        var saved: SwarmRecord?, quit: SwarmRecord?
        c.onChange = { saved = $0 }
        rig.launcher.onReset = { quit = saved }
        _ = await run(60, rig, c)
        rig.store.save([try XCTUnwrap(quit)])
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
        let again = rig.controller(try XCTUnwrap(rig.store.restore().first))
        await again.reconcileAfterRestart()
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
        XCTAssertEqual(again.record.agent(session)?.state, .idle)
        XCTAssertNil(again.record.agent(session)?.task)
    }

    func testAStopDuringTheResetReturnsTheTask() async {
        for works in [true, false] {
            let (rig, c, session, lease) = await finished()
            rig.backend.claimResults = [:]
            rig.launcher.resetResults[session] = works
            rig.launcher.onReset = { c.stop(reason: "test") }
            _ = await run(60, rig, c)
            XCTAssertEqual(rig.backend.returned, ["fx-1"])
            XCTAssertEqual(c.record.agent(session)?.state, .done)
            XCTAssertNil(c.record.agent(session)?.task)
            XCTAssertEqual(rig.allocator.released, [lease])
            XCTAssertEqual(rig.launcher.delivered.count + rig.launcher.created.count, 0)
        }
    }

    /// br cannot take it back yet. The agent keeps it on record, so a quit is covered, until it can.
    func testATaskThatCannotGoBackYetIsTriedEachTick() async throws {
        let (rig, c, session, lease) = await finished()
        rig.backend.claimResults = [:]
        rig.backend.returnToOpenFails = ["fx-1"]
        rig.launcher.resetResults[session] = false
        _ = await run(60, rig, c)
        XCTAssertEqual(c.record.agent(session)?.task, "fx-1")
        XCTAssertEqual(c.record.agent(session)?.state, .starting)
        XCTAssertEqual(rig.launcher.created.count, 0, "nobody else can claim it")
        rig.backend.returnToOpenFails = []
        _ = await run(5, rig, c)
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
        XCTAssertNil(c.record.agent(session)?.task)
        XCTAssertEqual(c.record.agent(session)?.excludedFromReuse, true)
        XCTAssertEqual(rig.allocator.released, [lease])
    }
}
