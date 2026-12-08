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
}
