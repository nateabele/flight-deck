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
                                  "--actor", "flightdeck-intake:\(id.uuidString)"],
                                 ["br", "sync", "--flush-only"]], "one flush after the writes puts the stamps in the JSONL")
        XCTAssertEqual(written, ["a1"])
    }

    func testAFailedWriteIsLoggedAndNothingIsFlushed() async {
        let id = UUID(uuidString: "6F1C2B9A-0000-4000-8000-000000000001")!
        var intake = Intake(projectPath: "/p", intent: "x", id: id)
        intake.release = ReleaseRecord(releasedAt: Date(), appliedSteps: 1, idMap: ["a": "a1"])
        let graph = GraphSnapshot(beads: ["a1": BeadSnapshot(id: "a1", title: "A", status: "open")])
        let r = StderrRunner(stderr: "Error: issue a1 is locked\nmore detail", code: 3)
        var logged: [String] = []
        var writer = IntakeStampWriter(runner: r, brPath: "br")
        writer.log = { logged.append($0) }
        let written = await writer.backfill([intake], graph: graph, project: "/p")
        XCTAssertEqual(written, [])
        XCTAssertEqual(logged, ["could not stamp a1 (exit 3): Error: issue a1 is locked"])
        XCTAssertFalse(r.calls.contains { $0.contains("sync") }, "nothing was written, so nothing is flushed")
    }
}

private final class StderrRunner: FlywheelProcessRunner, @unchecked Sendable {
    private(set) var calls: [[String]] = []
    let stderr: String
    let code: Int32
    init(stderr: String, code: Int32) { self.stderr = stderr; self.code = code }
    func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
        let result = try await runCapturingStderr(exe, args, cwd: cwd)
        return (result.stdout, result.exitCode)
    }
    func runCapturingStderr(_ exe: String, _ args: [String], cwd: String?) async throws
        -> (stdout: String, stderr: String, exitCode: Int32) {
        calls.append([exe] + args)
        return ("", stderr, code)
    }
}
