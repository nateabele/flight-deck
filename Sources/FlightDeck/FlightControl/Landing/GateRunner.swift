import Darwin
import Foundation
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
            enum Reason: String, Codable {
                case cancelled, timedOut
                /// The command ended by itself and left processes behind. It keeps its result.
                case leftovers
            }
            var reason: Reason
            var uptime: TimeInterval
        }
        /// The wrapper's, and so also the id of the session that the whole run is in.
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
        /// What was left of an ended run and could not be ended, because it belongs to another user.
        var outOfReach: [pid_t]?
    }

    struct Failure: Error, CustomStringConvertible {
        let what: String
        /// 0 when `what` says it all.
        var code: Int32 = errno
        var description: String { code == 0 ? what : "\(what): \(String(cString: strerror(code)))" }
    }

    /// What the login shell is given. It only prepares the environment and then replaces itself: a
    /// login shell that stays around the command is hit by the command's `kill 0`, and keeping it
    /// alive through that turned failures into exit 0.
    ///
    /// The path is in the text and not in a variable, because a startup file can change any variable.
    /// Quoted like this it means the same in sh, bash, zsh, dash, ksh and fish; `ShellQuote` does not,
    /// because fish reads a backslash inside single quotes as an escape.
    nonisolated static func loginCommand(_ folder: URL) -> String {
        let path = folder.appendingPathComponent("start").path
            .map { $0 == "'" ? #"'\''"# : $0 == "\\" ? #"'\\'"# : String($0) }.joined()
        return "exec /bin/bash -p '\(path)'"
    }

    /// `start` in the run's folder: everything between the login shell and the project's command. It
    /// trusts nothing that a startup file could have changed. Until it has written `started`, the run
    /// cannot pass.
    ///
    /// - **It goes back to the folder to test.** After a `cd` in a startup file the tests ran in another
    ///   checkout, and the one to land was never tested.
    /// - **It refuses to run with SIGTERM ignored.** That survives `exec`, and then a test that stops
    ///   itself with `kill $$` goes on to exit 0.
    /// - **The command is /bin/sh syntax** whatever each user's shell is, because it comes from a
    ///   shared file. /bin/sh is bash, and bash with `noexec` in `SHELLOPTS` runs nothing and exits 0.
    ///
    /// bash by name and with `-p`, so that it takes no function and no option from the environment.
    nonisolated static let startScript = """
        fd_gate_dir=${0%/*}
        fd_gate_fail() {
            {
                [ -z "$(/usr/bin/tail -c 1 "$fd_gate_dir/log")" ] || echo
                echo "Flight Deck: the tests did not run, $1"
            } >>"$fd_gate_dir/log"
            exit 125
        }
        # The x keeps the line breaks at the end, which $() removes.
        fd_gate_where=$(/bin/cat "$fd_gate_dir/directory" && echo x) || fd_gate_fail "because $fd_gate_dir could not be read."
        fd_gate_command=$(/bin/cat "$fd_gate_dir/command" && echo x) || fd_gate_fail "because $fd_gate_dir could not be read."
        fd_gate_where=${fd_gate_where%x}
        cd -- "$fd_gate_where" && [ . -ef "$fd_gate_where" ] || fd_gate_fail "because their folder could not be opened: $fd_gate_where"
        # bash reports the killed child on stderr, which is the log.
        exec 3>&2 2>/dev/null
        /bin/bash -p -c 'kill -TERM $$'
        fd_gate_status=$?
        exec 2>&3 3>&-
        [ "$fd_gate_status" -eq 143 ] || fd_gate_fail "because SIGTERM is ignored and a test that stops itself would read as passed. \
        Look for \\`trap '' TERM\\` in the startup files of the login shell."
        echo >"$fd_gate_dir/started" || fd_gate_fail "because their start could not be recorded in $fd_gate_dir."
        exec /usr/bin/env -u SHELLOPTS /bin/sh -c "${fd_gate_command%x}"

        """

    /// The leader of a run's session: `$1` is the login shell, `$2` the run's folder, `$3` the grace
    /// time in tenths of a second and `$4` the `loginCommand`.
    ///
    /// - **It waits for the app to record its pid.** If the app dies before that, `read` meets the end
    ///   of the pipe and the command never runs: an unrecorded run would go on in the worktree while
    ///   the next app starts another one there.
    /// - **The command gets a process group of its own** (`set -m`). Test scripts often end with
    ///   `kill 0` to stop their servers, and in a shared group that killed the wrapper with the result.
    /// - **It ends that group itself,** on SIGTERM and also after a normal end, because the app that
    ///   asked may quit before the grace time is over. It cannot see a process that made its own group:
    ///   the worktree is free only when the session is empty, which `state` looks at.
    /// - **It stops trying 5 s after the grace time.** A process of another user in that group can start
    ///   others for ever, and the result would never be written. `state` deals with what is left.
    /// - **After a SIGTERM it writes no `exit`.** A Mac that shuts down sends one to every process, and
    ///   the command's 143 would read as failed tests.
    ///
    /// Its own stderr goes nowhere: bash reports killed jobs there, and the log is the command's.
    nonisolated static let wrapper = """
        exec 3>&2 2>/dev/null
        fd_gate_dir=$2 fd_gate_grace=$3 fd_gate_stopped= fd_gate_group= fd_gate_gave_up=
        fd_gate_end() {
            [ -n "$fd_gate_group" ] && [ -z "$fd_gate_gave_up" ] || return 0
            local ticks=0
            kill -TERM -- "-$fd_gate_group" || return 0
            # A cancel can come while this loop runs, and then the trap runs it too.
            while [ -z "$fd_gate_gave_up" ] && kill -0 -- "-$fd_gate_group"; do
                [ "$ticks" -lt "$fd_gate_grace" ] || kill -KILL -- "-$fd_gate_group"
                [ "$ticks" -lt "$((fd_gate_grace + 50))" ] || fd_gate_gave_up=1
                ticks=$((ticks + 1))
                /bin/sleep 0.1
            done
        }
        fd_gate_say() {
            [ -z "$(/usr/bin/tail -c 1 "$fd_gate_dir/log")" ] || echo
            echo "Flight Deck: $1"
        }
        read -r fd_gate_go || exit 125
        trap 'fd_gate_stopped=1; fd_gate_end' TERM
        [ -z "$fd_gate_stopped" ] || exit 143
        set -m
        "$1" -lc "$4" </dev/null 2>&3 3>&- &
        fd_gate_group=$!
        set +m
        [ -z "$fd_gate_stopped" ] || fd_gate_end
        wait "$fd_gate_group"
        fd_gate_status=$?
        fd_gate_end
        [ -z "$fd_gate_stopped" ] || exit 143
        if [ ! -f "$fd_gate_dir/started" ]; then
            # 125 is from `start`, which has said why.
            [ "$fd_gate_status" -eq 125 ] || fd_gate_say 'the login shell ended before it ran the tests.'
            [ "$fd_gate_status" -ne 0 ] || fd_gate_status=125
        elif [ "$fd_gate_status" -eq 143 ]; then
            fd_gate_say 'the tests were ended by SIGTERM. If a script stops its own helpers with `kill 0`, make that script the whole test command.'
        fi
        echo "$fd_gate_status" >"$fd_gate_dir/exit.tmp" && [ -z "$fd_gate_stopped" ] && /bin/mv -f "$fd_gate_dir/exit.tmp" "$fd_gate_dir/exit"
        """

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
    /// `kill(2)`, which a test replaces to have a process that it may not signal.
    private let signal: (pid_t, Int32) -> Int32
    private let processes = ProcessTree()
    /// When a run's session was last known to be that run's (see `members`).
    private var lastSeen: [UUID: Date] = [:]
    /// What got a SIGKILL at the last question, for runs whose wrapper is gone.
    private var killed: [UUID: [ProcessIdentity]] = [:]

    init(root: URL, shell: String? = nil, limit: TimeInterval = 10_800, killGrace: TimeInterval = 10,
         now: @escaping () -> Date = Date.init,
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         signal: @escaping (pid_t, Int32) -> Int32 = Darwin.kill) {
        self.root = root
        // Not a default argument: those are evaluated outside the main actor, where `loginShell` lives.
        self.shell = shell ?? InfraService.loginShell()
        self.limit = limit
        self.killGrace = killGrace
        self.now = now
        self.uptime = uptime
        self.signal = signal
    }

    /// Starts `command` in the login shell. `environment` is the whole environment: nothing is
    /// inherited. Throws when nothing was started, and then leaves no run behind.
    func start(_ command: String, in directory: String, environment: [String: String]) throws -> UUID {
        // A shell runs "" or a comment with success, which would be a pass without a test.
        let lines = command.utf8.split(separator: 0x0A).map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard lines.contains(where: { !$0.isEmpty && !$0.hasPrefix("#") }) else { throw Failure(what: "there is no test command", code: 0) }
        let id = UUID()
        var run = Run(command: command, cwd: directory, at: now(), uptime: uptime())
        do {
            try FileManager.default.createDirectory(
                at: folder(id), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try write(run, id)
            try Self.prepare(folder(id), command: command, directory: directory)

            var ends: [Int32] = [0, 0]
            guard pipe(&ends) == 0 else { throw Failure(what: "cannot start the tests") }
            // Closed on every way out: without the "go", that is what makes the wrapper give up.
            defer { ends.forEach { close($0) } }
            for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
            // A wrapper that died at once must not take the app with it.
            _ = fcntl(ends[1], F_SETNOSIGPIPE, 1)

            let pid = try spawn(in: directory, environment: environment, id: id, input: ends[0])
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

    /// Cheap enough for the main actor: while a run goes on, two small files and one `sysctl`. It looks
    /// through all processes only once the wrapper is gone or was asked to end. It is also what holds
    /// the limit, because a timer would end with the app that set it.
    func state(_ id: UUID) -> State {
        guard let run = load(id) else { return .interrupted }
        if run.outOfReach != nil { return result(id, run) }
        // Before `exit` is read: a run that ends between the two reads has then written it.
        let live = isLive(run)
        if live, run.stop == nil {
            lastSeen[id] = Date()
            if uptime() - run.uptime >= limit, exitCode(id) == nil { end(id, run, .timedOut) }
            return .running
        }
        let left = members(id, run)
        guard live || !left.isEmpty else { return result(id, run) }
        if let stop = run.stop {
            // The wrapper had the grace time for itself first.
            guard uptime() - stop.uptime >= killGrace + (live ? Self.wrapperMargin : 0) else { return .running }
            let blocked = finish(run, left)
            if !live {
                // A process that may not be signalled can start others for ever, and each question then
                // finds a new one. So the others do not have to be gone: it is enough that none of them
                // is from the last time, when everything that could be ended got its SIGKILL.
                let others = left.filter { !blocked.contains($0) }
                let before = killed.updateValue(others, forKey: id)
                if !blocked.isEmpty, others.isEmpty || before.map({ !others.contains(where: $0.contains) }) == true {
                    giveUp(id, run, blocked)
                    return result(id, run)
                }
            }
        } else {
            end(id, run, .leftovers)
        }
        return .running
    }

    /// The run has ended, whatever is left of it.
    private func result(_ id: UUID, _ run: Run) -> State {
        switch run.stop?.reason {
        case .timedOut: return .timedOut
        case .cancelled: return .interrupted
        case .leftovers, nil: return exitCode(id).map(State.finished) ?? .interrupted
        }
    }

    /// Why the command of an ended run never began, or nil when it did. `start` leaves a file right before it
    /// runs the command, and that alone decides: a project's own command may end with any code and say anything.
    /// The words are the runner's own last line.
    func whyNothingRan(_ id: UUID) -> String? {
        guard !FileManager.default.fileExists(atPath: folder(id).appendingPathComponent("started").path) else { return nil }
        let last = tail(id, lines: 1), start = last.range(of: "Flight Deck: ").map { String(last[$0.upperBound...]) } ?? ""
        return start.replacingOccurrences(of: "the tests did not run, ", with: "").trimmingCharacters(in: CharacterSet(charactersIn: ". "))
    }

    /// The command of a run; nil when it is not known any more.
    func command(_ id: UUID) -> String? { load(id)?.command }
    func startedAt(_ id: UUID) -> Date? { load(id)?.at }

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

    /// SIGTERM to everything in the run's session, then SIGKILL after ten seconds. For the command's own
    /// group the wrapper does both, with or without this app. For the rest the SIGKILL comes from
    /// `state`, so ask it until it is no longer `running`. A run that has ended keeps its result.
    func cancel(_ id: UUID) {
        guard let run = load(id), run.stop == nil, isLive(run), exitCode(id) == nil else { return }
        end(id, run, .cancelled)
    }

    /// The runs in `directory` that go on. An app that quit between the start of one and noting its id knows
    /// nothing of it, and it would share the folder with the next one.
    func unfinished(in directory: String) -> [UUID] {
        let path = URL(fileURLWithPath: directory, isDirectory: true).path
        return ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).compactMap(UUID.init(uuidString:))
            .filter { id in load(id).map { URL(fileURLWithPath: $0.cwd, isDirectory: true).path == path } ?? false && state(id) == .running }
    }

    /// Deletes old runs, except `keeping`, the newest ten and any that still runs.
    func sweep(keeping: Set<UUID>) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        let newestFirst = names.compactMap(UUID.init(uuidString:))
            .map { (id: $0, at: load($0)?.at ?? .distantPast) }
            .sorted { $0.at > $1.at }
        for (id, _) in newestFirst.dropFirst(Self.keptRuns) where !keeping.contains(id) && state(id) != .running {
            try? FileManager.default.removeItem(at: folder(id))
            lastSeen[id] = nil
            killed[id] = nil
        }
    }

    /// `base` without anything that ties the run to a tab or to the task store. A tab can close
    /// while the tests run, and tests that find `BEADS_DIR` would write to the project's real tasks.
    /// Unlike `onOnlineEnvironment`, it leaves this app's control socket variable out: the tests are the
    /// repository's text, started by themselves each wave. That does NOT keep them from the socket: `flightdeck`
    /// is still on `PATH`, and with no variable it finds the default state folder's `control.sock`, where a caller
    /// with no token counts as a person (docs/FOLLOWUPS.md, "The tests can still reach the control socket").
    /// The route shims go before it.
    static func environment(base: [String: String], shims: String?, cli: URL? = RouteShims.bundledCLI(),
                            integration: URL? = RouteShims.bundledScript()?.deletingLastPathComponent()) -> [String: String] {
        let dropped: Set = ["AGENT_NAME", "CODEX_THREAD_ID", DelegationBootstrap.shimDirVariable,
                            "FLIGHTDECK_ROUTE_DEPTH"]
        let prefixes = ["FLIGHT_DECK_", "BEADS_", "BD_"]
        var result = base.filter { key, _ in !dropped.contains(key) && !prefixes.contains { key.hasPrefix($0) } }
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

    /// The processes of the run's session, without the wrapper that leads it. Nothing that is not in
    /// this list is ever signalled, except a wrapper that `isLive`.
    private func members(_ id: UUID, _ run: Run) -> [ProcessIdentity] {
        guard let leader = run.pid, let startTime = run.startTime else { return [] }
        let asked = Date()
        let current = processes.startTime(of: leader)
        // A stranger has the pid. macOS gives out no pid that still names a session, so ours is empty.
        if let current, current != startTime { return [] }

        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 256)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride)))
        let found = pids.prefix(max(count, 0)).filter { $0 > 0 && $0 != leader && getsid($0) == leader }
            .compactMap(processes.identity(of:))

        // With the wrapper gone, a stranger can have had the pid, started a session and exited too, as
        // daemons do. Everything in that session is younger than the end of ours. So one process from
        // a time when the session was surely ours is enough to know that it still is.
        if current == nil {
            let known = UInt64(max(lastKnown(id).timeIntervalSince1970, 0) * 1_000_000)
            guard found.contains(where: { $0.procStart <= known }) else { return [] }
        }
        lastSeen[id] = asked
        return found
    }

    /// The last time the session was surely this run's. These files are written only while it is, and
    /// they answer for what an earlier app saw.
    private func lastKnown(_ id: UUID) -> Date {
        ["run.json", "started", "exit"]
            .compactMap { try? FileManager.default.attributesOfItem(atPath: folder(id).appendingPathComponent($0).path)[.modificationDate] as? Date }
            .reduce(lastSeen[id] ?? .distantPast, max)
    }

    private func end(_ id: UUID, _ run: Run, _ reason: Run.Stop.Reason) {
        guard let leader = run.pid else { return }
        let left = members(id, run)
        var run = run
        run.stop = Run.Stop(reason: reason, uptime: uptime())
        // First, so that no app reads the end it causes as a result.
        do { try write(run, id) } catch {
            Self.logger.error("run \(id, privacy: .public): \(reason.rawValue, privacy: .public), but that could not be recorded: \(String(describing: error), privacy: .public)")
        }
        // The wrapper tells the command's group. A second SIGTERM makes some tools quit without
        // cleaning up, so only the others hear it from here.
        let told = Set(processes.children(of: leader).compactMap(processes.pgid(of:))).union([leader])
        for process in left where !told.contains(processes.pgid(of: process.pid) ?? leader) { send(SIGTERM, to: process) }
        if isLive(run) { _ = signal(leader, SIGTERM) }
    }

    /// The grace time is over. A wrapper goes last, when it is alone: it still ends the group by itself.
    /// Returns the processes that this app may not signal.
    private func finish(_ run: Run, _ left: [ProcessIdentity]) -> [ProcessIdentity] {
        if left.isEmpty, let leader = run.pid, isLive(run) { _ = signal(leader, SIGKILL) }
        return left.filter { !send(SIGKILL, to: $0) }
    }

    /// Only processes of another user are left, a root one for example, and what they start. Nothing
    /// here can end them, and waiting for them would hold up every later landing. So the run ends and
    /// its log names them.
    private func giveUp(_ id: UUID, _ run: Run, _ blocked: [ProcessIdentity]) {
        killed[id] = nil
        var run = run
        run.outOfReach = blocked.map(\.pid)
        let table = ProcessSnapshot.capture()
        let names = blocked.map { "\(table?.comm(of: $0.pid) ?? "unknown") (pid \($0.pid))" }.joined(separator: ", ")
        let what = blocked.count == 1 ? "this process of the tests is" : "these processes of the tests are"
        let line = "Flight Deck: \(what) still running, because Flight Deck may not end \(blocked.count == 1 ? "it" : "them"): \(names).\n"
        do {
            // First, so that the line is written once.
            try write(run, id)
            let file = try FileHandle(forUpdating: log(id))
            defer { try? file.close() }
            let size = try file.seekToEnd()
            var broken = false
            if size > 0 {
                try file.seek(toOffset: size - 1)
                broken = try file.read(upToCount: 1) != Data([0x0A])
            }
            try file.write(contentsOf: Data(((broken ? "\n" : "") + line).utf8))
        } catch {
            Self.logger.error("run \(id, privacy: .public): \(line, privacy: .public) \(String(describing: error), privacy: .public)")
        }
    }

    /// False when this app may not signal the process. It is looked up once more right before, because
    /// it may have ended since it was found.
    @discardableResult
    private func send(_ number: Int32, to process: ProcessIdentity) -> Bool {
        guard processes.isAlive(process) else { return true }
        return signal(process.pid, number) == 0 || errno != EPERM
    }

    /// What `start` reads. Files, because the login shell in between can change any variable.
    nonisolated static func prepare(_ folder: URL, command: String, directory: String) throws {
        let path = URL(fileURLWithPath: directory, isDirectory: true).path
        for (name, text) in [("start", startScript), ("command", command), ("directory", path)] {
            try Data(text.utf8).write(to: folder.appendingPathComponent(name))
        }
    }

    nonisolated static func arguments(shell: String, folder: URL, killGrace: TimeInterval) -> [String] {
        // bash by name, because `set -m` must work without a terminal. `-p` keeps it from running
        // the file that `BASH_ENV` names.
        ["/bin/bash", "-p", "-c", wrapper, "flightdeck-gate", shell, folder.path, String(Int(killGrace * 10)), loginCommand(folder)]
    }

    /// `posix_spawn`, because `Process` cannot give the child a session of its own.
    private func spawn(in directory: String, environment: [String: String], id: UUID,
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
        // In a session of its own, nothing that ends the app reaches it. No descriptor of the app's is
        // passed on: an hour-long run would hold its sockets open after it quit, and its own copy of
        // the pipe would hide the app's death.
        posix_spawnattr_setflags(&attributes, Int16(
            Int32(POSIX_SPAWN_SETSID) | Int32(POSIX_SPAWN_SETSIGDEF) | Int32(POSIX_SPAWN_SETSIGMASK) | Int32(POSIX_SPAWN_CLOEXEC_DEFAULT)))

        let argv = Self.arguments(shell: shell, folder: folder(id), killGrace: killGrace)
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
