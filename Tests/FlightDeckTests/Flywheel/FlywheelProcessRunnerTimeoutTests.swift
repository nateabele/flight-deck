import XCTest
@testable import FlightDeck

/// A `br`, `am` or `git` that never answers must not hold its caller: the swarm's tick awaits each
/// one, so a single hung call froze its swarm until the app restarted.
final class FlywheelProcessRunnerTimeoutTests: XCTestCase {
    private func elapsed(_ body: () async throws -> Void) async rethrows -> TimeInterval {
        let start = Date()
        try await body()
        return Date().timeIntervalSince(start)
    }

    func testAHungCommandFailsAtItsTimeLimitAndSaysWhich() async {
        let runner = SystemFlywheelProcessRunner(timeout: 1)
        let took = await elapsed {
            do {
                _ = try await runner.run("/bin/sleep", ["30"], cwd: nil)
                XCTFail("expected a timeout")
            } catch {
                XCTAssertEqual(error as? FlywheelCommandTimedOut, FlywheelCommandTimedOut(command: "/bin/sleep 30", seconds: 1))
            }
        }
        XCTAssertLessThan(took, 10)
    }

    /// A child that ignores the polite signal is killed, and the caller never waits for that.
    func testACommandThatIgnoresTerminationStillFailsOnTimeAndDies() async throws {
        let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent("fc-timeout-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let script = "trap '' TERM; echo $$ > '\(pidFile.path)'; while :; do sleep 0.2; done"
        let took = await elapsed {
            do {
                _ = try await SystemFlywheelProcessRunner(timeout: 1).run("/bin/sh", ["-c", script], cwd: nil)
                XCTFail("expected a timeout")
            } catch { XCTAssertTrue(error is FlywheelCommandTimedOut) }
        }
        XCTAssertLessThan(took, 10)
        let pid = try XCTUnwrap(pid_t(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        let deadline = Date().addingTimeInterval(10)
        while kill(pid, 0) == 0, Date() < deadline { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertNotEqual(kill(pid, 0), 0, "the child is gone")
    }

    /// A process the child left behind holds its output open, so the end of the output never comes.
    func testOutputHeldOpenByALeftoverProcessDoesNotHoldTheCaller() async {
        let took = await elapsed {
            _ = try? await SystemFlywheelProcessRunner(timeout: 1).run("/bin/sh", ["-c", "sleep 20 & exit 0"], cwd: nil)
        }
        XCTAssertLessThan(took, 10)
    }

    /// Hung commands must not take the threads every other task runs on.
    func testManyHungCommandsDoNotHoldUpAHealthyOne() async throws {
        let hung = (0..<24).map { _ in Task { try? await SystemFlywheelProcessRunner(timeout: 8).run("/bin/sleep", ["30"], cwd: nil) } }
        try await Task.sleep(nanoseconds: 300_000_000)
        let took = try await elapsed {
            let out = try await SystemFlywheelProcessRunner(timeout: 8).run("/bin/echo", ["hi"], cwd: nil)
            XCTAssertEqual(out.stdout, "hi\n")
        }
        XCTAssertLessThan(took, 4)
        hung.forEach { $0.cancel() }
        for task in hung { _ = await task.value }
    }

    func testOutputBothStreamsAndTheExitCodeComeBack() async throws {
        let out = try await SystemFlywheelProcessRunner().runCapturingStderr(
            "/bin/sh", ["-c", "head -c 300000 /dev/zero | tr '\\0' 'a'; head -c 200000 /dev/zero | tr '\\0' 'b' >&2; exit 3"], cwd: nil)
        XCTAssertEqual(out.stdout.count, 300_000)
        XCTAssertEqual(out.stderr.count, 200_000)
        XCTAssertEqual(out.exitCode, 3)
    }

    func testACancelledCallIsACancellationNotATimeout() async throws {
        let task = Task { try await SystemFlywheelProcessRunner(timeout: 30).run("/bin/sleep", ["30"], cwd: nil) }
        try await Task.sleep(nanoseconds: 200_000_000)
        task.cancel()
        do { _ = try await task.value; XCTFail("expected cancellation") } catch { XCTAssertTrue(error is CancellationError) }
    }
}
