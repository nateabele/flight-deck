import XCTest
import IntakeKit
@testable import FlightDeck

/// A swarm that paused itself over failing launches tries again by itself, one launch at a time,
/// waiting longer after each failure.
@MainActor
final class SwarmLaunchRetryTests: XCTestCase {
    private let failure = SpawnError.launchFailed("codex did not start")

    private func fail(_ rig: SwarmRig, _ count: Int) {
        rig.launcher.createResults = Array(repeating: .failure(failure), count: count)
    }

    /// A swarm of three slots that has just paused itself, with three ready tasks.
    private func selfPaused(_ rig: SwarmRig) async -> SwarmController {
        rig.leases("codex-subs", 12)
        fail(rig, 3)
        rig.backend.ready = ["fx-1", "fx-2", "fx-3"].map { SwarmFixtures.task($0, SwarmFixtures.block()) }
        let c = rig.controller(rig.record(cap: 3))
        await rig.run(c)
        XCTAssertEqual(c.record.state, .paused)
        return c
    }

    func testItTriesAgainWhenTheWaitIsUpAndNotBefore() async {
        let rig = SwarmRig()
        let c = await selfPaused(rig)
        rig.now += SwarmTiming.launchRetryWaits[0] - 1
        await rig.run(c)
        XCTAssertEqual(c.record.state, .paused)
        XCTAssertEqual(rig.launcher.created.count, 3)
        rig.now += 1
        await rig.run(c)
        XCTAssertEqual(c.record.state, .running)
        XCTAssertNil(c.record.banner)
    }

    func testTheBannerSaysItWillTryAgain() async {
        let c = await selfPaused(SwarmRig())
        XCTAssertTrue(c.record.banner?.contains(" · Tries again at ") ?? false, c.record.banner ?? "nil")
    }

    func testOnlyOneLaunchIsTriedAndAFailureWaitsLonger() async {
        let rig = SwarmRig()
        let c = await selfPaused(rig)
        var launches = 3
        for wait in SwarmTiming.launchRetryWaits + [SwarmTiming.launchRetryWaits.last!] {
            rig.now += wait - 1
            await rig.run(c)
            XCTAssertEqual(rig.launcher.created.count, launches, "not before \(wait)")
            fail(rig, 3)
            rig.now += 1
            await rig.run(c)
            launches += 1
            XCTAssertEqual(rig.launcher.created.count, launches, "one launch after \(wait)")
            XCTAssertEqual(c.record.state, .paused)
        }
    }

    func testAnAgentThatStartsWorkingEndsTheTrial() async {
        let rig = SwarmRig()
        let c = await selfPaused(rig)
        rig.launcher.createResults = []
        rig.now += SwarmTiming.launchRetryWaits[0]
        await rig.run(c)
        XCTAssertEqual(rig.launcher.created.count, 4, "one at a time until one works")
        await rig.run(c)
        XCTAssertEqual(rig.launcher.created.count, 4, "typed is not started")
        let agent = c.record.agents.first { $0.state == .working }!
        c.turnStarted(agent.session)
        XCTAssertNil(c.record.launchRetry)
        XCTAssertEqual(c.record.spawnFailures, [:])
        await rig.run(c)
        XCTAssertEqual(rig.launcher.created.count, 6, "the other slots fill")
    }

    /// Its claim failed, so it sat unused for a while. Someone may have used it, and left it at a dialog.
    func testATrialTabThatWaitedForItsClaimIsNotClosed() async {
        let rig = SwarmRig()
        let c = await selfPaused(rig)
        let ref = SessionRef(id: UUID(), agentName: "BlueLake")
        rig.launcher.createResults = [.success(ref)]
        rig.backend.ready = [SwarmFixtures.task("fx-1", SwarmFixtures.block())]
        rig.backend.claimResults["fx-1"] = .conflict
        rig.now += SwarmTiming.launchRetryWaits[0]
        await rig.run(c)
        XCTAssertEqual(c.record.agent(ref.id)?.state, .idle)
        rig.backend.claimResults = [:]
        rig.launcher.deliverFailures[ref.id] = .composerTimeout
        rig.now += ClaimFailure.firstWait
        await rig.run(c)
        XCTAssertEqual(rig.launcher.delivered.map(\.session), [ref.id])
        XCTAssertEqual(rig.launcher.discarded, [])
    }

