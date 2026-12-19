import Darwin
import FleetKit
import XCTest
@testable import FlightDeck

/// A helper ends with the app that started it, and one tab has one helper. A helper that lives on
/// confirms messages that no app hands to anybody.
@MainActor
final class PeerHelperLifetimeTests: XCTestCase {
    private var root: URL!
    private var leftovers: [pid_t] = []
    private var helpers: [PeerHelperProcess] = []

    override func setUp() async throws {
        root = URL(fileURLWithPath: "/tmp/fd-peer-life-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    override func tearDown() async throws {
        for helper in helpers { helper.stop() }
        for pid in leftovers { kill(pid, SIGKILL) }
        helpers = []; leftovers = []
        try? FileManager.default.removeItem(at: root)
    }
    private var executable: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("DerivedData/Build/Products/Debug/flightdeck-peer")
    }
    private func arguments(state: String, sockets: String = "s") -> [String] {
        ["serve", "--session", UUID().uuidString, "--name", "a", "--state-dir", root.appendingPathComponent(state).path,
         "--config", root.appendingPathComponent("config").path, "--socket-dir", root.appendingPathComponent(sockets).path]
    }
    private func helper(state: String) -> PeerHelperProcess {
        let helper = PeerHelperProcess(executable: executable, arguments: arguments(state: state), directory: root.path)
        helpers.append(helper)
        return helper
    }
    private func lives(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }
    private func waitFor(_ what: String, seconds: TimeInterval = 30, _ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !predicate(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(predicate(), what)
    }
    private func pid(in file: String) async throws -> pid_t {
        let url = root.appendingPathComponent(file)
        func read() -> pid_t? { (try? String(contentsOf: url, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) } }
        try await waitFor("\(file) is written") { read() != nil }
        let pid = try XCTUnwrap(read())
        leftovers.append(pid)
        return pid
    }
    /// What this process leaves open in a program it starts the plain way, as a terminal's shell is.
    private func inherited() throws -> Set<String> {
        let out = root.appendingPathComponent("fds-\(UUID().uuidString)").path
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 1, out, O_WRONLY | O_CREAT, 0o600)
        var pid: pid_t = 0
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/ls"), strdup("/dev/fd"), nil]
        defer { for pointer in argv { free(pointer) } }
        XCTAssertEqual(posix_spawn(&pid, "/bin/ls", &actions, nil, &argv, nil), 0)
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        return Set(try String(contentsOfFile: out, encoding: .utf8).split(separator: "\n").map(String.init))
    }

    // MARK: - Ends with its app

    func testATabDoesNotInheritAHelpersPipes() async throws {
        let before = try inherited()
        let helper = helper(state: "a")
        try await helper.start()
        let leaked = try inherited().subtracting(before)
        XCTAssertEqual(leaked, [], "a tab that holds a helper's pipe keeps it alive after the app: \(leaked.compactMap(Int32.init).map(describe))")
    }
    /// For the failure message: what an inherited descriptor is.
    private func describe(_ fd: Int32) -> String {
        var info = stat(), path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fstat(fd, &info) == 0 else { return "\(fd): closed" }
        _ = fcntl(fd, F_GETPATH, &path)
        return "\(fd): mode \(String(info.st_mode, radix: 8)) \(String(cString: path)) flags \(fcntl(fd, F_GETFD))"
    }

