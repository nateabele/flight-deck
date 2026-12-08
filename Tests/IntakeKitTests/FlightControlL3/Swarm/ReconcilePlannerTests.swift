import XCTest
import IntakeKit

final class ReconcilePlannerTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let a = UUID(uuidString: "A0000000-0000-4000-8000-000000000001")!
    private let b = UUID(uuidString: "B0000000-0000-4000-8000-000000000002")!
    private let s = UUID(uuidString: "50000000-0000-4000-8000-000000000003")!

    private func intakes(_ aMap: [String: String] = ["a": "a1"], _ bMap: [String: String] = [:]) -> [ReleasedIntakeRef] {
        var out = [ReleasedIntakeRef(id: a, project: "p", releasedAt: t0, idMap: aMap)]
        if !bMap.isEmpty { out.append(ReleasedIntakeRef(id: b, project: "p", releasedAt: t0.addingTimeInterval(60), idMap: bMap)) }
        return out
    }

    private func bead(_ id: String, _ status: String = "open", title: String? = nil,
                      labels: [String] = []) -> BeadSnapshot {
        BeadSnapshot(id: id, title: title ?? id, status: status, labels: labels)
    }

    private func graph(_ beads: [BeadSnapshot], _ edges: [(String, String)] = []) -> GraphSnapshot {
        GraphSnapshot(beads: Dictionary(uniqueKeysWithValues: beads.map { ($0.id, $0) }),
                      edges: Set(edges.map { DepEdge(dependent: $0.0, dependency: $0.1) }))
    }

    private func swarm(_ state: SwarmState, members: [String] = ["a1"],
                       cause: SwarmStopCause? = nil, banner: String? = nil,
                       waiting: [String: String] = [:]) -> ReconcileSwarm {
        ReconcileSwarm(id: s, intake: a, state: state, stopCause: cause, banner: banner,
                       members: members, waiting: waiting)
    }

    private func plan(_ g: GraphSnapshot, _ swarms: [ReconcileSwarm] = [], refusals: [UUID: String] = [:],
                      _ ints: [ReleasedIntakeRef]? = nil) -> ReconcilePlan {
        ReconcilePlanner.plan(intakes: ints ?? intakes(), graph: g, swarms: swarms, refusals: refusals)
    }

    func testAnIntakeWithReadyWorkAndNoSwarmIsLaunched() {
        let p = plan(graph([bead("a1")]))
        XCTAssertEqual(p.actions, [.launch(intake: a, members: ["a1"])])
        XCTAssertEqual(p.why["a1"], .noSwarm("launching"))
    }

    func testAnIntakeWhoseWorkWaitsOnAGateIsNotLaunchedAndNamesTheGate() {
        let p = plan(graph([bead("a1"), bead("g1", "deferred", title: "Sign-off")], [("a1", "g1")]))
        XCTAssertEqual(p.actions, [])
        XCTAssertEqual(p.waitingOn[a], ["Sign-off"])
        XCTAssertEqual(p.why["a1"], .waitingOnGate(id: "g1", title: "Sign-off"))
        XCTAssertEqual(p.why["a1"]?.line, "waiting on gate g1 (Sign-off)")
    }

    func testAReleaseWhileAnotherWaitsLaunchesOnlyTheNewcomer() {
        let g = graph([bead("a1"), bead("g1", "deferred", title: "Sign-off"), bead("b1")], [("a1", "g1")])
        let p = plan(g, [], intakes(["a": "a1"], ["b": "b1"]))
        XCTAssertEqual(p.actions, [.launch(intake: b, members: ["b1"])])
    }

    func testAnIdleSwarmWakesWhenAMemberBecomesReady() {
        let p = plan(graph([bead("a1")]), [swarm(.idle)])
        XCTAssertTrue(p.actions.contains(.wake(swarm: s)))
        XCTAssertEqual(p.why["a1"], .swarmIdle)
    }

    func testAHandStoppedSwarmIsNotRelaunched() {
        let p = plan(graph([bead("a1")]), [swarm(.stopped, cause: .byHand)])
        XCTAssertEqual(p.actions, [])
        XCTAssertEqual(p.why["a1"], .noSwarm("stopped by hand"))
        XCTAssertEqual(p.unstaffed[a], [])
    }

    /// Turn Off stops every swarm before the setting flips; a pass in between must not relaunch.
    func testASwarmStoppedByTurnOffIsNotRelaunched() {
        let p = plan(graph([bead("a1")]), [swarm(.stopped, cause: .turnedOff)])
        XCTAssertEqual(p.actions, [])
        XCTAssertEqual(p.why["a1"], .noSwarm("Flight Control turned off"))
        XCTAssertEqual(p.unstaffed[a], [])
    }

    func testAFinishedSwarmIsRelaunchedWhenATaskReopens() {
        let p = plan(graph([bead("a1")]), [swarm(.stopped, cause: .finished)])
        XCTAssertEqual(p.actions, [.launch(intake: a, members: ["a1"])])
    }

    func testMembersAreRefreshedOnTheLiveSwarm() {
        let g = graph([bead("a1"), bead("p9")], [("a1", "p9")])
        let p = plan(g, [swarm(.running)])
        XCTAssertEqual(p.actions, [.setMembers(swarm: s, members: ["a1", "p9"], waitingOn: [])])
    }

    func testARefusalCountsAsUnstaffedButAPauseOrACapDoesNot() {
        let g = graph([bead("a1")])
        XCTAssertEqual(plan(g, refusals: [a: "not_ready"]).unstaffed[a], ["a1"])
        let paused = plan(g, [swarm(.paused)])
        XCTAssertEqual(paused.unstaffed[a], [])
        XCTAssertEqual(paused.why["a1"]?.line, "its swarm is paused")
        XCTAssertEqual(plan(g, [swarm(.running, waiting: ["a1": "cap 2 reached"])]).unstaffed[a], [])
        XCTAssertEqual(plan(g, [swarm(.running)]).unstaffed[a], ["a1"])
    }

    /// Every agent it may run is at work, so what is ready waits its turn.
    func testReadyWorkInAFullSwarmIsNotUnstaffed() {
        let g = graph([bead("a1", "in_progress"), bead("a2"), bead("a3"), bead("a4")], [("a4", "a1")])
        let ints = intakes(["a": "a1", "b": "a2", "c": "a3", "d": "a4"])
        func swarm(_ full: String?, _ state: SwarmState = .running) -> ReconcileSwarm {
            ReconcileSwarm(id: s, intake: a, state: state, members: ["a1", "a2", "a3", "a4"], working: ["a1": "ann"],
                           unroutable: ["a3": "no execution block"], full: full)
        }
        let full = plan(g, [swarm("its cap is reached")], ints)
        XCTAssertEqual(full.unstaffed[a], [])
        XCTAssertEqual(full.why["a1"], .running(agent: "ann"))
        XCTAssertEqual(full.why["a2"], .waiting("its cap is reached"))
        XCTAssertEqual(full.why["a3"], .unroutable("no execution block"), "what is wrong with it is still said")
        XCTAssertEqual(full.why["a4"], .waitingOnTask(id: "a1", title: "a1"))
        XCTAssertEqual(plan(g, [swarm(nil)], ints).unstaffed[a], ["a2", "a3"], "a slot is free")
        XCTAssertEqual(plan(g, [swarm("its cap is reached", .paused)], ints).why["a2"], .swarmPaused(byHand: true, banner: nil))
    }

    func testWorkingStartingClosedAndHeldOutsideReasons() {
        let g = graph([bead("a1"), bead("a2"), bead("a3", "in_progress"), bead("a4", "closed")])
        var sw = swarm(.running, members: ["a1", "a2", "a3"])
        sw.working = ["a1": "ann"]
        sw.starting = ["a2"]
        let p = plan(g, [sw], intakes(["a": "a1", "b": "a2", "c": "a3", "d": "a4"]))
        XCTAssertEqual(p.why["a1"]?.line, "running: ann is on it")
        XCTAssertEqual(p.why["a2"], .starting)
        XCTAssertEqual(p.why["a3"], .heldOutside(assignee: "someone"))
        XCTAssertEqual(p.why["a4"], .closed)
        XCTAssertNil(p.waitingOn[a])
    }

    func testBlockedByAnOpenTaskAndAnUnadmittedTask() {
        let g = graph([bead("a1"), bead("a2", title: "Second"), bead("x9")], [("a1", "a2")])
        let p = plan(g, [swarm(.running)], intakes(["a": "a1", "b": "a2"]))
        XCTAssertEqual(p.why["a1"]?.line, "waiting on a2 (Second) to close")
        XCTAssertEqual(p.why["x9"], .notAdmitted)
    }

    func testIsReady() {
        let g = graph([bead("a1"), bead("p1", "tombstone"), bead("p2"), bead("g", "deferred")],
                      [("a1", "p1"), ("p2", "a1")])
        XCTAssertTrue(ReconcilePlanner.isReady("a1", in: g))
        XCTAssertFalse(ReconcilePlanner.isReady("p2", in: g))
        XCTAssertFalse(ReconcilePlanner.isReady("g", in: g))
    }
}
