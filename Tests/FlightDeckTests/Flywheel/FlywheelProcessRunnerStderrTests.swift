import XCTest
@testable import FlightDeck

final class FlywheelProcessRunnerStderrTests: XCTestCase {
    func testStdoutAndStderrComeBackSeparately() async throws {
        let result = try await SystemFlywheelProcessRunner().runCapturingStderr(
            "/bin/sh", ["-c", "echo out; echo err >&2; exit 3"], cwd: nil)
        XCTAssertEqual(result.stdout, "out\n")
        XCTAssertEqual(result.stderr, "err\n")
        XCTAssertEqual(result.exitCode, 3)
    }

    /// More than the 64KB a pipe holds: stderr must be drained while stdout is read, or the
    /// child blocks on write() and the run never ends.
    func testALargeStderrDoesNotDeadlock() async throws {
        let result = try await SystemFlywheelProcessRunner().runCapturingStderr(
            "/bin/sh", ["-c", "head -c 300000 /dev/zero | tr '\\0' e >&2; echo done"], cwd: nil)
        XCTAssertEqual(result.stdout, "done\n")
        XCTAssertEqual(result.stderr.utf8.count, 300_000)
    }
}