    /// The app is killed. A tab process that it started lives on and holds the helper's pipe, as the
    /// tabs of helpers from before this change do, so the pipe never closes.
    func testAHelperEndsWhenItsAppIsKilledWhileATabLivesOn() async throws {
        let app = Process()
        app.executableURL = URL(fileURLWithPath: "/bin/sh")
        app.arguments = ["-c", """
            mkfifo in; exec 3<>in
            "$0" "$@" <&3 3<&- >out 2>&1 & echo $! >helper
            sleep 600 & echo $! >tab
            wait
            """, executable.path] + arguments(state: "a")
        app.currentDirectoryURL = root
        try app.run()
        leftovers.append(app.processIdentifier)
        let helper = try await pid(in: "helper"), tab = try await pid(in: "tab")
        let out = root.appendingPathComponent("out")
        try await waitFor("the helper is ready") { ((try? String(contentsOf: out, encoding: .utf8)) ?? "").contains("ready") }
        kill(app.processIdentifier, SIGKILL)
        app.waitUntilExit()
        try await waitFor("the helper outlived its app", seconds: 15) { !self.lives(helper) }
        XCTAssertTrue(lives(tab), "precondition: the tab still holds the pipe")
        let sockets = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("s").path)
        XCTAssertEqual(sockets, [], "nobody can send to it any more")
    }

    /// Reading the output after the descriptor was closed would take bytes of whatever has its number.
    /// The read is held at its start while the helper ends and its object goes; only then may it go on.
    func testTheOutputIsNeverReadAfterItIsClosed() async throws {
        PeerHelperProcess.strayReads = 0
        final class Gate: @unchecked Sendable { var entered = false }
        let gate = Gate(), released = DispatchSemaphore(value: 0)
        var helper: PeerHelperProcess? = PeerHelperProcess(executable: executable, arguments: arguments(state: "r"), directory: root.path)
        try await helper?.start()
        nonisolated(unsafe) var first = true
        PeerHelperProcess.beforeRead = {
            guard first else { return }
            first = false
            gate.entered = true
            _ = released.wait(timeout: .now() + 10)
        }
        defer { PeerHelperProcess.beforeRead = nil; released.signal() }
        Task { [weak helper] in _ = try? await helper?.call("status") }
        try await waitFor("the helper's answer is being read") { gate.entered }
        helper?.stop()
        helper = nil
        try await Task.sleep(for: .milliseconds(500))
        released.signal()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(PeerHelperProcess.strayReads, 0, "the descriptor was closed under the reader")
    }

    /// The same with a 3 ms gap before every read and 200 helpers that end, as a review measured it
    /// (5 stray reads in 200 before the descriptor was closed by the source's own cancel handler).
    func testManyHelpersEndWithoutAStrayRead() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["PEER_LOSS_LONG"] == "1" || env["TEST_RUNNER_PEER_LOSS_LONG"] == "1" else { throw XCTSkip("set PEER_LOSS_LONG=1") }
        PeerHelperProcess.strayReads = 0
        PeerHelperProcess.beforeRead = { usleep(3_000) }
        defer { PeerHelperProcess.beforeRead = nil }
        for index in 0..<200 {
            var helper: PeerHelperProcess? = PeerHelperProcess(executable: executable, arguments: arguments(state: "m\(index % 4)"), directory: root.path)
            try await helper?.start()
            helper?.stop()
            helper = nil
            // The next one waits for this one's journal lock, which goes when the process does.
            try await Task.sleep(for: .milliseconds(30))
        }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(PeerHelperProcess.strayReads, 0, "of 200")
    }

    // MARK: - One journal, one helper

    func testASecondHelperForATabDoesNotStart() async throws {
        let first = helper(state: "a"), second = helper(state: "a")
        try await first.start()
        do {
            try await second.start()
            XCTFail("two helpers write one journal")
        } catch { XCTAssertTrue("\(error)".contains("another helper already serves this tab"), "the app logs this: \(error)") }
        XCTAssertTrue(first.process.isRunning)
        let third = helper(state: "b")
        try await third.start()
    }
    /// After a restart of the app the old helper may need a moment to end.
    func testAHelperWaitsForTheOneBeforeItToEnd() async throws {
        let first = helper(state: "a"), second = helper(state: "a")
        try await first.start()
        async let starting: Void = second.start()
        try await Task.sleep(for: .seconds(1))
        XCTAssertNil(second.address, "it started beside the first")
        first.stop()
        try await starting
        XCTAssertNotNil(second.address)
    }

    // MARK: - Helpers that an older build left behind

    private let mine = URL(fileURLWithPath: "/state/peers")
    private func orphan() -> PeerOrphans.Helper {
        .init(pid: 500, parent: 1, uid: getuid(), name: "flightdeck-peer", started: 1,
              argv: ["/Applications/Flight Deck.app/Contents/MacOS/flightdeck-peer", "serve", "--session", "x", "--name", "--state-dir",
                     "--state-dir", "/state/peers/5b1f6f0e-5c0c-4d62-8a55-0d8f5a2f7c11", "--advertise", "true"])
    }
    private func verdict(_ change: (inout PeerOrphans.Helper) -> Void = { _ in }, sockets: String = "/tmp/cc-socks") -> PeerOrphans.Verdict {
        var helper = orphan()
        change(&helper)
        return PeerOrphans.verdict(on: helper, stateDirectory: mine, socketDirectory: sockets)
    }
    private func assertLeft(_ verdict: PeerOrphans.Verdict, _ reason: String, line: UInt = #line) {
        guard case .leave(let said) = verdict, said.contains(reason) else { return XCTFail("\(verdict)", line: line) }
    }
    func testOnlyAnOrphanOfThisAppIsStopped() {
        XCTAssertEqual(verdict(), .stop, "a tab title that looks like a flag changes nothing")
        assertLeft(verdict { $0.parent = 77 }, "parent")
        assertLeft(verdict { $0.uid += 1 }, "user")
        assertLeft(verdict { $0.name = "flightdeck-peek" }, "name")
        assertLeft(verdict { $0.argv[7] = "/elsewhere/peers/5b1f6f0e-5c0c-4d62-8a55-0d8f5a2f7c11" }, "state folder")
        assertLeft(verdict { $0.argv[7] = "/state/peers/../../elsewhere/5b1f6f0e-5c0c-4d62-8a55-0d8f5a2f7c11" }, "state folder")
        assertLeft(verdict { $0.argv[7] = "/state/peers/not-a-tab" }, "state folder")
        assertLeft(verdict(sockets: "/tmp/fd-peer-debug-501"), "socket folder")
        assertLeft(verdict { $0.argv += ["--socket-dir", "/tmp/other"] }, "socket folder")
        assertLeft(verdict { $0.argv = ["flightdeck-peer"] }, "arguments")
        XCTAssertEqual(verdict({ $0.argv += ["--socket-dir", "/tmp/fd-peer-debug-501"] }, sockets: "/tmp/fd-peer-debug-501"), .stop)
    }

    /// A process with a helper's name and arguments, whose parent is gone. `PEER_OLD_HELPER` names a
    /// helper of a build that can be orphaned, for a run with the real thing.
    private func orphanProcess(_ name: String, state: URL, sockets: String) async throws -> pid_t {
        let folder = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var program = folder.appendingPathComponent("flightdeck-peer").path
        if let old = ProcessInfo.processInfo.environment["PEER_OLD_HELPER"] { program = old } else {
            // Not a copy of a system program: those are arm64e, and macOS 15 kills a re-signed arm64e
            // copy on launch (macOS 26 lets it run), so the orphan was dead before the sweep looked.
            // A program built here is plain arm64 and signed by the linker, on either.
            let source = folder.appendingPathComponent("stand-in.c")
            try "#include <unistd.h>\nint main(void) { for (;;) sleep(1); }\n".write(to: source, atomically: true, encoding: .utf8)
            let build = Process(), output = Pipe()
            build.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
            build.arguments = ["-o", program, source.path]
            build.standardError = output
            try build.run()
            let complaint = output.fileHandleForReading.readDataToEndOfFile()
            build.waitUntilExit()
            XCTAssertEqual(build.terminationStatus, 0, "building the stand-in: \(String(decoding: complaint, as: UTF8.self))")
        }
        let parent = Process()
        parent.executableURL = URL(fileURLWithPath: "/bin/sh")
        parent.currentDirectoryURL = folder
        parent.arguments = ["-c", "mkfifo in; exec 3<>in; \"$0\" \"$@\" <&3 >out 2>&1 & echo $! >../\(name).pid",
                            program, "serve", "--session", UUID().uuidString, "--name", "a tab",
                            "--state-dir", state.path, "--socket-dir", sockets, "--config", root.appendingPathComponent("config").path]
        try parent.run()
        parent.waitUntilExit()
        let pid = try await pid(in: name + ".pid")
        try await Task.sleep(for: .milliseconds(500))
        let said = (try? String(contentsOf: folder.appendingPathComponent("out"), encoding: .utf8)) ?? "(no out file)"
        XCTAssertTrue(lives(pid), "precondition: an orphan lives; its output: \(said)")
        return pid
    }
    func testTheSweepStopsThisAppsOrphanAndLeavesTheOthers() async throws {
        let state = root.appendingPathComponent("peers"), sockets = root.appendingPathComponent("s").path
        let ours = try await orphanProcess("ours", state: state.appendingPathComponent(UUID().uuidString.lowercased()), sockets: sockets)
        let other = try await orphanProcess("other", state: root.appendingPathComponent("elsewhere/\(UUID().uuidString.lowercased())"), sockets: sockets)
        let live = helper(state: "peers/" + UUID().uuidString.lowercased())
        try await live.start()
        final class Lines: @unchecked Sendable {
            private let lock = NSLock(); private var lines: [String] = []
            func add(_ line: String) { lock.withLock { lines.append(line) } }
            var all: [String] { lock.withLock { lines } }
        }
        let log = Lines()
        await PeerOrphans.sweep(stateDirectory: state, socketDirectory: sockets) { log.add($0) }
        XCTAssertFalse(lives(ours), "the sweep ends when the orphan has ended")
        XCTAssertTrue(lives(other))
        XCTAssertTrue(live.process.isRunning, "its parent is this process, which lives")
        XCTAssertTrue(log.all.contains { $0.contains("stopped") && $0.contains("\(ours)") }, "\(log.all)")
        XCTAssertTrue(log.all.contains { $0.contains("left") && $0.contains("\(other)") && $0.contains("state folder") }, "\(log.all)")
    }
}
