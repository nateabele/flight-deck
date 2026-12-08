import Foundation

/// What can go wrong while Flight Control is turned on for a project (`FlywheelSetup`), or taken out.
enum FlywheelError: Error, LocalizedError {
    /// The project's git hooks must not be changed, or cannot be read. `why` is one or more sentences.
    case hooksRefused(String)
    /// Set Up stopped after the steps in `done`.
    case partlySetUp(why: String, done: [String])
    /// One of `FlywheelSetup.initialize`'s bootstrap steps exited non-zero before `enable` ever
    /// ran. `step` names which one, so a plain-repo "Set Up Flight Control…" failure reads as
    /// specifically as an already-flywheel project's `enable` failure does.
    case initializeStep(step: String, exitCode: Int32, output: String)

    /// The one path that surfaces this to the user, so a failure reads as one clean sentence
    /// rather than `String(describing:)`'s `initializeStep(step: "br init", …)`.
    var errorDescription: String? {
        switch self {
        case .hooksRefused(let why):
            "\(why) Nothing was changed."
        case .partlySetUp(let why, let done):
            "\(why)\nDone before that: \(done.joined(separator: ", "))."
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
