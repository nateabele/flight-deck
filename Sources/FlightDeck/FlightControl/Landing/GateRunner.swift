import Darwin
import Foundation
import HostKit
import os

/// Runs a project's test command so that it outlives the app. A run can take an hour and the app is
/// replaced several times a day, so everything a run is lives in `<root>/<id>/` (`run.json`, `log`
/// and `exit`), and any later app reads it there. `InfraOnOnline` is the near relative, whose runs
/// end with the app.
@MainActor
final class GateRunner {
    enum State: Equatable {
        /// Also a run being stopped: until its last process is gone it still has the worktree.
        case running
        case finished(Int32)
        /// No result and no process: it was cancelled, or a crash or a restart of the Mac cut it off.
        case interrupted
        case timedOut
    }

    /// `run.json`. Written before the process starts, and again with the pid once there is one.
    struct Run: Codable {
        struct Stop: Codable {
            enum Reason: String, Codable { case cancelled, timedOut }
            var reason: Reason
            var uptime: TimeInterval
        }
        /// The wrapper's. The command has a process group of its own, in the wrapper's session.
        var pid: pid_t?
        /// With the pid, the process's identity: macOS reuses pids (see `ProcessIdentity`).
        var startTime: UInt64?
        var command: String
        var cwd: String
        /// For people and for `sweep`. The limit uses `uptime`.
        var at: Date
        /// Time awake since boot. On the clock on the wall, a Mac that slept through the night would
        /// time out a run that had five minutes. A restart sets it back, but no run outlives one.
        var uptime: TimeInterval
        /// Why this run was told to end. Kept here so that the next app gives the same answer.
        var stop: Stop?
    }

    struct Failure: Error, CustomStringConvertible {
        let what: String
        /// 0 when `what` says it all.
        var code: Int32 = errno
        var description: String { code == 0 ? what : "\(what): \(String(cString: strerror(code)))" }
    }

    /// The leader of a run's session: `$1` is the shell, `$2` the command, `$3` the run's folder and
    /// `$4` the grace time in tenths of a second.
    ///
    /// - **It waits for the app to record its pid.** If the app dies before that, `read` meets the end
    ///   of the pipe and the command never runs: an unrecorded run would go on in the worktree while
    ///   the next app starts another one there.
    /// - **The command gets a process group of its own** (`set -m`). Test scripts often end with
    ///   `kill 0` to stop their servers, and in a shared group that killed the wrapper with the result.
    /// - **It lives as long as anything in that group,** also after a normal end, so its pid answers for
    ///   the whole run and the worktree is free when it is gone. On SIGTERM it ends the group itself,
    ///   because the app that asked may quit before the grace time is over.
    /// - **After a SIGTERM it writes no `exit`.** A Mac that shuts down sends one to every process, and
    ///   the command's 143 would read as failed tests.
    ///
    /// Its own stderr goes nowhere: bash reports killed jobs there, and the log is the command's.
    nonisolated static let wrapper = """
        exec 3>&2 2>/dev/null
        fd_gate_dir=$3 fd_gate_grace=$4 fd_gate_stopped= fd_gate_group=
        fd_gate_end() {
            [ -n "$fd_gate_group" ] || return 0
            local ticks=0
            : >"$fd_gate_dir/stopping"
            kill -TERM -- "-$fd_gate_group" || return 0
            while kill -0 -- "-$fd_gate_group"; do
                [ "$ticks" -lt "$fd_gate_grace" ] || kill -KILL -- "-$fd_gate_group"
                ticks=$((ticks + 1))
                /bin/sleep 0.1
            done
        }
        read -r fd_gate_go || exit 125
        trap 'fd_gate_stopped=1; fd_gate_end' TERM
        [ -z "$fd_gate_stopped" ] || exit 143
        set -m
        "$1" -lc "$2" </dev/null 2>&3 3>&- &
        fd_gate_group=$!
        set +m
        [ -z "$fd_gate_stopped" ] || fd_gate_end
        wait "$fd_gate_group"
        fd_gate_status=$?
        fd_gate_end
        [ -z "$fd_gate_stopped" ] && echo "$fd_gate_status" >"$fd_gate_dir/exit.tmp" && /bin/mv -f "$fd_gate_dir/exit.tmp" "$fd_gate_dir/exit"
        """