    func testAResumeByHandStartsAfresh() async {
        let rig = SwarmRig()
        let c = await selfPaused(rig)
        rig.launcher.createResults = []
        await c.resume(); await c.settle()
        XCTAssertNil(c.record.launchRetry)
        XCTAssertEqual(rig.launcher.created.count, 6, "all three slots, not one")
    }

    func testAPauseByHandIsNeverResumed() async {
        let rig = SwarmRig()
        let c = rig.controller(rig.record(state: .paused))
        rig.backend.ready = [SwarmFixtures.task("fx-1", SwarmFixtures.block())]
        rig.now += 86_400
        await rig.run(c)
        XCTAssertEqual(c.record.state, .paused)
    }

    /// `flightdeck swarm pause` on a swarm that will retry: the person wants it to stay paused.
    func testPausingASelfPausedSwarmByHandKeepsItPaused() async {
        let rig = SwarmRig()
        let c = await selfPaused(rig)
        c.pause()
        rig.now += 86_400
        await rig.run(c)
        XCTAssertEqual(c.record.state, .paused)
        XCTAssertNil(c.record.banner)
    }

    /// Pausing during the trial is a pause by hand too.
    func testPausingDuringTheTrialKeepsItPaused() async {
        let rig = SwarmRig()
        let c = await selfPaused(rig)
        rig.launcher.createResults = []
        rig.now += SwarmTiming.launchRetryWaits[0]
        await rig.run(c)
        c.pause()
        rig.now += 86_400
        await rig.run(c)
        XCTAssertEqual(c.record.state, .paused)
    }

    /// A pause saved by a build that had no retry: it has waited long enough.
    func testAPauseSavedByAnOlderBuildIsRetried() async {
        let rig = SwarmRig()
        rig.leases("codex-subs", 1)
        var record = rig.record(cap: 1, state: .paused)
        record.banner = "Paused: 3 launches in a row failed for k — no login"
        rig.backend.ready = [SwarmFixtures.task("fx-1", SwarmFixtures.block())]
        let c = rig.controller(record)
        await rig.run(c)
        XCTAssertEqual(c.record.state, .running)
        XCTAssertEqual(rig.backend.claims.map(\.task), ["fx-1"])
    }

    /// After a relaunch nothing is claimed until the reconciler has said which intake owns what.
    func testARestoredPauseWaitsForTheFirstPass() async {
        let rig = SwarmRig()
        var record = rig.record(cap: 1, state: .paused)
        record.banner = "Paused: 3 launches in a row failed for k — no login"
        rig.mayStart = false
        let c = rig.controller(record)
        await rig.run(c)
        XCTAssertEqual(c.record.state, .paused)
    }

    func testTheRetrySurvivesARestart() async throws {
        let rig = SwarmRig()
        let c = await selfPaused(rig)
        rig.store.save([c.record])
        let restored = try XCTUnwrap(rig.store.restore().first)
        XCTAssertEqual(restored.launchRetry, c.record.launchRetry)
        XCTAssertNotNil(restored.launchRetry)
    }

    /// The first three stuck tabs stay open to show why; one an hour after that would bury the sidebar.
    func testATrialsStuckTabIsClosed() async {
        let rig = SwarmRig()
        let c = await selfPaused(rig)
        let ref = SessionRef(id: UUID(), agentName: "BlueLake")
        rig.launcher.createResults = [.success(ref)]
        rig.launcher.deliverFailures[ref.id] = .composerTimeout
        rig.now += SwarmTiming.launchRetryWaits[0]
        await rig.run(c)
        XCTAssertEqual(rig.launcher.discarded, [ref.id])
        XCTAssertEqual(c.record.state, .paused)
    }

    // MARK: review follow-ups

