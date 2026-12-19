import Foundation
import IntakeKit
import XCTest
@testable import FlightDeck

/// The app-owned supervisor: every released intake with work gets a swarm, a parked one wakes,
/// a stop by hand stays stopped, and restored swarms resume only once the first pass has said
/// what each intake owns. Every swarm runs on the fakes (`ReconcilerRig`).
@MainActor
final class SwarmReconcilerTests: XCTestCase {
    func testAReleaseIsStaffedOnTheFirstPass() async throws {
        let r = ReconcilerRig()
        r.bead("a1"); r.ready(["a1"])
        let a = r.release(["n1": "a1"])
        await r.pass()
        let live = try XCTUnwrap(r.live(a))
        XCTAssertEqual(live.state, .running)
        XCTAssertEqual(r.rig.backend.claims.map(\.task), ["a1"])
        XCTAssertEqual(r.reconciler.passCount, 1)
        XCTAssertTrue(r.reconciler.firstPassDone)
    }

    func testAGateClosingLaunchesTheWaitingIntake() async throws {
        let r = ReconcilerRig()
        r.bead("a1"); r.bead("g1", labels: ["need"]); r.edge("a1", "g1")
        let a = r.release(["n1": "a1"])
        await r.pass()
        XCTAssertNil(r.service.liveRecord(project: r.project, intake: a.id), "nothing of A can start")
        XCTAssertEqual(r.reconciler.why(task: "a1", project: r.project), .waitingOnGate(id: "g1", title: "Task g1"))

        r.bead("g1", "closed", labels: ["need"]); r.ready(["a1"])
        r.rig.now += ReconcilerTiming.coalesce
        r.reconciler.trigger()
        await r.settle()
        let live = try XCTUnwrap(r.live(a))
        XCTAssertEqual(live.filter.intakeTasks, ["a1"])
        XCTAssertTrue(r.rig.backend.claims.map(\.task).contains("a1"))
    }

    func testAParkedSwarmIsWokenWithinOnePass() async throws {
        let r = ReconcilerRig()
        // The graph says a1 is ready, but br's ready list has not caught up: the swarm finds
        // nothing to claim and parks.
        r.bead("a1")
        let a = r.release(["n1": "a1"])
        await r.pass()
        let parked = try XCTUnwrap(r.live(a))
        XCTAssertEqual(parked.state, .idle)

        r.ready(["a1"])
        r.rig.now += ReconcilerTiming.period
        r.reconciler.clockTick()
        await r.settle()
        XCTAssertEqual(r.reconciler.passCount, 2)
        XCTAssertEqual(r.service.record(id: parked.id)?.state, .running)
        XCTAssertEqual(r.rig.backend.claims.map(\.task), ["a1"])
    }

    func testThePassRunsEvery20Seconds() async {
        let r = ReconcilerRig()
        await r.pass()
        XCTAssertEqual(r.reconciler.passCount, 1)
        r.rig.now += 19
        r.reconciler.clockTick()
        await r.settle()
        XCTAssertEqual(r.reconciler.passCount, 1)
        r.rig.now += 1
        r.reconciler.clockTick()
        await r.settle()
        XCTAssertEqual(r.reconciler.passCount, 2)
    }

    func testEventPassesAreCoalescedToOnePerSecond() async {
        let r = ReconcilerRig()
        await r.pass()
        r.reconciler.trigger()
        r.reconciler.trigger()
        await r.settle()
        XCTAssertEqual(r.reconciler.passCount, 1, "within a second of the last pass an event waits")
        r.rig.now += 0.5
        r.reconciler.clockTick()
        await r.settle()
        XCTAssertEqual(r.reconciler.passCount, 1)
        r.rig.now += 0.5
        r.reconciler.clockTick()
        await r.settle()
        XCTAssertEqual(r.reconciler.passCount, 2, "the waiting event passes once a second has gone by")
        r.rig.now += 1
        r.reconciler.clockTick()
        await r.settle()
        XCTAssertEqual(r.reconciler.passCount, 2, "and only once")
    }

    /// A burst of events in one turn is one pass, not one per event.
    func testABurstOfEventsIsOnePass() async {
        let r = ReconcilerRig()
        await r.pass()
        r.rig.now += 2
        r.reconciler.trigger()
        r.reconciler.trigger()
        r.reconciler.clockTick()
        await r.settle()
        XCTAssertEqual(r.reconciler.passCount, 2)
    }

