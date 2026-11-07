import Foundation

/// The `PATH` a login shell produces, for the agent binaries Flight Deck spawns itself.
///
/// **Why this exists.** Flight Deck launched from Finder or the Dock inherits launchd's bare
/// environment — measured against a running app, not assumed:
///
///     ps eww <pid> -> PATH=/usr/bin:/bin:/usr/sbin:/sbin
///
/// Both `codex` and `claude` live in `~/.local/bin` on this machine, and homebrew installs land
/// in `/opt/homebrew/bin`. Neither directory is in that PATH, so `/usr/bin/env codex --version`
/// cannot find a codex that is installed and on the user's own `$PATH`, and
/// `CodexVersionProbe.check` reports `.notInstalled` — an error that names the right symptom
/// and the wrong cause.
///
/// **Why only codex noticed.** Claude is launched by typing into a ghostty pty running the
/// user's login shell, which sources their profile and gets the full PATH. Codex is the only
/// agent the app spawns as a child process of itself, so it is the only one that sees launchd's
/// PATH. The asymmetry is the bug, not codex.
///
/// `ShellToolLauncher` already solves this for tool templates by running them through
/// `$SHELL -lc`; this is the same move reduced to the single variable these two spawn sites
/// need, so neither has to become a shell invocation with the quoting that implies.
enum LoginShellPath {
    /// A success is kept for the whole run: the lookup spawns a login shell, which sources the
    /// user's whole profile, so it is cheap once and wasteful on every version probe and every
    /// app-server start. A failure is **not** kept. See `LoginShellPathCache`.
    private static let shared = LoginShellPathCache(lookUp: { lookUp() })

    /// The login shell's PATH, or `nil` when the lookup failed. On `nil`, callers leave the
    /// inherited PATH alone rather than replace it with something worse. Can block for up to
    /// `timeoutSeconds` while it runs a login shell, so never call it on the main actor.
    static func resolve() -> String? { shared.resolve() }

    /// `resolve()`'s answer when it can be given without running a lookup. The outer nil means
    /// "no answer yet: a lookup is due", the inner one "looked up and failed, and a retry is
    /// not due yet". For the main actor, which must not wait on a login shell.
    static func resolvedIfReady() -> String?? { shared.resolvedIfReady() }

    /// How long the login shell gets before we give up and keep the inherited PATH. A profile
    /// that hangs must not hang session creation; the same reasoning as `CodexVersionProbe`'s
    /// own watchdog, and the same budget.
    static let timeoutSeconds: Double = 5

    /// `printenv PATH`, **not** `echo $PATH`. In fish — the shell in use on this machine — a
    /// `$PATH` is a list and `echo` joins it with SPACES, which yields a string no `execvp`
    /// can use and would silently produce a PATH with exactly one bogus entry. `printenv`
    /// prints the exported, colon-separated value, and does so identically in fish, zsh and
    /// bash.
    ///
    /// `-lc` rather than `-c`: the profile that sets PATH is a *login* profile, which is
    /// precisely what a Finder launch skipped.
    static func lookUp(
        shell: String = ShellResolver.resolve(),
        run: (String, [String]) throws -> String = defaultRun
    ) -> String? {
        guard let output = try? run(shell, ["-lc", "printenv PATH"]) else { return nil }
        let path = output.trimmingCharacters(in: .whitespacesAndNewlines)
        // A shell that answered with nothing usable leaves the caller on the inherited PATH.
        // One bare directory is not a PATH worth trusting either — it is what a fish `echo`
        // bug would look like if the command above were ever "simplified" back to `echo`.
        guard !path.isEmpty, path.contains("/") else { return nil }
        return path
    }

    private static func defaultRun(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        // Matches `CodexVersionProbe.defaultRun`: an undrained stderr pipe is the classic
        // Foundation.Process deadlock shape even when this particular output is small.
        process.standardError = FileHandle.nullDevice
        try process.run()

        // A profile that never returns must not wedge the app. SIGTERM closes the child's end
        // of the pipe, which is what lets the read below return; the caller then sees empty
        // output and keeps the inherited PATH.
        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds, execute: watchdog)

