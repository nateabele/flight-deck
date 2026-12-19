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
                        ahead: TimeInterval = 0, asleep: TimeInterval = 0,
                        signal: @escaping (pid_t, Int32) -> Int32 = Darwin.kill) -> GateRunner {
        GateRunner(root: root, shell: shell, limit: limit, killGrace: killGrace,
                   now: { Date().addingTimeInterval(ahead + asleep) },
                   uptime: { ProcessInfo.processInfo.systemUptime + ahead }, signal: signal)
    }

    /// Every login shell of this Mac that a user is likely to have.
    private static let shells = ["/bin/sh", "/bin/bash", "/bin/zsh", "/bin/dash", "/bin/ksh", "/opt/homebrew/bin/fish", "/usr/local/bin/fish"]
        .filter(FileManager.default.isExecutableFile(atPath:))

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

    /// A pass that is not one lands broken code. Each of these ends itself on a failure, and a login
    /// shell that outlived its SIGTERM turned that into exit 0.
    func testACommandThatEndsItselfNeverPasses() async throws {
        let commands = ["false || kill 0", "false || kill $$", "fail() { kill $$; }; false || fail; echo ok",
                        "(false || kill 0) & (sleep 1 || kill 0) & wait", "(sleep 0.5; kill $$) & sleep 1; echo ok"]
        for shell in Self.shells {
            let runner = runner(shell: shell)
            var runs: [(String, UUID)] = []
            for command in commands {
                for _ in 0..<10 { runs.append((command, try start(command, on: runner))) }
            }
            for (command, id) in runs {
                let state = try await end(of: id, on: runner)
                XCTAssertEqual(state, .finished(143), "\(shell): \(command)")
            }
        }
    }

    /// `trap "kill 0" EXIT` is how a script stops the servers it started. It reaches every process of
    /// the script's group.
    func testAScriptThatKillsItsOwnGroupKeepsItsResult() async throws {
        try suite()
        for shell in Self.shells {
            let runner = runner(shell: shell)
            for code in [0, 3] {
                let id = try start("./suite.sh \(code)", on: runner)
                let state = try await end(of: id, on: runner)
                XCTAssertEqual(state, .finished(Int32(code)), shell)
                XCTAssertTrue(runner.tail(id, lines: 50).hasSuffix("ran \(code)"), "no job lines: \(runner.tail(id, lines: 50))")
            }
        }
    }

    /// The shell around such a script dies with it. That reads as failed, and the log says why.
    func testAScriptThatKillsTheShellAroundItFailsAndSaysWhy() async throws {
        try suite()
        for shell in Self.shells {
            let runner = runner(shell: shell)
            let id = try start("cd . && ./suite.sh 0", on: runner)
            let state = try await end(of: id, on: runner)
            XCTAssertEqual(state, .finished(143), shell)
            XCTAssertEqual(runner.tail(id, lines: 1), "Flight Deck: the tests were ended by SIGTERM. If a script stops its own "
                + "helpers with `kill 0`, make that script the whole test command.", shell)
        }
        let runner = runner()
        let id = try start("printf 'no line break'; kill $$", on: runner)
        _ = try await end(of: id, on: runner)
        XCTAssertTrue(runner.tail(id, lines: 5).contains("no line break\n"), "on a line of its own")
    }

    private func suite() throws {
        let script = temp.appendingPathComponent("suite.sh")
        try "#!/bin/bash\ntrap \"kill 0\" EXIT\n/bin/sleep 60 &\necho \"ran $1\"\nexit $1\n"
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    }

    // MARK: - What a startup file can do

    /// Puts `text` in the file that each login shell reads from this test's `HOME`.
    private func startup(_ text: String, fish: String? = nil) throws {
        let config = temp.appendingPathComponent(".config/fish", isDirectory: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        for (name, text) in [(".profile", text), (".zprofile", text), (".config/fish/config.fish", fish ?? text)] {
            try (text + "\n").write(to: temp.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
    }

    /// A startup file that ends the shell, or replaces it, ends with 0 and has run no test.
    func testALoginShellThatNeverRunsTheCommandDoesNotPass() async throws {
        for text in ["exit 0", "exec /usr/bin/true"] {
            try startup(text)
            for shell in Self.shells {
                // In fish, `exit` ends only the startup file, so there the command does run.
                if shell.hasSuffix("fish"), text == "exit 0" { continue }
                let runner = runner(shell: shell)
                let id = try start("true", on: runner)
                let state = try await end(of: id, on: runner)
                XCTAssertEqual(state, .finished(125), "\(shell): \(text)")
                XCTAssertEqual(runner.tail(id, lines: 1), "Flight Deck: the login shell ended before it ran the tests.", shell)
            }
        }
    }

    /// The tests would run in another checkout, and the one to land would never be tested.
    func testAStartupFileThatChangesTheFolderDoesNotMoveTheTests() async throws {
        try startup("cd /usr")
        let real = try XCTUnwrap(realpath(temp.path, nil))
        defer { free(real) }
        for shell in Self.shells {
            let runner = runner(shell: shell)
            let id = try start("/bin/pwd -P; exit 6", on: runner)
            let state = try await end(of: id, on: runner)
            XCTAssertEqual(state, .finished(6), shell)
            XCTAssertEqual(runner.tail(id, lines: 1), String(cString: real), shell)
        }
    }

    /// The run's folder is in the text that each login shell reads.
    func testFoldersWithOddNames() async throws {
        root = temp.appendingPathComponent(#"it's a \ "run" $HOME"#, isDirectory: true)
        let place = temp.appendingPathComponent(#"-it's a \ place"#, isDirectory: true)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        for shell in Self.shells {
            let runner = runner(shell: shell)
            let id = try runner.start("echo \"${PWD##*/}\"; exit 6", in: place.path, environment: ["PATH": "/usr/bin:/bin", "HOME": temp.path])
            let state = try await end(of: id, on: runner)
            XCTAssertEqual(state, .finished(6), shell)
            XCTAssertEqual(runner.tail(id, lines: 1), place.lastPathComponent, shell)
        }
    }

    func testAStartupFileCannotChangeTheCommand() async throws {
        let names = ["FLIGHT_DECK_GATE_COMMAND", "FLIGHT_DECK_GATE_STARTED", "FLIGHT_DECK_CONTROL_SOCKET", "HOME"]
        let values = ["FLIGHT_DECK_GATE_COMMAND": "true", "PATH": "/nowhere", "CDPATH": "/usr", "ENV": "/nowhere", "BASH_ENV": "/nowhere",
                      "IFS": "/", "POSIXLY_CORRECT": "1"]
        let texts = [
            ("unset " + names.joined(separator: " "), names.map { "set -e \($0)" }.joined(separator: "\n")),
            (values.map { "export \($0.key)='\($0.value)'" }.joined(separator: "\n") + "\ncd /",
             values.map { "set -gx \($0.key) '\($0.value)'" }.joined(separator: "\n") + "\ncd /"),
        ]
        for (text, fish) in texts {
            try startup(text, fish: fish)
            for shell in Self.shells {
                let runner = runner(shell: shell)
                let id = try start("echo \"ran\"; exit 6", on: runner)
                let state = try await end(of: id, on: runner)
                XCTAssertEqual(state, .finished(6), "\(shell): \(text)")
                XCTAssertEqual(runner.tail(id, lines: 1), "ran", shell)
            }
        }
    }

    /// Some of these end the start for good, some change nothing. None may pass without the command.
    func testNoStartupFileMakesAPassWithoutTheCommand() async throws {
        let mark = temp.appendingPathComponent("mark")
        // `noexec` from the environment makes bash read a command, run nothing and exit with 0. bash
        // itself cannot export it: there the name is read-only.
        for (text, fish) in [("alias exec=true", "alias exec=true"), ("alias exec=true; set -n", "alias exec=true"),
                             ("export SHELLOPTS=noexec", "set -gx SHELLOPTS noexec")] {
            try startup(text, fish: fish)
            for shell in Self.shells {
                try? FileManager.default.removeItem(at: mark)
                let runner = runner(shell: shell)
                let id = try start("/usr/bin/touch mark", on: runner)
                let state = try await end(of: id, on: runner)
                let ran = FileManager.default.fileExists(atPath: mark.path)
                XCTAssertTrue(ran ? state == .finished(0) : state != .finished(0), "\(shell): \(text): \(state), ran: \(ran)")
            }
        }
    }

    /// An ignored SIGTERM goes on through `exec`, and then `kill $$` does nothing.
    func testAStartupFileThatIgnoresSIGTERMStopsTheRun() async throws {
        try startup("trap '' TERM")
        for shell in Self.shells {
            let runner = runner(shell: shell, killGrace: 1)
            let id = try start("false || kill $$", on: runner)
            let state = try await end(of: id, on: runner)
            // fish gives its children the default again, so there the command runs, and fails.
            if shell.hasSuffix("fish"), state == .finished(143) { continue }
            XCTAssertEqual(state, .finished(125), shell)
            XCTAssertEqual(runner.tail(id, lines: 1), "Flight Deck: the tests did not run, because SIGTERM is ignored and a test that stops itself "
                + "would read as passed. Look for `trap '' TERM` in the startup files of the login shell.", shell)
        }
    }

    func testARunThatCannotRecordItsStartDoesNotRunTheCommand() async throws {
        try startup(#"for d in "$HOME"/gates/*; do mkdir "$d/started"; done"#)
        let runner = runner()
        let id = try start("touch ran", on: runner)
        let state = try await end(of: id, on: runner)
        XCTAssertEqual(state, .finished(125))
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.appendingPathComponent("ran").path))
        let log = runner.tail(id, lines: 5)
        XCTAssertTrue(log.hasSuffix("Flight Deck: the tests did not run, because their start could not be recorded in \(folder(id).path)."), log)
        XCTAssertFalse(log.contains("the login shell ended"), log)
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

    /// A shared command cannot depend on each user's login shell.
    func testTheCommandIsShellSyntaxUnderEveryLoginShell() async throws {
        let command = "x='a \"b\" $HOME'; if [ \"$x\" ]; then echo \"$x\"; fi\ncat <<'END'\n$x `y` \\\nEND\nexit 6"
        for shell in Self.shells {
            let runner = runner(shell: shell)
            let id = try start(command, on: runner)
            let state = try await end(of: id, on: runner)
            XCTAssertEqual(state, .finished(6), shell)
            XCTAssertTrue(runner.tail(id, lines: 50).hasSuffix("a \"b\" $HOME\n$x `y` \\"), "\(shell): \(runner.tail(id, lines: 50))")
        }
    }

    func testAnEmptyCommandIsNotAPassingTest() {
        for command in ["", " \n\t ", "# nothing yet", "\n  # one\r\n\n\t# two\n"] {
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
            try GateRunner.prepare(temp, command: "/usr/bin/touch '\(mark.path)'", directory: temp.path)
            let arguments = GateRunner.arguments(shell: "/bin/sh", folder: temp, killGrace: 1)
            process.executableURL = URL(fileURLWithPath: arguments[0])
            process.arguments = Array(arguments.dropFirst())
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

    func testACancelledCommandDoesNotGoOnToItsNextStep() async throws {
        for shell in Self.shells {
            let runner = runner(shell: shell, killGrace: 1)
            let id = try start("echo $$ > up; sleep 30; echo next", on: runner)
            _ = try await pid(in: "up")
            runner.cancel(id)
            let state = try await end(of: id, on: runner)
            XCTAssertEqual(state, .interrupted, shell)
            XCTAssertFalse(runner.tail(id, lines: 10).contains("next"), shell)
            try FileManager.default.removeItem(at: temp.appendingPathComponent("up"))
        }
    }

    // MARK: - A process with a group of its own, as `timeout` and `set -m` make

    func testACancelReachesAProcessWithItsOwnGroup() async throws {
        let first = runner(killGrace: 1)
        let id = try start("set -m; " + Self.stubborn + "wait", on: first)
        let child = try await pid(in: "child")
        XCTAssertNotEqual(getpgid(child), getpgid(getppid(of: child)))
        first.cancel(id)
        let next = runner(killGrace: 1)
        XCTAssertEqual(next.state(id), .running)
        let state = try await end(of: id, on: next)
        XCTAssertFalse(isAlive(child), "it still had the worktree")
        XCTAssertEqual(state, .interrupted)
    }

    func testACancelAsksAProcessWithItsOwnGroupFirst() async throws {
        let runner = runner()
        let id = try start(#"set -m; sh -c 'trap "echo > clean; exit" TERM; echo $$ > child; while :; do sleep 0.1; done' & wait"#, on: runner)
        let child = try await pid(in: "child")
        runner.cancel(id)
        _ = try await end(of: id, on: runner)
        XCTAssertFalse(isAlive(child))
        XCTAssertTrue(FileManager.default.fileExists(atPath: temp.appendingPathComponent("clean").path), "it could stop its servers")
    }

    func testANormalEndWaitsForAProcessWithItsOwnGroup() async throws {
        let id = try start("set -m; " + Self.stubborn + "until [ -s child ]; do sleep 0.05; done; exit 5", on: runner(killGrace: 1))
        let child = try await pid(in: "child")
        // Long enough for the wrapper to be gone, so a new app finds only what it left behind.
        try await eventually("the wrapper is gone") { (try? record(id).pid).map { !isAlive($0) } ?? false }
        let next = runner(killGrace: 1)
        XCTAssertEqual(next.state(id), .running)
        XCTAssertTrue(isAlive(child))
        let state = try await end(of: id, on: next)
        XCTAssertFalse(isAlive(child))
        XCTAssertEqual(state, .finished(5))
    }

    /// A daemon often starts as a session whose leader then exits. With the run's old pid, that looks
    /// like what the run left behind.
    func testAStrangersSessionUnderTheOldPidIsLeftAlone() async throws {
        let runner = runner(killGrace: 0)
        let other = try start("set -m; " + Self.stubborn + "until [ -s child ]; do sleep 0.05; done", on: runner)
        let child = try await pid(in: "child")
        let leader = try XCTUnwrap(record(other).pid)
        try await eventually("the wrapper is gone") { !isAlive(leader) }

        let id = try forge(pid: leader, startTime: 1)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3_600)],
                                              ofItemAtPath: folder(id).appendingPathComponent("run.json").path)
        XCTAssertEqual(runner.state(id), .interrupted)
        runner.cancel(id)
        XCTAssertEqual(runner.state(id), .interrupted)
        XCTAssertTrue(isAlive(child), "not this run's, so never signalled")
        let state = try await end(of: other, on: runner)
        XCTAssertEqual(state, .finished(0))
        XCTAssertFalse(isAlive(child))
    }

    /// A root process, for one: no signal of this app reaches it, so waiting would never end. This one
    /// also starts a new `sleep` each time the last one is killed, so it is never found alone.
    func testAProcessThatMayNotBeSignalledDoesNotKeepTheRunForEver() async throws {
        var child: pid_t = 0
        var tried = 0
        let runner = runner(killGrace: 0.5) { pid, signal in
            guard pid == child else { return Darwin.kill(pid, signal) }
            tried += 1
            errno = EPERM
            return -1
        }
        let other = Self.stubborn.replacingOccurrences(of: "> child", with: "> other")
        let id = try start("set -m; " + Self.stubborn + other + "until [ -s child ] && [ -s other ]; do sleep 0.05; done; exit 5", on: runner)
        child = try await pid(in: "child")
        let ordinary = try await pid(in: "other")
        XCTAssertEqual(runner.state(id), .running)
        let state = try await end(of: id, on: runner)
        XCTAssertEqual(state, .finished(5))
        XCTAssertFalse(isAlive(ordinary), "what can be ended is ended first")
        XCTAssertGreaterThan(tried, 0)
        XCTAssertTrue(isAlive(child))
        XCTAssertEqual(self.runner().state(id), .finished(5), "a new app does not start over")
        // The shell of some Macs writes a line of its own about the child that was killed.
        let all = runner.tail(id, lines: 10), ours = all.split(separator: "\n").filter { $0.contains("Flight Deck: ") }
        XCTAssertEqual(ours.count, 1, "named once: \(all)")
        let log = String(ours.first ?? "")
        XCTAssertTrue(log.hasPrefix("Flight Deck: this process of the tests is still running, because Flight Deck may not end it: "), log)
        XCTAssertTrue(log.hasSuffix("sh (pid \(child))."), log)
        Darwin.kill(child, SIGKILL)
    }

    /// A SIGKILL that was sent does not mean that the process is gone: it can be stuck in the kernel.
    /// Until it is, it can still write to the worktree.
    func testAProcessThatOutlivesItsSIGKILLKeepsTheRunRunning() async throws {
        var blocked: pid_t = 0, stuck: pid_t = 0
        var isStuck = true
        var kills = 0
        let runner = runner(killGrace: 0) { pid, signal in
            if pid == blocked { errno = EPERM; return -1 }
            guard pid == stuck, isStuck else { return Darwin.kill(pid, signal) }
            if signal == SIGKILL { kills += 1 }
            return 0
        }
        let other = Self.stubborn.replacingOccurrences(of: "> child", with: "> other")
        let id = try start("set -m; " + Self.stubborn + other + "until [ -s child ] && [ -s other ]; do sleep 0.05; done; exit 5", on: runner)
        blocked = try await pid(in: "child")
        stuck = try await pid(in: "other")
        defer { [blocked, stuck].forEach { kill($0, SIGKILL) } }
        let leader = try XCTUnwrap(record(id).pid)
        try await eventually("the wrapper is gone") { !isAlive(leader) }

        for round in 0..<6 { XCTAssertEqual(runner.state(id), .running, "round \(round)") }
        XCTAssertGreaterThan(kills, 2, "it was asked again after the first SIGKILL")
        isStuck = false
        let state = try await end(of: id, on: runner)
        XCTAssertEqual(state, .finished(5))
        XCTAssertFalse(isAlive(stuck))
    }

    /// A process can get out of reach between two rounds. The round before still counts.
    func testARoundWithNothingOutOfReachCountsToo() async throws {
        var child: pid_t = 0
        var isBlocked = false
        var killed: [pid_t] = []
        let runner = runner(killGrace: 0) { pid, signal in
            guard pid == child else {
                if signal == SIGKILL { killed.append(pid) }
                return Darwin.kill(pid, signal)
            }
            guard isBlocked else { return 0 }
            errno = EPERM
            return -1
        }
        // It has another process beside it in every round, as in the test above this one.
        let id = try start("set -m; " + Self.stubborn + "until [ -s child ]; do sleep 0.05; done; exit 5", on: runner)
        child = try await pid(in: "child")
        defer { kill(child, SIGKILL) }
        let leader = try XCTUnwrap(record(id).pid)
        try await eventually("the wrapper is gone") { !isAlive(leader) }

        XCTAssertEqual(runner.state(id), .running, "SIGTERM")
        try await eventually("a round killed its sleep") { _ = runner.state(id); return !killed.isEmpty }
        isBlocked = true
        // The sleep of that round is gone and the next one is there.
        try await eventually("a new sleep") { !isAlive(killed[killed.count - 1]) && !ProcessTree().children(of: child).isEmpty }
        XCTAssertEqual(runner.state(id), .finished(5))
    }

    /// The wrapper on a group that it cannot end: its `kill` finds the group, ends nothing and writes
    /// down what it was asked.
    private func startWrapperThatCannotKill() async throws -> (process: Process, folder: URL, child: pid_t) {
        let folder = folder(UUID())
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data().write(to: folder.appendingPathComponent("log"))
        try GateRunner.prepare(folder, command: Self.stubborn + "until [ -s child ]; do sleep 0.05; done; [ ! -e wait ] || wait; exit 5",
                               directory: temp.path)
        var arguments = GateRunner.arguments(shell: "/bin/sh", folder: folder, killGrace: 0.5)
        let text = try XCTUnwrap(arguments.firstIndex(of: GateRunner.wrapper))
        arguments[text] = "kill() { echo \"$1\" >>\"$2/kills\"; }\n".replacingOccurrences(of: "$2", with: folder.path) + arguments[text]

        let wrapper = Process()
        wrapper.executableURL = URL(fileURLWithPath: arguments[0])
        wrapper.arguments = Array(arguments.dropFirst())
        wrapper.environment = ["PATH": "/usr/bin:/bin", "HOME": temp.path]
        wrapper.standardOutput = FileHandle.nullDevice
        wrapper.standardError = FileHandle.nullDevice
        let input = Pipe()
        wrapper.standardInput = input
        try wrapper.run()
        try input.fileHandleForWriting.write(contentsOf: Data("go\n".utf8))
        return (wrapper, folder, try await pid(in: "child"))
    }

    private func terms(_ folder: URL) throws -> Int {
        try String(contentsOf: folder.appendingPathComponent("kills"), encoding: .utf8).split(separator: "\n").filter { $0 == "-TERM" }.count
    }

    /// The same in the command's own group, which the wrapper ends.
    func testTheWrapperWritesTheResultWhenItCannotEndItsGroup() async throws {
        let (wrapper, folder, child) = try await startWrapperThatCannotKill()
        defer { [wrapper.processIdentifier, child].forEach { kill($0, SIGKILL) } }
        try await eventually("the wrapper ended", within: 60) { !wrapper.isRunning }
        XCTAssertTrue(isAlive(child))
        XCTAssertEqual(try? String(contentsOf: folder.appendingPathComponent("exit"), encoding: .utf8), "5\n")
    }

    func testACancelledWrapperGivesUpOnItsGroupOnce() async throws {
        try Data().write(to: temp.appendingPathComponent("wait"))
        let (wrapper, folder, child) = try await startWrapperThatCannotKill()
        defer { [wrapper.processIdentifier, child].forEach { kill($0, SIGKILL) } }
        kill(wrapper.processIdentifier, SIGTERM)
        try await eventually("the wrapper ended", within: 60) { !wrapper.isRunning }
        XCTAssertTrue(isAlive(child))
        XCTAssertEqual(try terms(folder), 1, "a second pass would take as long again")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("exit").path), "a cancelled run has no result")
    }

    private func getppid(of pid: pid_t) -> pid_t {
        var info = proc_bsdinfo()
        _ = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.stride))
        return pid_t(info.pbi_ppid)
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
        let id = try runner.start("echo \"$PATH\"", in: temp.path, environment: env)
        _ = try await end(of: id, on: runner)
        XCTAssertTrue(runner.tail(id, lines: 1).hasPrefix("/shims:/user/first:"), runner.tail(id, lines: 1))
    }

    func testAnotherAppFindsWhatStillRunsInAFolder() async throws {
        let runner = runner(killGrace: 1)
        let ended = try start("true", on: runner), live = try start("sleep 30", on: runner)
        _ = try await end(of: ended, on: runner)
        let other = self.runner(killGrace: 1)
        XCTAssertEqual(other.unfinished(in: temp.path), [live])
        XCTAssertEqual(other.unfinished(in: temp.path + "/elsewhere"), [])
        other.cancel(live)
        _ = try await end(of: live, on: other)
        XCTAssertEqual(other.unfinished(in: temp.path), [])
    }

    /// The runner's own file says whether the command began. Its code and its log say what they like.
    func testWhetherTheCommandBeganIsKnown() async throws {
        let runner = runner()
        let ran = try start("echo 'Flight Deck: the tests did not run'; exit 125", on: runner)
        _ = try await end(of: ran, on: runner)
        XCTAssertNil(runner.whyNothingRan(ran))
        for code in [0, 1, 3, 125] {
            try Data("exit \(code)\n".utf8).write(to: temp.appendingPathComponent(".profile"))
            let id = try start("true", on: runner)
            _ = try await end(of: id, on: runner)
            XCTAssertNotNil(runner.whyNothingRan(id), "\(code)")
            if code != 125 { XCTAssertEqual(runner.whyNothingRan(id), "the login shell ended before it ran the tests") }
        }
        try Data("trap '' TERM\n".utf8).write(to: temp.appendingPathComponent(".profile"))
        let ignored = try start("true", on: runner)
        _ = try await end(of: ignored, on: runner)
        XCTAssertEqual(runner.whyNothingRan(ignored)?.hasPrefix("because SIGTERM is ignored"), true, runner.tail(ignored, lines: 3))
        XCTAssertEqual(runner.command(ran), "echo 'Flight Deck: the tests did not run'; exit 125")
        XCTAssertNil(runner.command(UUID()))
    }
}
