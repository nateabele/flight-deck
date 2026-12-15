import XCTest
import IntakeKit
@testable import FlightDeck

/// A prompt that was typed is not a prompt that arrived. An agent that never starts a turn on its
/// task gives the task back; one that may have started keeps it.
@MainActor
final class SwarmLostLaunchTests: XCTestCase {
    private let key = ConfigKey(SwarmFixtures.block()).rawValue

    /// A swarm of one slot whose agent has been prompted with fx-1.
    private func prompted(_ rig: SwarmRig) async -> (SwarmController, SessionRef, AccountLease) {
        let lease = rig.leases("codex-subs", 2)[0]
        let ref = SessionRef(id: UUID(), agentName: "BlueLake")
        rig.launcher.createResults = [.success(ref)]
        rig.backend.ready = [SwarmFixtures.task("fx-1", SwarmFixtures.block())]
        let c = rig.controller(rig.record(cap: 1))
        await rig.run(c)
        XCTAssertEqual(c.record.agent(ref.id)?.state, .working)
        return (c, ref, lease)
    }

    private func later(_ rig: SwarmRig) { rig.now += SwarmTiming.lostPromptAfter }

    func testATaskWhoseAgentNeverStartedGoesToAnotherAgent() async {
        let rig = SwarmRig()
        let (c, ref, lease) = await prompted(rig)
        later(rig)
        rig.backend.onReturnToOpen = { [backend = rig.backend] in backend.ready = [SwarmFixtures.task($0, SwarmFixtures.block())] }
        await rig.run(c)
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
        let lost = c.record.agent(ref.id)
        XCTAssertEqual(lost?.state, .idle)
        XCTAssertNil(lost?.task)
        XCTAssertEqual(lost?.marker, "never started")
        XCTAssertEqual(lost?.excludedFromReuse, true)
        XCTAssertEqual(rig.allocator.released, [lease])
        XCTAssertTrue(rig.store.log(swarm: c.record.id).contains { $0.kind == .stuck && $0.task == "fx-1" })
        XCTAssertEqual(rig.backend.claims.map(\.task), ["fx-1", "fx-1"])
        XCTAssertEqual(rig.launcher.created.count, 2, "a fresh agent, not the one that never started")
    }

    /// The lease may come for the same task at the same moment, from either side.
    func testATaskThatAnAgentNeverStartedGoesBackOnce() async {
        for leaseIsFirst in [false, true] {
            let rig = SwarmRig()
            let (c, ref, lease) = await prompted(rig)
            later(rig)
            rig.backend.ready = []
            var second = false
            rig.backend.during = { call in
                guard call == "open fx-1", !second else { return }
                second = true
                if leaseIsFirst { await c.tick() } else {
                    let reclaimed = await c.reclaim(session: ref.id, reason: "silent for 60 minutes")
                    XCTAssertFalse(reclaimed)
                }
            }
            if leaseIsFirst {
                let reclaimed = await c.reclaim(session: ref.id, reason: "silent for 60 minutes")
                XCTAssertTrue(reclaimed)
            } else {
                await rig.run(c)
            }
            XCTAssertTrue(second)
            XCTAssertEqual(rig.backend.returned, ["fx-1"], "lease first: \(leaseIsFirst)")
            XCTAssertEqual(rig.allocator.released, [lease], "lease first: \(leaseIsFirst)")
            XCTAssertEqual(rig.locks.freed, ["free \(ref.id)"], "lease first: \(leaseIsFirst)")
        }
    }

    func testNothingIsTakenBeforeTheWaitIsUp() async {
        let rig = SwarmRig()
        let (c, _, _) = await prompted(rig)
        rig.now += SwarmTiming.lostPromptAfter - 1
        await rig.run(c)
        XCTAssertTrue(rig.backend.returned.isEmpty)
    }

    func testAnAgentSeenStartingATurnKeepsItsTaskHoweverLongItIdles() async {
        let rig = SwarmRig()
        let (c, ref, _) = await prompted(rig)
        c.turnStarted(ref.id)
        rig.now += 86_400
        await rig.run(c)
        XCTAssertTrue(rig.backend.returned.isEmpty)
    }

    func testAnAgentFoundWorkingOnATickCountsAsStarted() async {
        let rig = SwarmRig()
        let (c, ref, _) = await prompted(rig)
        rig.host.busy.insert(ref.id)
        await rig.run(c)
        rig.host.busy.remove(ref.id)
        rig.now += 86_400
        await rig.run(c)
        XCTAssertTrue(rig.backend.returned.isEmpty)
    }

