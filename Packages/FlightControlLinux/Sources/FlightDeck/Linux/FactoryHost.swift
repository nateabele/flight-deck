import Foundation
import IntakeKit

/// The swarm's agents on a server. In the app an agent is a tab; here it is a name, and a job in the mailbox while
/// it works. Each job is a new conversation, so no agent is ever reset or used twice.
@MainActor
final class FactoryHost: SwarmHost, SwarmAgentLauncher {
    let mailbox: Mailbox
    var gate: () -> String? = { nil }
    /// The prompt for a task, and who asks for it.
    var prompt: (_ task: String, _ session: UUID) async -> Mailbox.Job? = { _, _ in nil }
    /// A new agent for a lane.
    var newAgent: (_ worktree: String) -> FactoryState.Agent = { _ in fatalError("not wired") }
    var agents: () -> [FactoryState.Agent] = { [] }
    var tell: (_ title: String, _ body: String) -> Void = { _, _ in }

    /// The open and taken jobs, read once a beat: the swarm asks for each agent many times.
    private(set) var working: [UUID: Mailbox.Job] = [:]
    private var lastActive: [UUID: Date] = [:]
    private var closed: Set<UUID> = []

    init(mailbox: Mailbox) { self.mailbox = mailbox; refresh() }

    func refresh() {
        // A finished job counts until its task is closed in br: until then its agent is not free.
        let jobs = mailbox.jobs(.open) + mailbox.jobs(.taken) + mailbox.jobs(.finished)
        working = Dictionary(jobs.compactMap { job in job.session.map { ($0, job) } }, uniquingKeysWith: { $1 })
        for (session, job) in working where job.takenAt != nil { lastActive[session] = mailbox.lastSign(job) ?? job.takenAt }
    }

    // MARK: SwarmAgentLauncher

    func createAgent(task: TaskRef, block: ExecutionBlock, lease: AccountLease?) async -> Result<SessionRef, SpawnError> {
        let agent = newAgent(task.lane?.worktree ?? task.project.path)
        return .success(SessionRef(id: agent.id, agentName: agent.name))
    }

    func deliver(_ text: String, to session: UUID) async -> Result<Void, SpawnError> {
        guard let task = Self.task(in: text) else { return .failure(.launchFailed("the prompt names no task")) }
        guard var job = await prompt(task, session) else { return .failure(.launchFailed("br could not show \(task)")) }
        job.gate = gate()
        do { try mailbox.post(job) } catch { return .failure(.launchFailed("the mailbox cannot be written: \(error)")) }
        working[session] = job
        return .success(())
    }

    /// The task that a swarm's prompt is about: `TaskPrompt` begins with it.
    static func task(in prompt: String) -> String? {
        prompt.wholeMatch(of: #/(?s)\s*Your task is (\S+): .*/#).map { String($0.1) }
    }

    func canReset(_ session: UUID) -> Bool { false }
    func resetContext(_ session: UUID) async -> ResetOutcome { .unsupported }
    func close(_ session: UUID) {
        closed.insert(session)
        mailbox.withdraw { $0.session == session }
        working[session] = nil
    }

    // MARK: SwarmHost

    func sessionExists(_ id: UUID) -> Bool { !closed.contains(id) && agents().contains { $0.id == id } }
    func isAgentIdle(_ id: UUID) -> Bool { working[id] == nil }
    func isAgentWorking(_ id: UUID) -> Bool { working[id] != nil }
    /// Never: a job whose worker went silent goes to the next worker, under the same agent.
    func agentProcessEnded(_ id: UUID) -> Bool { false }
    func waitsForFolderTrust(_ id: UUID) -> Bool { false }
    func tabs(inLane worktree: String) -> [UUID] { working.keys.filter { id in agents().contains { $0.id == id && $0.worktree == worktree } } }
    func knowsActivity(_ id: UUID) -> Bool { true }
    func canReach(_ id: UUID) -> Bool { true }
    func wakeIfAsleep(_ id: UUID) {}
    func canTell(_ id: UUID) async -> Bool { working[id] != nil }
    func conversation(_ id: UUID) -> UUID? { nil }
    func tellAgent(_ id: UUID, _ text: String) async -> Bool { mailbox.note(text, session: id) }
    func alert(_ id: UUID, project: String, title: String, body: String) { tell(title, body) }
    func lastActiveAt(for id: UUID) -> Date? { lastActive[id] }
    func flywheelAgents(inProject project: String) -> [(session: UUID, agentName: String)] { agents().filter { working[$0.id] != nil }.map { ($0.id, $0.name) } }
}

/// Every pool has room: the number of lanes is the only limit, and a worker's account is its own business.
struct FactoryCapacity: PoolAllocator, CapacityReader, PoolDirectory {
    func lease(pool: PoolID) -> AccountLease? { AccountLease(pool: pool, account: AccountRef(agent: .claude, id: nil, label: "worker")) }
    func release(_ lease: AccountLease) {}
    func headroom(pool: PoolID) -> [AccountHeadroom] { [] }
    func pools() -> [PoolSummary] { DefaultPoolDirectory(agents: AgentID.allCases).pools() }
    func defaultPool(for agent: AgentID) -> PoolID? { DefaultPoolDirectory(agents: AgentID.allCases).defaultPool(for: agent) }
}

/// Nothing is routed here: each task has its execution block from the release, or gets the one the factory was
/// started with, and no pool is ever full.
struct FactoryRouter: Router {
    var block: @Sendable (KindID, Date) -> ExecutionBlock
    func assign(kind: TaskKind, project: URL, catalogs: AdapterCatalogs, now: Date) -> Assignment { Assignment(block: block(kind.id, now)) }
    func spill(_ block: ExecutionBlock, kind: TaskKind, project: URL, exhausted: Set<PoolID>, catalogs: AdapterCatalogs, now: Date) -> Assignment? { nil }
}
