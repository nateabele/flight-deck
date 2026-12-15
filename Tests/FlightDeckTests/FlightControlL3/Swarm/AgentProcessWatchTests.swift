import IntakeKit
import XCTest
@testable import FlightDeck

/// A wrong "ended" takes a healthy agent's task after two minutes, so most of these are the ways the
/// answer must stay "not ended".
@MainActor
final class AgentProcessWatchTests: XCTestCase {
    /// The process table as a script. A live read and a snapshot see the same one.
    private final class Table: ProcessInspecting, @unchecked Sendable {
        struct Row { var ppid: pid_t; var start: UInt64; var argv: [String]? }
        private let lock = NSLock()
        private var rows: [pid_t: Row] = [:]
        private var daemons: [UUID: pid_t] = [:]
        private var taken = 0
        private var main = false
        /// Whether a pidfile was ever read on the main thread.
        var askedOnMain: Bool { lock.withLock { main } }
        func daemon(_ id: UUID) -> pid_t? {
            lock.withLock {
                main = main || Thread.isMainThread
                return daemons[id]
            }
        }
        func set(_ pid: pid_t?, for id: UUID) { lock.withLock { daemons[id] = pid } }
        var snapshots: Int { lock.withLock { taken } }
        subscript(pid: pid_t) -> Row? {
            get { lock.withLock { rows[pid] } }
            set { lock.withLock { rows[pid] = newValue } }
        }
        private var now: ProcessSnapshot {
            ProcessSnapshot(entries: lock.withLock { rows }.mapValues { .init(ppid: $0.ppid, startTime: $0.start, pgid: 1, comm: "x") })
        }
        func children(of ppid: pid_t) -> Set<pid_t> { now.children(of: ppid) }
        func descendants(of pid: pid_t) -> [ProcessIdentity] { now.descendants(of: pid) }
        func startTime(of pid: pid_t) -> UInt64? { now.startTime(of: pid) }
        func isAlive(_ identity: ProcessIdentity) -> Bool { now.isAlive(identity) }
        func pgid(of pid: pid_t) -> pid_t? { nil }
        func snapshot() -> ProcessInspecting { lock.withLock { taken += 1 }; return now }
    }

    private var table: Table!
    private var watch: AgentProcessWatch!
    private var tabs: [UUID: AgentProcessWatch.Tab] = [:]
    private var at = Date(timeIntervalSince1970: 1_790_000_000)

    override func setUp() async throws {
        table = Table()
        tabs = [:]
        let table = self.table!
        watch = AgentProcessWatch(
            sources: .init(daemon: { id in table.daemon(id).map { ($0, "/tmp/\(id).sock") } }, inspector: table,
                           argv0: { pid, _ in table[pid]?.argv?.first }, argv: { table[$0]?.argv }),
            tab: { [unowned self] in self.tabs[$0] }, now: { [unowned self] in self.at })
    }

    /// A tab whose daemon is `pid`, its shell `pid + 1`, and (running) its agent `pid + 2`.
    private func tab(_ agent: AgentID, pid: pid_t = 100, adopted: Bool = false) -> UUID {
        let id = UUID()
        tabs[id] = .init(agent: agent, adopted: adopted)
        table.set(pid, for: id)
        table[1] = .init(ppid: 0, start: 1, argv: ["launchd"])
        table[pid] = .init(ppid: 1, start: 10, argv: ["-/tmp/flight-deck/fd-abduco", "-c", "/tmp/\(id).sock", "/opt/bin/fish"])
        table[pid + 1] = .init(ppid: pid, start: 11, argv: ["/opt/bin/fish"])
        table[pid + 2] = .init(ppid: pid + 1, start: 12, argv: [AgentProfiles.profile(for: agent).binaryName, "--resume", "x"])
        return id
    }

    /// What the lease keeper would hear: it asks, and asks again 20 s later.
    private func ended(_ id: UUID) async -> Bool {
        at += 20
        _ = watch.ended(id)
        await watch.settle()
        return watch.ended(id)
    }

    private func assert(_ id: UUID, ended expected: Bool, _ what: String = "", line: UInt = #line) async {
        let answer = await ended(id)
        XCTAssertEqual(answer, expected, what, line: line)
    }

