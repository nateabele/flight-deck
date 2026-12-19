import Foundation
import IntakeKit

/// Everything the hand-off driver does to the world, behind one seam so the driver is a pure
/// state machine its tests can run against a fake.
@MainActor
protocol HandoffHost: AnyObject {
    func activity(of session: SessionRef) -> SessionActivity?
    /// Whether the tab still exists. After `.stopFailed` the old agent's lease is held until it does not.
    func sessionExists(_ session: SessionRef) -> Bool
    func isRateLimited(_ session: SessionRef) -> Bool
    /// True only when Escape was actually sent; the store refuses an idle composer or a dialog.
    @discardableResult
    func interrupt(_ session: SessionRef) -> Bool
    /// Tells the user a hand-off is waiting on them. Must return at once: the answer comes back
    /// through `HandoffDecisionSink`, never as a result here, so a slow human cannot stall the driver.
    func requestConfirmation(_ request: HandoffRequest)
    func kind(for block: ExecutionBlock, project: URL) -> TaskKind?
    func catalogs() async -> AdapterCatalogs
    /// The files the agent has locked. Nil keeps the planner's list.
    func reservedFiles(of session: SessionRef) -> [String]?
    /// The one stack that all lanes of the task's project share, while it has a lane.
    func sharedStack(for task: TaskRef) -> String?
    /// The worktrees that name the task, where the project's agents work in their own; nil elsewhere.
    func ownWorktrees(for task: TaskRef) async -> [String]?
    /// A warning, or nil when it worked.
    func reassign(task: TaskRef, to agentName: String) async -> String?
    /// The old agent's file locks become the new one's.
    func carryLocks(from old: SessionRef, to new: SessionRef, task: TaskRef)
    /// True only when the exit command was accepted for delivery (not proof the agent exited); false means it is still running.
    func stopAgent(_ session: SessionRef) async -> Bool
    func markHandedOff(_ handoff: CompletedHandoff)
    func record(_ entry: HandoffLogEntry)
    func notify(title: String, body: String, session: SessionRef)
}

/// A hand-off that finished: the new agent holds the task, and the old one was told to exit (or,
/// after `.stopFailed`, could not be told and may still run — the swarm records the new agent
/// either way, since it is the one holding the task).
/// Carries what the swarm needs to record the new agent — the block and lease it was actually
/// spawned on (a spill changes both) and the task, whose project names the swarm. Two session
/// refs alone could not: the swarm would have recorded the old agent's block and lease.
struct CompletedHandoff: Equatable {
    var old: SessionRef
    var new: SessionRef
    var task: TaskRef
    var block: ExecutionBlock
    var lease: AccountLease
    /// The account the old agent ran on, for a log line written after the fact.
    var fromAccount: AccountRef
}

/// One line of the hand-off log (L3-U §5.8): both tabs and both accounts, so "where did my
/// agent go" has an answer after the fact.
struct HandoffLogEntry: Codable, Equatable {
    enum Outcome: String, Codable { case handedOff, spawnFailed, waitingForCapacity, declined, interrupted, stopFailed, unrecorded }
    var at: Date
    var outcome: Outcome
    var task: String
    var oldSession: UUID
    var oldAgent: String
    var newSession: UUID?
    var newAgent: String?
    var fromAccount: String
    var toAccount: String?
    var detail: String?
}

/// `br update --assignee`, with the warning-not-throw shape `IntakeDelivery` uses: a hand-off that
/// already spawned its new agent must not roll back because a bookkeeping command failed — it is
/// logged and the user is told.
struct BrHandoffCommands {
    var runner: FlywheelProcessRunner = SystemFlywheelProcessRunner()
    var brPath = "br"
    static let actor = "flightdeck-handoff"

    func reassign(task: TaskRef, to agent: String) async -> String? {
        await run(brPath, ["update", task.id, "--assignee", agent, "--actor", Self.actor], cwd: task.project.path,
                  describing: "br update \(task.id) --assignee \(agent)")
    }

    private func run(_ executable: String, _ args: [String], cwd: String, describing: String) async -> String? {
        do {
            let (stdout, code) = try await runner.run(executable, args, cwd: cwd)
            guard code != 0 else { return nil }
            let first = stdout.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) ?? "(no output)"
            return "\(describing) failed (exit \(code)): \(first)"
        } catch {
            return "\(describing) failed: \(error)"
        }
    }
}

// In an extension, so the struct keeps its memberwise init.
extension BrHandoffCommands {
    init(tools: FlywheelToolPaths) { self.init(brPath: tools.br) }
}

/// The production host. The parts only the swarm knows — a task's
/// kind for spill, the catalogs, the agents' file locks, marking the old tab "handed off →",
/// where the swarm log lives — are hooks `FlightControlGraph.attach` sets; their defaults are the
/// safe answer (no spill, keep the planner's list, a log file of its own).
@MainActor
final class StoreHandoffHost: HandoffHost {
    private weak var store: SessionStore?
    private let commands: BrHandoffCommands
    private let logURL: URL

