import FleetKit
import HostKit
import XCTest
@testable import FlightDeck

/// `[infra.<name>] on_online`: the hook a machine's first `ready` starts on the controller.
/// Every test runs it through `FakeOnOnlineSpawner`; the one real process is in
/// `PosixOnOnlineSpawnerTests`.
@MainActor
final class InfraOnOnlineTests: XCTestCase {
    var h: InfraHarness!
    override func setUp() async throws { h = try InfraHarness() }
    override func tearDown() async throws { h = nil }

    func config(_ command: String? = "./prewarm.sh") -> InfraConfig {
        InfraConfig(source: .preset("aws-linux"), region: "us-east-1", instanceType: "t3.small", ttl: .init(seconds: 3600),
                    idle: .init(seconds: 1800), onOnline: command)
    }

    func up(_ name: String = "gpu", command: String? = "./prewarm.sh", instance: String = "i-1") async throws -> InfraMachine {
        h.tofu.outputs = TofuOutputs(address: "198.51.100.7", instanceID: instance, hourlyUSD: nil)
        h.hostComesOnline(after: .applied)
        return try await h.service.up(name: name, config: config(command), repoRoot: h.repo, owner: InfraServiceTests.infraOwner) {
            self.h.events.append($0)
        }
    }

    /// An enrolled machine a relaunch finds: its host comes online, so `resumeAfterLaunch` adopts it.
    func enrolling(_ name: String = "gpu", instance: String = "i-1", command: String? = "./prewarm.sh",
                   ran: OnOnlineRun? = nil) throws {
        let slot = try h.hosts.enroll(key: .mint(), name: name, endpoints: ["198.51.100.7:47410"]).slot
        var m = InfraMachine.fixture(name: name, repoRoot: h.repo.path, state: .enrolling, slot: slot)
        m.instanceID = instance
        m.onOnlineCommand = command
        m.onOnline = ran
        try h.registry.upsert(m)
        try h.prepareWorkdir(name)
        h.hostOnline(name)
    }

    // MARK: - up

    func testUpStartsTheHookAndReturnsWithoutWaitingForIt() async throws {
        let m = try await up()
        XCTAssertEqual(m.state, .ready)
        let hook = try XCTUnwrap(h.spawner.started.first, "the hook started")
        XCTAssertEqual(h.spawner.started.count, 1)
        // Still running: `up` came back anyway.
        XCTAssertEqual(h.registry.machine(named: "gpu")?.onOnline?.finishedAt, nil)
        XCTAssertEqual(m.onOnline?.instanceID, "i-1", "the machine `up` returns carries the run")
        XCTAssertEqual(hook.launch.command, "./prewarm.sh")
        XCTAssertEqual(hook.launch.cwd.path, h.repo.standardizedFileURL.path, "the worktree whose config named it")
        XCTAssertEqual(hook.launch.shell, InfraService.loginShell())
        XCTAssertEqual(hook.launch.log, h.registry.workdir(for: "gpu").appendingPathComponent("on-online.log"))
        let line = "on_online started (log: \(hook.launch.log.path))"
        XCTAssertTrue(h.events.contains(.progress(line)), "\(h.events)")
    }

    func testTheRunIsRecordedBeforeTheProcessStarts() async throws {
        // A crash between the two must never start it twice, so the record comes first.
        var seen: OnOnlineRun?
        h.spawner.onSpawn = { [h] _ in seen = MainActor.assumeIsolated { h!.registry.machine(named: "gpu")?.onOnline } }
        _ = try await up()
        let run = try XCTUnwrap(seen, "the registry named the run when the process started")
        XCTAssertNil(run.finishedAt)
        XCTAssertEqual(run.instanceID, "i-1")
    }

