import IntakeKit
import XCTest
@testable import FlightDeck

/// A task that two agents lost waits for a person. Left to itself it would open a tab, and light the
/// display, for each agent it ends, all night.
@MainActor
final class SwarmHeldTaskTests: XCTestCase {
    /// A swarm over a br whose tasks are ready again once they go back.
    private func swarm(_ ready: [String] = ["fx-1"], cap: Int = 1) -> (SwarmRig, SwarmController) {
        let rig = SwarmRig()
        rig.leases("codex-subs", 40)
        rig.backend.isLikeBr = true
        rig.backend.ready = ready.map { SwarmFixtures.task($0, SwarmFixtures.block()) }
        return (rig, rig.controller(rig.record(cap: cap)))
    }

    /// A way for an agent at work on `task` to lose it.
    private struct Way {
        let name: String
        let lose: (SwarmRig, SwarmController, String) async -> Void
    }

    private static func holder(_ c: SwarmController, _ task: String) -> UUID? {
        c.record.agents.first { $0.task == task && $0.state == .working }?.session
    }

    private static func reclaim(_ reason: String) -> (SwarmRig, SwarmController, String) async -> Void {
        { _, c, task in
            guard let session = holder(c, task) else { return }
            let done = await c.reclaim(session: session, reason: reason)
            XCTAssertTrue(done)
        }
    }

    private static let ways = [
        Way(name: "its process ended", lose: reclaim("its process ended")),
        Way(name: "silent", lose: reclaim("silent for 60 minutes")),
        Way(name: "its tab closed") { rig, c, task in
            guard let session = holder(c, task) else { return }
            rig.host.existing.remove(session)
            await rig.run(c)
        },
    ]

    /// The app's ticks, five seconds apart, in which every agent that gets `task` loses it.
    private func run(_ ticks: Int, _ rig: SwarmRig, _ c: SwarmController, losing task: String = "fx-1", _ way: Way? = nil) async {
        for _ in 0..<ticks {
            await rig.run(c)
            await (way ?? Self.ways[0]).lose(rig, c, task)
            rig.now += 5
        }
    }

    private func claims(_ rig: SwarmRig, _ task: String = "fx-1") -> Int { rig.backend.claims.filter { $0.task == task }.count }

    // MARK: Holding it

    func testATaskThatTwoAgentsLostIsNotClaimedAgain() async {
        for way in Self.ways {
            let (rig, c) = swarm()
            await run(200, rig, c, way)
            XCTAssertEqual(claims(rig), 2, way.name)
            XCTAssertEqual(rig.launcher.created.count, 2, "\(way.name): tabs opened")
            XCTAssertEqual(c.record.held, ["fx-1"], way.name)
            XCTAssertEqual(c.record.state, .running, way.name)
            XCTAssertEqual(c.record.waiting, [WaitingTask(task: "fx-1", reason: TaskReturns.reason)], way.name)
        }
    }

    /// A prompt that its agent's tab never takes, while other tasks' prompts are taken, so that the
    /// failed launches never come three in a row. Each counts once the next launch works, so it takes a third.
    func testATaskWhosePromptIsNeverTakenIsHeld() async {
        let (rig, c) = swarm(["fx-1", "fx-2", "fx-3", "fx-4", "fx-5"], cap: 2)
        rig.launcher.onDeliver = { [unowned rig] in
            guard let last = rig.launcher.delivered.last else { return }
            rig.launcher.deliverFailures[last.session] = last.prompt.contains("fx-1") ? .composerTimeout : nil
        }
        for _ in 0..<60 {
            await rig.run(c)
            for agent in c.record.agents where agent.state == .working {
                rig.backend.statuses[agent.task ?? ""] = TaskStatusReading(status: "closed", assignee: agent.agentName)
            }
            await c.taskSetChanged(inProgress: [])
            rig.now += 5
        }
        XCTAssertEqual(claims(rig), 3)
        XCTAssertEqual(c.record.held, ["fx-1"])
        XCTAssertEqual(c.record.state, .running)
        XCTAssertEqual(["fx-2", "fx-3", "fx-4", "fx-5"].map { claims(rig, $0) }, [1, 1, 1, 1])
    }

