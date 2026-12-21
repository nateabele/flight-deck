import XCTest
import IntakeKit

final class SwarmMembershipTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let a = UUID(uuidString: "A0000000-0000-4000-8000-000000000001")!
    private let b = UUID(uuidString: "B0000000-0000-4000-8000-000000000002")!

    private func intakes(_ aMap: [String: String] = [:], _ bMap: [String: String] = [:]) -> [ReleasedIntakeRef] {
        [ReleasedIntakeRef(id: b, project: "p", releasedAt: t0.addingTimeInterval(60), idMap: bMap),
         ReleasedIntakeRef(id: a, project: "p", releasedAt: t0, idMap: aMap)]
    }

    private func bead(_ id: String, _ status: String = "open", labels: [String] = [],
                      ref: String? = nil) -> BeadSnapshot {
        BeadSnapshot(id: id, title: id, status: status, labels: labels, externalRef: ref)
    }

    private func graph(_ beads: [BeadSnapshot], _ edges: [(String, String)] = []) -> GraphSnapshot {
        GraphSnapshot(beads: Dictionary(uniqueKeysWithValues: beads.map { ($0.id, $0) }),
                      edges: Set(edges.map { DepEdge(dependent: $0.0, dependency: $0.1) }))
    }

    func testOwnOpenTasksAreMembersAndClosedOnesAreNot() {
        let g = graph([bead("a1"), bead("a2", "closed")])
        let m = SwarmMembership.resolve(intakes(["a": "a1", "b": "a2"]), graph: g)
        XCTAssertEqual(m[a], ["a1"])
    }

    func testAnOpenPrerequisiteOutsideTheIntakeIsAdmittedTransitively() {
        let g = graph([bead("a1"), bead("p1"), bead("p2")], [("a1", "p1"), ("p1", "p2")])
        let m = SwarmMembership.resolve(intakes(["a": "a1"]), graph: g)
        XCTAssertEqual(m[a], ["a1", "p1", "p2"])
    }

    func testAGateIsNeverAdmittedAndNotTraversed() {
        let g = graph([bead("a1"), bead("g1", "deferred"), bead("p3")], [("a1", "g1"), ("g1", "p3")])
        let m = SwarmMembership.resolve(intakes(["a": "a1"]), graph: g)
        XCTAssertEqual(m[a], ["a1"])
    }

    func testAPrerequisiteAddedAfterReleaseIsPickedUp() {
        let g = graph([bead("a1"), bead("p9")], [("a1", "p9")])
        let m = SwarmMembership.resolve(intakes(["a": "a1"]), graph: g)
        XCTAssertTrue(m[a]!.contains("p9"))
    }

    func testASharedPrerequisiteGoesToTheEarliestReleasedIntake() {
        let g = graph([bead("a1"), bead("b1"), bead("p1")], [("a1", "p1"), ("b1", "p1")])
        let m = SwarmMembership.resolve(intakes(["a": "a1"], ["b": "b1"]), graph: g)
        XCTAssertEqual(m[a], ["a1", "p1"])
        XCTAssertEqual(m[b], ["b1"])
    }

    func testAnotherLiveIntakesOwnTaskIsNotAdmittedOrTraversed() {
        let g = graph([bead("a1"), bead("b1"), bead("p1")], [("b1", "a1"), ("a1", "p1")])
        let m = SwarmMembership.resolve(intakes(["a": "a1"], ["b": "b1"]), graph: g)
        XCTAssertEqual(m[b], ["b1"])
        XCTAssertEqual(m[a], ["a1", "p1"])
    }

    func testAStampedTaskOutsideTheIdMapIsOwned() {
        let g = graph([bead("a1"), bead("x1", ref: "fd:\(a.uuidString):x")])
        let list = intakes(["a": "a1"])
        XCTAssertEqual(SwarmMembership.owners(list, graph: g)["x1"], a)
        XCTAssertTrue(SwarmMembership.resolve(list, graph: g)[a]!.contains("x1"))
    }

    func testATaskOwnedByANonLiveIntakeCanBeAdmittedAsAPrerequisite() {
        let ghost = UUID()
        let g = graph([bead("a1"), bead("z1", ref: "fd:\(ghost.uuidString):z")], [("a1", "z1")])
        let list = intakes(["a": "a1"])
        XCTAssertNil(SwarmMembership.owners(list, graph: g)["z1"])
        XCTAssertEqual(SwarmMembership.resolve(list, graph: g)[a], ["a1", "z1"])
    }

    /// An archived intake, or one in the Trash, is in no list. Its tasks are its own still.
    func testEveryOwnerReadsTheStampAlone() {
        let gone = UUID()
        let graph = graph([bead("x", ref: IntakeStamp(intake: gone, tempId: "n").externalRef), bead("y", ref: IntakeStamp(intake: a, tempId: "n").externalRef),
                           bead("z"), bead("w", ref: "JIRA-1")])
        XCTAssertEqual(SwarmMembership.everyOwner(intakes(["n": "y", "m": "z"]), graph: graph), ["x": gone, "y": a, "z": a])
        XCTAssertNil(SwarmMembership.owners(intakes(["n": "y"]), graph: graph)["x"])
    }
}
