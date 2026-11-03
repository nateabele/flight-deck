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

    /// Runs `git <args>` in `dir`. `GIT_TERMINAL_PROMPT=0` keeps a credential prompt from hanging.
    /// Both pipes are drained at once: git blocks once a pipe nobody reads fills up.
    static func run(_ args: [String], in dir: String) throws -> Output {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + args
        process.currentDirectoryURL = URL(fileURLWithPath: dir, isDirectory: true)
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = environment
        let pipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = pipe
        process.standardError = errorPipe
        try process.run()
        let errors = ErrorTail()
        let drained = DispatchGroup()
        DispatchQueue.global(qos: .utility).async(group: drained) {
            errors.data = errorPipe.fileHandleForReading.readDataToEndOfFile()
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        drained.wait()
        process.waitUntilExit()
        return Output(
            status: process.terminationStatus, output: String(decoding: data, as: UTF8.self),
            error: tail(errors.data))
    }

    /// The last `errorLimit` bytes of `data`, trimmed. A cut mid-character decodes to a
    /// replacement character at the front, which is harmless in an error message.
    static func tail(_ data: Data) -> String {
        String(decoding: data.suffix(errorLimit), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Written by the stderr reader before `drained.wait()` returns, and read only after.
    private final class ErrorTail: @unchecked Sendable {
        var data = Data()
    }
}
