import XCTest
import IntakeKit
@testable import FlightDeck

/// The liveness a tab's pool lease follows. Driven against real child processes, because the
/// two facts that matter are the kernel's: argv[0] (not the versioned executable name) is what
/// identifies an agent, and a SIGSTOP'd process is still running.
final class AgentProcessProbeTests: XCTestCase {
    private var children: [Process] = []

    override func tearDown() {
        for child in children where child.isRunning {
            kill(child.processIdentifier, SIGCONT)
            child.terminate()
        }
        children.removeAll()
    }

    /// `exec -a <name>` sets argv[0] without a binary of that name, which is exactly how a
    /// versioned claude looks: its file is `2.1.293`, its argv[0] is `claude`.
    private func spawn(argv0: String) throws -> Process {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/bash")
        child.arguments = ["-c", "exec -a \(argv0) /bin/sleep 30"]
        try child.run()
        children.append(child)
        // Wait for the exec to land, so argv[0] is the new one.
        let deadline = Date().addingTimeInterval(30)
        while ProcessArguments.argv0(of: child.processIdentifier) != argv0, Date() < deadline { usleep(20_000) }
        return child
    }

    func testArgvZeroIsWhatTheShellRanNotTheExecutableName() throws {
        let child = try spawn(argv0: "claude")
        XCTAssertEqual(ProcessArguments.argv0(of: child.processIdentifier), "claude")
    }

    func testAnAgentIsFoundByItsProfilesBinaryNameUnderTheRoot() throws {
        _ = try spawn(argv0: "codex")
        let probe = AgentProcessProbe()
        XCTAssertTrue(probe.isRunning(.codex, under: [getpid()]))
        XCTAssertFalse(probe.isRunning(.grok, under: [getpid()]), "another agent's binary is not this agent")
        XCTAssertFalse(probe.isRunning(.codex, under: []), "no root, nothing to find")
    }

    /// Ruling: smart sleep SIGSTOPs an idle agent and keeps the process, so it keeps its lease.
    func testASleepingAgentStillReadsRunning() throws {
        let child = try spawn(argv0: "agy")
        kill(child.processIdentifier, SIGSTOP)
        XCTAssertTrue(AgentProcessProbe().isRunning(.gemini, under: [getpid()]))
    }

    func testAnExitedAgentReadsGone() throws {
        let child = try spawn(argv0: "grok")
        child.terminate()
        child.waitUntilExit()
        XCTAssertFalse(AgentProcessProbe().isRunning(.grok, under: [getpid()]))
    }

    /// An OpenCode tab's agent is its `opencode attach` client: the shell runs `opencode`, and the
    /// client is a single process with that argv[0] (probed on opencode 1.18.34 with
    /// `opencode serve`: no child, `ps -o args` reads `opencode serve …`). The per-account
    /// `opencode serve` is spawned by Flight Deck, not under the tab, so it is never the match.
    func testAnOpenCodeTabsAttachClientIsItsAgent() throws {
        _ = try spawn(argv0: "opencode")
        XCTAssertTrue(AgentProcessProbe().isRunning(.opencode, under: [getpid()]))
        XCTAssertFalse(AgentProcessProbe().isRunning(.claude, under: [getpid()]))
    }

    // MARK: - Anything besides the agent

    private struct Tree: ProcessInspecting {
        var childrenByParent: [pid_t: Set<pid_t>]
        func children(of ppid: pid_t) -> Set<pid_t> { childrenByParent[ppid] ?? [] }
        func descendants(of pid: pid_t) -> [ProcessIdentity] { [] }
        func startTime(of pid: pid_t) -> UInt64? { nil }
        func isAlive(_ identity: ProcessIdentity) -> Bool { true }
        func pgid(of pid: pid_t) -> pid_t? { nil }
    }

    /// The daemon's child is the tab's shell, and whatever the agent starts is the agent's own.
    func testOnlyWhatTheShellRanBesidesTheAgentCounts() {
        func probe(_ tree: [pid_t: Set<pid_t>]) -> Bool {
            AgentProcessProbe(inspector: Tree(childrenByParent: tree), argv0: { [2: "-zsh", 3: "/bin/claude", 4: "node", 5: "npm"][$0] })
                .runsMore(than: .claude, under: 1)
        }
        XCTAssertFalse(probe([:]))
        XCTAssertFalse(probe([1: [2]]), "a bare shell")
        XCTAssertFalse(probe([1: [2], 2: [3], 3: [4]]), "the agent and its own server")
        XCTAssertFalse(probe([1: [3], 3: [4]]), "a shell that became the agent")
        XCTAssertTrue(probe([1: [2], 2: [5]]))
        XCTAssertTrue(probe([1: [2], 2: [3, 5]]), "beside the agent")
    }
}
