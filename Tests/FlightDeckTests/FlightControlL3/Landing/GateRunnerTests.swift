import Darwin
import XCTest
@testable import FlightDeck

/// Real `/bin/sh` runs in a temporary directory. A "new app" is a second `GateRunner` on the same
/// root: nothing but the files passes between them.
@MainActor
final class GateRunnerTests: XCTestCase {
    private var temp: URL!
    private var root: URL!
    private var started: [(GateRunner, UUID)] = []

    override func setUp() async throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("gates-\(UUID().uuidString)", isDirectory: true)
        root = temp.appendingPathComponent("gates", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for (runner, id) in started where runner.state(id) == .running {
            // The wrapper ends the command too, as it does for a cancel.
            if let pid = try? record(id).pid { kill(pid, SIGTERM) }
        }
        started = []
        try? FileManager.default.removeItem(at: temp)
    }

    /// A command that is just starting a process can miss the SIGTERM and then ends by the SIGKILL, so
    /// tests that end a run in its first moments use a short `killGrace`.
    /// `ahead` is time awake, `asleep` only moves the clock on the wall.
    private func runner(shell: String = "/bin/sh", limit: TimeInterval = 10_800, killGrace: TimeInterval = 10,
                        ahead: TimeInterval = 0, asleep: TimeInterval = 0) -> GateRunner {
        GateRunner(root: root, shell: shell, limit: limit, killGrace: killGrace,
                   now: { Date().addingTimeInterval(ahead + asleep) },
                   uptime: { ProcessInfo.processInfo.systemUptime + ahead })
    }

    /// A child of the command that ignores SIGTERM and writes its pid to `child`.
    private static let stubborn = #"sh -c 'trap "" TERM; echo $$ > child; while :; do sleep 1; done' & "#

    private func start(_ command: String, on runner: GateRunner, environment: [String: String] = [:]) throws -> UUID {
        let base = ["PATH": "/usr/bin:/bin", "HOME": temp.path].merging(environment) { $1 }
        let id = try runner.start(command, in: temp.path, environment: base)
        started.append((runner, id))
        return id
    }