    /// Nothing launches, so it is not the task. Held, it would leave the swarm nothing to try again with.
    func testATaskIsNotHeldWhileNothingLaunches() async {
        let (rig, c) = swarm()
        rig.launcher.duringDeliver = { [unowned rig] in rig.launcher.deliverFailures[$0] = .composerTimeout }
        for _ in 0..<10 { await rig.run(c); rig.now += 5 }
        XCTAssertEqual(c.record.state, .paused)
        XCTAssertEqual(claims(rig), 3)
        for wait in SwarmTiming.launchRetryWaits {
            rig.now += wait
            await rig.run(c)
            XCTAssertEqual(c.record.state, .paused)
        }
        XCTAssertEqual(claims(rig), 3 + SwarmTiming.launchRetryWaits.count)
        rig.launcher.duringDeliver = nil
        rig.now += 3_600
        await rig.run(c)
        guard let session = Self.holder(c, "fx-1") else { return XCTFail("it tries again") }
        c.turnStarted(session)
        XCTAssertNil(c.record.launchRetry)
        XCTAssertEqual(c.record.returns, [:])
        XCTAssertTrue(rig.host.alerts.isEmpty)
    }

    /// Its prompts were never taken, and then it was done some other way.
    func testATaskThatIsNotReadyAnyMoreIsNotHeld() async {
        let (rig, c) = swarm()
        rig.launcher.duringDeliver = { [unowned rig] in rig.launcher.deliverFailures[$0] = .composerTimeout }
        for _ in 0..<2 { await rig.run(c); rig.now += 5 }
        XCTAssertEqual(claims(rig), 2)
        rig.launcher.duringDeliver = nil
        rig.backend.ready = [SwarmFixtures.task("fx-2", SwarmFixtures.block())]
        await rig.run(c)
        guard let session = Self.holder(c, "fx-2") else { return XCTFail("the other task is started") }
        c.turnStarted(session)
        XCTAssertEqual(c.record.returns, [:])
        XCTAssertTrue(rig.host.alerts.isEmpty)
    }

    func testTheSecondReturnIsWhatHoldsIt() async {
        let (rig, c) = swarm()
        await run(1, rig, c)
        XCTAssertEqual(c.record.returns["fx-1"]?.count, 1)
        XCTAssertEqual(c.record.held, [])
        await rig.run(c)
        XCTAssertEqual(claims(rig), 2, "the first is tried again at once")
        XCTAssertEqual(c.record.agents.compactMap(\.task), ["fx-1"])
    }

    func testTheOtherTasksGoOn() async {
        let (rig, c) = swarm(["fx-1", "fx-2", "fx-3"], cap: 2)
        await run(50, rig, c)
        XCTAssertEqual(claims(rig), 2)
        XCTAssertEqual(Set(c.record.agents.compactMap(\.task)), ["fx-2", "fx-3"])
        XCTAssertEqual(c.record.agents.filter { $0.state == .working }.count, 2)
    }

    /// What is not an agent's failure is not counted.
    func testOnlyATaskTakenBackFromItsAgentCounts() async {
        let cases: [(String, (SwarmRig, SwarmController, UUID) async -> Void)] = [
            ("a person reopened it", { rig, c, _ in
                rig.backend.statuses["fx-1"] = TaskStatusReading(status: "open", assignee: nil)
                await c.taskSetChanged(inProgress: [])
            }),
            ("a need", { _, c, session in
                _ = await c.releaseForNeed(session: session, signal: NeedSignal(kind: .credential, what: "a key"), summary: "no key")
            }),
            ("a reclaim br refused", { rig, c, session in
                rig.backend.returnToOpenFails = ["fx-1"]
                _ = await c.reclaim(session: session, reason: "its process ended")
            }),
            ("a reclaim no longer due", { _, c, session in
                _ = await c.reclaim(session: session, reason: "its process ended", stillDue: { false })
            }),
            ("a closed task's tab", { rig, c, session in
                rig.backend.statuses["fx-1"] = TaskStatusReading(status: "closed", assignee: "Agent1")
                rig.host.existing.remove(session)
                await rig.run(c)
            }),
        ]
        for (name, lose) in cases {
            let (rig, c) = swarm()
            await rig.run(c)
            guard let session = Self.holder(c, "fx-1") else { XCTFail(name); continue }
            rig.backend.ready = []
            await lose(rig, c, session)
            XCTAssertEqual(c.record.returns, [:], name)
        }
    }

