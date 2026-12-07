import XCTest
import IntakeKit
@testable import FlightDeck

final class IntakeStampWriterTests: XCTestCase {
    func testBackfillStampsOnlyUnstampedReleasedTasks() async {
        let id = UUID(uuidString: "6F1C2B9A-0000-4000-8000-000000000001")!
        var intake = Intake(projectPath: "/p", intent: "x", id: id)
        intake.release = ReleaseRecord(releasedAt: Date(), appliedSteps: 2, idMap: ["a": "a1", "b": "a2"])
        let graph = GraphSnapshot(beads: [
            "a1": BeadSnapshot(id: "a1", title: "A", status: "open"),
            "a2": BeadSnapshot(id: "a2", title: "B", status: "open", externalRef: "gh-9"),
        ])
        let r = RecordingRunner(replies: ["br update": ("", 0)])
        let written = await IntakeStampWriter(runner: r, brPath: "br").backfill([intake], graph: graph, project: "/p")
        XCTAssertEqual(r.calls, [["br", "update", "a1", "--external-ref", "fd:\(id.uuidString):a",
                                  "--actor", "flightdeck-intake:\(id.uuidString)"]])
        XCTAssertEqual(written, ["a1"])
    }
}