    private func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }

    private func record(_ id: UUID) throws -> GateRunner.Run {
        try JSONDecoder().decode(GateRunner.Run.self, from: Data(contentsOf: folder(id).appendingPathComponent("run.json")))
    }

    /// A run as another app would have left it.
    private func forge(pid: pid_t?, startTime: UInt64?, at: Date = Date()) throws -> UUID {
        let id = UUID()
        try FileManager.default.createDirectory(at: folder(id), withIntermediateDirectories: true)
        let run = GateRunner.Run(pid: pid, startTime: startTime, command: "true", cwd: temp.path, at: at, uptime: 0, stop: nil)
        try JSONEncoder().encode(run).write(to: folder(id).appendingPathComponent("run.json"))
        return id
    }

    private func eventually(_ what: String, within seconds: TimeInterval = 20, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { return XCTFail("never: \(what)") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func end(of id: UUID, on runner: GateRunner) async throws -> GateRunner.State {
        try await eventually("the run ended") { runner.state(id) != .running }
        return runner.state(id)
    }

    /// The pid a command wrote to `name`, once it has.
    private func pid(in name: String) async throws -> pid_t {
        let file = temp.appendingPathComponent(name)
        var pid: pid_t?
        try await eventually("\(name) was written") {
            pid = (try? String(contentsOf: file, encoding: .utf8)).flatMap { $0.hasSuffix("\n") ? pid_t($0.dropLast()) : nil }
            return pid != nil
        }
        return try XCTUnwrap(pid)
    }

    /// Not `kill(pid, 0)`: that also finds a dead process that launchd has not reaped yet, which on a
    /// busy Mac made an ended child look alive.
    private func isAlive(_ pid: pid_t) -> Bool { getpgid(pid) >= 0 }

    // MARK: - The result

    func testTheExitCodeAndTheLogAreKept() async throws {
        let runner = runner()
        let id = try start("echo out; echo err >&2; pwd; exit 3", on: runner)
        let state = try await end(of: id, on: runner)
        XCTAssertEqual(state, .finished(3))
        let log = try String(contentsOf: runner.log(id), encoding: .utf8)
        XCTAssertTrue(log.contains("out\n"), log)
        XCTAssertTrue(log.contains("err\n"), log)
        XCTAssertTrue(log.contains(temp.lastPathComponent), "it ran in its directory: \(log)")
        XCTAssertEqual(self.runner().state(id), .finished(3), "a new app finds the result")
    }

    func testTailIsTheEndOfTheLog() async throws {
        let runner = runner()
        let id = try start("printf 'one\\ntwo\\r\\nthree\\nfour\\n'", on: runner)
        _ = try await end(of: id, on: runner)
        XCTAssertEqual(runner.tail(id, lines: 2), "three\nfour")
        XCTAssertEqual(runner.tail(id, lines: 50), "one\ntwo\r\nthree\nfour")
        XCTAssertEqual(runner.tail(id, lines: 0), "")
        XCTAssertEqual(runner.tail(UUID(), lines: 5), "", "no such run")
    }

    func testTailOfAHugeLogReadsOnlyItsEnd() throws {
        let runner = runner()
        let id = try forge(pid: nil, startTime: nil)
        let line = String(repeating: "x", count: 99) + "\n"
        try Data((String(repeating: line, count: 30_000) + "last\n").utf8).write(to: runner.log(id))
        XCTAssertEqual(runner.tail(id, lines: 1), "last")
        let all = runner.tail(id, lines: 1_000_000).split(separator: "\n")
        XCTAssertLessThan(all.count, 30_000)
        XCTAssertEqual(all.first?.count, 99, "never half a line")
    }

    /// `trap "kill 0" EXIT` is how a script stops the servers it started. It reaches every process of
    /// the script's group, so neither the wrapper nor the login shell may die of it.
    func testAScriptThatKillsItsOwnGroupKeepsItsResult() async throws {
        let script = temp.appendingPathComponent("suite.sh")
        try "#!/bin/bash\ntrap \"kill 0\" EXIT\n/bin/sleep 60 &\necho \"ran $1\"\nexit $1\n"
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let shells = ["/bin/sh", "/bin/bash", "/bin/zsh", "/opt/homebrew/bin/fish", "/usr/local/bin/fish"]
        for shell in shells where FileManager.default.isExecutableFile(atPath: shell) {
            let runner = runner(shell: shell)
            for (command, code, log) in [("./suite.sh 0", 0, "ran 0"), ("./suite.sh 3", 3, "ran 3"),
                                         ("cd . && ./suite.sh 0", 0, "ran 0"), ("./suite.sh 4; echo after", 0, "ran 4\nafter")] {
                let id = try start(command, on: runner)
                let state = try await end(of: id, on: runner)
                XCTAssertEqual(state, .finished(Int32(code)), "\(shell): \(command)")
                XCTAssertTrue(runner.tail(id, lines: 50).hasSuffix(log), "no job lines: \(runner.tail(id, lines: 50))")
            }
        }
    }

    func testWhatTheCommandLeavesBehindIsEndedBeforeTheResult() async throws {
        let runner = runner(killGrace: 0.5)
        let id = try start(Self.stubborn + "until [ -s child ]; do sleep 0.05; done; echo done; exit 5", on: runner)
        let child = try await pid(in: "child")
        let state = try await end(of: id, on: runner)
        XCTAssertFalse(isAlive(child), "nothing uses the worktree any more")
        XCTAssertEqual(state, .finished(5), "the code is the command's own")
        XCTAssertEqual(runner.tail(id, lines: 10), "done")
    }

    func testTheCommandReachesTheShellAsItWasWritten() async throws {
        let command = "printf '%s|' 'a \"b\"' \"c 'd'\" \"$HOME\"\ncat <<'END'\n$HOME `x` 'y' \"z\" \\\nEND\necho tail\\"
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-lc", command]
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": temp.path]
        process.standardOutput = pipe
        try process.run()
        let direct = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertTrue(direct.contains("$HOME `x` 'y' \"z\" \\\n"), direct)

        let runner = runner()
        let id = try start(command, on: runner)
        let state = try await end(of: id, on: runner)
        XCTAssertEqual(state, .finished(0))
        XCTAssertEqual(try String(contentsOf: runner.log(id), encoding: .utf8), direct)
    }

    func testAnEmptyCommandIsNotAPassingTest() {
        for command in ["", " \n\t "] {
            XCTAssertThrowsError(try runner().start(command, in: temp.path, environment: [:]))
        }
    }

    func testACommandThatCannotStartThrowsAndLeavesNothing() throws {
        XCTAssertThrowsError(try runner().start("true", in: temp.path + "/missing", environment: [:]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    // MARK: - Across a restart

    func testASecondRunnerAdoptsARunningGate() async throws {
        let id = try start("sleep 1", on: runner())
        let next = runner()
        XCTAssertEqual(next.state(id), .running)
        let state = try await end(of: id, on: next)
        XCTAssertEqual(state, .finished(0))
    }

    func testTheRunHasItsOwnSessionSoAQuitDoesNotEndIt() throws {
        let id = try start("sleep 30", on: runner())
        let pid = try XCTUnwrap(record(id).pid)
        XCTAssertEqual(getpgid(pid), pid)
        XCTAssertEqual(getsid(pid), pid)
    }

    func testARunWhoseProcessIsGoneIsInterrupted() async throws {
        let runner = runner()
        let id = try start("echo $$ > up; sleep 30", on: runner)
        let group = try await pid(in: "up")
        XCTAssertEqual(runner.state(id), .running)
        kill(try XCTUnwrap(record(id).pid), SIGKILL)
        killpg(group, SIGKILL)
        let state = try await end(of: id, on: runner)
        XCTAssertEqual(state, .interrupted)
        XCTAssertEqual(runner.state(UUID()), .interrupted, "a run nobody knows")
    }

    /// Logout and restart send SIGTERM to everything: the tests were cut off, they did not fail.
    func testAShutdownIsNotAFailedTest() async throws {
        let runner = runner(killGrace: 1)
        let id = try start("echo $$ > up; sleep 30", on: runner)
        let group = try await pid(in: "up")
        killpg(group, SIGTERM)
        kill(try XCTUnwrap(record(id).pid), SIGTERM)
        let state = try await end(of: id, on: runner)
        XCTAssertEqual(state, .interrupted)
    }

    func testACrashBeforeThePidWasRecordedIsInterrupted() throws {
        XCTAssertEqual(runner().state(try forge(pid: nil, startTime: nil)), .interrupted)
    }

    /// The other half of that crash: a command nobody recorded must not run in the worktree.
    func testTheCommandNeverRunsUnlessItsPidWasRecorded() throws {
        func run(_ input: String) throws -> Bool {
            let mark = temp.appendingPathComponent("ran")
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = ["-p", "-c", GateRunner.wrapper, "gate", "/bin/sh", "touch '\(mark.path)'", temp.path, "10"]
            process.standardInput = pipe
            try process.run()
            try pipe.fileHandleForWriting.write(contentsOf: Data(input.utf8))
            try pipe.fileHandleForWriting.close()
            process.waitUntilExit()
            return FileManager.default.fileExists(atPath: mark.path)
        }
        XCTAssertFalse(try run(""), "the app died first")
        XCTAssertTrue(try run("go\n"))
    }

    func testAReusedPidIsNotARunningGate() async throws {
        let runner = runner()
        let other = try start("sleep 30", on: runner)
        let live = try record(other)
        let id = try forge(pid: live.pid, startTime: try XCTUnwrap(live.startTime) + 1)
        XCTAssertEqual(runner.state(id), .interrupted)
        runner.cancel(id)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(runner.state(other), .running, "a stranger's process is never signalled")
    }

    // MARK: - Ending a run

    func testCancelEndsTheWholeGroup() async throws {
        let runner = runner()
        let id = try start("sleep 60 & echo $! > child; wait", on: runner)
        let child = try await pid(in: "child")
        XCTAssertTrue(isAlive(child))
        runner.cancel(id)
        try await eventually("the child is gone", within: 8) { !isAlive(child) }
        let state = try await end(of: id, on: runner)
        XCTAssertEqual(state, .interrupted, "a cancelled run has no result")
    }

    func testACancelledRunIsRunningUntilItsLastProcessIsGone() async throws {
        let id = try start(Self.stubborn + "wait", on: runner(killGrace: 1))
        let child = try await pid(in: "child")
        runner(killGrace: 1).cancel(id)
        // A new app from here on: the one that cancelled never insists.
        let next = runner()
        XCTAssertEqual(next.state(id), .running, "it still has the worktree")
        XCTAssertTrue(isAlive(child))
        let state = try await end(of: id, on: next)
        XCTAssertFalse(isAlive(child), "nothing is left when the run reads as ended")
        XCTAssertEqual(state, .interrupted)
    }

    /// The wrapper does this itself. If it cannot, the app still reaches the command's own group.
    func testTheNextAppKillsWhatTheWrapperDoesNot() async throws {
        let first = runner(killGrace: 1_000)
        let id = try start(Self.stubborn + "wait", on: first)
        let child = try await pid(in: "child")
        first.cancel(id)
        XCTAssertEqual(runner(ahead: 5).state(id), .running, "inside the ten seconds")
        XCTAssertTrue(isAlive(child))
        let state = try await end(of: id, on: runner(ahead: 30))
        XCTAssertFalse(isAlive(child))
        XCTAssertEqual(state, .interrupted)
    }

    func testACancelRightAfterTheStart() async throws {
        let runner = runner(killGrace: 1)
        for _ in 0..<10 {
            let id = try start("sleep 30", on: runner)
            runner.cancel(id)
            let state = try await end(of: id, on: runner)
            XCTAssertEqual(state, .interrupted)
        }
    }

    /// The login shell outlives the SIGTERM of a `kill 0`, so it must not go on after a cancel.
    func testACancelledCommandDoesNotGoOnToItsNextStep() async throws {
        let runner = runner(killGrace: 1)
        let id = try start("echo $$ > up; sleep 30; echo next", on: runner)
        _ = try await pid(in: "up")
        runner.cancel(id)
        _ = try await end(of: id, on: runner)
        XCTAssertFalse(runner.tail(id, lines: 10).contains("next"))
    }

    func testCancelAfterTheEndKeepsTheResult() async throws {
        let runner = runner()
        let id = try start("exit 4", on: runner)
        _ = try await end(of: id, on: runner)
        runner.cancel(id)
        XCTAssertEqual(runner.state(id), .finished(4))
    }

    func testALongRunTimesOut() async throws {
        let runner = runner(limit: 1)
        let id = try start("sleep 60 & echo $! > child; wait", on: runner)
        XCTAssertEqual(runner.state(id), .running)
        let child = try await pid(in: "child")
        let state = try await end(of: id, on: runner)
        XCTAssertEqual(state, .timedOut)
        try await eventually("the child is gone") { !isAlive(child) }
        XCTAssertEqual(self.runner().state(id), .timedOut, "a new app reads the same")
    }

    func testTheLimitHoldsForARunAnEarlierAppStarted() async throws {
        let id = try start("sleep 60", on: runner())
        XCTAssertEqual(runner(ahead: 10_700).state(id), .running)
        let state = try await end(of: id, on: runner(ahead: 10_900))
        XCTAssertEqual(state, .timedOut)
    }

    func testTheLimitCountsOnlyTimeAwake() async throws {
        let id = try start("sleep 30", on: runner(killGrace: 1))
        XCTAssertEqual(runner(asleep: 8 * 3_600).state(id), .running)
        XCTAssertNil(try record(id).stop)
        let state = try await end(of: id, on: runner(ahead: 10_900))
        XCTAssertEqual(state, .timedOut)
    }

    func testAResultReadLateIsStillTheResult() async throws {
        let first = runner()
        let id = try start("exit 0", on: first)
        _ = try await end(of: id, on: first)
        XCTAssertEqual(runner(ahead: 20_000).state(id), .finished(0))
    }

    // MARK: - Sweeping

    func testSweepKeepsTheNamedTheNewestTenAndTheRunning() async throws {
        let runner = runner()
        let long = Date(timeIntervalSinceNow: -3_600)
        let old = try (0..<14).map { try forge(pid: nil, startTime: nil, at: long.addingTimeInterval(Double($0))) }
        let live = try start("sleep 30", on: runner)
        var run = try record(live)
        run.at = long.addingTimeInterval(-60)
        try JSONEncoder().encode(run).write(to: folder(live).appendingPathComponent("run.json"))
        let stranger = root.appendingPathComponent("not-a-run")
        try Data().write(to: stranger)

        runner.sweep(keeping: [old[0]])

        let left = try Set(FileManager.default.contentsOfDirectory(atPath: root.path))
        XCTAssertEqual(left, Set((old.suffix(10) + [old[0], live]).map(\.uuidString) + ["not-a-run"]))
    }

    // MARK: - The environment

    func testTheGateNeverSeesATabsIdentityOrTheTaskStore() async throws {
        let identity = ["BEADS_DB": "/p/.beads/beads.db", "BEADS_DIR": "/p/.beads", "BEADS_JSONL": "/p/i.jsonl", "BD_ACTOR": "BlueLake",
                        "AGENT_NAME": "BlueLake", "CODEX_THREAD_ID": "T",
                        "FLIGHT_DECK_CALLER": "TAB.mac", "FLIGHT_DECK_SESSION_ID": "TAB", "FLIGHT_DECK_SWARM": "1",
                        "FLIGHT_DECK_EVENT_DIR": "/e", "FLIGHT_DECK_USAGE_DIR": "/u", "FLIGHTDECK_ROUTE_DEPTH": "1",
                        "FLIGHT_DECK_CONTROL_SOCKET": "/other.sock"]
        let base = identity.merging(["PATH": "/usr/bin:/bin", "HOME": temp.path, "LANG": "en_US.UTF-8"]) { $1 }
        let env = GateRunner.environment(base: base, socket: "/s/control.sock", shims: "/s/shims", cli: nil, integration: nil)
        XCTAssertEqual(env, ["PATH": "/s/shims:/usr/bin:/bin", "HOME": temp.path, "LANG": "en_US.UTF-8",
                             "FLIGHT_DECK_CONTROL_SOCKET": "/s/control.sock", "FLIGHTDECK_SHIM_DIR": "/s/shims"])

        let runner = runner()
        let id = try runner.start("env", in: temp.path, environment: env)
        _ = try await end(of: id, on: runner)
        let log = try String(contentsOf: runner.log(id), encoding: .utf8)
        XCTAssertTrue(log.contains("FLIGHT_DECK_CONTROL_SOCKET=/s/control.sock\n"), log)
        for key in identity.keys where key != "FLIGHT_DECK_CONTROL_SOCKET" { XCTAssertFalse(log.contains(key + "="), key) }
    }

    func testFlightdeckIsFoundWithNoShims() {
        let cli = URL(fileURLWithPath: "/A.app/Contents/MacOS/flightdeck")
        let base = ["PATH": "/usr/bin", "FLIGHTDECK_SHIM_DIR": "/a/tabs/shims"]
        let env = GateRunner.environment(base: base, socket: "/s", shims: nil, cli: cli, integration: nil)
        XCTAssertEqual(env, ["PATH": "/A.app/Contents/MacOS:/usr/bin", "FLIGHTDECK_CLI": cli.path, "FLIGHT_DECK_CONTROL_SOCKET": "/s"])
        let both = GateRunner.environment(base: base, socket: "/s", shims: "/shims", cli: cli, integration: nil)
        XCTAssertEqual(both["PATH"], "/shims:/A.app/Contents/MacOS:/usr/bin")
    }

    /// A login shell's startup files put other directories in front.
    func testTheShimsAreStillFirstInsideTheLoginShell() async throws {
        try "export PATH=/user/first:$PATH\n".write(to: temp.appendingPathComponent(".zprofile"), atomically: true, encoding: .utf8)
        let repo = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
        let env = GateRunner.environment(
            // nix-darwin's /etc/zshenv replaces `PATH` outright unless this is set, and no shim
            // directory survives that, in a tab either. This is about the files that add to it.
            base: ["PATH": "/usr/bin:/bin", "HOME": temp.path, "__NIX_DARWIN_SET_ENVIRONMENT_DONE": "1"],
            socket: "/s", shims: "/shims", cli: nil,
            integration: repo.appendingPathComponent("Resources/RouteShim", isDirectory: true))
        let runner = GateRunner(root: root, shell: "/bin/zsh")
        let id = try runner.start("print -r -- $path[1] $path[2]", in: temp.path, environment: env)
        _ = try await end(of: id, on: runner)
        XCTAssertEqual(runner.tail(id, lines: 1), "/shims /user/first")
    }
}
