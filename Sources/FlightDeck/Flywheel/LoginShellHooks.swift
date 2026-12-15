import Foundation
import IntakeKit

/// A repository's hooks, with the user's login shell to ask which of them git runs
/// (`HooksPathQuestion`). The shell is started as `LoginShellPath` starts it, for at most 5 seconds, so
/// never use these on the main actor.
enum LoginShellHooks {
    static func hooks(_ project: URL) -> RepoHooks { RepoHooks(project: project, asking: { ask($0) }) }

    static func ask(_ folder: URL) -> [String]? {
        guard !CodexTestGuard.isBlocking else { return nil }
        return HooksPathQuestion.loginShell(ShellResolver.resolve(), environment: ProcessInfo.processInfo.environment, at: folder,
                                            seconds: LoginShellPath.timeoutSeconds)
    }
}