    /// Ready work the swarm cannot route must not make the reconciler and the swarm take turns
    /// waking and parking it, once a second, for ever.
    func testReadyWorkWithNoBlockNeverLoopsWakeAndPark() async throws {
        let r = ReconcilerRig()
        r.feedServiceChanges()
        r.bead("a1")
        r.rig.backend.ready = [SwarmFixtures.task("a1", nil)]
        r.rig.backend.statuses["a1"] = TaskStatusReading(status: "open", assignee: nil)
        let a = r.release(["n1": "a1"])
        await r.pass()
        for _ in 0..<5 {
            r.rig.now += 1
            r.reconciler.clockTick()
            await r.settle()
        }
        let live = try XCTUnwrap(r.live(a))
        let kinds = r.rig.store.log(swarm: live.id).map(\.kind)
        XCTAssertEqual(kinds.filter { $0 == .wake }.count, 0)
        XCTAssertEqual(kinds.filter { $0 == .park }.count, 0)
        XCTAssertEqual(live.state, .running)
        XCTAssertEqual(r.reconciler.why(task: "a1", project: r.project), .unroutable("no execution block"))
    }

    /// The first pass usually runs before any graph has been read: restored swarms wait for the
    /// pass that plans over one, not the first pass that runs.
    func testRestoredSwarmsWaitForTheGraph() async throws {
        let intake = UUID()
        let saved = SwarmRecord(id: UUID(), project: SwarmFixtures.project, cap: 1, poolCaps: [:],
                                filter: .intake(id: intake, tasks: ["a1"]), state: .running, agents: [],
                                createdAt: SwarmFixtures.at)
        let r = ReconcilerRig(restored: [saved])
        r.bead("a1"); r.ready(["a1"])
        r.release(["n1": "a1"], id: intake)
        r.graphRead = false
        await r.pass()
        XCTAssertEqual(r.service.record(id: saved.id)?.state, .running)
        XCTAssertFalse(try XCTUnwrap(r.service.controller(id: saved.id)).mayStart, "no graph yet, so nothing is known to own a1")
        XCTAssertFalse(r.reconciler.firstPassDone)
        XCTAssertTrue(r.service.awaitingFirstPass)

        r.graphRead = true
        r.rig.now += ReconcilerTiming.coalesce
        r.reconciler.trigger()
        await r.settle()
        XCTAssertTrue(r.reconciler.firstPassDone)
        XCTAssertTrue(try XCTUnwrap(r.service.controller(id: saved.id)).mayStart)
    }

    func testRestoredSwarmsStartAfterAPeriodWhenNoGraphLands() async throws {
        let intake = UUID()
        let saved = SwarmRecord(id: UUID(), project: SwarmFixtures.project, cap: 1, poolCaps: [:],
                                filter: .intake(id: intake, tasks: ["a1"]), state: .running, agents: [],
                                createdAt: SwarmFixtures.at)
        let r = ReconcilerRig(restored: [saved])
        r.bead("a1"); r.ready(["a1"])
        r.release(["n1": "a1"], id: intake)
        r.graphRead = false
        let t0 = r.rig.now
        await r.pass()
        r.rig.now = t0 + ReconcilerTiming.period - 1
        r.reconciler.trigger()
        await r.settle()
        XCTAssertEqual(r.reconciler.passCount, 2)
        let controller = try XCTUnwrap(r.service.controller(id: saved.id))
        XCTAssertFalse(controller.mayStart, "19 s on, the graph may still land")
        r.rig.now = t0 + 2 * ReconcilerTiming.period
        r.reconciler.clockTick()
        await r.settle()
        XCTAssertEqual(r.reconciler.passCount, 3)
        XCTAssertTrue(r.reconciler.firstPassDone)
        XCTAssertTrue(controller.mayStart)
    }

    func testRestoredSwarmsStartWorkOnlyAfterTheFirstPass() async throws {
        let intake = UUID()
        let saved = SwarmRecord(id: UUID(), project: SwarmFixtures.project, cap: 1, poolCaps: [:],
                                filter: .intake(id: intake, tasks: ["a1"]), state: .running, agents: [],
                                createdAt: SwarmFixtures.at)
        let r = ReconcilerRig(restored: [saved])
        r.bead("a1"); r.ready(["a1"])
        r.release(["n1": "a1"], id: intake)
        await r.service.settle()
        XCTAssertEqual(r.service.record(id: saved.id)?.state, .running)
        XCTAssertEqual(r.rig.backend.claims, [])
        XCTAssertTrue(r.service.awaitingFirstPass)
        await r.pass()
        XCTAssertEqual(r.service.record(id: saved.id)?.state, .running)
        XCTAssertFalse(r.service.awaitingFirstPass)
    }

    func testARestoredSwarmIsReleasedEvenWhenNoIntakeHasWork() async {
        let saved = SwarmRecord(id: UUID(), project: SwarmFixtures.project, cap: 1, poolCaps: [:],
                                filter: .allReady, state: .running, agents: [], createdAt: SwarmFixtures.at)
        let r = ReconcilerRig(restored: [saved])
        r.intakes = []
        await r.service.settle()
        XCTAssertEqual(r.service.record(id: saved.id)?.state, .running)
        await r.pass()
        XCTAssertFalse(r.service.awaitingFirstPass)
    }