    func testATranscriptThatShowsATurnCountsAsStarted() async {
        let rig = SwarmRig()
        let (c, ref, _) = await prompted(rig)
        rig.evidence[ref.id] = .started
        later(rig)
        await rig.run(c)
        XCTAssertTrue(rig.backend.returned.isEmpty)
        XCTAssertEqual(c.record.agent(ref.id)?.turnSeen, true)
    }

    func testAnAgentNobodyCanReadKeepsItsTask() async {
        let rig = SwarmRig()
        let (c, ref, _) = await prompted(rig)
        rig.evidence[ref.id] = .unknown
        rig.now += 86_400
        await rig.run(c)
        XCTAssertTrue(rig.backend.returned.isEmpty)
    }

    /// At a dialog, or with no status yet: not idle, so nothing is known.
    func testAnAgentThatIsNotIdleKeepsItsTask() async {
        let rig = SwarmRig()
        let (c, ref, _) = await prompted(rig)
        rig.host.atDialog.insert(ref.id)
        later(rig)
        await rig.run(c)
        XCTAssertTrue(rig.backend.returned.isEmpty)
    }

    func testATaskSomeoneElseHoldsOrThatIsClosedIsLeftAlone() async {
        let rig = SwarmRig()
        let (c, _, _) = await prompted(rig)
        later(rig)
        for status in [TaskStatusReading(status: "closed", assignee: "BlueLake"),
                       TaskStatusReading(status: "in_progress", assignee: "GreenFox")] {
            rig.backend.statuses["fx-1"] = status
            await rig.run(c)
        }
        rig.backend.statuses["fx-1"] = nil  // unreadable
        await rig.run(c)
        XCTAssertTrue(rig.backend.returned.isEmpty)
    }

    func testAnAgentThatStartsWhileTheTaskIsBeingReadKeepsIt() async {
        let rig = SwarmRig()
        let (c, ref, _) = await prompted(rig)
        later(rig)
        rig.backend.onStatus = { _ in c.turnStarted(ref.id) }
        await rig.run(c)
        XCTAssertTrue(rig.backend.returned.isEmpty)
    }

    /// The turn begins while br is opening the task: the agent is working, so the task is its own.
    func testAnAgentThatStartsWhileTheTaskGoesBackTakesItAgain() async {
        let rig = SwarmRig()
        let (c, ref, _) = await prompted(rig)
        later(rig)
        rig.backend.onReturnToOpen = { _ in c.turnStarted(ref.id) }
        await rig.run(c)
        XCTAssertEqual(rig.backend.claims.map(\.actor), ["BlueLake", "BlueLake"])
        XCTAssertEqual(c.record.agent(ref.id)?.state, .working)
        XCTAssertEqual(c.record.agent(ref.id)?.task, "fx-1")
        XCTAssertEqual(c.record.agent(ref.id)?.excludedFromReuse, false)
    }

    func testAGiveBackThatFailsIsTriedAgain() async {
        let rig = SwarmRig()
        let (c, ref, _) = await prompted(rig)
        later(rig)
        rig.backend.returnToOpenFails = ["fx-1"]
        await rig.run(c)
        XCTAssertEqual(c.record.agent(ref.id)?.task, "fx-1")
        rig.backend.returnToOpenFails = []
        await rig.run(c)
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
    }

    /// Three lost in a row is a broken launch, not bad luck: typing the prompt does not clear the count.
    func testThreeLostInARowPauseTheSwarm() async {
        let rig = SwarmRig()
        rig.leases("codex-subs", 4)
        let c = rig.controller(rig.record(cap: 1))
        rig.backend.ready = [SwarmFixtures.task("fx-1", SwarmFixtures.block())]
        rig.backend.onReturnToOpen = { [backend = rig.backend] in backend.ready = [SwarmFixtures.task($0, SwarmFixtures.block())] }
        await rig.run(c)
        for _ in 1...3 {
            later(rig)
            await rig.run(c)
        }
        XCTAssertEqual(rig.backend.returned, ["fx-1", "fx-1", "fx-1"])
        XCTAssertEqual(rig.launcher.created.count, 3)
        XCTAssertEqual(c.record.state, .paused)
        XCTAssertTrue(c.record.banner?.hasPrefix("Paused: 3 launches in a row failed") ?? false, c.record.banner ?? "nil")
    }