    // MARK: Telling the person

    func testThePersonIsToldOnce() async throws {
        for way in Self.ways {
            let (rig, c) = swarm(["fx-1", "fx-2"])
            await run(100, rig, c, way)
            XCTAssertEqual(rig.host.alerts.map(\.title), ["Task fx-1 is on hold"], way.name)
            rig.store.save([c.record])
            let again = rig.controller(try XCTUnwrap(rig.store.restore().first))
            await again.resumeAfterRestart()
            await run(20, rig, again, way)
            XCTAssertEqual(rig.host.alerts.count, 1, "\(way.name): not again after a restart")
        }
    }

    /// Whatever else it does, and with the task's name.
    func testTheSwarmSaysWhatItIsStalledOn() async {
        let (rig, c) = swarm(["fx-1", "fx-2"])
        await run(20, rig, c)
        XCTAssertEqual(c.record.activeCount, 1)
        XCTAssertEqual(c.record.stalledOn, ["fx-1"])
        XCTAssertEqual(SwarmAnnotations.header(c.record, contested: 0).text, "swarm stalled on fx-1 · 1/1 · 1 waiting")
        c.pause()
        XCTAssertEqual(c.record.stalledOn, [], "paused")
        XCTAssertEqual(SwarmAnnotations.header(c.record, contested: 0).text, "swarm paused · 1/1 · 1 waiting")
    }

    // MARK: Letting it go

    /// br moves a task's `updated_at` for the return, for our comment, and for nothing else here.
    func testOurOwnCommentDoesNotLetItGo() async {
        for unread in [false, true] {
            let (rig, c) = swarm()
            // Nothing can be read of the task just after the comment, either.
            rig.backend.during = { [unowned rig] in
                if unread, $0 == "comment fx-1" { rig.backend.statuses["fx-1"] = nil }
            }
            await run(50, rig, c, Self.ways[1])
            XCTAssertEqual(rig.backend.comments.count, 2, "precondition")
            XCTAssertEqual(claims(rig), 2, "unread: \(unread)")
        }
    }

    /// The comment is written while br's list of ready tasks is on its way, which then shows the task as
    /// it was before.
    func testAListThatIsOlderThanOurCommentDoesNotLetItGo() async throws {
        let (rig, c) = swarm(["fx-1", "fx-2"], cap: 2)
        await run(1, rig, c)
        await rig.run(c)
        let session = try XCTUnwrap(Self.holder(c, "fx-1"))
        // fx-1 is back, but not commented on yet, when the list is made.
        rig.backend.during = { [unowned rig] call in
            guard call == "comment fx-1" else { return }
            rig.backend.during = nil
            rig.backend.duringReady = { [unowned rig] in
                rig.backend.duringReady = nil
                // The rest of the reclaim, its comment included, comes meanwhile.
                for _ in 0..<50 { await Task.yield() }
            }
            Task { await c.tick() }
            for _ in 0..<5 { await Task.yield() }
        }
        _ = await c.reclaim(session: session, reason: "silent for 60 minutes")
        for _ in 0..<100 { await Task.yield() }
        await run(20, rig, c)
        XCTAssertEqual(claims(rig), 2)
    }

    func testAChangeBySomeoneElseLetsItGo() async {
        for way in Self.ways {
            let (rig, c) = swarm()
            await run(50, rig, c, way)
            rig.backend.write("fx-1")
            await rig.run(c)
            XCTAssertEqual(claims(rig), 3, way.name)
            XCTAssertEqual(c.record.stalledOn, [], way.name)
            XCTAssertEqual(c.record.waiting, [], way.name)
            await way.lose(rig, c, "fx-1")
            await run(50, rig, c, way)
            XCTAssertEqual(claims(rig), 4, "\(way.name): held once more")
            XCTAssertEqual(rig.host.alerts.count, 2, "\(way.name): and said once more")
        }
    }

    /// Every slot is in use, so nothing can start, but the swarm is not stalled any more.
    func testAChangeIsSeenWhileEverySlotIsInUse() async {
        let (rig, c) = swarm(["fx-1", "fx-2"])
        await run(20, rig, c)
        XCTAssertEqual(c.freeSlots, 0)
        XCTAssertEqual(c.record.stalledOn, ["fx-1"], "precondition")
        rig.backend.write("fx-1")
        await rig.run(c)
        XCTAssertEqual(c.record.stalledOn, [])
        XCTAssertEqual(claims(rig), 2)
    }

