import Darwin
import Foundation
import IntakeKit

/// Whether a tab's agent process is known to have ended (`SwarmHost.agentProcessEnded`). A yes takes
/// the agent's task two minutes later, so everything not known is a no.
///
/// A yes needs all of these:
/// - the tab's own fd-abduco daemon runs, found by its pidfile and by the socket it was started on;
/// - nothing is left in it but a shell at its prompt. Any other process may be the agent under a name
///   this does not know, or work that the agent left running;
/// - the agent was seen in that terminal in this run of the app, or the app found the terminal already
///   running (`Tab.adopted`), so nothing is about to start the agent in it;
/// - for codex and OpenCode, no process of theirs runs anywhere on this Mac. A server that all tabs
///   share runs their turns, and goes on running them when the tab's own process has ended;
/// - all of it still holds, read live, at the moment of asking.
///
/// So claude, grok and agy are judged by their tab, and codex and OpenCode only when their server has
/// gone too. A frozen (SIGSTOP) agent is still in its terminal.
///
/// `ended` answers at once from the last reading, and has the next one taken off the main thread: one
/// read of the process table for all the tabs asked about. Only a tab about to be called ended costs
/// the main thread a look, at one or two processes.
@MainActor
final class AgentProcessWatch {
    /// How old a reading may be. Its caller asks every 20 s (`LeaseKeeper.period`).
    static let freshFor: TimeInterval = 45
    /// A reading younger than this is not taken again.
    static let askAgainAfter: TimeInterval = 5

    struct Tab: Equatable {
        var agent: AgentID
        /// The app attached to a terminal that was already running, so it types no launch command.
        var adopted: Bool
    }

    /// What is read of the Mac, off the main thread.
    struct Sources: @unchecked Sendable {
        /// The tab's fd-abduco, and the socket it must have been started on.
        var daemon: (UUID) -> (pid: pid_t, socket: String)?
        var inspector: ProcessInspecting
        var argv0: (pid_t, ProcessInspecting) -> String?
        var argv: (pid_t) -> [String]?

        static func live(daemon: SessionDaemon, control: DaemonControlling, inspector: ProcessInspecting, cache: ArgvZeroCache) -> Sources {
            Sources(daemon: { id in control.daemonPID(id).map { ($0, daemon.socketPath(for: id)) } }, inspector: inspector,
                    argv0: { pid, table in cache.argv0(of: pid, in: table, read: ProcessArguments.argv0(of:)) },
                    argv: ProcessArguments.argv(of:))
        }
    }

    private struct Question: Sendable {
        var agent: AgentID
        /// Its turns run in a server, not in its tab.
        var hasServer: Bool
    }

    private enum State: Equatable, Sendable {
        case unknown
        case running(in: ProcessIdentity)
        case bareShell(in: ProcessIdentity, shells: Set<pid_t>)
    }

    private let sources: Sources
    private let tab: (UUID) -> Tab?
    private let now: () -> Date

    private var readings: [UUID: (state: State, at: Date)] = [:]
    /// Tab → the terminal (fd-abduco) its agent was last seen in.
    private var seen: [UUID: ProcessIdentity] = [:]
    private var wanted: [UUID: Question] = [:]
    private var reading: Task<Void, Never>?

    /// `tab` is nil for a tab that is closed, frozen or being moved: nothing is known of those.
    init(sources: Sources, tab: @escaping (UUID) -> Tab?, now: @escaping () -> Date = Date.init) {
        self.sources = sources; self.tab = tab; self.now = now
    }

    func ended(_ id: UUID) -> Bool {
        guard let tab = tab(id) else {
            readings[id] = nil
            seen[id] = nil
            return false
        }
        let last = readings[id], age = last.map { now().timeIntervalSince($0.at) } ?? .infinity
        if !(0..<Self.askAgainAfter).contains(age) { ask(id, tab.agent) }
        guard let last, (0..<Self.freshFor).contains(age), case .bareShell(let terminal, let shells) = last.state,
              tab.adopted || seen[id] == terminal else { return false }
        let live = sources.inspector
        return live.isAlive(terminal) && Set(live.descendants(of: terminal.pid).map(\.pid)) == shells
    }

    /// Waits for every reading asked for.
    func settle() async {
        while let reading { await reading.value }
    }

    private func ask(_ id: UUID, _ agent: AgentID) {
        wanted[id] = Question(agent: agent, hasServer: agent.needsRuntimeStart)
        guard reading == nil else { return }
        reading = Task { [weak self] in
            while let self, !self.wanted.isEmpty { await self.read() }
            self?.reading = nil
        }
    }

    private func read() async {
        let asked = wanted, sources = self.sources
        wanted = [:]
        let found = await withCheckedContinuation { done in
            SessionStore.processProbeQueue.async { done.resume(returning: Self.states(asked, sources)) }
        }
        let at = now()
        for (id, state) in found {
            guard tab(id)?.agent == asked[id]?.agent else { continue }
            readings[id] = (state, at)
            if case .running(let terminal) = state { seen[id] = terminal }
        }
        readings = readings.filter { tab($0.key) != nil }
        seen = seen.filter { tab($0.key) != nil }
    }

    // MARK: Off the main thread

    private nonisolated static func states(_ asked: [UUID: Question], _ sources: Sources) -> [UUID: State] {
        let table = sources.inspector.snapshot()
        var states: [UUID: State] = [:]
        for (id, question) in asked { states[id] = state(of: id, question, table, sources) }
        return states
    }

    private nonisolated static func state(of id: UUID, _ question: Question, _ table: ProcessInspecting, _ sources: Sources) -> State {
        // A pidfile can outlive its daemon, and the number be another process's, another tab's included.
        guard let daemon = sources.daemon(id), let start = table.startTime(of: daemon.pid),
              let argv = sources.argv(daemon.pid), argv.first?.hasSuffix("fd-abduco") == true, argv.contains(daemon.socket)
        else { return .unknown }
        let terminal = ProcessIdentity(pid: daemon.pid, procStart: start)
        let probe = AgentProcessProbe(inspector: table, argv0: { sources.argv0($0, table) })
        if probe.isRunning(question.agent, under: [daemon.pid]) { return .running(in: terminal) }
        let inside = table.descendants(of: daemon.pid).map(\.pid)
        guard !inside.isEmpty, inside.allSatisfy({ isShellAtItsPrompt(sources.argv($0)) }) else { return .unknown }
        if question.hasServer, probe.isRunning(question.agent, under: [1]) { return .unknown }
        return .bareShell(in: terminal, shells: Set(inside))
    }

    /// A shell that was given nothing to run: `fish`, `-zsh`, `/bin/bash -l`.
    private nonisolated static func isShellAtItsPrompt(_ argv: [String]?) -> Bool {
        guard let argv, let first = argv.first else { return false }
        var name = (first as NSString).lastPathComponent
        if name.hasPrefix("-") { name.removeFirst() }
        return ["sh", "bash", "zsh", "fish", "dash", "ksh", "csh", "tcsh", "nu"].contains(name)
            && argv.dropFirst().allSatisfy { $0.hasPrefix("-") }
    }
}
