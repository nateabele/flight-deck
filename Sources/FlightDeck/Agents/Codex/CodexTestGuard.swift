import Foundation

/// Keeps a test from starting the user's own codex. A test that gives `SessionStore.overrideAdapter`
/// the wrong account is not told: the store just finds no override, starts codex's real shared daemon
/// and makes threads in the user's history.
enum CodexTestGuard {
    /// For the tests that are about the real codex and run only when asked for.
    nonisolated(unsafe) static var testsMayStartCodex = false

    /// Throws in a test process that has not opted in.
    static func check() throws {
        guard NSClassFromString("XCTestCase") != nil, !testsMayStartCodex else { return }
        NSLog("[CodexTestGuard] a test tried to start the real codex. Does its adapter override name the account preferences gives?")
        throw AgentLaunchError.prepareFailed("a test may not start the real codex")
    }
}
