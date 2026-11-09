import Darwin
import Foundation

/// One run of a machine's `on_online` hook, as `infra.json` records it. Written *before* the
/// process starts, so a crash or quit mid-hook leaves `finishedAt` nil and the hook is never
/// started a second time for the same instance: a prewarm run twice is waste, a provisioning
/// step run twice can be harm.
struct OnOnlineRun: Codable, Equatable, Sendable {
    var startedAt: Date
    /// The cloud instance the hook ran for. A machine record can come to hold a different
    /// instance (a spot reclaim recreated under the same name), and that earns a fresh run.
    var instanceID: String?
    var log: String
    var finishedAt: Date? = nil
    var exitStatus: Int? = nil
    /// The signal that ended it, when one did.
    var signal: Int? = nil
    /// Why it never started (the shell could not be spawned).
    var failure: String? = nil

    /// `running | ok | failed (exit N) | failed (signal N) | failed (could not start) |
    /// interrupted`, as `infra ls` shows it. `running` is only what this process is still
    /// supervising: a record with no end that nothing is watching was cut off by a quit or crash.
    func status(supervised: Bool) -> String {
        if failure != nil { return "failed (could not start)" }
        guard finishedAt != nil else { return supervised ? "running" : "interrupted" }
        if let signal { return "failed (signal \(signal))" }
        return exitStatus == 0 ? "ok" : "failed (exit \(exitStatus ?? -1))"
    }
}

/// What the hook is started with. The environment is complete (nothing is inherited), so the
/// real spawner and the test fake see exactly what the process would.
struct OnOnlineLaunch: Equatable, Sendable {
    var shell: String
    var command: String
    var cwd: URL
    var environment: [String: String]
    /// Stdout and stderr both append here.
    var log: URL
}

enum OnOnlineExit: Equatable, Sendable {
    case exited(Int32)
    case signaled(Int32)
}

/// A running hook, as far as `InfraService` needs to stop it.
protocol OnOnlineProcess: AnyObject, Sendable {
    /// SIGTERM to the hook's whole process group, then SIGKILL to it after ten seconds.
    func terminate()
}

/// The seam between `InfraService` and a real process, so no test starts a shell it did not
/// write itself.
protocol OnOnlineSpawning: Sendable {
    /// Starts the hook and returns at once. `onExit` runs once, on any thread, when the
    /// leader exits.
    func spawn(_ launch: OnOnlineLaunch, onExit: @escaping @Sendable (OnOnlineExit) -> Void) throws -> OnOnlineProcess
}

struct OnOnlineSpawnError: Error, CustomStringConvertible {
    let what: String
    let code: Int32
    var description: String { "\(what): \(String(cString: strerror(code)))" }
}

/// `posix_spawn` of `<shell> -lc '<command>'` as the leader of its own process group, so a
/// SIGTERM to the group reaches whatever the command forked. `Process` has no way to ask for a
/// new group.
struct PosixOnOnlineSpawner: OnOnlineSpawning {
    static let killGrace: TimeInterval = 10

    func spawn(_ launch: OnOnlineLaunch, onExit: @escaping @Sendable (OnOnlineExit) -> Void) throws -> OnOnlineProcess {
        let logFD = open(launch.log.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        guard logFD >= 0 else { throw OnOnlineSpawnError(what: "cannot open \(launch.log.path)", code: errno) }
        defer { close(logFD) }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, logFD, 1)
        posix_spawn_file_actions_adddup2(&actions, logFD, 2)
        posix_spawn_file_actions_addchdir_np(&actions, launch.cwd.path)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // The hook starts with default signal handling: an ignored SIGTERM survives exec, and a process
        // that watches signals through Dispatch ignores them, so without this a `terminate()` would
        // only ever be answered by the SIGKILL ten seconds later.
        var defaults = sigset_t()
        sigfillset(&defaults)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        posix_spawnattr_setsigmask(&attributes, &mask)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        posix_spawnattr_setpgroup(&attributes, 0)

        let argv: [String] = [launch.shell, "-lc", launch.command]
        let envp: [String] = launch.environment.map { "\($0.key)=\($0.value)" }
        var arguments: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
        var environment: [UnsafeMutablePointer<CChar>?] = envp.map { strdup($0) } + [nil]
        defer { (arguments + environment).forEach { free($0) } }

        var pid: pid_t = 0
        let status = posix_spawn(&pid, launch.shell, &actions, &attributes, &arguments, &environment)
        guard status == 0 else { throw OnOnlineSpawnError(what: "cannot start \(launch.shell)", code: status) }

        // A thread of its own: `waitpid` blocks until the hook is done, which may be an hour.
        Thread.detachNewThread {
            var wait: Int32 = 0
            while waitpid(pid, &wait, 0) < 0 && errno == EINTR {}
            let signal = wait & 0x7f
            onExit(signal == 0 ? .exited((wait >> 8) & 0xff) : .signaled(signal))
        }
        return PosixOnOnlineProcess(pid: pid)
    }
}

private final class PosixOnOnlineProcess: OnOnlineProcess {
    let pid: pid_t
    init(pid: pid_t) { self.pid = pid }

    func terminate() {
        let pid = pid
        killpg(pid, SIGTERM)
        // Unconditional: the leader may have exited on the TERM with a child that ignored it,
        // and the group id cannot be reused while any member remains. A group already empty
        // answers ESRCH, which is nothing to undo.
        DispatchQueue.global().asyncAfter(deadline: .now() + PosixOnOnlineSpawner.killGrace) { killpg(pid, SIGKILL) }
    }
}

extension InfraService {
    /// The user's login shell from the password database, which a Dock launch's environment may not
    /// carry in `$SHELL`; `ShellResolver`'s answer when the database has none.
    static func loginShell() -> String {
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell, shell.pointee != 0 {
            return String(cString: shell)
        }
        return ShellResolver.resolve()
    }

    /// The hook's whole environment: the login environment the app repaired for its own tools,
    /// plus what a prewarm needs to talk to the machine it is for. `FLIGHT_DECK_SESSION_ID` and
    /// the caller token are removed whatever the app inherited: a tab-scoped identity would tie
    /// the hook's runs to a tab that may close, so its `flightdeck` calls must be a human
    /// shell's (the control socket treats a caller with no token as one).
    static func onOnlineEnvironment(base: [String: String], machine: InfraMachine, cli: URL?,
                                    controlSocket: URL?) -> [String: String] {
        var environment = base
        environment.removeValue(forKey: ControlEnvironment.sessionVariable)
        environment.removeValue(forKey: ControlEnvironment.callerVariable)
        // The paired host carries the machine's name, which is what `run --on` takes.
        environment["FLIGHTDECK_HOST"] = machine.name
        environment["FLIGHTDECK_INFRA_NAME"] = machine.name
        environment["FLIGHTDECK_INFRA_REPO"] = machine.repoRoot
        if let instanceID = machine.instanceID { environment["FLIGHTDECK_INFRA_INSTANCE_ID"] = instanceID }
        // A Debug build's socket is not the default one, and the CLI would otherwise reach the
        // installed app's.
        if let controlSocket { environment[ControlEnvironment.socketVariable] = controlSocket.path }
        guard let cli else { return environment }
        return RouteShims.environment(environment, prepending: cli.deletingLastPathComponent(), cli: cli, inherited: nil)
    }
}
