import XCTest
@testable import FlightDeck

/// `am` takes an exclusive, machine-wide lock for every write and fails at once when it cannot
/// have it, rather than waiting. A swarm's launches boot together, so all but one failed,
/// exit 1, with the reason on stderr that nothing read, and three of those paused the swarm.
private let busyStderr = "error: Resource is temporarily busy. mailbox activity lock is busy for storage root /x"
private let identityJSON = #"{"agent":{"name":"BlueFalcon"},"inbox":[]}"#

private final class ScriptedRunner: FlywheelProcessRunner, @unchecked Sendable {
    typealias Reply = (stdout: String, stderr: String, exitCode: Int32)
    private let lock = NSLock()
    private var replies: [Reply]
    private var calls = 0
    var callCount: Int { lock.withLock { calls } }
    init(_ replies: [Reply]) { self.replies = replies }

    func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
        let reply = try await runCapturingStderr(exe, args, cwd: cwd)
        return (reply.stdout, reply.exitCode)
    }

    func runCapturingStderr(_ exe: String, _ args: [String], cwd: String?) async throws -> Reply {
        lock.withLock {
            calls += 1
            return replies.count > 1 ? replies.removeFirst() : replies[0]
        }
    }
}

/// Fails the way `am` does whenever two boots overlap, so the assertion is the real one: a burst
/// of launches all come back with an identity.
private final class ExclusiveLockRunner: FlywheelProcessRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var held = false
    private var overlaps = 0
    var overlapCount: Int { lock.withLock { overlaps } }

    func run(_ exe: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
        let acquired = lock.withLock { () -> Bool in
            if held { overlaps += 1; return false }
            held = true
            return true
        }
        guard acquired else { return ("", 1) }
        try await Task.sleep(nanoseconds: 20_000_000)
        lock.withLock { held = false }
        return (identityJSON, 0)
    }
}

final class AgentMailBootRetryTests: XCTestCase {
    private func coordinator(_ runner: FlywheelProcessRunner) -> FlywheelCoordinator {
        FlywheelCoordinator(runner: runner, amPath: "am", busyRetryDelays: [.zero, .zero])
    }

    private func boot(_ runner: FlywheelProcessRunner) async throws -> FlywheelIdentity {
        try await coordinator(runner).boot(project: "/tmp/p", program: "claude-code", model: "m", name: nil)
    }

    func testABusyLockIsRetriedUntilItClears() async throws {
        let runner = ScriptedRunner([("", busyStderr, 1), ("", busyStderr, 1), (identityJSON, "", 0)])
        let identity = try await boot(runner)
        XCTAssertEqual(identity.agentName, "BlueFalcon")
        XCTAssertEqual(runner.callCount, 3)
    }

    /// The same collision, from the check that loses the race later. No daemon is involved.
    func testTheDaemonWordingOfABusyMailboxIsRetriedToo() async throws {
        let refused = "error: macros start-session could not be proxied through the running Agent Mail daemon at "
            + "http://127.0.0.1:8765/mcp/: Connection refused (os error 61). Refusing local SQLite fallback "
            + "because another Agent Mail process already owns the mailbox: PID 1"
        let runner = ScriptedRunner([("", refused, 1), (identityJSON, "", 0)])
        let identity = try await boot(runner)
        XCTAssertEqual(identity.agentName, "BlueFalcon")
        XCTAssertEqual(runner.callCount, 2)
    }

    func testALockThatStaysBusyGivesUpAndNamesTheLock() async {
        let runner = ScriptedRunner([("", busyStderr, 1)])
        do {
            _ = try await boot(runner)
            XCTFail("expected a failure")
        } catch {
            XCTAssertEqual(runner.callCount, 3, "one try, then one per retry delay")
            XCTAssertTrue(error.localizedDescription.contains("mailbox activity lock is busy"),
                          error.localizedDescription)
        }
    }

    func testAnyOtherFailureIsNotRetried() async {
        let runner = ScriptedRunner([("", "error: database disk image is malformed", 1)])
        do {
            _ = try await boot(runner)
            XCTFail("expected a failure")
        } catch {
            XCTAssertEqual(runner.callCount, 1)
            XCTAssertTrue(error.localizedDescription.contains("database disk image is malformed"),
                          error.localizedDescription)
        }
    }

    func testStdoutIsStillReportedWhenStderrIsEmpty() async {
        let runner = ScriptedRunner([("something on stdout", "", 1)])
        do {
            _ = try await boot(runner)
            XCTFail("expected a failure")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("something on stdout"), error.localizedDescription)
        }
    }
}

final class AgentMailBootQueueTests: XCTestCase {
    func testConcurrentBootsNeverOverlap() async throws {
        let queue = AgentMailBootQueue()
        let runner = ExclusiveLockRunner()
        let coordinator = FlywheelCoordinator(runner: runner, amPath: "am", busyRetryDelays: [])
        let names = try await withThrowingTaskGroup(of: String.self, returning: [String].self) { group in
            for _ in 0..<8 {
                group.addTask {
                    try await queue.inTurn {
                        try await coordinator.boot(project: "/tmp/p", program: "claude-code", model: "m", name: nil)
                    }.agentName
                }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        XCTAssertEqual(names.count, 8)
        XCTAssertEqual(runner.overlapCount, 0)
    }

    func testAFailedTurnHandsTheQueueOn() async throws {
        struct Boom: Error {}
        let queue = AgentMailBootQueue()
        do {
            _ = try await queue.inTurn { () async throws -> Int in throw Boom() }
            XCTFail("expected the failure to reach the caller")
        } catch is Boom {}
        let value = try await queue.inTurn { 7 }
        XCTAssertEqual(value, 7, "a queue that kept a failed turn would hang here")
    }
}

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
