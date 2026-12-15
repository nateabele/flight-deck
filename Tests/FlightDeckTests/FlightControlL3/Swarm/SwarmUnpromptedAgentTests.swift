import IntakeKit
import XCTest
@testable import FlightDeck

/// An agent whose claim failed was never given a prompt. Its context is clean, so the swarm claims
/// with it again as it is. Resetting it first is not only needless: an agent that cannot be reset is
/// given up for a fresh tab, so a claim that went on failing opened a tab every five seconds.
@MainActor
final class SwarmUnpromptedAgentTests: XCTestCase {
    private static let failures: [ClaimOutcome] = [.conflict, .failed("br is locked")]

    /// A running swarm whose every agent cannot be reset, with fx-1 ready and its claim failing.
    private func failing(_ outcome: ClaimOutcome, leases: Int = 9) -> (SwarmRig, SwarmController) {
        let rig = SwarmRig()
        rig.leases("codex-subs", leases)
        let inserted = rig.launcher.onCreate
        rig.launcher.onCreate = { [unowned rig] ref in
            inserted?(ref)
            rig.launcher.resetResults[ref.id] = false
        }
        rig.backend.ready = [SwarmFixtures.task("fx-1", SwarmFixtures.block())]
        rig.backend.claimResults["fx-1"] = outcome
        rig.backend.statuses["fx-1"] = TaskStatusReading(status: "open", assignee: nil)
        return (rig, rig.controller(rig.record(cap: 3)))
    }

    private func ticks(_ count: Int, _ rig: SwarmRig, _ c: SwarmController) async {
        // Past the longest wait after a claim that failed, so each of them tries again.
        for _ in 0..<count { rig.now += ClaimFailure.longestWait; await rig.run(c) }
    }

    private func assertOneTab(_ rig: SwarmRig, _ outcome: ClaimOutcome, line: UInt = #line) {
        XCTAssertEqual(rig.launcher.created.count, 1, "\(outcome): tabs", line: line)
        XCTAssertEqual(rig.allocator.released, [], "\(outcome): its account stays its own", line: line)
        XCTAssertEqual(rig.launcher.resets, [], "\(outcome)", line: line)
        XCTAssertEqual(rig.host.woken, [], "\(outcome): a tab is not woken for a claim that fails", line: line)
    }

    func testAClaimThatKeepsFailingOpensOneTab() async throws {
        for outcome in Self.failures {
            let (rig, c) = failing(outcome)
            await ticks(20, rig, c)
            XCTAssertEqual(rig.backend.claims.count, 20, "\(outcome): tried each tick")
            XCTAssertEqual(rig.allocator.leaseCalls.count, 1, "\(outcome)")
            assertOneTab(rig, outcome)

            rig.backend.claimResults = [:]
            await ticks(1, rig, c)
            assertOneTab(rig, outcome)
            let agent = try XCTUnwrap(c.record.agents.first)
            XCTAssertEqual(rig.launcher.delivered.map(\.session), [agent.session], "\(outcome): that same tab is prompted")
            XCTAssertEqual(agent.state, .working)
            XCTAssertEqual(agent.task, "fx-1")
        }
    }

    func testAnAgentThatWasPromptedStillGetsAFreshTab() async throws {
        for outcome in Self.failures {
            let (rig, c) = failing(outcome)
            await ticks(1, rig, c)
            rig.backend.claimResults = [:]
            await ticks(1, rig, c)
            let first = try XCTUnwrap(c.record.agents.first)
            rig.backend.statuses["fx-1"] = TaskStatusReading(status: "closed", assignee: first.agentName)
            rig.backend.ready = [SwarmFixtures.task("fx-2", SwarmFixtures.block())]
            await c.taskSetChanged(inProgress: [])
            XCTAssertEqual(rig.launcher.resets, [first.session], "\(outcome)")
            XCTAssertEqual(rig.launcher.created.map(\.task), ["fx-1", "fx-2"], "\(outcome)")
            XCTAssertEqual(rig.allocator.released, [first.lease?.lease].compactMap { $0 }, "\(outcome): the first's account goes back")
        }
    }

