import Foundation
import IntakeKit
import XCTest
@testable import FlightDeck

/// The 2026-12-06 stranding, replayed on the fakes: intake A released work behind a gate and
/// intake B released ready work a minute later, and one swarm per project left B's ready task with
/// no agent while A waited. Each released intake now gets its own swarm, A reads Waiting on gate,
/// and when the gate closes A is staffed within one reconciler tick beside B. A launch that keeps
/// being refused shows Unstaffed at five minutes and never Executing.
@MainActor
final class SwarmStrandingReplayTests: XCTestCase {
    func testTheStrandingReplay() async throws {
        let r = ReconcilerRig()
        let p = r.project
        r.bead("a1")
        r.graph.beads["g1"] = BeadSnapshot(id: "g1", title: "Outside sign-off", status: "deferred")
        r.edge("a1", "g1")
        r.bead("b1")
        let a = r.release(["n1": "a1"])
        r.rig.now += 60
        let bRef = r.release(["n1": "b1"])
        r.ready(["b1"])

        await r.reconciler.pass(); await r.service.settle()
        XCTAssertNil(r.service.liveRecord(project: p, intake: a.id))
        XCTAssertEqual(r.reconciler.plans[SwarmService.key(p)]?.waitingOn[a.id], ["Outside sign-off"])
        XCTAssertEqual(r.status(a).execution, .waiting)
        XCTAssertEqual(r.status(a).execution?.word, "Waiting on gate")
        let b = try XCTUnwrap(r.service.liveRecord(project: p, intake: bRef.id))
        XCTAssertEqual(b.intake, bRef.id)
        XCTAssertEqual(b.lane, .main)
        XCTAssertEqual(r.rig.backend.claims.map(\.task), ["b1"])

        // The gate closes.
        r.closeTask("g1")
        r.ready(["a1"])
        let before = r.reconciler.passCount
        r.rig.now += 20
        r.reconciler.clockTick()
        await r.reconciler.settle(); await r.service.settle()
        XCTAssertEqual(r.reconciler.passCount, before + 1, "within one reconciler tick")
        let aLive = try XCTUnwrap(r.service.liveRecord(project: p, intake: a.id))
        XCTAssertNotEqual(aLive.id, b.id)
        XCTAssertEqual(r.rig.backend.claims.map(\.task), ["b1", "a1"])
        XCTAssertEqual(r.service.record(id: b.id)?.state, .running)
    }

    func testARefusedStaffingShowsUnstaffedWithinFiveMinutesAndNeverExecuting() async {
        // No swarm dependencies: every launch is refused "not_ready".
        let r = ReconcilerRig(withDependencies: false)
        let p = r.project
        r.bead("a1")
        r.ready(["a1"])
        let a = r.release(["n1": "a1"])
        let t0 = r.rig.now

        for step in 0...15 {
            r.rig.now = t0.addingTimeInterval(Double(step * 20))
            r.reconciler.clockTick()
            await r.reconciler.settle()
            XCTAssertNotEqual(r.status(a).execution, .executing, "step \(step)")
        }
        XCTAssertEqual(r.reconciler.why(task: "a1", project: p).line, "no swarm: not_ready")
        r.rig.now = t0.addingTimeInterval(299)
        XCTAssertEqual(r.status(a).execution, .starting)
        r.rig.now = t0.addingTimeInterval(300)
        XCTAssertEqual(r.status(a).execution, .unstaffed)
        XCTAssertTrue(r.status(a).needsAttention(now: r.rig.now))
    }
}

extension ReconcilerRig {
    /// The intake's status as its card shows it: `IntakeDisplayStatus.derive` over the graph's task
    /// statuses and waits (as `IntakeService.syncExecution` folds a watcher read), with the
    /// reconciler's view of its swarm, at the rig's clock.
    func status(_ ref: ReleasedIntakeRef) -> IntakeDisplayStatus {
        guard let intake = intakeRecords[ref.id] else { preconditionFailure("unknown intake \(ref.id)") }
        let ids = Set(ref.idMap.values)
        var snapshots = graph.beads
        for edge in graph.edges { snapshots[edge.dependent]?.blockedBy.append(edge.dependency) }
        let (waiting, waitingOn) = IntakeService.waiting(ids, in: snapshots)
        return IntakeDisplayStatus.derive(intake, taskStatuses: snapshots.mapValues(\.status).filter { ids.contains($0.key) },
                                          waitingTasks: waiting, waitingOn: waitingOn,
                                          swarm: reconciler.view(intake: ref.id), now: rig.now)
    }

    /// The task closes in the graph.
    func closeTask(_ id: String) { graph.beads[id]?.status = "closed" }
}