    // MARK: Ended

    func testAnAgentThatWasSeenAndIsGoneHasEnded() async {
        for agent in [AgentID.claude, .grok, .gemini] {
            let id = tab(agent)
            await assert(id, ended: false, "\(agent) is running")
            table[102] = nil
            await assert(id, ended: true, "\(agent): only its shell is left")
            table[102] = .init(ppid: 101, start: 99, argv: [AgentProfiles.profile(for: agent).binaryName])
            await assert(id, ended: false, "\(agent) was started again")
        }
    }

    /// Their turns run in a server that other tabs share, so the tab's own process proves nothing
    /// while one is running anywhere.
    func testACodexOrOpenCodeAgentHasNotEndedWhileAServerRuns() async {
        for (agent, server) in [(AgentID.codex, ["/x/bin/codex", "app-server"]), (.opencode, ["opencode", "serve"])] {
            let id = tab(agent)
            await assert(id, ended: false)
            table[500] = .init(ppid: 1, start: 5, argv: server)
            table[102] = nil
            await assert(id, ended: false, "\(agent)'s server may be running its turn")
            table[500] = .init(ppid: 1, start: 5, argv: ["/usr/bin/something"])
            await assert(id, ended: true, "\(agent): no tab, no server")
            table[500] = nil
        }
        // claude, grok and agy run in the tab: another tab's is not theirs.
        let id = tab(.claude)
        await assert(id, ended: false)
        table[102] = nil
        table[500] = .init(ppid: 1, start: 5, argv: ["claude"])
        await assert(id, ended: true)
    }

    /// The app restarted around a live terminal whose agent had already ended. Nothing starts it again.
    func testATabAdoptedWithABareShellHasEnded() async {
        let id = tab(.claude, adopted: true)
        table[102] = nil
        await assert(id, ended: true)
    }

    // MARK: Not known

    func testTheFirstQuestionIsNeverAnsweredYes() {
        let id = tab(.claude, adopted: true)
        table[102] = nil
        XCTAssertFalse(watch.ended(id))
    }

    /// A tab that is still starting has only its shell too.
    func testAnAgentNeverSeenHasNotEnded() async {
        let id = tab(.claude)
        table[102] = nil
        await assert(id, ended: false)
    }

    /// An account switch and a restart give the tab another terminal, with no agent in it yet.
    func testANewTerminalForgetsTheAgentSeenInTheOldOne() async {
        let id = tab(.claude)
        await assert(id, ended: false)
        table[102] = nil
        table[100]?.start = 77
        await assert(id, ended: false)
    }

    func testAnythingElseInTheTerminalMayBeTheAgent() async {
        let left: [(String, [String]?)] = [
            ("a wrapper", ["node", "/usr/local/bin/claude.js"]), ("a build", ["make"]), ("a script", ["/bin/bash", "run-agent.sh"]),
            ("a command", ["sh", "-c", "id=$1; grok"]), ("unreadable", nil), ("nothing", []),
        ]
        for (what, argv) in left {
            let id = tab(.claude)
            await assert(id, ended: false)
            table[102] = .init(ppid: 101, start: 50, argv: argv)
            await assert(id, ended: false, what)
        }
        // Not the shell's name: what it was asked to do.
        let id = tab(.claude)
        await assert(id, ended: false)
        table[102] = .init(ppid: 101, start: 50, argv: ["-zsh"])
        await assert(id, ended: true, "a shell in a shell is still only a shell")
    }

    func testATerminalThatCannotBeReadIsNotEnded() async {
        let id = tab(.claude)
        await assert(id, ended: false)
        table[102] = nil
        table.set(nil, for: id)
        await assert(id, ended: false, "no pidfile")
        table.set(100, for: id)
        table[100]?.argv = ["-/tmp/flight-deck/fd-abduco", "-c", "/tmp/another-tab.sock", "fish"]
        await assert(id, ended: false, "the pid is another tab's now")
        table[100]?.argv = nil
        await assert(id, ended: false, "unreadable")
        table[100] = nil
        await assert(id, ended: false, "gone, and the tab still there")
    }