    /// `command` for a login shell that lives through a script's `kill 0`. The shell is in the
    /// script's group, and died of that SIGTERM before it could report the script's exit code: always
    /// under fish, and under the others when the script is not the whole command. The file tells it
    /// the SIGTERM that is meant for it, after which it must not go on to its next step. It is a
    /// handler and not `trap ''`, because the command's children would inherit that.
    static func shielded(_ command: String, shell: String, stopping: URL) -> String {
        switch URL(fileURLWithPath: shell).lastPathComponent {
        case "sh", "bash", "zsh", "dash", "ksh":
            let handler = "[ ! -e \(ShellQuote.quoted(stopping.path)) ] || exit 143"
            return "trap \(ShellQuote.quoted(handler)) TERM\n\(command)"
        case "fish":
            let path = stopping.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
            return "function __flightdeck_gate_term --on-signal TERM; test -e '\(path)'; and exit 143; end\n\(command)"
        default:
            return command
        }
    }

    /// How much of a log's end `tail` reads: it runs on the main actor, and a log can be huge.
    private static let tailBytes: UInt64 = 1 << 20
    private static let keptRuns = 10
    /// What the wrapper gets on top of the grace time before the app steps in.
    private static let wrapperMargin: TimeInterval = 5
    private static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "landing")

    private let root: URL
    private let shell: String
    private let limit: TimeInterval
    private let killGrace: TimeInterval
    private let now: () -> Date
    private let uptime: () -> TimeInterval
    private let processes = ProcessTree()

    init(root: URL, shell: String? = nil, limit: TimeInterval = 10_800, killGrace: TimeInterval = 10,
         now: @escaping () -> Date = Date.init,
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.root = root
        // Not a default argument: those are evaluated outside the main actor, where `loginShell` lives.
        self.shell = shell ?? InfraService.loginShell()
        self.limit = limit
        self.killGrace = killGrace
        self.now = now
        self.uptime = uptime
    }

    /// Starts `command` in the login shell. `environment` is the whole environment: nothing is
    /// inherited. Throws when nothing was started, and then leaves no run behind.
    func start(_ command: String, in directory: String, environment: [String: String]) throws -> UUID {
        // A shell runs "" with success, which would be a pass without a test.
        guard !command.allSatisfy(\.isWhitespace) else { throw Failure(what: "there is no test command", code: 0) }
        let id = UUID()
        var run = Run(command: command, cwd: directory, at: now(), uptime: uptime())
        do {
            try FileManager.default.createDirectory(
                at: folder(id), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try write(run, id)

            var ends: [Int32] = [0, 0]
            guard pipe(&ends) == 0 else { throw Failure(what: "cannot start the tests") }
            // Closed on every way out: without the "go", that is what makes the wrapper give up.
            defer { ends.forEach { close($0) } }
            for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
            // A wrapper that died at once must not take the app with it.
            _ = fcntl(ends[1], F_SETNOSIGPIPE, 1)

            let pid = try spawn(command, in: directory, environment: environment, id: id, input: ends[0])
            guard let startTime = processes.startTime(of: pid) else { throw Failure(what: "the tests ended at once", code: ESRCH) }
            run.pid = pid
            run.startTime = startTime
            try write(run, id)
            guard Darwin.write(ends[1], "go\n", 3) == 3 else { throw Failure(what: "cannot start the tests") }
        } catch {
            try? FileManager.default.removeItem(at: folder(id))
            throw error
        }
        return id
    }

    /// Cheap enough for the main actor: two small files and one `sysctl`. It is also what holds the
    /// limit, because a timer would end with the app that set it.
    func state(_ id: UUID) -> State {
        guard let run = load(id) else { return .interrupted }
        // Before `exit` is read: a run that ends between the two reads has then written it.
        let live = isLive(run)
        if run.stop == nil, let code = exitCode(id) { return .finished(code) }
        guard live, let pid = run.pid else { return run.stop?.reason == .timedOut ? .timedOut : .interrupted }
        if let stop = run.stop {
            if uptime() - stop.uptime >= killGrace + Self.wrapperMargin { killSession(of: run, leader: pid) }
        } else if uptime() - run.uptime >= limit {
            end(id, run, .timedOut)
        }
        return .running
    }

    func log(_ id: UUID) -> URL { folder(id).appendingPathComponent("log") }

    /// The last `lines` lines of the log, without the final line break.
    func tail(_ id: UUID, lines: Int) -> String {
        guard lines > 0, let file = try? FileHandle(forReadingFrom: log(id)) else { return "" }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd() else { return "" }
        let start = size > Self.tailBytes ? size - Self.tailBytes : 0
        guard (try? file.seek(toOffset: start)) != nil,
              let data = try? file.read(upToCount: Int(Self.tailBytes)) else { return "" }
        // Split as bytes: to a Swift `Character`, "\r\n" is not a "\n".
        var parts = data.split(separator: 0x0A, omittingEmptySubsequences: false)
        if parts.last?.isEmpty == true { parts.removeLast() }
        // The first is the rest of a line that began before `start`.
        if start > 0, parts.count > 1 { parts.removeFirst() }
        return parts.suffix(lines).map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n")
    }

    /// SIGTERM to everything the command started, then SIGKILL after ten seconds. The wrapper does
    /// both, with or without this app. A run that has ended keeps its result.
    func cancel(_ id: UUID) {
        guard let run = load(id), run.stop == nil, isLive(run), exitCode(id) == nil else { return }
        end(id, run, .cancelled)
    }

    /// Deletes old runs, except `keeping`, the newest ten and any that still runs.
    func sweep(keeping: Set<UUID>) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        let newestFirst = names.compactMap(UUID.init(uuidString:))
            .map { (id: $0, at: load($0)?.at ?? .distantPast) }
            .sorted { $0.at > $1.at }
        for (id, _) in newestFirst.dropFirst(Self.keptRuns) where !keeping.contains(id) && state(id) != .running {
            try? FileManager.default.removeItem(at: folder(id))
        }
    }

    /// `base` without anything that ties the run to a tab or to the task store. A tab can close
    /// while the tests run, and tests that find `BEADS_DIR` would write to the project's real tasks.
    /// Like `onOnlineEnvironment`, it names this app's socket and puts its `flightdeck` on `PATH`;
    /// the route shims go before that.
    static func environment(base: [String: String], socket: String, shims: String?, cli: URL? = RouteShims.bundledCLI(),
                            integration: URL? = RouteShims.bundledScript()?.deletingLastPathComponent()) -> [String: String] {
        let dropped: Set = ["AGENT_NAME", "CODEX_THREAD_ID", DelegationBootstrap.shimDirVariable,
                            "FLIGHTDECK_ROUTE_DEPTH"]
        let prefixes = ["FLIGHT_DECK_", "BEADS_", "BD_"]
        var result = base.filter { key, _ in !dropped.contains(key) && !prefixes.contains { key.hasPrefix($0) } }
        result[ControlEnvironment.socketVariable] = socket
        if let cli {
            result = RouteShims.environment(result, prepending: cli.deletingLastPathComponent(), cli: cli, inherited: nil)
        }
        guard let shims else { return result }
        result = RouteShims.environment(result, prepending: URL(fileURLWithPath: shims, isDirectory: true), cli: cli, inherited: nil)
        // `route-exec` needs it to look past the shims for the real command.
        result[DelegationBootstrap.shimDirVariable] = shims
        // The login shell's startup files rebuild `PATH`; this puts the shims back in front.
        return integration.map { RouteShims.shellIntegration(result, integration: $0, inherited: [:]) } ?? result
    }

    // MARK: - Files

    private func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    private func record(_ id: UUID) -> URL { folder(id).appendingPathComponent("run.json") }

    private func load(_ id: UUID) -> Run? {
        (try? Data(contentsOf: record(id))).flatMap { try? JSONDecoder().decode(Run.self, from: $0) }
    }

    private func write(_ run: Run, _ id: UUID) throws {
        try JSONEncoder().encode(run).write(to: record(id), options: .atomic)
    }

    private func exitCode(_ id: UUID) -> Int32? {
        (try? String(contentsOf: folder(id).appendingPathComponent("exit"), encoding: .utf8))
            .flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    // MARK: - The process

    private func isLive(_ run: Run) -> Bool {
        guard let pid = run.pid, let startTime = run.startTime else { return false }
        return processes.isAlive(ProcessIdentity(pid: pid, procStart: startTime))
    }

    /// Only for a run that `isLive`: a stranger can have the pid once the wrapper is gone.
    private func end(_ id: UUID, _ run: Run, _ reason: Run.Stop.Reason) {
        guard let pid = run.pid else { return }
        var run = run
        run.stop = Run.Stop(reason: reason, uptime: uptime())
        // First, so that no app reads the end it causes as a result.
        do { try write(run, id) } catch {
            Self.logger.error("run \(id, privacy: .public): \(reason.rawValue, privacy: .public), but that could not be recorded: \(String(describing: error), privacy: .public)")
        }
        kill(pid, SIGTERM)
    }

    /// For a wrapper that did not end its run in time. The command's processes are found through the
    /// session, which the wrapper leads: while it lives, its pid names no other session.
    private func killSession(of run: Run, leader: pid_t) {
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 256)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride)))
        let members = pids.prefix(max(count, 0)).filter { $0 > 0 && $0 != leader && getsid($0) == leader }
        // Again, after the search: only now is it certain that the session was this run's.
        guard isLive(run) else { return }
        // The wrapper goes last, when it is alone: without it nothing would find the others.
        (members.isEmpty ? [leader] : members).forEach { kill($0, SIGKILL) }
    }

    /// `posix_spawn`, because `Process` cannot give the child a session of its own.
    private func spawn(_ command: String, in directory: String, environment: [String: String], id: UUID,
                       input: Int32) throws -> pid_t {
        let logFD = open(log(id).path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        guard logFD >= 0 else { throw Failure(what: "cannot open \(log(id).path)") }
        defer { close(logFD) }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, input, 0)
        posix_spawn_file_actions_adddup2(&actions, logFD, 1)
        posix_spawn_file_actions_adddup2(&actions, logFD, 2)
        posix_spawn_file_actions_addchdir_np(&actions, directory)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Default signal handling, as in `PosixOnOnlineSpawner`: an ignored SIGTERM survives exec.
        var all = sigset_t(), none = sigset_t()
        sigfillset(&all)
        sigemptyset(&none)
        posix_spawnattr_setsigdefault(&attributes, &all)
        posix_spawnattr_setsigmask(&attributes, &none)
        // In a session of its own, nothing that ends the app reaches it. No descriptor of the app's is passed on: an hour-long run would hold its
        // sockets open after it quit, and its own copy of the pipe would hide the app's death.
        posix_spawnattr_setflags(&attributes, Int16(
            Int32(POSIX_SPAWN_SETSID) | Int32(POSIX_SPAWN_SETSIGDEF) | Int32(POSIX_SPAWN_SETSIGMASK) | Int32(POSIX_SPAWN_CLOEXEC_DEFAULT)))

        // bash by name, because `set -m` must work without a terminal. `-p` keeps it from running
        // the file that `BASH_ENV` names.
        let argv = ["/bin/bash", "-p", "-c", Self.wrapper, "flightdeck-gate", shell,
                    Self.shielded(command, shell: shell, stopping: folder(id).appendingPathComponent("stopping")),
                    folder(id).path, String(Int(killGrace * 10))]
        var arguments: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
        var variables: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (arguments + variables).forEach { free($0) } }

        var pid: pid_t = 0
        let status = posix_spawn(&pid, "/bin/bash", &actions, &attributes, &arguments, &variables)
        guard status == 0 else { throw Failure(what: "cannot run the tests in \(directory)", code: status) }
        // Reaped while this app lives: a zombie still has its pid and start time, and would read as
        // a run that never ends. After a quit, launchd does it.
        let child = pid
        Thread.detachNewThread {
            var wait: Int32 = 0
            while waitpid(child, &wait, 0) < 0 && errno == EINTR {}
        }
        return pid
    }
}