    /// A read that failed, or a task that is not ready for a while, says nothing.
    func testNothingElseLetsItGo() async {
        let (rig, c) = swarm(cap: 2)
        await run(20, rig, c)
        rig.backend.readyFails = true
        await run(5, rig, c)
        rig.backend.readyFails = false
        let ready = rig.backend.ready
        rig.backend.ready = [SwarmFixtures.task("fx-2", SwarmFixtures.block())]
        await run(5, rig, c)
        rig.backend.ready = ready
        c.pause()
        await c.resume()
        await run(20, rig, c)
        XCTAssertEqual(claims(rig), 2)
    }

    func testItIsHeldAfterARestart() async throws {
        let (rig, c) = swarm()
        await run(20, rig, c)
        rig.store.save([c.record])
        let again = rig.controller(try XCTUnwrap(rig.store.restore().first))
        XCTAssertEqual(again.record.held, ["fx-1"])
        await again.resumeAfterRestart()
        await run(20, rig, again)
        XCTAssertEqual(claims(rig), 2)
        rig.backend.write("fx-1")
        await rig.run(again)
        XCTAssertEqual(claims(rig), 3)
    }

    // MARK: What the intake reads as

    private func execution(_ r: ReconcilerRig, _ intake: ReleasedIntakeRef, blocked: Set<String> = []) throws -> IntakeDisplayStatus {
        IntakeDisplayStatus.derive(try XCTUnwrap(r.intakeRecords[intake.id]), taskStatuses: r.graph.beads.mapValues(\.status),
                                   blockedTasks: blocked, swarm: r.reconciler.view(intake: intake.id), now: r.rig.now)
    }

    /// An intake of two tasks, whose a1 two agents have lost and whose a2 is at work.
    private func heldIntake() async throws -> (ReconcilerRig, ReleasedIntakeRef, SwarmController) {
        let r = ReconcilerRig()
        r.bead("a1"); r.bead("a2"); r.ready(["a1", "a2"])
        r.rig.backend.isLikeBr = true
        let a = r.release(["n1": "a1", "n2": "a2"])
        await r.pass()
        let c = try XCTUnwrap(r.service.controller(id: try XCTUnwrap(r.live(a)).id))
        await run(4, r.rig, c, losing: "a1")
        XCTAssertEqual(c.record.held, ["a1"], "precondition")
        r.bead("a2", "in_progress")
        r.rig.now += ReconcilerTiming.period
        await r.pass()
        return (r, a, c)
    }