    /// An agent moved here from a stopped swarm, or by a hand-off, was already working.
    func testAnAdoptedAgentIsNotALostLaunch() async {
        let rig = SwarmRig()
        var old = rig.record(state: .stopped, agents: [rig.agent("BlueLake", state: .done, task: "fx-1")])
        old.stopCause = .byHand
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
        let c = rig.controller(rig.record(cap: 1))
        _ = await c.adopt(from: old)
        rig.now += 86_400
        await rig.run(c)
        XCTAssertTrue(rig.backend.returned.isEmpty)
    }

    func testARecordSavedBeforeTurnsWereWatchedStillLoads() throws {
        let rig = SwarmRig()
        let record = rig.record(agents: [rig.agent("BlueLake", state: .working, task: "fx-1")])
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        var agents = try XCTUnwrap(json["agents"] as? [[String: Any]])
        for key in ["turnSeen", "waitsOnPerson"] { agents[0][key] = nil }
        json["agents"] = agents
        json["launchRetry"] = nil
        let loaded = try JSONDecoder().decode(SwarmRecord.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(loaded.agents[0].turnSeen)
        XCTAssertNil(loaded.launchRetry)
    }

    // MARK: a claim that gets no answer

    /// br may have made the claim before it hung; treated as a plain failure, the task stayed in
    /// progress under an agent that was never told about it.
    func testAClaimThatLandedWithoutAnAnswerIsUsed() async {
        let rig = SwarmRig()
        rig.leases("codex-subs", 1)
        let ref = SessionRef(id: UUID(), agentName: "BlueLake")
        rig.launcher.createResults = [.success(ref)]
        rig.backend.ready = [SwarmFixtures.task("fx-1", SwarmFixtures.block())]
        rig.backend.claimResults["fx-1"] = .failed("br did not run")
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
        let c = rig.controller(rig.record(cap: 1))
        await rig.run(c)
        XCTAssertEqual(c.record.agent(ref.id)?.state, .working)
        XCTAssertEqual(c.record.agent(ref.id)?.task, "fx-1")
        XCTAssertEqual(rig.launcher.delivered.count, 1)
    }

    func testAClaimThatLandedForAnAgentStopRetiredGoesBack() async {
        let rig = SwarmRig()
        rig.leases("codex-subs", 1)
        rig.launcher.createResults = [.success(SessionRef(id: UUID(), agentName: "BlueLake"))]
        rig.backend.ready = [SwarmFixtures.task("fx-1", SwarmFixtures.block())]
        rig.backend.claimResults["fx-1"] = .failed("br did not run")
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
        let c = rig.controller(rig.record(cap: 1))
        rig.backend.onStatus = { _ in c.stop(reason: "stopped from the menu") }
        await rig.run(c)
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
        XCTAssertTrue(rig.launcher.delivered.isEmpty)
    }

    func testAClaimNobodyCanReadIsSettledOnceBrAnswers() async {
        let rig = SwarmRig()
        rig.leases("codex-subs", 1)
        let ref = SessionRef(id: UUID(), agentName: "BlueLake")
        rig.launcher.createResults = [.success(ref)]
        rig.backend.ready = [SwarmFixtures.task("fx-1", SwarmFixtures.block())]
        rig.backend.claimResults["fx-1"] = .failed("br did not run")
        let c = rig.controller(rig.record(cap: 1))
        await rig.run(c)
        XCTAssertEqual(c.record.agent(ref.id)?.pendingClaim, "fx-1", "unknown, so not forgotten")
        XCTAssertTrue(rig.launcher.delivered.isEmpty)

        rig.backend.ready = []
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
        await rig.run(c)
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
        XCTAssertNil(c.record.agent(ref.id)?.pendingClaim)
    }

    func testAClaimThatTrulyFailedFreesItsAgent() async {
        let rig = SwarmRig()
        rig.leases("codex-subs", 1)
        let ref = SessionRef(id: UUID(), agentName: "BlueLake")
        rig.launcher.createResults = [.success(ref)]
        rig.backend.ready = [SwarmFixtures.task("fx-1", SwarmFixtures.block())]
        rig.backend.claimResults["fx-1"] = .failed("database is locked")
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "open", assignee: nil)
        let c = rig.controller(rig.record(cap: 1))
        await c.tick(); await c.settle()
        XCTAssertEqual(c.record.agent(ref.id)?.state, .idle)
        XCTAssertNil(c.record.agent(ref.id)?.pendingClaim)
    }
}
