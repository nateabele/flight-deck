import IntakeKit
import XCTest
@testable import FlightDeck

/// A swarm with more ready work than slots is busy, not unstaffed: what its intake reads as on the Mac,
/// and on the phone.
@MainActor
final class SwarmFullStatusTests: XCTestCase {
    @MainActor
    private final class Intake {
        let r: ReconcilerRig
        let ref: ReleasedIntakeRef
        let swarm: UUID
        /// Tasks an agent said it is blocked on.
        var blocked: Set<String> = []
        var controller: SwarmController { r.service.controller(id: swarm)! }
        var now: Date { r.rig.now }

        /// `edges`: the first of each waits on the second.
        init(_ tasks: [String], edges: [(String, String)] = [], ready: [String]? = nil, cap: Int, auto: Bool = false) async {
            let id = UUID(), swarm = UUID()
            self.swarm = swarm
            r = ReconcilerRig(restored: [SwarmRecord(id: swarm, project: SwarmFixtures.project, cap: cap, poolCaps: [:],
                                                     filter: .intake(id: id, tasks: tasks), state: .running, agents: [],
                                                     createdAt: SwarmFixtures.at, autoCap: auto)])
            for task in tasks {
                r.bead(task)
                r.rig.backend.statuses[task] = TaskStatusReading(status: "open", assignee: nil)
            }
            for (dependent, dependency) in edges { r.edge(dependent, dependency) }
            r.ready(ready ?? tasks)
            ref = r.release(Dictionary(uniqueKeysWithValues: tasks.map { ("n-" + $0, $0) }), id: id)
            await r.service.settle()
            await r.pass()
            await run(0)
        }

        /// The app for `seconds`, reading br as it goes.
        func run(_ seconds: TimeInterval) async {
            for _ in 0...Int(seconds / ReconcilerTiming.period) {
                await controller.tick()
                await r.service.settle()
                for (task, reading) in r.rig.backend.statuses { r.bead(task, reading.status) }
                await r.pass()
                r.rig.now += ReconcilerTiming.period
            }
        }

        func close(_ task: String) async {
            r.rig.backend.statuses[task] = TaskStatusReading(status: "closed", assignee: "x")
            await controller.taskSetChanged(inProgress: Set(r.rig.backend.statuses.filter { $0.value.status == "in_progress" }.keys))
        }

        var status: IntakeDisplayStatus {
            IntakeDisplayStatus.derive(r.intakeRecords[ref.id]!, taskStatuses: r.graph.beads.mapValues(\.status), blockedTasks: blocked,
                                       swarm: r.reconciler.view(intake: ref.id), now: now)
        }

        /// What the phone is sent: the status, what an older phone gets for it, and whether it asks for the person.
        var wire: [String] {
            let sent = IntakeSummaryProjection.summary(r.intakeRecords[ref.id]!, tape: nil, seats: nil,
                                                       needsAttention: status.needsAttention(now: now), status: status)
            return [sent.execution ?? "-", FleetService.legacyExecution(sent.execution) ?? "-", sent.needsAttention ? "needs you" : "quiet"]
        }

        func why(_ task: String) -> TaskWhy { r.reconciler.why(task: task, project: r.project) }
        var working: [String] { controller.record.agents.filter { $0.state == .working }.compactMap(\.task).sorted() }
    }

    private let executing = ["executing", "executing", "quiet"]

    func testAFullSwarmReadsAsExecuting() async {
        for (cap, auto) in [(1, false), (2, false), (1, true), (2, true)] {
            let what = "cap \(cap), auto \(auto)"
            let i = await Intake(["a1", "a2", "a3", "a4"], cap: cap, auto: auto)
            XCTAssertEqual(i.working.count, cap, what)
            for _ in 0..<6 {
                await i.run(600)
                XCTAssertEqual(i.status.execution, .executing, what)
                XCTAssertEqual(i.wire, executing, what)
            }
            let reason = "the swarm is at its cap of \(cap) agent\(cap == 1 ? "" : "s")"
            XCTAssertEqual(i.why("a4"), .waiting(reason), what)
            XCTAssertEqual(i.why("a4").line, "waiting: " + reason, what)
        }
    }

    /// a1's closing frees three tasks at once, and a2 goes on in its own wave.
    func testOverlappingWaves() async {
        let i = await Intake(["a1", "a2", "a3", "a4", "a5"], edges: [("a3", "a1"), ("a4", "a1"), ("a5", "a1")], ready: ["a1", "a2"],
                             cap: 2, auto: true)
        XCTAssertEqual(i.working, ["a1", "a2"])
        i.r.ready(["a3", "a4", "a5"])
        await i.close("a1")
        await i.run(3_600)
        XCTAssertEqual(i.working, ["a2", "a3"])
        XCTAssertEqual(i.status.execution, .executing)
        XCTAssertEqual(i.wire, executing)
    }

