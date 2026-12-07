import Foundation

/// What can go wrong while Flight Control is turned on for a project (`FlywheelSetup`).
enum FlywheelError: Error, LocalizedError {
    /// The guard install (part of `FlywheelSetup.enable`) exited non-zero. `output` is its
    /// stdout, for surfacing to the user/logs.
    case guardInstall(exitCode: Int32, output: String)
    /// One of `FlywheelSetup.initialize`'s bootstrap steps exited non-zero before `enable` ever
    /// ran. `step` names which one, so a plain-repo "Set Up Flight Control…" failure reads as
    /// specifically as an already-flywheel project's `enable` failure does.
    case initializeStep(step: String, exitCode: Int32, output: String)

    /// The one path that surfaces this to the user, so a failure reads as one clean sentence
    /// rather than `String(describing:)`'s `guardInstall(exitCode: 1, output: "...")`.
    var errorDescription: String? {
        switch self {
        case .guardInstall(let exitCode, let output):
            "Agent Mail guard install failed (exit \(exitCode)): \(Self.firstLine(of: output))"
        case .initializeStep(let step, let exitCode, let output):
            "Flight Control setup step `\(step)` failed (exit \(exitCode)): \(Self.firstLine(of: output))"
        }
    }

    /// `output` is a whole process's stdout, often several lines of logging, and the alert/log
    /// line this feeds wants one sentence, not a dump.
    private static func firstLine(of output: String) -> String {
        output.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true)
            .first.map(String.init) ?? "(no output)"
    }
}
