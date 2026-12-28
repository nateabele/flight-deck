import Foundation

/// How Flight Control runs external commands (`br`, chiefly). A protocol so tests can substitute
/// a fake that records argv and returns canned output instead of actually spawning one.
protocol FlywheelProcessRunner: Sendable {
    func run(_ executable: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32)

    /// `run`, keeping stderr too. Callers that report a failure want this: a program may print its
    /// reason on stderr and nothing on stdout, so a stdout-only caller can say only "(no output)".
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

/// A command ran past its time limit and was killed. Whether it did its work first is not known.
struct FlywheelCommandTimedOut: Error, Equatable, LocalizedError {
    let command: String
    let seconds: TimeInterval
    var errorDescription: String? { "`\(command)` did not answer within \(Int(seconds)) seconds." }
}

/// One child process, read on threads of its own and settled exactly once: when it has exited and
/// closed its stdout, when its time is up, or when its caller stops waiting, whichever is first.
///
/// The caller suspends rather than blocks. A blocked one holds a thread of the pool every Swift
/// task shares, and the pool is as small as the number of cores, so a few hung children stopped
/// tasks that had nothing to do with them. And nothing here waits for a killed child's output to
/// end: a process it left behind can hold the pipe open long after it is gone.
private final class FlywheelChild: @unchecked Sendable {
    typealias Output = (stdout: String, stderr: String, exitCode: Int32)

    private let process = Process()
    private let out = Pipe(), err = Pipe()
    private let lock = NSLock()
    private var waiter: CheckedContinuation<Output, Error>?
    private var settled = false
    private var started = false
    private var cancelled = false

    init(_ executable: String, _ args: [String], cwd: String?, environment: [String: String]) {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [executable] + args
        process.environment = environment
        if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        process.standardOutput = out
        process.standardError = err
    }

    func output(within seconds: TimeInterval, command: String) async throws -> Output {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { start($0, seconds: seconds, command: command) }
        } onCancel: {
            lock.withLock { cancelled = true }
            giveUp(CancellationError())
        }
    }

    private func start(_ continuation: CheckedContinuation<Output, Error>, seconds: TimeInterval, command: String) {
        lock.withLock { waiter = continuation }
        guard !lock.withLock({ cancelled }) else { return settle(.failure(CancellationError())) }

        // Both pipes are drained from the start: a child that fills one (64 KB) blocks on it, so
        // waiting for its exit, or for the other pipe, first would deadlock.
        let outData = Box(), errData = Box()
        let finished = DispatchGroup(), errRead = DispatchGroup()
        finished.enter()
        process.terminationHandler = { _ in finished.leave() }
        do { try process.run() } catch {
            finished.leave()
            return settle(.failure(error))
        }
        lock.withLock { started = true }
        Self.drain(out, into: outData, finished)
        Self.drain(err, into: errData, errRead)

        finished.notify(queue: .global(qos: .utility)) { [self] in
            // Bounded: a daemon the child left behind can hold stderr open.
            _ = errRead.wait(timeout: .now() + 1)
            // A child someone killed has no result to report, only what it got as far as writing.
            if process.terminationReason == .uncaughtSignal { return settle(.failure(CancellationError())) }
            settle(.success((outData.text, errData.text, process.terminationStatus)))
        }
        // Weak: this runs `seconds` from now however soon the child finishes, and holding each one
        // until then would hold its pipes open too.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) { [weak self] in
            self?.giveUp(FlywheelCommandTimedOut(command: command, seconds: seconds))
        }
        // A cancellation that landed while the child was starting found nothing to kill.
        if lock.withLock({ cancelled }) { giveUp(CancellationError()) }
    }

    /// Fails the caller now and ends the child behind its back: asked first, then killed.
    private func giveUp(_ error: Error) {
        guard lock.withLock({ started && !settled }) else { return }
        settle(.failure(error))
        process.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [self] in
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    private func settle(_ result: Result<Output, Error>) {
        let resume: CheckedContinuation<Output, Error>? = lock.withLock {
            guard !settled else { return nil }
            settled = true
            defer { waiter = nil }
            return waiter
        }
        resume?.resume(with: result)
    }

    private static func drain(_ pipe: Pipe, into box: Box, _ group: DispatchGroup) {
        group.enter()
        // A thread of its own rather than a queue's: one held open by a leftover process never ends.
        Thread.detachNewThread {
            box.data = pipe.fileHandleForReading.readDataToEndOfFile()
            // Not left to deinit: on Linux, Foundation keeps the `Process` and its pipes alive for as long as
            // the thread that started it, and two descriptors stayed open for every command.
            try? pipe.fileHandleForReading.close()
            group.leave()
        }
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = Data()
        var data: Data {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
        var text: String { String(data: data, encoding: .utf8) ?? "" }
    }
}

/// Spawns real processes via `Foundation.Process`, going through `/usr/bin/env` so a
/// bare executable name (e.g. `"br"`) resolves on `PATH` the same way it would in a
/// shell. The PATH is the login shell's (`LoginShellPath.repairing`): an app opened from
/// the Finder or Dock inherits launchd's `/usr/bin:/bin:/usr/sbin:/sbin`, where `br`
/// (in `~/.local/bin`) is not found, so every task-graph read and release failed
/// with 127 and Release stayed disabled.
struct SystemFlywheelProcessRunner: FlywheelProcessRunner {
    /// The environment children get: Flight Deck's own, with the login shell's PATH added.
    var environment: @Sendable () -> [String: String] = { LoginShellPath.repairing() }
    /// How long one command may take. Far longer than any of them needs (`br` answers in a few
    /// seconds at worst), because it is there for one that will never answer.
    var timeout: TimeInterval = 60

    func run(_ executable: String, _ args: [String], cwd: String?) async throws -> (stdout: String, exitCode: Int32) {
        let result = try await runCapturingStderr(executable, args, cwd: cwd)
        return (result.stdout, result.exitCode)
    }

    /// Throws `FlywheelCommandTimedOut` past `timeout`, and `CancellationError` when the caller was
    /// cancelled or the child was killed: neither is a result anyone may act on.
    func runCapturingStderr(
        _ executable: String, _ args: [String], cwd: String?
    ) async throws -> (stdout: String, stderr: String, exitCode: Int32) {
        // The executable and its subcommand: enough to find it, without a whole prompt or description.
        let command = ([executable] + args.prefix(1)).joined(separator: " ")
        return try await FlywheelChild(executable, args, cwd: cwd, environment: environment())
            .output(within: timeout, command: command)
    }
}
