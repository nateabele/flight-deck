import FleetKit
import XCTest
import IntakeKit
@testable import FlightDeck

/// A task the lease takes back from a silent agent. Every refusal leaves the agent as it was.
@MainActor
final class SwarmReclaimTests: XCTestCase {
    /// A paused swarm (so nothing else moves) whose BlueLake works on t1, as br shows it.
    private func working(_ rig: SwarmRig) -> (SwarmController, SwarmAgentRecord, AccountLease) {
        let lease = SwarmFixtures.lease("codex-subs", "A")
        let agent = rig.agent("BlueLake", lease: lease, state: .working, task: "t1")
        rig.backend.statuses["t1"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
        return (rig.controller(rig.record(state: .paused, agents: [agent])), agent, lease)
    }

    private func reclaim(_ c: SwarmController, _ agent: SwarmAgentRecord, stillDue: () -> Bool = { true }) async -> Bool {
        await c.reclaim(session: agent.session, reason: "silent for 60 minutes", stillDue: stillDue)
    }

    private func assertUntouched(_ rig: SwarmRig, _ c: SwarmController, _ agent: SwarmAgentRecord,
                                 file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(rig.backend.returned, [], file: file, line: line)
        XCTAssertEqual(rig.backend.comments.count, 0, file: file, line: line)
        XCTAssertEqual(rig.allocator.released, [], file: file, line: line)
        XCTAssertEqual(rig.locks.freed, [], file: file, line: line)
        XCTAssertEqual(rig.host.told.count, 0, file: file, line: line)
        XCTAssertEqual(c.record.agent(agent.session), agent, file: file, line: line)
    }

    func testAReclaimReturnsTheTaskAndKeepsTheTab() async {
        let rig = SwarmRig()
        let (c, agent, lease) = working(rig)
        let done = await reclaim(c, agent)
        XCTAssertTrue(done)
        XCTAssertEqual(rig.backend.returned, ["t1"])
        XCTAssertEqual(rig.backend.comments.map(\.id), ["t1"])
        XCTAssertEqual(rig.backend.comments.map(\.text),
                       ["Returned by Flight Deck: BlueLake was silent for 60 minutes. Its tab is still open."])
        let after = c.record.agent(agent.session)
        XCTAssertEqual(after?.state, .done)
        XCTAssertEqual(after?.excludedFromReuse, true)
        XCTAssertNil(after?.task)
        XCTAssertTrue(rig.host.sessionExists(agent.session))
        XCTAssertEqual(rig.store.log(swarm: c.record.id).filter { $0.kind == .reclaim }.map(\.task), ["t1"])

        let again = await reclaim(c, agent)
        XCTAssertFalse(again)
        c.stop(reason: "test")
        await rig.run(c)
        XCTAssertEqual(rig.allocator.released, [lease], "released once")
        XCTAssertEqual(rig.backend.returned, ["t1"])
    }

    func testTheCommentListsWhatMayBeUncommitted() async {
        let rig = SwarmRig()
        let (c, agent, _) = working(rig)
        // Edited while br answered, so read only once the task is back.
        rig.backend.during = { [unowned rig] call in
            if call == "open t1" { rig.locks.held[agent.session] = (1...22).map { "Sources/F\($0).swift" } }
        }
        _ = await reclaim(c, agent)
        XCTAssertEqual(rig.locks.freed, ["free \(agent.session)"], "read, then freed")
        for text in [rig.backend.comments.first?.text ?? "", rig.host.told.first?.text ?? ""] {
            XCTAssertTrue(text.contains("- Sources/F20.swift"), text)
            XCTAssertFalse(text.contains("F21"), text)
            XCTAssertTrue(text.contains("+2 more"), text)
        }
    }

    // MARK: The agent is told

    func testTheAgentIsToldThatItsTaskWasReturned() async {
        for files in [[], ["a.swift", "b.swift"]] {
            let rig = SwarmRig()
            let (c, agent, _) = working(rig)
            rig.locks.held[agent.session] = files
            _ = await reclaim(c, agent)
            XCTAssertEqual(rig.host.told.map(\.session), [agent.session])
            XCTAssertEqual(rig.host.told.map(\.text), [
                "Flight Deck returned task t1 because you were silent for 60 minutes. Do not go on with it: another agent may have it now."
                    + (files.isEmpty ? "" : "\n\nThese files may hold your uncommitted work. Leave them as they are:\n- a.swift\n- b.swift"),
            ])
            XCTAssertNil(PromptText.rejection(for: rig.host.told.first?.text ?? ""))
            let order = ["open t1", "free \(agent.session)", "comment t1", "tell"].map { rig.log.index(of: $0) ?? -1 }
            XCTAssertEqual(order, order.sorted(), "\(rig.log.entries)")
            XCTAssertFalse(order.contains(-1), "\(rig.log.entries)")
            XCTAssertEqual(rig.host.woken, [])
        }
    }

    /// Nobody is there to read it, and typed into what is left of the tab it could run.
    func testAnAgentWhoseProcessEndedIsNotTold() async {
        let rig = SwarmRig()
        let (c, agent, _) = working(rig)
        rig.host.ended = [agent.session]
        let done = await c.reclaim(session: agent.session, reason: "its process ended")
        XCTAssertTrue(done)
        XCTAssertEqual(rig.backend.comments.count, 1)
        XCTAssertEqual(rig.host.told.count, 0)
    }

    /// A comment that fails does not keep the agent from being told.
    func testTheAgentIsToldThoughTheCommentFailed() async {
        let rig = SwarmRig()
        let (c, agent, _) = working(rig)
        rig.backend.commentFails = true
        _ = await reclaim(c, agent)
        XCTAssertEqual(rig.host.told.count, 1)
    }

    // MARK: What it is owed

    /// BlueLake's task was taken back while its tab could not be told, as a frozen one cannot.
    private func owing(_ rig: SwarmRig) async -> (SwarmController, UUID) {
        let (c, agent, _) = working(rig)
        rig.host.untellable = [agent.session]
        _ = await reclaim(c, agent)
        XCTAssertEqual(rig.host.told.count, 0)
        XCTAssertEqual(rig.backend.comments.count, 1, "the task's comment does not wait")
        return (c, agent.session)
    }

    func testANoticeIsSentOnceWhenTheTabMayBeTold() async {
        let rig = SwarmRig()
        let (c, session) = await owing(rig)
        await c.tellOwed()
        XCTAssertEqual(rig.host.told.count, 0)
        rig.host.untellable = []
        // Two passes at once.
        rig.host.duringTell = { [unowned rig] in rig.host.duringTell = nil; await c.tellOwed() }
        await c.tellOwed()
        XCTAssertEqual(rig.host.told.map(\.session), [session])
        XCTAssertTrue(rig.host.told.first?.text.hasPrefix("Flight Deck returned task t1 because") == true)
        for _ in 0..<3 { rig.now += 3_600; await c.tellOwed() }
        XCTAssertEqual(rig.host.told.count, 1)
        XCTAssertEqual(rig.host.woken, [])
    }

    func testAnOwedNoticeIsSavedWithTheSwarm() async throws {
        let rig = SwarmRig()
        let (c, session) = await owing(rig)
        rig.store.save([c.record])
        rig.host.untellable = []
        let again = rig.controller(try XCTUnwrap(rig.store.restore().first))
        await again.tellOwed()
        XCTAssertEqual(rig.host.told.map(\.session), [session])
        XCTAssertNil(again.record.agent(session)?.owedNotice)
    }

    /// The message may have arrived, or wait in an inbox for a person to let it in. A second one at
    /// each pass would pile up there.
    func testANoticeThatDidNotArriveIsTriedThreeTimes() async {
        let rig = SwarmRig()
        let (c, _) = await owing(rig)
        rig.host.untellable = []
        rig.host.tellFails = true
        for _ in 0..<15 { await c.tellOwed(); rig.now += 20 } // five minutes of passes
        XCTAssertEqual(rig.host.told.count, 1)
        for _ in 0..<15 { await c.tellOwed(); rig.now += 20 }
        XCTAssertEqual(rig.host.told.count, 2)
        for _ in 0..<200 { await c.tellOwed(); rig.now += 20 }
        XCTAssertEqual(rig.host.told.count, 3)
    }

    /// A message held in an inbox is still there after a relaunch.
    func testARelaunchDoesNotTryThreeTimesMore() async throws {
        let rig = SwarmRig()
        var (c, _) = await owing(rig)
        rig.host.untellable = []
        rig.host.tellFails = true
        for _ in 0..<4 {
            var saved = c.record
            c.onChange = { saved = $0 }
            await c.tellOwed()
            rig.store.save([saved])
            rig.now += 3_600
            c = rig.controller(try XCTUnwrap(rig.store.restore().first))
        }
        for _ in 0..<3 { await c.tellOwed(); rig.now += 3_600 }
        XCTAssertEqual(rig.host.told.count, 3)
    }

    /// Cleared, or resumed on something else: what the notice is about is not in it.
    func testATabInAnotherConversationIsOwedNothing() async throws {
        let rig = SwarmRig()
        let (c, session) = await owing(rig)
        rig.host.conversations[session] = UUID()
        await c.tellOwed() // still not to be told
        XCTAssertNil(c.record.agent(session)?.owedNotice)
        rig.host.conversations = [:]
        rig.host.untellable = []
        await c.tellOwed()
        XCTAssertEqual(rig.host.told.count, 0)
    }

    func testTheConversationIsSavedWithTheNotice() async throws {
        let rig = SwarmRig()
        let (c, session) = await owing(rig)
        rig.store.save([c.record])
        rig.host.untellable = []
        rig.host.conversations[session] = UUID()
        let again = rig.controller(try XCTUnwrap(rig.store.restore().first))
        await again.tellOwed()
        XCTAssertEqual(rig.host.told.count, 0)
    }

    func testAStoppedSwarmOwesNothing() async {
        let rig = SwarmRig()
        let (c, session) = await owing(rig)
        c.stop(reason: "test")
        rig.host.untellable = []
        await c.tellOwed()
        XCTAssertEqual(rig.host.told.count, 0)
        XCTAssertNil(c.record.agent(session)?.owedNotice)
    }

    func testAClosedTabIsOwedNothing() async {
        let rig = SwarmRig()
        let (c, session) = await owing(rig)
        rig.host.existing.remove(session)
        await c.tellOwed()
        rig.host.existing.insert(session) // opened again
        rig.host.untellable = []
        await c.tellOwed()
        XCTAssertEqual(rig.host.told.count, 0)
    }

    func testAReturnedAgentIsNeverReused() async {
        let rig = SwarmRig()
        rig.leases("codex-subs", 1)
        let (c, agent, _) = working(rig)
        _ = await reclaim(c, agent)
        XCTAssertEqual(c.record.agent(agent.session)?.wasReturned, true)
        rig.backend.ready = [SwarmFixtures.task("t1", SwarmFixtures.block())]
        await c.resume()
        await c.settle()
        XCTAssertEqual(rig.backend.claims.map(\.actor), ["Agent1"], "a fresh agent takes the task")
        XCTAssertEqual(rig.launcher.resets, [])
        XCTAssertEqual(c.record.agent(agent.session)?.wasReturned, true)
    }

    func testTheCommentReadsForAnEndedProcess() {
        XCTAssertEqual(SwarmController.reclaimComment(agent: "BlueLake", reason: "its process ended", tabOpen: true, left: []),
                       "Returned by Flight Deck: BlueLake stopped (its process ended). Its tab is still open.")
        XCTAssertEqual(SwarmController.reclaimComment(agent: "BlueLake", reason: "silent for 60 minutes", tabOpen: false, left: ["a.swift"]),
                       "Returned by Flight Deck: BlueLake was silent for 60 minutes.\n\nThese files may hold its uncommitted work:\n- a.swift")
    }

    // MARK: Refusals

    func testATaskSomeoneElseTookIsNotReturned() async {
        for reading in [TaskStatusReading(status: "in_progress", assignee: "RedFox"), TaskStatusReading(status: "in_progress", assignee: nil),
                        TaskStatusReading(status: "open", assignee: nil), TaskStatusReading(status: "closed", assignee: "BlueLake")] {
            let rig = SwarmRig()
            let (c, agent, _) = working(rig)
            rig.backend.statuses["t1"] = reading
            let done = await reclaim(c, agent)
            XCTAssertFalse(done)
            assertUntouched(rig, c, agent)
        }
    }

    func testAnUnreadableTaskIsNotReturned() async {
        let rig = SwarmRig()
        let (c, agent, _) = working(rig)
        rig.backend.statuses["t1"] = nil
        let done = await reclaim(c, agent)
        XCTAssertFalse(done)
        assertUntouched(rig, c, agent)
    }

    /// The agent started working while br answered.
    func testAnAgentThatStartsWorkingWhileBrAnswersKeepsItsTask() async {
        let rig = SwarmRig()
        let (c, agent, _) = working(rig)
        var due = true
        rig.backend.onStatus = { _ in due = false }
        let done = await reclaim(c, agent, stillDue: { due })
        XCTAssertFalse(done)
        assertUntouched(rig, c, agent)
    }

    func testAHandOffThatBeginsWhileBrAnswersKeepsTheTask() async {
        let rig = SwarmRig()
        let (c, agent, _) = working(rig)
        rig.backend.onStatus = { [unowned rig] _ in rig.inHandoff = ["t1"] }
        let done = await reclaim(c, agent)
        XCTAssertFalse(done)
        assertUntouched(rig, c, agent)
    }

    /// br refused the write: the agent keeps its task, and the next try can still work.
    func testAReturnThatFailsLeavesTheAgentItsTask() async {
        let rig = SwarmRig()
        let (c, agent, _) = working(rig)
        rig.backend.returnToOpenFails = ["t1"]
        let first = await reclaim(c, agent)
        XCTAssertFalse(first)
        assertUntouched(rig, c, agent)
        rig.backend.returnToOpenFails = []
        let second = await reclaim(c, agent)
        XCTAssertTrue(second)
        XCTAssertEqual(rig.backend.returned, ["t1"])
    }

    /// stop() retires the agent while the task goes back: the lease it released is not released again.
    func testAStopWhileTheTaskGoesBackReleasesTheLeaseOnce() async {
        let rig = SwarmRig()
        let (c, agent, lease) = working(rig)
        rig.backend.onReturnToOpen = { _ in c.stop(reason: "test") }
        _ = await reclaim(c, agent)
        XCTAssertEqual(rig.allocator.released, [lease])
        XCTAssertEqual(c.record.agent(agent.session)?.state, .done)
        XCTAssertNil(c.record.agent(agent.session)?.task, "a relaunch must not adopt a claim that went back")
    }

    // MARK: The closed-tab sweep returns a closed tab's task, and nothing else does

    func testAClosedTabIsLeftToTheSweep() async {
        let rig = SwarmRig()
        let (c, agent, lease) = working(rig)
        rig.host.existing.remove(agent.session)
        let done = await reclaim(c, agent)
        XCTAssertFalse(done)
        assertUntouched(rig, c, agent)
        await rig.run(c)
        XCTAssertEqual(rig.backend.returned, ["t1"])
        XCTAssertEqual(rig.backend.comments.count, 0)
        XCTAssertEqual(rig.allocator.released, [lease])
        XCTAssertEqual(c.record.agent(agent.session)?.marker, "tab closed")
    }

    /// The tab closes, and a tick sweeps, while the reclaim reads br.
    func testATabThatClosesDuringAReclaimIsReturnedOnce() async {
        let rig = SwarmRig()
        let (c, agent, lease) = working(rig)
        rig.backend.onStatus = { [unowned rig] _ in
            rig.backend.onStatus = nil
            rig.host.existing.remove(agent.session)
            await c.tick()
        }
        let done = await reclaim(c, agent)
        XCTAssertFalse(done)
        await rig.run(c)
        await rig.run(c)
        XCTAssertEqual(rig.backend.returned, ["t1"])
        XCTAssertEqual(rig.backend.comments.count, 0)
        XCTAssertEqual(rig.allocator.released, [lease])
    }

    /// The tab closes as the task goes back: the reclaim finishes, and the sweep finds nothing to do.
    func testATabThatClosesAsTheTaskGoesBackIsReturnedOnce() async {
        let rig = SwarmRig()
        let (c, agent, lease) = working(rig)
        rig.backend.onReturnToOpen = { [unowned rig] _ in rig.host.existing.remove(agent.session) }
        let done = await reclaim(c, agent)
        XCTAssertTrue(done)
        await rig.run(c)
        XCTAssertEqual(rig.backend.returned, ["t1"])
        XCTAssertEqual(rig.backend.comments.map(\.text), ["Returned by Flight Deck: BlueLake was silent for 60 minutes."])
        XCTAssertEqual(rig.allocator.released, [lease])
    }

    /// The closed tab is opened again (the same session) while the sweep reads br, and the lease
    /// falls due in that moment.
    func testAReclaimDuringASweepReturnsNothingMore() async {
        let rig = SwarmRig()
        let (c, agent, lease) = working(rig)
        rig.host.existing.remove(agent.session)
        var done: Bool?
        rig.backend.onStatus = { [unowned rig, unowned self] _ in
            rig.backend.onStatus = nil
            rig.host.existing.insert(agent.session)
            done = await self.reclaim(c, agent)
        }
        await rig.run(c)
        XCTAssertEqual(done, false)
        XCTAssertEqual(rig.backend.returned, ["t1"])
        XCTAssertEqual(rig.backend.comments.count, 0)
        XCTAssertEqual(rig.allocator.released, [lease])
    }

    /// The Observe watcher sees the task open while the reclaim is still writing it: the agent must
    /// not become idle, where a slot would prompt it again.
    func testTheWatcherSeeingItOpenDoesNotFreeTheAgent() async {
        let rig = SwarmRig()
        let (c, agent, _) = working(rig)
        rig.backend.onStatus = { [unowned rig] _ in
            rig.backend.onStatus = nil
            rig.backend.statuses["t1"] = TaskStatusReading(status: "open", assignee: nil)
            await c.taskSetChanged(inProgress: [])
            rig.backend.statuses["t1"] = TaskStatusReading(status: "in_progress", assignee: "BlueLake")
        }
        let done = await reclaim(c, agent)
        XCTAssertTrue(done)
        XCTAssertEqual(c.record.agent(agent.session)?.state, .done)
        XCTAssertEqual(rig.store.log(swarm: c.record.id).filter { $0.kind == .reopen }.count, 0)
    }
}