        // Read before waiting — see `CodexVersionProbe.defaultRun` for why this ordering is
        // not interchangeable.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// `base` with the login shell's directories APPENDED to whatever PATH it already had —
    /// never replacing it, and never reordering it.
    ///
    /// **Append, do not substitute.** Substituting looks equivalent and is not: it discards a
    /// PATH the caller set on purpose. `CodexIntegrationTests` forces a `startCodex` failure by
    /// putting a stub `codex` FIRST on PATH, and a wholesale replacement silently found the
    /// real codex instead and collapsed the test's premise — the same way it would silently
    /// defeat a user's shim, a version manager, or anything else deliberately placed ahead of
    /// the default. The rule this encodes is narrow and defensible: add directories the app
    /// could not see, change nothing about the ones it could.
    ///
    /// The cost is that a duplicate binary already reachable on the inherited PATH still wins.
    /// That is the correct trade — it is also what would happen in the user's own terminal.
    static func repairing(
        _ base: [String: String] = ProcessInfo.processInfo.environment,
        path: String? = resolve()
    ) -> [String: String] {
        guard let path else { return base }
        let inherited = (base["PATH"] ?? "").split(separator: ":").map(String.init)
        let known = Set(inherited)
        let additions = path.split(separator: ":").map(String.init).filter { !$0.isEmpty && !known.contains($0) }
        guard !additions.isEmpty else { return base }
        var environment = base
        environment["PATH"] = (inherited + additions).joined(separator: ":")
        return environment
    }
}

/// Remembers `LoginShellPath.lookUp`'s answer. It keeps a success for the whole run, and keeps a
/// failure for only `retryInterval` seconds.
///
/// **Why a failure is not kept.** The first lookup runs while the app starts. After a crash, the
/// app restores every tab at the same time. In this state a login shell took longer than the
/// 5 s timeout, and the lookup failed. The old code cached that failure in a `static let` until
/// the app quit. Every child the app spawned then got launchd's bare PATH. In a project with
/// Agent Mail, each new tab ran `/usr/bin/env am macros start-session`, which exited 127
/// because `am` is in `~/.local/bin`. Each tab launch in that project failed, but launches in
/// other projects worked. Only an app restart repaired it. The same fish profile answers in
/// 0.5 s when the machine is not busy, so a later attempt succeeds.
///
/// `retryInterval` limits the retries. If a profile hangs, the app tries again after the
/// interval, not on every spawn.
final class LoginShellPathCache: @unchecked Sendable {
    /// How long a failure is kept before the next caller tries again.
    static let defaultRetryInterval: TimeInterval = 30

    private let lookUp: () -> String?
    private let now: () -> Date
    private let retryInterval: TimeInterval

    /// Holds `state` and serializes the lookups themselves: callers that arrive during a lookup
    /// wait for its answer and do not start a second login shell. This is what `static let`
    /// initialization did.
    private let lock = NSLock()
    private var state: State = .notLookedUp

    private enum State {
        case notLookedUp
        case found(String)
        case failed(at: Date)
    }

    init(
        lookUp: @escaping () -> String?,
        now: @escaping () -> Date = Date.init,
        retryInterval: TimeInterval = LoginShellPathCache.defaultRetryInterval
    ) {
        self.lookUp = lookUp
        self.now = now
        self.retryInterval = retryInterval
    }

    func resolve() -> String? {
        lock.lock()
        defer { lock.unlock() }
        if case .some(let answer) = answerLocked() { return answer }
        let path = lookUp()
        state = path.map(State.found) ?? .failed(at: now())
        return path
    }

    func resolvedIfReady() -> String?? {
        // `try`, not `lock()`: while a lookup holds the lock, the answer is not ready, and the
        // main actor must not wait for it.
        guard lock.try() else { return nil }
        defer { lock.unlock() }
        return answerLocked()
    }

    /// The answer when a lookup is not due: `.some(path)`, or `.some(nil)` for a recent failure.
    /// `nil` when a lookup is due.
    private func answerLocked() -> String?? {
        switch state {
        case .notLookedUp:
            return nil
        case .found(let path):
            return .some(path)
        case .failed(let at):
            return now().timeIntervalSince(at) < retryInterval ? .some(nil) : nil
        }
    }
}