    /// An agent from before the failures says nothing about new launches: its finishing a task must
    /// not cut the wait short.
    func testAnOlderAgentFinishingItsTaskDoesNotEndTheWait() async {
        let rig = SwarmRig(); rig.leases("codex-subs", 6)
        let old = rig.agent("BlueLake", state: .working, task: "fx-0")
        rig.launcher.createResults = Array(repeating: .failure(failure), count: 3)
        rig.backend.ready = ["fx-1", "fx-2", "fx-3"].map { SwarmFixtures.task($0, SwarmFixtures.block()) }
        let c = rig.controller(rig.record(cap: 4, agents: [old]))
        await rig.run(c)
        XCTAssertEqual(c.record.state, .paused)
        let retry = c.record.launchRetry
        c.turnStarted(old.session)
        rig.backend.statuses["fx-0"] = TaskStatusReading(status: "closed", assignee: "BlueLake")
        await c.taskSetChanged(inProgress: [])
        XCTAssertEqual(c.record.state, .paused)
        XCTAssertEqual(c.record.launchRetry, retry)
    }

    /// In a trial, a reused agent working is no proof that a new tab launches.
    func testAReusedAgentDoesNotEndTheTrial() async {
        let rig = SwarmRig()
        let c = await selfPaused(rig)
        let old = rig.agent("BlueLake", lease: SwarmFixtures.lease("codex-subs", "A"))
        var record = c.record
        record.agents.append(old)
        let next = rig.controller(record)
        rig.now += SwarmTiming.launchRetryWaits[0]
        await rig.run(next)
        XCTAssertEqual(next.record.agent(old.session)?.state, .working)
        next.turnStarted(old.session)
        XCTAssertNotNil(next.record.launchRetry)
    }

    func testAReusedTabIsNeverClosedByATrial() async {
        let rig = SwarmRig()
        let c = await selfPaused(rig)
        let old = rig.agent("BlueLake", lease: SwarmFixtures.lease("codex-subs", "A"))
        rig.launcher.deliverFailures[old.session] = .composerTimeout
        var record = c.record
        record.agents.append(old)
        let next = rig.controller(record)
        rig.now += SwarmTiming.launchRetryWaits[0]
        await rig.run(next)
        XCTAssertEqual(next.record.agent(old.session)?.marker, "stuck at start")
        XCTAssertTrue(rig.launcher.discarded.isEmpty)
    }

    func testATrialTabSomeoneIsUsingIsNotClosed() async {
        let rig = SwarmRig()
        let c = await selfPaused(rig)
        let ref = SessionRef(id: UUID(), agentName: "BlueLake")
        rig.launcher.createResults = [.success(ref)]
        rig.launcher.deliverFailures[ref.id] = .composerTimeout
        rig.launcher.onDeliver = { [host = rig.host] in host.busy.insert(ref.id) }
        rig.now += SwarmTiming.launchRetryWaits[0]
        await rig.run(c)
        XCTAssertTrue(rig.launcher.discarded.isEmpty)
    }

    func testDrainThenPauseStaysPaused() async {
        let rig = SwarmRig()
        let old = rig.agent("BlueLake", state: .working, task: "fx-0")
        rig.leases("codex-subs", 6)
        rig.launcher.createResults = Array(repeating: .failure(failure), count: 3)
        rig.backend.ready = ["fx-1", "fx-2", "fx-3"].map { SwarmFixtures.task($0, SwarmFixtures.block()) }
        rig.evidence[old.session] = .unknown
        let c = rig.controller(rig.record(cap: 4, agents: [old]))
        await rig.run(c)
        c.drain()
        c.pause()
        rig.now += 86_400
        await rig.run(c)
        XCTAssertEqual(c.record.state, .paused)
    }

    /// Its process ended with the tab open: never idle, never working. The swarm goes on without it.
    func testATrialAgentNothingIsKnownAboutDoesNotHoldTheSwarmForever() async {
        let rig = SwarmRig()
        let c = await selfPaused(rig)
        let ref = SessionRef(id: UUID(), agentName: "BlueLake")
        rig.launcher.createResults = [.success(ref)]
        rig.now += SwarmTiming.launchRetryWaits[0]
        await rig.run(c)
        rig.host.atDialog.insert(ref.id)
        let launched = rig.launcher.created.count
        rig.now += 2 * SwarmTiming.lostPromptAfter
        await rig.run(c)
        XCTAssertEqual(rig.launcher.created.count, launched, "still waited for")
        rig.now += 1
        await rig.run(c)
        XCTAssertEqual(rig.launcher.created.count, launched + 1)
    }
}
