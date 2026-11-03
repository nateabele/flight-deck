// Sources/FlightDeck/Cloud/GitProcess.swift
import Foundation

/// One synchronous `git` invocation. Shared by `ShellGitRemoteReader` and `ShellGit` so neither
/// carries its own `Process` plumbing.
enum GitProcess {
    struct Output {
        let status: Int32
        let output: String
        /// The tail of standard error, at most `errorLimit` bytes: what a failure reports.
        let error: String
    }

    /// How much of standard error is kept. git puts the reason last, so the tail is the part
    /// worth showing.
    static let errorLimit = 2048

    /// A command that ran past its deadline and was killed.
    struct TimedOut: Error, Equatable {
        let seconds: TimeInterval

        /// "git fetch timed out after 120 s".
        func message(for args: [String]) -> String {
            let shown = seconds == seconds.rounded() ? String(Int(seconds)) : String(seconds)
            return "git \(args.first ?? "") timed out after \(shown) s"
        }
    }

    /// Runs `git <args>` in `dir`. `GIT_TERMINAL_PROMPT=0` keeps a credential prompt from hanging;
    /// `environment` adds to (and overrides) the inherited environment. Both pipes are drained at
    /// once: git blocks once a pipe nobody reads fills up.
    ///
    /// With a `timeout`, git is killed once it runs that long and `TimedOut` is thrown without
    /// waiting for the pipes: a child git started (ssh, a credential helper) can hold them open
    /// past git's own death. `command` stands in for `git` in tests.
    static func run(
        _ args: [String], in dir: String, timeout: TimeInterval? = nil,
        environment extra: [String: String] = [:], command: [String] = ["git"]
    ) throws -> Output {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = command + args
        process.currentDirectoryURL = URL(fileURLWithPath: dir, isDirectory: true)
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment.merge(extra) { _, new in new }
        process.environment = environment
        let pipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = pipe
        process.standardError = errorPipe
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        let output = Buffer()
        let errors = Buffer()
        let drained = DispatchGroup()
        DispatchQueue.global(qos: .utility).async(group: drained) {
            errors.data = errorPipe.fileHandleForReading.readDataToEndOfFile()
        }
        DispatchQueue.global(qos: .utility).async(group: drained) {
            output.data = pipe.fileHandleForReading.readDataToEndOfFile()
        }
        if let timeout {
            guard exited.wait(timeout: .now() + timeout) == .success else {
                process.terminate()
                if exited.wait(timeout: .now() + 2) == .timedOut { kill(process.processIdentifier, SIGKILL) }
                throw TimedOut(seconds: timeout)
            }
            // git is done; a child still holding a pipe gets no more than the same deadline.
            guard drained.wait(timeout: .now() + timeout) == .success else { throw TimedOut(seconds: timeout) }
        } else {
            exited.wait()
            drained.wait()
        }
        return Output(
            status: process.terminationStatus, output: String(decoding: output.data, as: UTF8.self),
            error: tail(errors.data))
    }

    /// The last `errorLimit` bytes of `data`, trimmed. A cut mid-character decodes to a
    /// replacement character at the front, which is harmless in an error message.
    static func tail(_ data: Data) -> String {
        String(decoding: data.suffix(errorLimit), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Written by a pipe reader before `drained.wait()` returns, and read only after.
    private final class Buffer: @unchecked Sendable {
        var data = Data()
    }
}