    func testTheHookEnvironment() async throws {
        h.baseEnvironment = { ["PATH": "/usr/bin:/bin", "FLIGHT_DECK_SESSION_ID": "TAB", "FLIGHT_DECK_CALLER": "TAB.mac", "HOME": "/h"] }
        _ = try await up()
        let env = try XCTUnwrap(h.spawner.started.first).launch.environment
        XCTAssertEqual(env["FLIGHTDECK_HOST"], "gpu")
        XCTAssertEqual(env["FLIGHTDECK_INFRA_NAME"], "gpu")
        XCTAssertEqual(env["FLIGHTDECK_INFRA_REPO"], h.repo.standardizedFileURL.path)
        XCTAssertEqual(env["FLIGHTDECK_INFRA_INSTANCE_ID"], "i-1")
        XCTAssertEqual(env["FLIGHTDECK_CLI"], "/Applications/Flight Deck.app/Contents/MacOS/flightdeck")
        XCTAssertEqual(env["PATH"], "/Applications/Flight Deck.app/Contents/MacOS:/usr/bin:/bin")
        XCTAssertEqual(env["FLIGHT_DECK_CONTROL_SOCKET"], "/tmp/fd-test/control.sock")
        XCTAssertEqual(env["HOME"], "/h", "the login environment")
        XCTAssertNil(env["FLIGHT_DECK_SESSION_ID"], "a human shell's scope, not a tab's")
        XCTAssertNil(env["FLIGHT_DECK_CALLER"])
    }

    func testNoInstanceIDMeansNoVariable() {
        var m = InfraMachine.fixture(name: "gpu")
        m.instanceID = nil
        let env = InfraService.onOnlineEnvironment(base: [:], machine: m, cli: nil, controlSocket: nil)
        XCTAssertNil(env["FLIGHTDECK_INFRA_INSTANCE_ID"])
        XCTAssertNil(env["FLIGHTDECK_CLI"])
    }

    func testNoCommandStartsNothing() async throws {
        _ = try await up(command: nil)
        _ = try await up("blank", command: "   ")
        XCTAssertTrue(h.spawner.started.isEmpty)
        XCTAssertNil(h.registry.machine(named: "gpu")?.onOnline)
    }

    func testAnExistingReadyMachineIsNotRunAgain() async throws {
        _ = try await up()
        _ = try await h.service.up(name: "gpu", config: config(), repoRoot: h.repo, owner: InfraServiceTests.infraOwner) { _ in }
        XCTAssertEqual(h.spawner.started.count, 1)
    }

    // MARK: - exit

    func testACleanExitIsRecordedAndLogged() async throws {
        _ = try await up()
        h.spawner.started[0].finish(.exited(0))
        await settle()
        let run = try XCTUnwrap(h.registry.machine(named: "gpu")?.onOnline)
        XCTAssertEqual(run.exitStatus, 0); XCTAssertNotNil(run.finishedAt)
        XCTAssertEqual(h.service.wire(try XCTUnwrap(h.registry.machine(named: "gpu")), now: h.now).onOnline, "ok")
        XCTAssertTrue(h.hookNotifier.sent.isEmpty)
        let log = try String(contentsOf: h.spawner.started[0].launch.log, encoding: .utf8)
        XCTAssertTrue(log.contains("on_online: ./prewarm.sh"), log)
        XCTAssertTrue(log.contains("exit status 0"), log)
    }

    func testWhileItRunsTheStatusIsRunning() async throws {
        let m = try await up()
        XCTAssertEqual(h.service.wire(m, now: h.now).onOnline, "running")
    }

    func testAFailingHookNotifiesAndLeavesTheMachineReady() async throws {
        _ = try await up()
        h.spawner.started[0].finish(.exited(3))
        await settle()
        let m = try XCTUnwrap(h.registry.machine(named: "gpu"))
        XCTAssertEqual(m.state, .ready, "never blocks, never retried")
        XCTAssertEqual(m.onOnline?.exitStatus, 3)
        XCTAssertEqual(h.service.wire(m, now: h.now).onOnline, "failed (exit 3)")
        let sent = try XCTUnwrap(h.hookNotifier.sent.first)
        XCTAssertTrue(sent.title.contains("gpu"), sent.title)
        XCTAssertTrue(sent.body.contains(h.spawner.started[0].launch.log.path), sent.body)
        XCTAssertEqual(h.spawner.started.count, 1)
    }