    /// A tab that has only just opened, or an agent that reports only its turns, shows nothing at all.
    func testATabThatShowsNoStatusIsUsedAgain() async {
        for outcome in Self.failures {
            let (rig, c) = failing(outcome)
            let made = rig.launcher.onCreate
            rig.launcher.onCreate = { [unowned rig] ref in made?(ref); rig.host.statusless.insert(ref.id) }
            await ticks(20, rig, c)
            assertOneTab(rig, outcome)
        }
    }

    /// A tab someone is using is left to them.
    func testATabAtWorkIsNotUsedAgain() async throws {
        let (rig, c) = failing(.conflict)
        await ticks(1, rig, c)
        rig.host.busy.insert(try XCTUnwrap(c.record.agents.first).session)
        await ticks(5, rig, c)
        XCTAssertEqual(rig.launcher.created.count, 2)
    }

    /// Its own pool is full, so the agent runs on another, and is not what the task's block asks for.
    func testASpilledAgentIsUsedAgain() async {
        for outcome in Self.failures {
            let (rig, c) = failing(outcome, leases: 1)
            _ = rig.allocator.lease(pool: "codex-subs")
            rig.leases("claude-subs", 9)
            rig.router.spills["tests"] = Assignment(block: SwarmFixtures.block("claude-subs", model: "opus", agent: .claude))
            await ticks(20, rig, c)
            XCTAssertEqual(rig.launcher.created.map(\.block.pool), ["claude-subs"], "\(outcome)")
            assertOneTab(rig, outcome)
            rig.backend.claimResults = [:]
            await ticks(1, rig, c)
            XCTAssertEqual(rig.launcher.delivered.map(\.session), c.record.agents.map(\.session), "\(outcome)")
        }
    }

    // MARK: Across a restart

    /// The record, saved and read back, under a new controller.
    private func relaunch(_ rig: SwarmRig, _ saved: SwarmRecord, edit: (inout [String: Any]) -> Void = { _ in }) async throws -> SwarmController {
        rig.store.save([saved])
        rig.now += ClaimFailure.longestWait
        var file = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: rig.store.fileURL)) as? [String: Any])
        edit(&file)
        try JSONSerialization.data(withJSONObject: file).write(to: rig.store.fileURL)
        let c = rig.controller(try XCTUnwrap(rig.store.restore().first))
        await c.reconcileAfterRestart()
        await c.resumeAfterRestart()
        await c.settle()
        return c
    }

    func testARestartKeepsTheSameTab() async throws {
        for outcome in Self.failures {
            let (rig, c) = failing(outcome)
            await ticks(3, rig, c)
            let again = try await relaunch(rig, c.record)
            await ticks(3, rig, again)
            assertOneTab(rig, outcome)
        }
    }

    /// Saved by an app that did not note it: it may have been prompted.
    func testAnAgentNothingIsKnownOfIsReset() async throws {
        let (rig, c) = failing(.conflict)
        await ticks(1, rig, c)
        rig.backend.claimResults = [:] // a claim that fails again resets nobody
        _ = try await relaunch(rig, c.record) { file in
            var swarms = file["swarms"] as? [[String: Any]] ?? []
            var agents = swarms[0]["agents"] as? [[String: Any]] ?? []
            agents[0]["neverPrompted"] = nil
            swarms[0]["agents"] = agents
            file["swarms"] = swarms
        }
        XCTAssertEqual(rig.launcher.resets.count, 1)
    }

    /// The app dies as the prompt is typed. What was saved before that must already say so.
    func testACrashDuringThePromptCountsAsPrompted() async throws {
        let (rig, c) = failing(.conflict)
        rig.backend.claimResults = [:]
        var saved: SwarmRecord?, atPrompt: SwarmRecord?
        c.onChange = { saved = $0 }
        rig.launcher.onDeliver = { if atPrompt == nil { atPrompt = saved } }
        await ticks(1, rig, c)
        let crashed = try XCTUnwrap(atPrompt)
        rig.backend.ready = [SwarmFixtures.task("fx-2", SwarmFixtures.block())]
        _ = try await relaunch(rig, crashed)
        XCTAssertEqual(rig.launcher.resets, crashed.agents.map(\.session))
    }
}
