import XCTest
@testable import FlightDeck

final class FlywheelReadCommandsTests: XCTestCase {
    func testInProgressBeadsUnwrapsIssuesEnvelope() async {
        let fake = MultiRunner()
        // Keyed "br list --status", not "br list": the real argv's prefix(2) is
        // ["list","--status"], per Task 1's confirmed `br --db <db> list --status
        // in_progress --json` shape (findings doc, 2026-09-24).
        fake.responses["br list --status"] =
            (#"{"issues":[{"id":"bd-142","title":"refactor auth","status":"in_progress","assignee":"BlueFalcon"}]}"#, 0)
        let rc = FlywheelReadCommands(runner: fake, brPath: "br")
        let beads = await rc.inProgressBeads(project: "/tmp/p")
        XCTAssertEqual(beads?.first?.id, "bd-142")
        XCTAssertEqual(beads?.first?.assignee, "BlueFalcon")
        XCTAssertEqual(fake.argv.first, ["br", "list", "--status", "in_progress", "--json", "--db", "/tmp/p/.beads/beads.db"])
    }

    func testMissingCommandDegradesToNilNotThrow() async {
        let fake = MultiRunner()                 // every response defaults to exit 127
        let beads = await FlywheelReadCommands(runner: fake, brPath: "br").inProgressBeads(project: "/tmp/p")
        XCTAssertNil(beads, "a non-zero exit must degrade to nil, not throw or crash")
    }

    func testGarbageStdoutDegradesToNil() async {
        let fake = MultiRunner()
        fake.responses["br list --status"] = ("not json at all", 0)
        let beads = await FlywheelReadCommands(runner: fake, brPath: "br").inProgressBeads(project: "/tmp/p")
        XCTAssertNil(beads)
    }
}