    func testEverySlotHeldByAnAgentThatGetsNowhere() async {
        let i = await Intake(["a1", "a2"], cap: 1)
        XCTAssertEqual(i.working, ["a1"])
        for (alerts, wire) in [(true, ["stalled", "blocked", "needs you"]), (false, ["stalled", "blocked", "quiet"])] {
            i.r.service.leaseHealth = { _ in .stalled("silent", alerts: alerts) }
            await i.run(3_600)
            XCTAssertEqual(i.wire, wire, "alerts: \(alerts)")
            XCTAssertFalse(i.why("a2").countsAsUnstaffed)
        }
        i.r.service.leaseHealth = nil
        i.blocked = ["a1"]
        await i.run(3_600)
        XCTAssertEqual(i.wire, ["blocked", "blocked", "needs you"])
        XCTAssertNil(i.r.reconciler.view(intake: i.ref.id)?.unstaffedSince)
    }

    /// After launches failed, it starts one agent and waits to see it work before the next.
    func testASwarmThatTriesOneLaunchAtATime() async {
        let i = await Intake(["a1", "a2", "a3"], ready: ["a1"], cap: 3)
        XCTAssertEqual(i.working, ["a1"])
        i.r.rig.launcher.createResults = Array(repeating: .failure(.launchFailed("no login")), count: 3)
        i.r.ready(["a2", "a3"])
        await i.run(60)
        XCTAssertEqual(i.controller.record.state, .paused)
        await i.run(SwarmTiming.launchRetryWaits[0])
        XCTAssertEqual(i.working, ["a1", "a2"])
        await i.run(400)
        XCTAssertEqual(i.working, ["a1", "a2"])
        XCTAssertEqual(i.wire, executing)
        XCTAssertFalse(i.why("a3").countsAsUnstaffed)
    }

    /// br did not say whether it made the claim, and cannot be asked.
    func testAClaimThatMayHaveLandedIsStarting() async {
        let i = await Intake(["a1", "a2"], ready: ["a1"], cap: 2)
        i.r.rig.backend.claimResults["a2"] = .failed("br hung")
        i.r.rig.backend.statuses["a2"] = nil
        i.r.ready(["a2"])
        await i.run(0)
        XCTAssertNotNil(i.controller.record.claimFailures["a2"])
        XCTAssertEqual(i.r.service.reconcileSnapshots(forProject: i.r.project).first?.starting, ["a2"])
    }

    /// Its only agent is being given its next task, and that takes long.
    func testEverySlotStarting() async {
        let i = await Intake(["a1", "a2", "a3"], cap: 1)
        XCTAssertEqual(i.working, ["a1"])
        var during: [[String]] = []
        i.r.rig.launcher.duringDeliver = { _ in
            i.r.bead("a1", "closed"); i.r.bead("a2", "in_progress")
            for _ in 0..<40 { i.r.rig.now += ReconcilerTiming.period; await i.r.reconciler.pass() }
            during.append(i.wire)
        }
        await i.close("a1")
        XCTAssertEqual(during, [["starting", "executing", "quiet"]])
    }

    // MARK: Truly unstaffed

    /// The slot is free again, and nobody takes the work.
    func testAFreedSlotThatNobodyFillsReadsAsUnstaffed() async {
        let i = await Intake(["a1", "a2", "a3"], cap: 2)
        await i.run(1_200)
        XCTAssertEqual(i.status.execution, .executing)
        i.r.rig.backend.readyFails = true
        await i.close("a1")
        await i.run(240)
        XCTAssertEqual(i.status.execution, .executing, "not for five minutes yet")
        XCTAssertEqual(i.why("a3"), .unstaffed)
        await i.run(120)
        XCTAssertEqual(i.wire, ["unstaffed", "blocked", "needs you"])

        i.r.rig.backend.readyFails = false
        await i.run(40)
        XCTAssertEqual(i.working, ["a2", "a3"])
        XCTAssertEqual(i.wire, executing)
    }

    func testAnIntakeWithNoSwarmReadsAsUnstaffed() async {
        let r = ReconcilerRig(withDependencies: false)
        r.bead("a1"); r.ready(["a1"])
        let a = r.release(["n1": "a1"])
        await r.pass()
        r.rig.now += HonestStateTiming.unstaffedAfter
        await r.pass()
        let status = IntakeDisplayStatus.derive(r.intakeRecords[a.id]!, taskStatuses: ["a1": "open"],
                                                swarm: r.reconciler.view(intake: a.id), now: r.rig.now)
        XCTAssertEqual(status.execution, .unstaffed)
    }
}