    func testTwoIntakesNeverAdmitTheSameTask() async throws {
        let r = ReconcilerRig()
        r.bead("a1"); r.bead("b1"); r.bead("b2"); r.bead("p1")
        r.edge("a1", "p1"); r.edge("b1", "p1")
        r.ready(["p1", "b2"])
        let a = r.release(["n1": "a1"])
        let b = r.release(["n1": "b1", "n2": "b2"], offset: 1)
        await r.pass()
        let tasksA = Set(try XCTUnwrap(r.live(a)?.filter.intakeTasks))
        let tasksB = Set(try XCTUnwrap(r.live(b)?.filter.intakeTasks))
        XCTAssertEqual(tasksA, ["a1", "p1"], "the shared prerequisite goes to the intake released first")
        XCTAssertEqual(tasksB, ["b1", "b2"])
        XCTAssertTrue(tasksA.isDisjoint(with: tasksB))
        XCTAssertEqual(Set(r.rig.backend.claims.map(\.task)), ["p1", "b2"])
    }

    func testAStopFromTheMenuStaysStoppedAcrossPasses() async throws {
        let r = ReconcilerRig()
        r.bead("a1"); r.ready(["a1"])
        let a = r.release(["n1": "a1"])
        await r.pass()
        let live = try XCTUnwrap(r.live(a))
        XCTAssertTrue(r.service.stop(swarm: live.id))
        for _ in 0..<3 {
            r.rig.now += ReconcilerTiming.period
            r.reconciler.clockTick()
            await r.settle()
        }
        XCTAssertEqual(r.reconciler.passCount, 4)
        XCTAssertNil(r.service.liveRecord(project: r.project, intake: a.id))
        XCTAssertEqual(r.reconciler.why(task: "a1", project: r.project).line, "no swarm: stopped by hand")
    }

    /// Turn Off stops the swarms, then reads and reopens each claim. A pass that runs in that
    /// window (each stop is an event) must not relaunch a swarm that takes the work back.
    func testAPassDuringTurnOffLaunchesNothing() async throws {
        let r = ReconcilerRig()
        r.bead("a1"); r.ready(["a1"])
        let a = r.release(["n1": "a1"])
        await r.pass()
        XCTAssertNotNil(r.live(a))
        let launchesBefore = r.launches.count
        var passedDuringTurnOff = false
        r.rig.backend.onStatus = { _ in
            guard !passedDuringTurnOff else { return }
            passedDuringTurnOff = true
            r.rig.now += ReconcilerTiming.period
            await r.reconciler.pass()
        }
        let off = FlightControlOff(swarm: r.service, releaseLocks: { _ in 0 },
                                   stopObserving: { _ in }, setEnabled: { _, on in r.flightControlOn = on })
        _ = await off.run(project: r.project)
        await r.settle()
        XCTAssertTrue(passedDuringTurnOff)
        XCTAssertEqual(r.launches.count, launchesBefore, "a pass during Turn Off launches nothing")
        XCTAssertNil(r.live(a))
        XCTAssertFalse(r.flightControlOn)
    }

    /// The reconciler's launch re-checks the setting: a pass planned while Flight Control was on
    /// does not launch once it is off.
    func testTheLaunchRechecksFlightControl() async throws {
        let r = ReconcilerRig()
        r.bead("a1"); r.ready(["a1"])
        let a = r.release(["n1": "a1"])
        r.onBackfill = { r.flightControlOn = false }
        await r.pass()
        XCTAssertEqual(r.launches.count, 1, "the pass planned a launch while Flight Control was on")
        XCTAssertNil(r.live(a), "and the launch, run after it went off, started nothing")
        XCTAssertEqual(r.rig.backend.claims, [])
    }

    /// A swarm Turn Off stopped stays stopped until the project is turned on again; then the
    /// reconciler staffs the intake as it would any other.
    func testATurnedOffSwarmRelaunchesOnceTheProjectIsTurnedOnAgain() async throws {
        let r = ReconcilerRig()
        r.bead("a1"); r.ready(["a1"])
        let a = r.release(["n1": "a1"])
        await r.pass()
        _ = await r.service.turnOff(project: r.project)
        r.ready(["a1"])
        r.rig.now += ReconcilerTiming.period
        await r.pass()
        XCTAssertNil(r.live(a), "still turned off")
        XCTAssertEqual(r.reconciler.why(task: "a1", project: r.project), .noSwarm("Flight Control turned off"))

        r.service.flightControlTurnedOn(project: r.project)
        // Observe starts again, and tells each swarm what is in progress.
        await r.service.applyProjections([SwarmService.key(r.project): FlywheelProjection(agents: [], reservations: [], depEdges: [],
                                                                                          beadsByID: [:], lanesUnavailable: [])])
        r.rig.now += ReconcilerTiming.period
        await r.pass()
        XCTAssertNotNil(r.live(a))
    }

