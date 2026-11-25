import FleetKit
import XCTest
@testable import FlightDeckCLI

/// `flightdeck intake tasks ID [--fresh] [--json]`: parsing, and the table a person reads.
final class IntakeTasksCLITests: XCTestCase {
    private let id = UUID()
    private func parse(_ args: String...) throws -> CLIInvocation { try CLIArguments.parse(args) }

    func testParsesAFullIdWithFreshAndJSON() throws {
        XCTAssertEqual(try parse("intake", "tasks", id.uuidString).command, .intakeTasks(intake: id.uuidString, fresh: false))
        let both = try parse("intake", "tasks", id.uuidString, "--fresh", "--json")
        XCTAssertEqual(both.command, .intakeTasks(intake: id.uuidString, fresh: true))
        XCTAssertTrue(both.json)
    }

    func testTakesAnyIntakeNameAndRefusesAMissingOneAndAnUnknownFlag() throws {
        XCTAssertThrowsError(try parse("intake", "tasks"))
        // A prefix or title parses; the runner resolves it against the snapshot (`CLIIntakeResolver`).
        XCTAssertEqual(try parse("intake", "tasks", "7b1c").command, .intakeTasks(intake: "7b1c", fresh: false))
        XCTAssertThrowsError(try parse("intake", "tasks", id.uuidString, "--wat"))
        XCTAssertThrowsError(try parse("intake", "tasks", id.uuidString, "extra"))
    }

    func testRefusalsAreSentences() {
        XCTAssertEqual(IntakeTasksOutput.refusal("unknown_intake"), "No intake has that id.")
        XCTAssertNotNil(IntakeTasksOutput.refusal("intake_moved_on"))
        XCTAssertNil(IntakeTasksOutput.refusal("something_new"))
        XCTAssertTrue(IntakeTasksOutput.refusalJSON("unknown_intake", "No intake has that id.").contains(#""error":"unknown_intake""#))
    }

    func testTheTableShowsStatusHolderBlockedWaveAndETA() {
        let review = WireReleaseReview(
            state: "released", summary: "2 new tasks", canRelease: false, releaseButton: "", confirmation: "",
            tasks: [
                WireReviewTask(op: 0, id: "new:n1", title: "First", origin: "new", shownID: "fd-1", wave: 0,
                               status: "inProgress", holder: "PinkPelican", estimateMinutes: 25, elapsedMinutes: 30, overrun: true),
                WireReviewTask(op: 1, id: "new:n2", title: "Second", origin: "new",
                               drift: WireTaskDrift(kind: "drifted", reason: "now in progress"), shownID: "fd-2", wave: 1,
                               status: "blocked", blocker: WireTaskBlocker(key: "k", agentName: "BlueOtter", summary: "?"),
                               estimateMinutes: 15, estimateIsFallback: true),
                WireReviewTask(op: 2, id: "b1", title: "Done one", origin: "edit", shownID: "b1", wave: 0,
                               status: "done", actualMinutes: 12),
            ],
            progress: "Released: 1 in progress · 1 done",
            projectETA: WireProjectETA(minutes: 40, floorMinutes: 25, cap: 2, unestimated: 1, waitingOutside: 0,
                                       currentWave: 1, waveCount: 2))
        let text = IntakeTasksOutput.text(WireIntakeTasks(review: review, liveStatus: "stale"))
        let lines = text.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines[0], "Released: 1 in progress · 1 done")
        XCTAssertEqual(lines[1].split(whereSeparator: { $0.isWhitespace }).map(String.init),
                       ["ID", "TITLE", "STATUS", "HOLDER", "BLOCKED", "WAVE", "ETA"])
        func cells(_ line: String) -> [String] { line.split(whereSeparator: { $0.isWhitespace }).map(String.init) }
        XCTAssertEqual(cells(lines[2]), ["fd-1", "First", "inProgress", "PinkPelican", "-", "1", "30m", "of", "~25m", "(over)"])
        XCTAssertEqual(cells(lines[3]), ["fd-2", "Second", "blocked", "-", "BlueOtter", "2", "~?"])
        XCTAssertEqual(cells(lines[4]), ["b1", "Done", "one", "done", "-", "-", "1", "took", "12m"])
        XCTAssertTrue(text.contains("ETA ~40m at 2 agents (floor 25m), wave 1 of 2, 1 without an estimate"))
        XCTAssertTrue(text.contains("Drift: fd-2 drifted: now in progress"))
        XCTAssertTrue(text.contains("Live status may be out of date"))
    }
}
