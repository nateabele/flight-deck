import XCTest
import IntakeKit

final class IntakeStampTests: XCTestCase {
    private let id = UUID(uuidString: "6F1C2B9A-0000-4000-8000-000000000001")!

    func testRoundTrip() {
        let s = IntakeStamp(intake: id, tempId: "n1")
        XCTAssertEqual(s.externalRef, "fd:6F1C2B9A-0000-4000-8000-000000000001:n1")
        XCTAssertEqual(IntakeStamp.parse(s.externalRef), s)
        XCTAssertEqual(IntakeStamp.parse("fd:6f1c2b9a-0000-4000-8000-000000000001:n1"), s)
    }

    func testTempIdWithAColonSurvives() {
        XCTAssertEqual(IntakeStamp.parse("fd:\(id.uuidString):n:1")?.tempId, "n:1")
    }

    func testForeignRefsAreNotStamps() {
        XCTAssertNil(IntakeStamp.parse("gh-123"))
        XCTAssertNil(IntakeStamp.parse("fd:nope:n1"))
        XCTAssertNil(IntakeStamp.parse(nil))
    }

    func testBackfillSkipsStampedForeignAndMissingTasks() {
        let g = GraphSnapshot(beads: [
            "a1": BeadSnapshot(id: "a1", title: "A", status: "open"),
            "a2": BeadSnapshot(id: "a2", title: "B", status: "open", externalRef: "gh-9"),
            "a3": BeadSnapshot(id: "a3", title: "C", status: "tombstone"),
        ])
        let map = ["a": "a1", "b": "a2", "c": "a3", "d": "gone"]
        let out = IntakeStamp.backfill(intake: id, idMap: map, graph: g)
        XCTAssertEqual(out.map(\.id), ["a1"])
        XCTAssertEqual(out.map(\.ref), ["fd:\(id.uuidString):a"])
    }

    func testBackfillTreatsAnEmptyRefAsNone() {
        let g = GraphSnapshot(beads: ["a1": BeadSnapshot(id: "a1", title: "A", status: "open", externalRef: "")])
        let out = IntakeStamp.backfill(intake: id, idMap: ["a": "a1"], graph: g)
        XCTAssertEqual(out.map(\.id), ["a1"])
    }

    func testBackfillWritesOnePairPerTaskFirstTempIdWins() {
        let g = GraphSnapshot(beads: ["a1": BeadSnapshot(id: "a1", title: "A", status: "open")])
        let out = IntakeStamp.backfill(intake: id, idMap: ["z": "a1", "b": "a1"], graph: g)
        XCTAssertEqual(out.map(\.id), ["a1"])
        XCTAssertEqual(out.map(\.ref), ["fd:\(id.uuidString):b"])
    }

    func testGates() {
        XCTAssertTrue(TaskGate.isGate(BeadSnapshot(id: "g", title: "G", status: "deferred")))
        XCTAssertTrue(TaskGate.isGate(BeadSnapshot(id: "g", title: "G", status: "open", labels: ["external-dependency"])))
        XCTAssertTrue(TaskGate.isGate(BeadSnapshot(id: "g", title: "G", status: "open", labels: ["need"])))
        XCTAssertFalse(TaskGate.isGate(BeadSnapshot(id: "t", title: "T", status: "open")))
    }
}