    func testTheIntakeReadsAsStalled() async throws {
        let (r, a, c) = try await heldIntake()
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.active, ["a2"])
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.stalled, ["a1"])
        let status = try execution(r, a)
        XCTAssertEqual(status.execution, .stalled)
        XCTAssertTrue(status.needsAttention(now: r.rig.now))
        XCTAssertEqual(r.reconciler.why(task: "a1", project: r.project), .waiting(TaskReturns.reason))

        // Someone changed it.
        r.rig.backend.write("a1")
        await r.rig.run(c)
        r.bead("a1", "in_progress")
        r.rig.now += ReconcilerTiming.period
        await r.pass()
        XCTAssertEqual(try execution(r, a).execution, .executing)
    }

    func testThePhaseOneStatusesStillWin() async throws {
        let (r, a, c) = try await heldIntake()
        XCTAssertEqual(try execution(r, a, blocked: ["a2"]).execution, .blocked)
        c.pause()
        r.rig.now += ReconcilerTiming.period
        await r.pass()
        XCTAssertEqual(try execution(r, a).execution, .paused)
        await c.resume()
        // A person's answer to it, after which br does not list it as ready. One deferred to a date stays open.
        let ready = r.rig.backend.ready
        for (status, reads) in [("deferred", IntakeDisplayStatus.Execution.executing), ("closed", .executing), ("blocked", .blocked),
                                ("in_progress", .executing), ("open", .executing)] {
            r.bead("a1", status)
            r.rig.backend.ready = []
            await r.rig.run(c)
            r.rig.now += ReconcilerTiming.period
            await r.pass()
            XCTAssertEqual(try execution(r, a).execution, reads, status)
            XCTAssertEqual(r.reconciler.view(intake: a.id)?.stalled, [], status)
            XCTAssertEqual(c.record.stalledOn, [], status)

            // Ready again, and nothing about it changed. The first pass may have to give it back to the swarm.
            r.bead("a1")
            r.rig.backend.ready = ready
            for _ in 0..<2 {
                await r.rig.run(c)
                r.rig.now += ReconcilerTiming.period
                await r.pass()
            }
            XCTAssertEqual(try execution(r, a).execution, .stalled, "after \(status)")
            XCTAssertEqual(c.record.stalledOn, ["a1"], "after \(status)")
            XCTAssertEqual(claims(r.rig, "a1"), 2, "after \(status)")
        }
        r.bead("a1"); r.bead("g1", labels: ["need"]); r.edge("a1", "g1")
        r.rig.now += ReconcilerTiming.period
        await r.pass()
        XCTAssertEqual(try execution(r, a).execution, .executing, "it waits on a gate now")
    }

    /// The person's own Resume, of this swarm or of all of them.
    func testAPersonsResumeTriesItAgain() async throws {
        for all in [false, true] {
            let (r, _, c) = try await heldIntake()
            let id = c.record.id
            XCTAssertTrue(r.service.resume(swarm: id))
            await r.settle()
            XCTAssertEqual(c.record.held, ["a1"], "it is running, so there was nothing to resume")
            XCTAssertTrue(r.service.pause(swarm: id))
            XCTAssertTrue(all ? r.service.resume(project: r.project) : r.service.resume(swarm: id))
            await r.settle()
            XCTAssertEqual(claims(r.rig, "a1"), 3)
            XCTAssertEqual(c.record.held, [])
            XCTAssertEqual(c.record.stalledOn, [])
            XCTAssertEqual(c.record.waiting, [])
            await run(20, r.rig, c, losing: "a1")
            XCTAssertEqual(claims(r.rig, "a1"), 4, "two more tries")
            XCTAssertEqual(c.record.held, ["a1"])
            XCTAssertEqual(r.rig.host.alerts.count, 2)
        }
    }

    /// The app resumes every swarm it was running, at every launch.
    func testTheAppsOwnResumeDoesNot() async throws {
        let id = UUID()
        var saved = SwarmRecord(id: UUID(), project: SwarmFixtures.project, cap: 2, poolCaps: [:], filter: .intake(id: id, tasks: ["a1"]),
                                state: .running, agents: [], createdAt: SwarmFixtures.at)
        saved.returns["a1"] = TaskReturns(count: TaskReturns.limit)
        let r = ReconcilerRig(restored: [saved])
        r.bead("a1"); r.ready(["a1"])
        let a = r.release(["n1": "a1"], id: id)
        await r.service.settle()
        XCTAssertEqual(r.live(a)?.state, .paused, "precondition")
        await r.pass()
        await r.service.controller(id: saved.id)?.tick()
        await r.settle()
        XCTAssertEqual(r.live(a)?.state, .running, "precondition")
        XCTAssertEqual(r.live(a)?.held, ["a1"])
        XCTAssertEqual(claims(r.rig, "a1"), 0)
    }

    func testThePersonIsToldWhatToDo() async {
        let (rig, c) = swarm()
        await run(20, rig, c)
        let advice = "Change the task, or pause and resume the swarm, to try again"
        XCTAssertEqual(c.record.waiting.map(\.reason), ["on hold: two agents lost it. " + advice])
        XCTAssertEqual(rig.host.alerts.map(\.body), ["Two agents lost it. \(advice)."])
    }

    func testARelaunchTriesItAgain() async throws {
        let (r, a, c) = try await heldIntake()
        c.stop(reason: "test")
        r.rig.now += 1
        let refusal = await r.starter.start(project: r.project, token: UUID(), intake: a.id, cap: 2, poolCaps: nil, requireReady: false,
                                            members: ["a1", "a2"])
        XCTAssertNil(refusal)
        await r.settle()
        let live = try XCTUnwrap(r.live(a))
        XCTAssertEqual(live.held, [])
        XCTAssertTrue(live.agents.contains { $0.task == "a1" && $0.state == .working })
    }
}
