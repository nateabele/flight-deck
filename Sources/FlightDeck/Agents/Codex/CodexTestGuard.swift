import Foundation

/// Keeps a test from starting the user's own codex. A test that gives `SessionStore.overrideAdapter`
/// the wrong account is not told: the store just finds no override, starts codex's real shared daemon
/// and makes threads in the user's history.
enum CodexTestGuard {
    /// For the tests that are about the real codex, or another real agent, and run only when asked for.
    nonisolated(unsafe) static var testsMayStartCodex = false

    /// A test process that has not opted in. `SignInProbe.system`, `SystemHeadlessRunner` and
    /// `ClaudeModelProcess` ask too: many tests build an `IntakeService` without fakes for all of them,
    /// and it ran the user's own agents.
    static var isBlocking: Bool { NSClassFromString("XCTestCase") != nil && !testsMayStartCodex }

    /// Throws in a test process that has not opted in.
    static func check() throws {
        guard isBlocking else { return }
        NSLog("[CodexTestGuard] a test tried to start the real codex. Does its adapter override name the account preferences gives?")
        throw AgentLaunchError.prepareFailed("a test may not start the real codex")
    }
}