    func testATerminalWithNothingInItIsNotEnded() async {
        let id = tab(.claude)
        await assert(id, ended: false)
        table[102] = nil
        table[101] = nil
        await assert(id, ended: false)
    }

    /// Asleep, moving to another account, or closed: the store has no tab to ask about.
    func testATabTheStoreSaysNothingAboutIsNotEnded() async {
        let id = tab(.claude)
        await assert(id, ended: false)
        table[102] = nil
        let was = tabs[id]
        tabs[id] = nil
        await assert(id, ended: false)
        tabs[id] = was
        await assert(id, ended: false, "and it must be seen again")
    }

    /// A reading is as old as the last time anyone asked.
    func testAnAgentStartedSinceTheReadingHasNotEnded() async {
        let id = tab(.claude)
        await assert(id, ended: false)
        table[102] = nil
        await assert(id, ended: true)
        table[102] = .init(ppid: 101, start: 60, argv: ["claude"])
        XCTAssertFalse(watch.ended(id), "before any new reading")
        table[102] = nil
        table[100]?.start = 61
        XCTAssertFalse(watch.ended(id), "another terminal")
    }

    func testAnOldReadingIsNotAnAnswer() async {
        let id = tab(.claude)
        await assert(id, ended: false)
        table[102] = nil
        await assert(id, ended: true)
        at += AgentProcessWatch.freshFor
        XCTAssertFalse(watch.ended(id))
        await watch.settle()
        at -= 3_600
        XCTAssertFalse(watch.ended(id), "nor one from a clock set back")
    }

    // MARK: Cost

    func testOneReadOfTheProcessTableAnswersEveryTabOffTheMainThread() async {
        let ids = (0..<20).map { tab(.claude, pid: pid_t(1_000 + $0 * 10)) }
        for id in ids { _ = watch.ended(id) }
        await watch.settle()
        XCTAssertEqual(table.snapshots, 1)
        for _ in 0..<5 { for id in ids { _ = watch.ended(id) } }
        await watch.settle()
        XCTAssertEqual(table.snapshots, 1, "asked again at once, it uses what it has")
        XCTAssertFalse(table.askedOnMain)
    }

    // MARK: For real

    /// The real fd-abduco, with a process called `claude` in it that is then killed.
    func testARealTerminalWhoseAgentIsKilled() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/fdpw-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let checkout = URL(fileURLWithPath: #filePath).pathComponents.prefix { $0 != "Tests" }.dropFirst().joined(separator: "/")
        let binary = URL(fileURLWithPath: "/" + checkout + "/vendor/fd-abduco-artifacts/fd-abduco")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path), "fd-abduco is not built")
        let daemon = SessionDaemon(directory: root, bundledBinary: binary), control = PosixDaemonControl(daemon: daemon)
        let id = UUID()
        defer {
            control.terminate(id)
            try? FileManager.default.removeItem(at: root)
        }
        let start = Process()
        start.executableURL = binary
        start.arguments = ["-n", daemon.socketPath(for: id), "/bin/sh", "-c", "/bin/bash -c 'exec -a claude /bin/sleep 60'; exec /bin/sh"]
        try start.run()
        start.waitUntilExit()
        watch = AgentProcessWatch(sources: .live(daemon: daemon, control: control, inspector: ProcessTree(), cache: ArgvZeroCache()),
                                  tab: { _ in .init(agent: .claude, adopted: false) }, now: { [unowned self] in self.at })

        func claude() -> pid_t? {
            control.daemonPID(id).flatMap { root in
                ProcessTree().descendants(of: root).map(\.pid).first { ProcessArguments.argv0(of: $0) == "claude" }
            }
        }
        for _ in 0..<200 where claude() == nil { try await Task.sleep(for: .milliseconds(25)) }
        let agent = try XCTUnwrap(claude())
        let running = await ended(id)
        XCTAssertFalse(running)
        kill(agent, SIGSTOP)
        let asleep = await ended(id)
        XCTAssertFalse(asleep, "a stopped process has not ended")
        kill(agent, SIGKILL)
        var over = false
        for _ in 0..<100 where !over {
            try await Task.sleep(for: .milliseconds(50))
            over = await ended(id)
        }
        XCTAssertTrue(over)
    }
}
