// Sources/FlightDeck/Cloud/GitProcess.swift
import Foundation

/// One synchronous `git` invocation. Shared by `ShellGitRemoteReader` and `ShellGit` so neither
/// carries its own `Process` plumbing.
enum GitProcess {
    struct Result {
        let status: Int32
        let output: String
    }

    /// Runs `git <args>` in `dir`. Standard error is discarded (git is chatty on stderr and
    /// callers only read stdout); `GIT_TERMINAL_PROMPT=0` keeps a credential prompt from hanging.
    static func run(_ args: [String], in dir: String) throws -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + args
        process.currentDirectoryURL = URL(fileURLWithPath: dir, isDirectory: true)
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Result(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }
}
