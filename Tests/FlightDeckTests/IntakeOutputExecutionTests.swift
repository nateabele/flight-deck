import FleetKit
import XCTest

/// `flightdeck intake ls` and `intake show` word a released intake by its tasks (Executing, Blocked,
/// Completed) beside the raw `state`, which `--json` keeps for scripts.
final class IntakeOutputExecutionTests: XCTestCase {
    private func summary(_ state: String, execution: String? = nil, done: Int? = nil) -> WireIntakeSummary {
        WireIntakeSummary(id: UUID(), title: "Offline sync", state: state, needsAttention: false, now: "Review",
                          releasedTaskCount: 3, createdAt: Date(timeIntervalSinceReferenceDate: 1),
                          execution: execution, releasedTasksDone: done)
    }

    private func project(_ intakes: [WireIntakeSummary]) -> WireProject {
        var project = WireProject(id: UUID(), name: "larkOS", path: "/w/larkOS")
        project.intakes = intakes
        return project
    }

    private func detail(_ s: WireIntakeSummary) -> WireIntakeDetail {
        WireIntakeDetail(etag: "e", project: UUID(), summary: s, intent: "i", servedAt: Date())
    }

    func testListShowsTheStatusAfterTheRawStateAndAddsNoColumn() {
        let out = IntakeOutput.list([project([summary("released", execution: "executing", done: 1)])])
        XCTAssertTrue(out.contains("released · Executing 1/3"), out)
        XCTAssertFalse(out.contains("STATUS"), out)
        XCTAssertTrue(IntakeOutput.list([project([summary("review")])]).contains("ID        STATE   ATTENTION  NOW"))
    }

    func testListWordsEachProgression() {
        XCTAssertTrue(IntakeOutput.list([project([summary("released", execution: "blocked", done: 0)])]).contains("Blocked"))
        let completed = IntakeOutput.list([project([summary("released", execution: "completed", done: 3)])])
        XCTAssertTrue(completed.contains("Completed"), completed)
        XCTAssertTrue(completed.contains("released · Completed"), completed)
        XCTAssertFalse(completed.contains("Completed 3/3"), completed)
        let partial = IntakeOutput.list([project([summary("partiallyReleased", execution: "executing", done: 0)])])
        XCTAssertTrue(partial.contains("partiallyReleased · Executing 0/3"), partial)
    }

    func testListLeavesOtherStatesAndOlderMacsDashed() {
        let out = IntakeOutput.list([project([summary("review"), summary("released")])])
        XCTAssertFalse(out.contains("Executing"), out)
        XCTAssertFalse(out.contains("Completed"), out)
    }

    func testShowHasAStatusRowAndKeepsTheStateRow() {
        let out = IntakeOutput.detail(detail(summary("released", execution: "blocked", done: 1)), project: nil)
        XCTAssertTrue(out.contains("state     released"), out)
        XCTAssertTrue(out.contains("status    Blocked · 1 of 3 tasks done"), out)
    }

    func testWaitingIsWordedAndNamesWhatItWaitsOn() {
        var waiting = summary("released", execution: "waiting", done: 1)
        XCTAssertTrue(IntakeOutput.list([project([waiting])]).contains("released · Waiting on gate 1/3"))
        waiting.waitingOn = "Sign-off +1"
        let out = IntakeOutput.detail(detail(waiting), project: nil)
        XCTAssertTrue(out.contains("status    Waiting on gate · 1 of 3 tasks done · waiting on Sign-off +1"), out)
    }

    func testShowHasNoStatusRowWithoutOne() {
        XCTAssertFalse(IntakeOutput.detail(detail(summary("review")), project: nil).contains("status"))
    }

    func testJSONKeepsTheRawStateAndAddsTheExecution() throws {
        let data = try JSONEncoder().encode(summary("released", execution: "completed", done: 3))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["state"] as? String, "released")
        XCTAssertEqual(json["execution"] as? String, "completed")
    }
}