    /// Final review I1: a Run Ready Tasks swarm (no intake) runs beside intake swarms and must not
    /// claim what a live released intake owns, even while that intake's own swarm cannot take it.
    func testARunReadyTasksSwarmLeavesIntakeWorkToTheIntake() async throws {
        let r = ReconcilerRig()
        r.bead("a1")
        let a = r.release(["n1": "a1"])
        // br's ready list has not caught up with the graph: A's swarm launches and parks.
        await r.pass()
        let parked = try XCTUnwrap(r.live(a))
        XCTAssertTrue(r.service.pause(swarm: parked.id))
        XCTAssertTrue(r.service.isOwnedByIntake(project: r.project, task: "a1"))
        XCTAssertFalse(r.service.isOwnedByIntake(project: r.project, task: "x9"))

        r.ready(["a1", "x9"])
        let all = try XCTUnwrap(r.service.launch(project: r.project, cap: 3, poolCaps: [:], filter: .allReady))
        await r.settle()
        XCTAssertEqual(r.rig.backend.claims.map(\.task), ["x9"])
        XCTAssertEqual(r.service.record(id: all.id)?.agents.compactMap(\.task), ["x9"])
    }

    /// Final review I1: a member another swarm holds (a Run Ready Tasks swarm claimed it before the
    /// intake was released) is being worked on; the intake does not read Starting for ever.
    func testAMemberAnotherSwarmWorksCountsAsActive() async throws {
        let r = ReconcilerRig()
        r.ready(["a1"])
        _ = try XCTUnwrap(r.service.launch(project: r.project, cap: 3, poolCaps: [:], filter: .allReady))
        await r.settle()
        XCTAssertEqual(r.rig.backend.claims.map(\.task), ["a1"])
        r.bead("a1", "in_progress")
        let a = r.release(["n1": "a1"])
        await r.pass()
        XCTAssertNil(r.live(a))
        guard case .running = r.reconciler.why(task: "a1", project: r.project) else {
            return XCTFail("a1 reads \(r.reconciler.why(task: "a1", project: r.project))")
        }
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.active, ["a1"])
    }

    /// Final review M4: pausing a parked swarm by hand sticks; the reconciler wakes only an idle one.
    func testAHandPauseOfAParkedSwarmSticks() async throws {
        let r = ReconcilerRig()
        r.bead("a1")
        let a = r.release(["n1": "a1"])
        await r.pass()
        let parked = try XCTUnwrap(r.live(a))
        XCTAssertEqual(parked.state, .idle)
        XCTAssertTrue(r.service.pause(swarm: parked.id))
        r.ready(["a1"])
        for _ in 0..<3 {
            r.rig.now += ReconcilerTiming.period
            r.reconciler.clockTick()
            await r.settle()
        }
        XCTAssertEqual(r.service.record(id: parked.id)?.state, .paused)
        XCTAssertEqual(r.rig.backend.claims, [])
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.pause, .byHand)
    }

    /// Final review M1: two spellings of one UUID in `reconciler.json` (a hand edit, another
    /// writer's case) must load, not trap at every launch.
    func testTwoSpellingsOfOneIntakeLoad() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("reconciler-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let id = UUID()
        let json = """
        {"v":1,"unstaffedSince":{"\(id.uuidString)":"2026-12-01T00:00:00Z","\(id.uuidString.lowercased())":"2026-12-02T00:00:00Z"},
         "waitingSince":{},"systemPausedSince":{},"orphanSince":{}}
        """
        try Data(json.utf8).write(to: root.appendingPathComponent("reconciler.json"))
        let timers = ReconcilerStateStore(root: root).load()
        XCTAssertEqual(timers.unstaffedSince.count, 1)
        XCTAssertEqual(timers.unstaffedSince[id], ISO8601DateFormatter().date(from: "2026-12-01T00:00:00Z"),
                       "the earlier start is kept: a value is always \"since\"")
    }

    func testTimersSurviveARestart() async {
        let r = ReconcilerRig(withDependencies: false)
        let t0 = r.rig.now
        r.bead("a1"); r.ready(["a1"])
        let a = r.release(["n1": "a1"])
        await r.pass()
        XCTAssertEqual(r.launches.map(\.0), [a.id], "a launch was tried")
        XCTAssertNil(r.live(a), "and refused: routing is not connected")
        XCTAssertEqual(r.reconciler.timers.unstaffedSince[a.id], t0)
        XCTAssertEqual(r.reconciler.why(task: "a1", project: r.project), .noSwarm("launching"))

        r.rig.now += ReconcilerTiming.period
        await r.pass()
        XCTAssertEqual(r.reconciler.timers.unstaffedSince[a.id], t0, "kept while it stays unstaffed")
        XCTAssertEqual(r.reconciler.why(task: "a1", project: r.project), .noSwarm("not_ready"), "the refusal is the reason")

        let next = r.makeReconciler()
        XCTAssertEqual(next.timers.unstaffedSince[a.id], t0)
    }

    func testFlightControlOffLaunchesNothing() async {
        let r = ReconcilerRig()
        r.bead("a1"); r.ready(["a1"])
        r.intakes = []
        await r.pass()
        XCTAssertTrue(r.service.records(forProject: r.project).isEmpty)
        XCTAssertEqual(r.reconciler.why(task: "a1", project: r.project), .notAdmitted)
    }

    func testBackfillRunsOncePerProject() async {
        let r = ReconcilerRig()
        r.bead("a1"); r.ready(["a1"])
        r.release(["n1": "a1"])
        await r.pass()
        r.rig.now += ReconcilerTiming.period
        await r.pass()
        XCTAssertEqual(r.reconciler.passCount, 2)
        XCTAssertEqual(r.backfills, [SwarmService.key(r.project)])
    }

    func testTheServiceIsNotAskedForWhileNoIntakeHasMembers() async {
        let r = ReconcilerRig()
        r.bead("a1", "closed")
        r.release(["n1": "a1"])
        await r.pass()
        XCTAssertEqual(r.serviceAsks, 0, "the built one is read; nothing builds one")
        r.bead("a1", "open"); r.ready(["a1"])
        r.rig.now += ReconcilerTiming.period
        await r.pass()
        XCTAssertEqual(r.serviceAsks, 1, "an intake with members may build it")
    }

    func testTheWaitingTimerFollowsTheGate() async throws {
        let r = ReconcilerRig()
        let t0 = r.rig.now
        r.bead("a1"); r.bead("g1", labels: ["need"]); r.edge("a1", "g1")
        let a = r.release(["n1": "a1"])
        await r.pass()
        XCTAssertEqual(r.reconciler.timers.waitingSince[a.id], t0)
        XCTAssertNil(r.reconciler.timers.unstaffedSince[a.id], "waiting on a gate is a stated reason")

        r.rig.now += ReconcilerTiming.period
        await r.pass()
        XCTAssertEqual(r.reconciler.timers.waitingSince[a.id], t0, "kept, not restarted")

        r.bead("g1", "closed", labels: ["need"]); r.ready(["a1"])
        r.rig.now += ReconcilerTiming.period
        await r.pass()
        XCTAssertNil(r.reconciler.timers.waitingSince[a.id], "cleared once something can start")
    }

    /// A swarm paused with a banner paused itself (failing launches); one paused by hand has none.
    func testTheSystemPauseTimerRunsOnlyWhileTheSwarmPausedItself() async throws {
        let intake = UUID()
        var saved = SwarmRecord(id: UUID(), project: SwarmFixtures.project, cap: 1, poolCaps: [:],
                                filter: .intake(id: intake, tasks: ["a1"]), state: .paused, agents: [],
                                createdAt: SwarmFixtures.at)
        saved.banner = "Paused: no login"
        let r = ReconcilerRig(restored: [saved])
        let t0 = r.rig.now
        r.bead("a1"); r.ready(["a1"])
        r.release(["n1": "a1"], id: intake)
        await r.pass()
        XCTAssertEqual(r.reconciler.timers.systemPausedSince[intake], t0, "it came back paused, as it was")

        XCTAssertTrue(r.service.resume(swarm: saved.id))
        await r.service.settle()
        r.rig.now += ReconcilerTiming.period
        await r.pass()
        XCTAssertNil(r.reconciler.timers.systemPausedSince[intake], "resumed")

        XCTAssertTrue(r.service.pause(swarm: saved.id))
        r.rig.now += ReconcilerTiming.period
        await r.pass()
        XCTAssertNil(r.reconciler.timers.systemPausedSince[intake], "a pause by hand carries no banner")
    }

    func testTimersAreSavedOnlyWhenTheyChange() async throws {
        let r = ReconcilerRig()
        r.bead("a1"); r.bead("g1", labels: ["need"]); r.edge("a1", "g1")
        r.release(["n1": "a1"])
        await r.pass()
        let file = r.stateRoot.appendingPathComponent("reconciler.json")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual(json["v"] as? Int, 1)
        try FileManager.default.removeItem(at: file)
        r.rig.now += ReconcilerTiming.period
        await r.pass()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "nothing changed, nothing written")
    }

    // MARK: Views (what each intake's status reads)

    func testAViewIsNilBeforeAPassSawTheGraph() async {
        let r = ReconcilerRig()
        r.bead("a1"); r.ready(["a1"])
        let a = r.release(["n1": "a1"])
        r.graphRead = false
        await r.pass()
        XCTAssertNil(r.reconciler.view(intake: a.id))
        r.graphRead = true
        r.rig.now += ReconcilerTiming.period
        await r.pass()
        XCTAssertNotNil(r.reconciler.view(intake: a.id))
    }

    /// The person is not told "Stalled" before the agent has even been nudged (15 minutes).
    func testAHolderIdleForTenMinutesIsNotStalled() async throws {
        let r = ReconcilerRig()
        r.bead("a1"); r.ready(["a1"])
        let a = r.release(["n1": "a1"])
        await r.pass()
        let session = try XCTUnwrap(r.live(a)?.agents.first { $0.task == "a1" }?.session)
        r.rig.host.activity[session] = r.rig.now
        r.rig.now += 660
        await r.pass()
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.active, ["a1"])
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.stalled, [])
    }

    /// The view shows what the lease says: live through a long turn, Stalled at 30 silent minutes.
    func testAViewMarksAHolderWhoseLeaseStalled() async throws {
        let r = ReconcilerRig()
        r.bead("a1"); r.ready(["a1"])
        let a = r.release(["n1": "a1"])
        await r.pass()
        var working = true
        let keeper = LeaseKeeper(
            inputs: .init(leased: { [unowned r] in LeaseKeeper.leased(in: r.service.allRecords) },
                          reading: { _ in LeaseReading(tabExists: true, processDead: false, working: working, atDialog: false,
                                                       exempt: false, transcriptAt: nil) },
                          nudge: { _ in nil }, alert: { _, _ in }, reclaim: { _, _ in }),
            store: LeaseStore(root: r.stateRoot), clock: nil, now: { [rig = r.rig] in rig.now })
        r.service.leaseHealth = { keeper.health($0) }
        func run(_ seconds: TimeInterval) async {
            for _ in 0..<Int(seconds / LeaseKeeper.period) { r.rig.now += LeaseKeeper.period; keeper.tick() }
            await r.pass()
        }
        keeper.tick()
        await run(LeaseKeeper.warmUp + 2_400)
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.active, ["a1"], "a 40-minute turn is not a stall")
        working = false
        await run(1_780)
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.stalled, [])
        await run(20)
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.stalled, ["a1"])
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.active, [])
    }

    /// An agent out of usage is not live, but nobody needs to be told: it resolves itself.
    func testAQuietStallShowsWithoutAskingForAttention() async throws {
        let r = ReconcilerRig()
        r.bead("a1"); r.ready(["a1"])
        let a = r.release(["n1": "a1"])
        await r.pass()
        r.service.leaseHealth = { _ in .stalled("out of usage", alerts: false) }
        r.rig.now += ReconcilerTiming.period
        await r.pass()
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.stalled, ["a1"])
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.quiet, ["a1"])
        r.service.leaseHealth = { _ in .stalled("silent for 30 minutes", alerts: true) }
        r.rig.now += ReconcilerTiming.period
        await r.pass()
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.quiet, [])
    }

    /// What a returned task's agent is owed goes out on a pass, whichever swarm it was in.
    func testAPassSendsWhatAnAgentIsOwed() async throws {
        var agent = SwarmAgentRecord(session: UUID(), agentName: "BlueLake", block: SwarmFixtures.block(), lease: nil, task: nil,
                                     state: .done, stateSince: SwarmFixtures.at)
        agent.marker = SwarmAgentRecord.returnedMarker
        agent.owedNotice = "your task was returned"
        let r = ReconcilerRig(restored: [SwarmRecord(id: UUID(), project: SwarmFixtures.project, cap: 1, poolCaps: [:], filter: .allReady,
                                                     state: .paused, agents: [agent], createdAt: SwarmFixtures.at)])
        r.rig.host.existing = [agent.session]
        r.rig.host.untellable = [agent.session]
        await r.pass()
        XCTAssertEqual(r.rig.host.told.count, 0)
        r.rig.host.untellable = []
        r.rig.now += ReconcilerTiming.period
        await r.pass()
        r.rig.now += ReconcilerTiming.period
        await r.pass()
        XCTAssertEqual(r.rig.host.told.map(\.text), ["your task was returned"])
    }

    // MARK: A claim that keeps failing

    private func execution(_ r: ReconcilerRig, _ intake: ReleasedIntakeRef) -> IntakeDisplayStatus? {
        guard let record = r.intakeRecords[intake.id] else { return nil }
        return IntakeDisplayStatus.derive(record, taskStatuses: r.graph.beads.mapValues(\.status),
                                          swarm: r.reconciler.view(intake: intake.id), now: r.rig.now)
    }

    /// Nothing else is ready, so the intake must not look as if it were being worked on. The first
    /// failure may be a claim that lost a race, so it shows and asks for nobody.
    func testAnIntakeWhoseOnlyTaskCannotBeClaimedReadsAsStalled() async throws {
        let r = ReconcilerRig()
        r.bead("a1"); r.ready(["a1"])
        r.rig.backend.claimResults["a1"] = .conflict
        let a = r.release(["n1": "a1"])
        await r.pass()
        r.rig.now += ReconcilerTiming.period
        await r.pass()
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.stalled, ["a1"])
        XCTAssertEqual(execution(r, a)?.execution, .stalled)
        XCTAssertEqual(execution(r, a)?.needsAttention(now: r.rig.now), false)
        XCTAssertEqual(r.reconciler.why(task: "a1", project: r.project), .waiting("its claim was refused"))

        // The next try: what it reads as must not flicker while br is asked.
        r.rig.now += ClaimFailure.firstWait
        var during: [IntakeDisplayStatus.Execution?] = []
        r.rig.backend.during = { [unowned r, unowned self] call in
            guard call == "claim a1" else { return }
            await r.reconciler.pass()
            during.append(self.execution(r, a)?.execution)
        }
        let live = try XCTUnwrap(r.live(a))
        await r.service.controller(id: live.id)?.tick()
        await r.settle()
        XCTAssertEqual(during, [.stalled])
        r.rig.now += ReconcilerTiming.period
        await r.pass()
        XCTAssertEqual(execution(r, a)?.execution, .stalled)
        XCTAssertEqual(execution(r, a)?.needsAttention(now: r.rig.now), true, "it failed again a minute later")

        r.rig.backend.during = nil
        r.rig.backend.claimResults = [:]
        r.rig.now += ClaimFailure.longestWait
        await r.service.controller(id: live.id)?.tick()
        await r.settle()
        await r.pass()
        XCTAssertEqual(execution(r, a)?.execution, .executing)
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.stalled, [])
    }

    func testAnIntakeThatHasOtherWorkIsNotStalledByIt() async throws {
        let r = ReconcilerRig()
        r.bead("a1"); r.bead("a2"); r.ready(["a1", "a2"])
        r.rig.backend.claimResults["a1"] = .conflict
        let a = r.release(["n1": "a1", "n2": "a2"])
        await r.pass()
        r.rig.now += ReconcilerTiming.period
        let live = try XCTUnwrap(r.live(a))
        await r.service.controller(id: live.id)?.tick()
        await r.settle()
        await r.pass()
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.active, ["a2"])
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.stalled, [])
        XCTAssertEqual(execution(r, a)?.execution, .executing)
    }

    func testAPausedIntakeReadsAsPausedWhateverCouldNotBeClaimed() async throws {
        let r = ReconcilerRig()
        r.bead("a1"); r.ready(["a1"])
        r.rig.backend.claimResults["a1"] = .conflict
        let a = r.release(["n1": "a1"])
        await r.pass()
        r.service.pause(swarm: try XCTUnwrap(r.live(a)).id)
        r.rig.now += ReconcilerTiming.period
        await r.pass()
        XCTAssertEqual(execution(r, a)?.execution, .paused)
    }

    /// A task in progress for a tab that does not exist, which no swarm holds, stalls once it has
    /// been seen that way for ten minutes.
    func testAnOrphanClaimStallsAfterTenMinutes() async throws {
        let r = ReconcilerRig()
        let t0 = r.rig.now
        r.graph.beads["a1"] = BeadSnapshot(id: "a1", title: "Task a1", status: "in_progress", assignee: "GhostTab")
        let a = r.release(["n1": "a1"])
        await r.pass()
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.stalled, [])
        r.rig.now = t0 + 599
        await r.pass()
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.stalled, [])
        r.rig.now = t0 + 600
        await r.pass()
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.stalled, ["a1"])
    }

    func testAClaimByALiveTabIsActiveNotOrphaned() async throws {
        let r = ReconcilerRig()
        r.rig.host.agentsByProject[r.project] = [(UUID(), "BlueLake")]
        r.graph.beads["a1"] = BeadSnapshot(id: "a1", title: "Task a1", status: "in_progress", assignee: "BlueLake")
        let a = r.release(["n1": "a1"])
        await r.pass()
        r.rig.now += 3_600
        await r.pass()
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.active, ["a1"])
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.stalled, [])
        XCTAssertTrue(r.reconciler.timers.orphanSince.isEmpty)
    }

    func testAViewSaysHowTheSwarmIsPaused() async throws {
        let r = ReconcilerRig()
        let t0 = r.rig.now
        r.bead("a1"); r.bead("a2"); r.ready(["a1"])
        let a = r.release(["n1": "a1", "n2": "a2"])
        await r.pass()
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.pause, IntakeSwarmView.Pause.none)
        let live = try XCTUnwrap(r.live(a))
        XCTAssertTrue(r.service.pause(swarm: live.id))
        r.rig.now = t0 + ReconcilerTiming.period
        await r.pass()
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.pause, .byHand)
        XCTAssertTrue(r.service.stop(swarm: live.id))
        r.rig.now = t0 + 2 * ReconcilerTiming.period
        await r.pass()
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.pause, .byHand, "stopped by hand")
    }

    func testAViewOfARestoredSwarmIsNotPaused() async throws {
        let intake = UUID()
        let saved = SwarmRecord(id: UUID(), project: SwarmFixtures.project, cap: 1, poolCaps: [:],
                                filter: .intake(id: intake, tasks: ["a1"]), state: .running, agents: [],
                                createdAt: SwarmFixtures.at)
        let r = ReconcilerRig(restored: [saved])
        r.bead("a1"); r.ready(["a1"])
        r.release(["n1": "a1"], id: intake)
        await r.pass()
        XCTAssertEqual(r.reconciler.view(intake: intake)?.pause, IntakeSwarmView.Pause.none)
    }

    func testAViewIsRunnableUnlessAGateHoldsEverything() async {
        let r = ReconcilerRig()
        r.bead("a1"); r.bead("g1", labels: ["need"]); r.edge("a1", "g1")
        let a = r.release(["n1": "a1"])
        await r.pass()
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.runnable, false)
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.waitingSince, r.reconciler.timers.waitingSince[a.id])
        r.bead("g1", "closed", labels: ["need"]); r.ready(["a1"])
        r.rig.now += ReconcilerTiming.period
        await r.pass()
        XCTAssertEqual(r.reconciler.view(intake: a.id)?.runnable, true)
    }

    // MARK: Snapshots (carry-over: the planner's inputs)

    /// The planner reads the LAST stopped swarm as the newest, and an agent of a swarm that holds a
    /// task is that swarm's claim, never "held outside".
    func testSnapshotsAreOldestFirstAndCountEveryHeldTask() async throws {
        let r = ReconcilerRig()
        let intake = UUID()
        let older = SwarmRecord(id: UUID(), project: r.project, cap: 1, poolCaps: [:],
                                filter: .intake(id: intake, tasks: ["t1"]), state: .stopped, agents: [],
                                createdAt: SwarmFixtures.at)
        var newer = older
        newer.id = UUID(); newer.createdAt = SwarmFixtures.at + 60
        var working = r.rig.agent("BlueLake", state: .working, task: "t1")
        working.marker = "adopted"
        let starting = r.rig.agent("GreenFox", state: .starting, task: "t2")
        var pending = r.rig.agent("RedOak", state: .idle)
        pending.pendingClaim = "t3"
        let live = SwarmRecord(id: UUID(), project: r.project, cap: 3, poolCaps: [:],
                               filter: .intake(id: UUID(), tasks: ["t1", "t2", "t3"]), state: .paused,
                               agents: [working, starting, pending], createdAt: SwarmFixtures.at + 120)
        // Saved in reverse, so dictionary order cannot pass for createdAt order.
        r.rig.store.save([live, newer, older])
        let s = SwarmService(store: r.rig.store, backend: r.rig.backend, launcher: r.rig.launcher, spawner: nil,
                             host: r.rig.host, registry: RoutingCapabilityRegistry([]), clock: nil,
                             now: { [rig = r.rig] in rig.now })
        let snapshots = s.reconcileSnapshots(forProject: r.project)
        XCTAssertEqual(snapshots.map(\.id), [older.id, newer.id, live.id])
        let last = try XCTUnwrap(snapshots.last)
        XCTAssertEqual(last.working, ["t1": "BlueLake"])
        XCTAssertEqual(last.starting, ["t2", "t3"])
        XCTAssertEqual(last.members, ["t1", "t2", "t3"])
    }

    /// Ready work that a hold keeps back is explained, for as long as the hold lasts, and ends with it.
    func testAHoldIsNotUnstaffed() async throws {
        let r = ReconcilerRig()
        r.bead("a1")
        let a = r.release(["n1": "a1"])
        await r.pass()
        let swarm = try XCTUnwrap(r.live(a))
        r.service.setHold(SwarmHold(kind: .landing, reason: "landing wave 1"), swarm: swarm.id)
        r.ready(["a1"])
        r.rig.now += HonestStateTiming.unstaffedAfter + 1
        await r.pass()
        XCTAssertEqual(r.rig.backend.claims.count, 0)
        XCTAssertEqual(r.reconciler.why(task: "a1", project: r.project), .waiting("landing wave 1"))
        XCTAssertNil(r.reconciler.view(intake: a.id)?.unstaffedSince)
        r.service.setHold(nil, swarm: swarm.id)
        await r.settle()
        XCTAssertEqual(r.rig.backend.claims.map(\.task), ["a1"])
    }
}