    func testASignalIsAFailure() async throws {
        _ = try await up()
        h.spawner.started[0].finish(.signaled(9))
        await settle()
        let m = try XCTUnwrap(h.registry.machine(named: "gpu"))
        XCTAssertEqual(h.service.wire(m, now: h.now).onOnline, "failed (signal 9)")
        XCTAssertEqual(h.hookNotifier.sent.count, 1)
    }

    func testASpawnFailureNotifiesAndLeavesTheMachineReady() async throws {
        h.spawner.failure = OnOnlineSpawnError(what: "cannot start /bin/nope", code: ENOENT)
        let m = try await up()
        XCTAssertEqual(m.state, .ready)
        let stored = try XCTUnwrap(h.registry.machine(named: "gpu"))
        XCTAssertEqual(h.service.wire(stored, now: h.now).onOnline, "failed (could not start)")
        XCTAssertEqual(h.hookNotifier.sent.count, 1)
        XCTAssertTrue(h.hookNotifier.sent[0].body.contains("cannot start /bin/nope"), h.hookNotifier.sent[0].body)
    }

    func testARecordWithNoEndThatNothingWatchesIsInterrupted() throws {
        var m = InfraMachine.fixture(name: "gpu")
        m.onOnline = OnOnlineRun(startedAt: h.now, instanceID: "i-1", log: "/x/on-online.log")
        XCTAssertEqual(h.service.wire(m, now: h.now).onOnline, "interrupted")
        XCTAssertNil(h.service.wire(.fixture(name: "gpu"), now: h.now).onOnline)
    }

    // MARK: - once per instance

    func testARelaunchThatAdoptsAnEnrolledMachineRunsTheHookOnce() async throws {
        try enrolling()
        await h.service.resumeAfterLaunch()
        XCTAssertEqual(h.registry.machine(named: "gpu")?.state, .ready)
        XCTAssertEqual(h.spawner.started.count, 1)
        XCTAssertEqual(h.spawner.started[0].launch.environment["FLIGHTDECK_INFRA_INSTANCE_ID"], "i-1")
        await h.service.resumeAfterLaunch()
        XCTAssertEqual(h.spawner.started.count, 1, "a ready machine is not adopted again")
    }

    func testTheSameInstanceNeverRunsTwice() async throws {
        // `up` started it and the app quit before the machine was marked ready again.
        try enrolling(ran: OnOnlineRun(startedAt: h.now, instanceID: "i-1", log: "/x"))
        await h.service.resumeAfterLaunch()
        XCTAssertEqual(h.registry.machine(named: "gpu")?.state, .ready)
        XCTAssertTrue(h.spawner.started.isEmpty)
    }

    func testANewInstanceUnderTheSameRecordRunsItAgain() async throws {
        try enrolling(instance: "i-2", ran: OnOnlineRun(startedAt: h.now, instanceID: "i-1", log: "/x", finishedAt: h.now, exitStatus: 0))
        await h.service.resumeAfterLaunch()
        XCTAssertEqual(h.spawner.started.count, 1)
        XCTAssertEqual(h.registry.machine(named: "gpu")?.onOnline?.instanceID, "i-2")
        XCTAssertEqual(h.spawner.started[0].launch.environment["FLIGHTDECK_INFRA_INSTANCE_ID"], "i-2")
    }

    func testANameRecreatedAfterDownIsANewMachineAndRunsAgain() async throws {
        _ = try await up(instance: "i-1")
        h.spawner.started[0].finish(.exited(0))
        await settle()
        try await h.service.down(name: "gpu") { _ in }
        XCTAssertNil(h.registry.machine(named: "gpu"))
        _ = try await up(instance: "i-2")
        XCTAssertEqual(h.spawner.started.count, 2)
        XCTAssertEqual(h.spawner.started[1].launch.environment["FLIGHTDECK_INFRA_INSTANCE_ID"], "i-2")
    }

    // MARK: - destroy

