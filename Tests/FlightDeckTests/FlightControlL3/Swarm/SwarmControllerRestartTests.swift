import XCTest
import IntakeKit
@testable import FlightDeck

/// Spec §2 and the crash-mid-claim Review Focus item. A launch the crash interrupted never
/// reached its prompt, so the agent never heard about the task: whatever claim landed goes back
/// to open, and the agent is idle and reusable.
@MainActor
final class SwarmControllerRestartTests: XCTestCase {
    func testRestoreReopensAClaimThatLandedBeforeTheCrash() async {
        let rig = SwarmRig()
        var a = rig.agent("BlueLake", state: .starting)
        a.pendingClaim = "fx-1"
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
        let c = rig.controller(rig.record(state: .paused, agents: [a]))
        await c.reconcileAfterRestart()
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
        XCTAssertEqual(c.record.agent(a.session)?.state, .idle)
        XCTAssertNil(c.record.agent(a.session)?.pendingClaim)
    }

    func testRestoreDropsAPendingClaimThatNeverLanded() async {
        let rig = SwarmRig()
        var a = rig.agent("BlueLake", state: .starting)
        a.pendingClaim = "fx-1"
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "open", assignee: nil)
        let c = rig.controller(rig.record(state: .paused, agents: [a]))
        await c.reconcileAfterRestart()
        XCTAssertTrue(rig.backend.returned.isEmpty, "a task that is already open needs no reopening")
        XCTAssertEqual(c.record.agent(a.session)?.state, .idle)
        XCTAssertNil(c.record.agent(a.session)?.pendingClaim)
    }

    func testRestoreNeverTouchesAClaimAnotherAgentHolds() async {
        let rig = SwarmRig()
        var a = rig.agent("BlueLake", state: .starting)
        a.pendingClaim = "fx-1"
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "in_progress", assignee: "RedFox")
        let c = rig.controller(rig.record(state: .paused, agents: [a]))
        await c.reconcileAfterRestart()
        XCTAssertTrue(rig.backend.returned.isEmpty)
        XCTAssertEqual(c.record.agent(a.session)?.state, .idle)
    }

    func testAnUnreadableClaimIsLeftForALaterRetry() async {
        let rig = SwarmRig()
        var a = rig.agent("BlueLake", state: .starting)
        a.pendingClaim = "fx-1"
        // No status scripted: the read returns nil.
        let c = rig.controller(rig.record(state: .paused, agents: [a]))
        await c.reconcileAfterRestart()
        XCTAssertTrue(rig.backend.returned.isEmpty, "an unreadable status is never a reason to reopen")
        XCTAssertEqual(c.record.agent(a.session)?.pendingClaim, "fx-1", "and the claim is not dropped")
        XCTAssertEqual(c.record.agent(a.session)?.state, .starting)
    }

    func testAClaimedButUnpromptedStarterAlsoGivesItsClaimBack() async {
        let rig = SwarmRig()
        let a = rig.agent("BlueLake", state: .starting, task: "fx-1")
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
        let c = rig.controller(rig.record(state: .paused, agents: [a]))
        await c.reconcileAfterRestart()
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
        XCTAssertNil(c.record.agent(a.session)?.task)
    }

    func testWorkingAgentsAreLeftWorking() async {
        let rig = SwarmRig()
        let a = rig.agent("BlueLake", state: .working, task: "fx-1")
        let c = rig.controller(rig.record(state: .paused, agents: [a]))
        await c.reconcileAfterRestart()
        XCTAssertEqual(c.record.agent(a.session)?.state, .working)
        XCTAssertTrue(rig.backend.returned.isEmpty)
    }

    func testARestoredSwarmClaimsNothingUntilResumed() async throws {
        let rig = SwarmRig()
        rig.leases("codex-subs", 1)
        rig.store.save([rig.record(cap: 1, state: .running)])
        let restored = try XCTUnwrap(rig.store.restore().first)
        XCTAssertEqual(restored.banner, SwarmStore.restartBanner)
        rig.backend.ready = [SwarmFixtures.task("fx-1", SwarmFixtures.block())]
        let c = rig.controller(restored)
        await rig.run(c)
        XCTAssertTrue(rig.backend.claims.isEmpty)
        await c.resume(); await c.settle()
        XCTAssertEqual(rig.backend.claims.map(\.task), ["fx-1"])
    }

    /// Only the restart's own pause is lifted: a swarm paused by hand, or by its failing launches,
    /// before the restart stays paused.
    func testResumeAfterRestartLiftsOnlyTheRestartsPause() async {
        let rig = SwarmRig()
        var restarted = rig.record(state: .paused); restarted.banner = SwarmStore.restartBanner
        let c = rig.controller(restarted)
        await c.resumeAfterRestart()
        XCTAssertNotEqual(c.record.state, .paused, "resumed (and, with nothing ready, it then stops itself)")
        XCTAssertNil(c.record.banner)

        let byHand = rig.controller(rig.record(state: .paused))
        await byHand.resumeAfterRestart()
        XCTAssertEqual(byHand.record.state, .paused)

        var failing = rig.record(state: .paused); failing.banner = "Paused: 3 launches in a row failed for k — no login"
        let selfPaused = rig.controller(failing)
        await selfPaused.resumeAfterRestart()
        XCTAssertEqual(selfPaused.record.state, .paused)
    }

    func testAnUnreadableRestoredClaimIsRetriedOnTheNextTickEvenWhilePaused() async {
        let rig = SwarmRig()
        var a = rig.agent("BlueLake", state: .starting)
        a.pendingClaim = "fx-1"
        let c = rig.controller(rig.record(state: .paused, agents: [a]))
        await c.reconcileAfterRestart()
        XCTAssertEqual(c.record.agent(a.session)?.state, .starting)
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
        await c.tick()
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
        XCTAssertEqual(c.record.agent(a.session)?.state, .idle)
        XCTAssertNil(c.record.agent(a.session)?.pendingClaim)
        await c.tick()
        XCTAssertEqual(rig.backend.returned, ["fx-1"], "reconciled once, never again")
    }

    func testAFailedReopenLeavesTheRestoredAgentUntouchedUntilItSucceeds() async {
        let rig = SwarmRig()
        var a = rig.agent("BlueLake", state: .starting)
        a.pendingClaim = "fx-1"
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
        rig.backend.returnToOpenFails = ["fx-1"]
        let c = rig.controller(rig.record(state: .paused, agents: [a]))
        await c.reconcileAfterRestart()
        XCTAssertEqual(c.record.agent(a.session)?.pendingClaim, "fx-1")
        XCTAssertEqual(c.record.agent(a.session)?.state, .starting)
        rig.backend.returnToOpenFails = []
        await c.tick()
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
        XCTAssertNil(c.record.agent(a.session)?.pendingClaim)
        XCTAssertEqual(c.record.agent(a.session)?.state, .idle)
    }

    func testAFailedReopenOfAClosedTabsClaimKeepsItsRecordUntilItSucceeds() async {
        let rig = SwarmRig()
        let a = rig.agent("BlueLake", state: .working, task: "fx-1")
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
        rig.backend.returnToOpenFails = ["fx-1"]
        let c = rig.controller(rig.record(state: .running, agents: [a]))
        rig.host.existing.remove(a.session)
        await c.tick()
        XCTAssertEqual(c.record.agent(a.session)?.task, "fx-1")
        XCTAssertEqual(c.record.agent(a.session)?.state, .working)
        rig.backend.returnToOpenFails = []
        await c.tick()
        XCTAssertEqual(rig.backend.returned, ["fx-1"])
        XCTAssertNil(c.record.agent(a.session)?.task)
        XCTAssertEqual(c.record.agent(a.session)?.state, .done)
    }

    /// Turn Off's stop() can retire a restored agent while its claim is read; the give-back must
    /// not then set it idle again with a lease stop() already released.
    func testStopDuringARestoredReconcileDoesNotReviveTheAgent() async {
        let rig = SwarmRig()
        let lease = SwarmFixtures.lease("codex-subs", "A")
        var a = rig.agent("BlueLake", lease: lease, state: .starting)
        a.pendingClaim = "fx-1"
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
        let c = rig.controller(rig.record(state: .paused, agents: [a]))
        rig.backend.onStatus = { _ in c.stop(reason: "Flight Control turned off") }
        await c.reconcileAfterRestart()
        XCTAssertEqual(c.record.agent(a.session)?.state, .done)
        XCTAssertNil(c.record.agent(a.session)?.pendingClaim, "the claim was given back")
        XCTAssertEqual(rig.allocator.released, [lease])
    }
}
