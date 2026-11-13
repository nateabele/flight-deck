import Foundation

/// How `FlywheelCoordinator` invokes external commands (`am`, chiefly). A protocol so
/// tests can substitute a fake that records argv and returns canned output instead of
/// actually spawning `am`.
protocol FlywheelProcessRunner: Sendable {
    func run(_ executable: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32)

    /// `run`, keeping stderr too. Callers that report a failure want this: `am` prints its reason
    /// on stderr and nothing on stdout, so a stdout-only caller can say only "(no output)".
    func runCapturingStderr(
        _ executable: String, _ args: [String], cwd: String?
    ) async throws -> (stdout: String, stderr: String, exitCode: Int32)
}

extension FlywheelProcessRunner {
    /// A runner with no stderr to offer, which is every test fake that only implements `run`.
    func runCapturingStderr(
        _ executable: String, _ args: [String], cwd: String?
    ) async throws -> (stdout: String, stderr: String, exitCode: Int32) {
        let (stdout, exitCode) = try await run(executable, args, cwd: cwd)
        return (stdout, "", exitCode)
    }
}

/// Reads a pipe to its end on its own thread, so a child that fills it never blocks while the
/// caller is busy reading the other one.
private final class PipeDrain: @unchecked Sendable {
    private let lock = NSLock()
    private let finished = DispatchSemaphore(value: 0)
    private var data = Data()

    init(_ handle: FileHandle) {
        DispatchQueue.global(qos: .utility).async { [self] in
            let read = handle.readDataToEndOfFile()
            lock.withLock { data = read }
            finished.signal()
        }
    }

    /// What arrived, waiting at most `seconds` for the end. Bounded because a daemon the child
    /// left behind can hold the write end open long after the child itself exited.
    func collected(within seconds: TimeInterval) -> Data {
        _ = finished.wait(timeout: .now() + seconds)
        return lock.withLock { data }
    }
}

/// Spawns real processes via `Foundation.Process`, going through `/usr/bin/env` so a
/// bare executable name (e.g. `"am"`) resolves on `PATH` the same way it would in a
/// shell. The PATH is the login shell's (`LoginShellPath.repairing`): an app opened from
/// the Finder or Dock inherits launchd's `/usr/bin:/bin:/usr/sbin:/sbin`, where `br` and
/// `am` (in `~/.local/bin`) are not found, so every task-graph read and release failed
/// with 127 and Release stayed disabled.
struct SystemFlywheelProcessRunner: FlywheelProcessRunner {
    /// The environment children get: Flight Deck's own, with the login shell's PATH added.
    var environment: @Sendable () -> [String: String] = { LoginShellPath.repairing() }

    func run(_ executable: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
        let result = try await runCapturingStderr(executable, args, cwd: cwd)
        return (result.stdout, result.exitCode)
    }

    func runCapturingStderr(
        _ executable: String, _ args: [String], cwd: String?
    ) async throws -> (stdout: String, stderr: String, exitCode: Int32) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [executable] + args
        process.environment = environment()
        if let cwd {
            process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        }

        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        let stderrPipe = Pipe()
        process.standardError = stderrPipe

        try process.run()

        // An undrained stderr pipe is the classic Foundation.Process deadlock shape — see
        // `LoginShellPath.defaultRun` — so stderr is read from the start, beside stdout.
        let stderrDrain = PipeDrain(stderrPipe.fileHandleForReading)

        // `readDataToEndOfFile()` + `waitUntilExit()` below are synchronous and never poll
        // `Task.isCancelled` — a caller (e.g. `SessionStore.bootFlywheelIdentityIfNeeded`'s
        // timeout race calling `group.cancelAll()`) cancelling this task would otherwise do
        // nothing until the child exits on its own. `withTaskCancellationHandler`'s `onCancel`
        // fires out-of-band the instant cancellation happens, so it can `terminate()` the
        // process directly: that closes its stdout, `readDataToEndOfFile()` sees EOF, and
        // `waitUntilExit()` returns right after — turning cancellation into a real wall-clock
        // bound instead of an ignored flag.
        let (data, terminationStatus, terminatedBySignal) = await withTaskCancellationHandler {
            // Read before waiting: a child that writes more than the pipe buffer holds
            // (64KB on macOS) blocks on write() until someone drains it, so waiting first
            // would deadlock. `LoginShellPath.defaultRun` documents the same ordering.
            let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (data, process.terminationStatus, process.terminationReason == .uncaughtSignal)
        } onCancel: {
            process.terminate()
        }

        // A process we killed via `terminate()`, or a task cancelled after the process
        // happened to finish on its own, both mean the caller stopped waiting for a real
        // result — surface that as cancellation rather than the exit code/stdout of a run
        // nobody asked for, so `bootFlywheelIdentityIfNeeded` classifies it as the failure
        // it is instead of a bogus success.
        if terminatedBySignal || Task.isCancelled {
            throw CancellationError()
        }

        let stdout = String(data: data, encoding: .utf8) ?? ""
        let stderr = String(data: stderrDrain.collected(within: 1), encoding: .utf8) ?? ""
        return (stdout, stderr, terminationStatus)
    }
}