    func testDownTerminatesARunningHook() async throws {
        _ = try await up()
        let hook = h.spawner.started[0]
        try await h.service.down(name: "gpu") { _ in }
        XCTAssertTrue(hook.terminated)
        hook.finish(.signaled(15))
        await settle()
        XCTAssertTrue(h.hookNotifier.sent.isEmpty, "a hook we killed for a destroyed machine is not a failure to report")
    }

    func testQuittingTerminatesRunningHooks() async throws {
        _ = try await up()
        h.service.terminateOnOnlineHooks()
        XCTAssertTrue(h.spawner.started[0].terminated)
    }

    func testOlderRecordsStillDecode() throws {
        let data = try JSONEncoder().encode(InfraMachine.fixture(name: "gpu"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(object["onOnline"]); XCTAssertNil(object["onOnlineCommand"])
        XCTAssertNil(try JSONDecoder().decode(InfraMachine.self, from: data).onOnline)
    }

    /// The exit handler hops to the main actor; a few yields let it land.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }
}

/// The real spawner against a shell script this test writes: the only place a hook is a process.
final class PosixOnOnlineSpawnerTests: XCTestCase {
    private func directory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("onl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func run(_ launch: OnOnlineLaunch) throws -> (OnOnlineProcess, () async -> OnOnlineExit) {
        let (stream, continuation) = AsyncStream.makeStream(of: OnOnlineExit.self)
        let process = try PosixOnOnlineSpawner().spawn(launch) { continuation.yield($0); continuation.finish() }
        return (process, { await stream.first { _ in true }! })
    }

    func testRunsTheCommandInItsOwnGroupWithTheEnvironmentAndLogsBothStreams() async throws {
        let dir = try directory()
        let out = dir.appendingPathComponent("env.txt")
        let log = dir.appendingPathComponent("on-online.log")
        let launch = OnOnlineLaunch(
            shell: "/bin/sh",
            command: "echo \"$FLIGHTDECK_HOST|$FLIGHTDECK_INFRA_INSTANCE_ID|$PWD|$$|$(ps -o pgid= -p $$ | tr -d ' ')\" > '\(out.path)'; echo to-stdout; echo to-stderr >&2; exit 7",
            cwd: dir.resolvingSymlinksInPath(),
            environment: ["PATH": "/usr/bin:/bin", "FLIGHTDECK_HOST": "gpu", "FLIGHTDECK_INFRA_INSTANCE_ID": "i-9"],
            log: log)
        let (_, exit) = try run(launch)
        let status = await exit()
        XCTAssertEqual(status, .exited(7))
        let fields = try String(contentsOf: out, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "|").map(String.init)
        XCTAssertEqual(fields[0], "gpu"); XCTAssertEqual(fields[1], "i-9")
        XCTAssertEqual(URL(fileURLWithPath: fields[2]).resolvingSymlinksInPath().path, dir.resolvingSymlinksInPath().path, "cwd")
        XCTAssertEqual(fields[3], fields[4], "the shell leads its own process group")
        XCTAssertNotEqual(fields[4], String(getpgrp()))
        let text = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(text.contains("to-stdout") && text.contains("to-stderr"), text)
    }

    func testTerminateEndsTheWholeGroup() async throws {
        let dir = try directory()
        let launch = OnOnlineLaunch(shell: "/bin/sh", command: "sleep 60 & sleep 60; wait", cwd: dir,
                                    environment: ["PATH": "/usr/bin:/bin"], log: dir.appendingPathComponent("l.log"))
        let (process, exit) = try run(launch)
        process.terminate()
        let status = await exit()
        XCTAssertEqual(status, .signaled(SIGTERM))
    }

    func testAMissingShellThrows() throws {
        let dir = try directory()
        let launch = OnOnlineLaunch(shell: "/nonexistent/sh", command: "true", cwd: dir, environment: [:], log: dir.appendingPathComponent("l.log"))
        XCTAssertThrowsError(try PosixOnOnlineSpawner().spawn(launch) { _ in })
    }
}