    var kindLookup: (ExecutionBlock, URL) -> TaskKind? = { _, _ in nil }
    var catalogProvider: () async -> AdapterCatalogs = { AdapterCatalogs([]) }
    var locks: () -> (any SwarmLocks)? = { nil }
    var stackLookup: (TaskRef) -> String? = { _ in nil }
    var worktreeLookup: (TaskRef) async -> [String]? = { _ in nil }
    var onHandedOff: (CompletedHandoff) -> Void = { _ in }

    init(store: SessionStore, commands: BrHandoffCommands = BrHandoffCommands(), logURL: URL = StoreHandoffHost.defaultLogURL) {
        self.store = store; self.commands = commands; self.logURL = logURL
    }

    /// Split by build like every other Flight Deck runtime file, so a debug build's hand-offs
    /// never appear in the real fleet's history.
    nonisolated static var defaultLogURL: URL { defaultLogURL(defaults: .standard) }

    /// Under `-FlightDeckResetState` (every UI test) a scratch file for this process: the real
    /// `swarm-log` would collect a test run's hand-offs, and the Observe lane would show them
    /// in the user's history. The same file every call, so the reader finds what was written.
    nonisolated static func defaultLogURL(defaults: UserDefaults) -> URL {
        if defaults.bool(forKey: "FlightDeckResetState") { return resetLogURL }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Flight Deck", isDirectory: true)
            .appendingPathComponent("swarm-log", isDirectory: true)
            .appendingPathComponent("handoffs-\(ClaudePluginLocation.buildTag).jsonl")
    }

    private nonisolated static let resetLogURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("FlightDeck-swarm-log-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent("handoffs-\(ClaudePluginLocation.buildTag).jsonl")

    func activity(of session: SessionRef) -> SessionActivity? { store?.statuses[session.id]?.activity }
    func sessionExists(_ session: SessionRef) -> Bool { store?.sessionExists(session.id) ?? false }

    func isRateLimited(_ session: SessionRef) -> Bool {
        guard let e = store?.apiErrors[session.id] else { return false }
        return RateLimitClassifier.isRateLimit(status: e.status, kind: e.kind)
    }

    func interrupt(_ session: SessionRef) -> Bool { store?.interruptTurn(session.id) ?? false }

    /// The notification is the whole job; the answer arrives through the driver's decision sink
    /// (phone `handoff.confirm` / `handoff.decline`). Nothing here answers for the user.
    func requestConfirmation(_ request: HandoffRequest) {
        notify(title: "Hand-off needs a confirmation",
               body: "\(request.oldAgent) is over its limit on \(request.fromAccount.label). Confirm or decline the hand-off of task \(request.task.id) from Flight Control on your phone; until then it stays on its account.",
               session: request.oldSession)
    }

    func kind(for block: ExecutionBlock, project: URL) -> TaskKind? { kindLookup(block, project) }
    func catalogs() async -> AdapterCatalogs { await catalogProvider() }
    func reservedFiles(of session: SessionRef) -> [String]? { locks()?.paths(heldBy: session.id) }
    func sharedStack(for task: TaskRef) -> String? { stackLookup(task) }
    func ownWorktrees(for task: TaskRef) async -> [String]? { await worktreeLookup(task) }
    func reassign(task: TaskRef, to agentName: String) async -> String? { await commands.reassign(task: task, to: agentName) }
    func carryLocks(from old: SessionRef, to new: SessionRef, task: TaskRef) {
        let name = new.agentName.flatMap { $0.isEmpty ? nil : $0 } ?? "a new agent"
        locks()?.carry(from: old.id, to: LockHolder(session: new.id, agentName: name, task: task.id, lane: task.lane?.branch ?? "main"))
    }
    func stopAgent(_ session: SessionRef) async -> Bool {
        // `.sent`/`.queued` mean the command was ACCEPTED FOR DELIVERY (a queued one goes out when
        // the composer returns), not that the agent has exited; `.duplicate` means this exact
        // command was already accepted. Every other case typed nothing, and reporting those as delivered would let the
        // driver mark the hand-off done while the old agent keeps burning the over-limit account.
        switch store?.retireAgent(session.id) {
        case .sent?, .queued?, .duplicate?: return true
        default: return false
        }
    }
    func markHandedOff(_ handoff: CompletedHandoff) { onHandedOff(handoff) }

    func record(_ entry: HandoffLogEntry) {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys]
        guard var line = try? enc.encode(entry) else { return }
        line.append(0x0A)
        try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: logURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        } else {
            try? line.write(to: logURL)
        }
    }

    func notify(title: String, body: String, session: SessionRef) {
        store?.notifier?.notify(sessionID: session.id, title: title, subtitle: "Flight Control", body: body)
    }
}
