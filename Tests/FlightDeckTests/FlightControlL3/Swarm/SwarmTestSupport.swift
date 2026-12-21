import Foundation
import IntakeKit
@testable import FlightDeck

/// One ordered log shared by the L3-S fakes, so a test can assert the ORDER of side effects
/// across the backend and the launcher — "release" before "reset" is a Review Focus item.
@MainActor
final class SwarmCallLog {
    private(set) var entries: [String] = []
    func add(_ entry: String) { entries.append(entry) }
    func index(of entry: String) -> Int? { entries.firstIndex(of: entry) }
}

/// br as a scripted table. A successful claim takes the task out of `ready`, as br does.
@MainActor
final class FakeSwarmBackend: SwarmBackend {
    let log: SwarmCallLog
    var ready: [ReadyTask] = []
    var readyFails = false
    /// Whether the batched status read (`taskStatuses`) answers nil.
    var statusListFails = false
    /// Tasks whose `writeBlock` fails (and records nothing).
    var writeFails: Set<String> = []
    var claimResults: [String: ClaimOutcome] = [:]
    /// Runs inside `claim`, `taskDetail`, `returnToOpen` and `comment`, before anything else, with
    /// "claim <id>", "detail <id>", "open <id>" or "comment <id>": a test can act across the await.
    var during: ((String) async -> Void)?
    /// Runs inside `claim`, before its outcome is returned, so a test can stop the swarm mid-claim.
    var onClaim: ((String) -> Void)?
    /// Runs inside `status`, before the reading is returned. Async so a test can run a whole
    /// tick inside another path's await, which is how two controller paths interleave live.
    var onStatus: ((String) async -> Void)?
    var statuses: [String: TaskStatusReading] = [:]
    /// Tasks whose `returnToOpen` fails (leaving the status untouched) until the test clears them.
    var returnToOpenFails: Set<String> = []
    var details: [String: TaskDetail] = [:]
    /// Tasks whose `setEstimate` fails (and records nothing).
    var estimateFails: Set<String> = []
    struct ClaimCall: Equatable { let task: String; let actor: String }
    struct WriteCall: Equatable { let task: String; let block: ExecutionBlock }
    private(set) var readyCalls = 0
    private(set) var statusCalls = 0
    private(set) var statusListCalls = 0
    private(set) var openNeedsCalls = 0
    private(set) var claims: [ClaimCall] = []
    private(set) var returned: [String] = []
    private(set) var written: [WriteCall] = []
    private(set) var estimates: [(String, Int)] = []
    /// Need beads `openNeeds` lists; a created need is not added (a test scripts what br holds).
    var needs: [OpenNeed] = []
    var createNeedFails = false
    var depFails = false
    var commentFails = false
    /// Runs inside `createNeed`, before it answers, so a test can act while a release is mid-flight.
    var onCreateNeed: (() async -> Void)?
    /// Runs inside `returnToOpen`, before it answers.
    var onReturnToOpen: ((String) -> Void)?
    var dirty: [String] = []
    struct CreatedNeed: Equatable { let id: String; let title: String; let description: String; let need: Need }
    struct DepCall: Equatable { let dependent: String; let dependency: String }
    private(set) var createdNeeds: [CreatedNeed] = []
    private(set) var deps: [DepCall] = []
    private(set) var comments: [(id: String, text: String)] = []

    /// As br does: every write to a task moves its revision, and one that goes back is ready again.
    var isLikeBr = false
    private(set) var writes: [String: Int] = [:]
    private var rows: [String: ReadyTask] = [:]
    /// Someone, or the fake itself, writes to a task.
    func write(_ id: String) { writes[id, default: 0] += 1 }
    private func revision(_ id: String) -> String? { isLikeBr ? "\(writes[id, default: 0])" : nil }
    /// Runs inside `readyTasks`, after br's answer is settled and before it is returned.
    var duringReady: (() async -> Void)?

    init(log: SwarmCallLog) { self.log = log }

    func readyTasks(project: URL) async -> Result<[ReadyTask], SwarmBackendError> {
        readyCalls += 1
        var ready = ready
        if isLikeBr { for i in ready.indices { ready[i].revision = revision(ready[i].id) } }
        await duringReady?()
        return readyFails ? .failure(SwarmBackendError(message: "br ready failed")) : .success(ready)
    }
    func taskDetail(_ id: String, project: URL) async -> TaskDetail? {
        await during?("detail \(id)")
        return details[id]
    }
    func status(_ id: String, project: URL) async -> TaskStatusReading? {
        statusCalls += 1
        await onStatus?(id)
        guard isLikeBr, var reading = statuses[id] else { return statuses[id] }
        reading.revision = revision(id)
        return reading
    }
    /// The batched read: every scripted status, by id.
    func taskStatuses(project: URL) async -> [String: String]? {
        statusListCalls += 1
        return statusListFails ? nil : statuses.mapValues(\.status)
    }
    /// Task → what it depends on; `dependencyFails` answers nil.
    var dependsOn: [String: [String]] = [:]
    var dependencyFails = false
    /// How often br was asked.
    private(set) var dependencyAsks = 0
    func dependencies(of id: String, project: URL) async -> [String]? { dependencyAsks += 1; return dependencyFails ? nil : dependsOn[id] ?? [] }
    func claim(_ id: String, actor: String, project: URL) async -> ClaimOutcome {
        await during?("claim \(id)")
        claims.append(ClaimCall(task: id, actor: actor)); log.add("claim \(id) \(actor)")
        onClaim?(id)
        let outcome = claimResults[id] ?? .claimed
        if outcome == .claimed {
            statuses[id] = TaskStatusReading(status: "in_progress", assignee: actor)
            write(id)
            rows[id] = ready.first { $0.id == id }
            ready.removeAll { $0.id == id }
        }
        return outcome
    }
    func returnToOpen(_ id: String, project: URL) async -> Bool {
        await during?("open \(id)")
        onReturnToOpen?(id)
        if returnToOpenFails.contains(id) { return false }
        returned.append(id); log.add("open \(id)")
        statuses[id] = TaskStatusReading(status: "open", assignee: nil)
        write(id)
        if isLikeBr, let row = rows[id], !ready.contains(where: { $0.id == id }) { ready.insert(row, at: 0) }
        return true
    }
    func writeBlock(_ block: ExecutionBlock, task: String, existingContext: String?, project: URL) async -> Bool {
        if writeFails.contains(task) { return false }
        written.append(WriteCall(task: task, block: block)); return true
    }
    func setEstimate(_ id: String, minutes: Int, project: URL) async -> Bool {
        if estimateFails.contains(id) { return false }
        estimates.append((id, minutes)); return true
    }
    /// Runs inside `openNeeds`, before it answers.
    var onOpenNeeds: (() async -> Void)?
    func openNeeds(project: URL) async -> [OpenNeed] {
        openNeedsCalls += 1
        await onOpenNeeds?()
        return needs
    }
    private(set) var needKeys: [String: String] = [:]
    func createNeed(title: String, description: String, need: Need, key: String?, project: URL) async -> String? {
        await onCreateNeed?()
        if createNeedFails { return nil }
        if let known = key.flatMap({ needKeys[$0] }) { return known }
        if let key { needKeys[key] = "need-\(createdNeeds.count + 1)" }
        let id = "need-\(createdNeeds.count + 1)"
        createdNeeds.append(CreatedNeed(id: id, title: title, description: description, need: need)); log.add("create-need \(id)")
        return id
    }
    func addDependency(_ dependent: String, on dependency: String, project: URL) async -> Bool {
        if depFails { return false }
        deps.append(DepCall(dependent: dependent, dependency: dependency)); log.add("dep \(dependent) \(dependency)")
        return true
    }
    func comment(_ id: String, _ text: String, project: URL) async -> Bool {
        await during?("comment \(id)")
        if commentFails { return false }
        write(id)
        comments.append((id, text)); log.add("comment \(id)"); return true
    }
    /// The checkouts `dirtyPaths` was asked about.
    private(set) var dirtyAsked: [String] = []
    func dirtyPaths(project: URL) async -> [String] { dirtyAsked.append(project.path); return dirty }

    struct CreatedTask: Equatable { let id: String; let title: String; let description: String; let intake: UUID; let key: String }
    private(set) var reopened: [(id: String, comment: String)] = []
    private(set) var createdTasks: [CreatedTask] = []
    var reopenFails: Set<String> = []
    var createTaskFails = false
    private(set) var createTaskCalls = 0
    var blocks: [String: ExecutionBlock] = [:]
    /// Runs after a task was reopened or made, so a rig can keep its graph in step.
    var onOpened: ((String) -> Void)?
    func reopen(_ id: String, comment: String, project: URL) async -> Bool {
        if reopenFails.contains(id) { return false }
        reopened.append((id, comment)); log.add("reopen \(id)")
        statuses[id] = TaskStatusReading(status: "open", assignee: nil)
        write(id)
        onOpened?(id)
        return true
    }
    func createTask(title: String, description: String, block: ExecutionBlock, intake: UUID, key: String, project: URL) async -> String? {
        createTaskCalls += 1
        if createTaskFails { return nil }
        if let known = createdTasks.first(where: { $0.intake == intake && $0.key == key }) { return known.id }
        let id = "made-\(createdTasks.count + 1)"
        createdTasks.append(CreatedTask(id: id, title: title, description: description, intake: intake, key: key)); log.add("create-task \(id)")
        statuses[id] = TaskStatusReading(status: "open", assignee: nil)
        onOpened?(id)
        return id
    }
    func block(of id: String, project: URL) async -> ExecutionBlock? { blocks[id] ?? SwarmFixtures.block() }
}

/// The spawner as a script. With nothing scripted, a creation succeeds as `Agent<n>`.
@MainActor
final class FakeSwarmAgentLauncher: SwarmAgentLauncher {
    let log: SwarmCallLog
    var createResults: [Result<SessionRef, SpawnError>] = []
    var deliverFailures: [UUID: SpawnError] = [:]
    var resetResults: [UUID: Bool] = [:]
    /// Agents of a kind that cannot be reset.
    var cannotReset: Set<UUID> = []
    var onCreate: ((SessionRef) -> Void)?
    /// Runs at the start of every `createAgent`, success or not.
    var onCreateAttempt: (() -> Void)?
    /// Runs inside `resetContext`, before its result is returned.
    var onReset: (() -> Void)?
    /// The same, with time for other things to happen.
    var duringReset: (() async -> Void)?
    /// Runs inside `deliver`, before its result is returned.
    var onDeliver: (() -> Void)?
    /// The same, with time for the agent to do something: the prompt is typed before `deliver` returns.
    var duringDeliver: ((UUID) async -> Void)?
    /// Structs rather than tuples so tests can map them with key paths.
    struct CreateCall { let task: String; let block: ExecutionBlock; let lease: AccountLease?; let lane: LaneRef? }
    struct DeliverCall { let session: UUID; let prompt: String }
    private(set) var created: [CreateCall] = []
    private(set) var delivered: [DeliverCall] = []
    private(set) var resets: [UUID] = []
    private(set) var discarded: [UUID] = []
    func close(_ session: UUID) { discarded.append(session) }
    private var names: [UUID: String] = [:]

    init(log: SwarmCallLog) { self.log = log }

    /// A session the test placed in the record itself, so the log can name it.
    func register(_ ref: SessionRef) { names[ref.id] = ref.agentName }
    func name(_ id: UUID) -> String { names[id] ?? "?" }

    func createAgent(task: TaskRef, block: ExecutionBlock, lease: AccountLease?) async -> Result<SessionRef, SpawnError> {
        created.append(CreateCall(task: task.id, block: block, lease: lease, lane: task.lane))
        onCreateAttempt?()
        let result = createResults.isEmpty
            ? .success(SessionRef(id: UUID(), agentName: "Agent\(created.count)"))
            : createResults.removeFirst()
        if case .success(let ref) = result {
            register(ref); onCreate?(ref); log.add("create \(task.id) \(ref.agentName ?? "?")")
        } else {
            log.add("create-failed \(task.id)")
        }
        return result
    }
    func deliver(_ prompt: String, to session: UUID) async -> Result<Void, SpawnError> {
        delivered.append(DeliverCall(session: session, prompt: prompt)); log.add("prompt \(name(session))")
        onDeliver?()
        await duringDeliver?(session)
        if let error = deliverFailures[session] { return .failure(error) }
        return .success(())
    }
    func canReset(_ session: UUID) -> Bool { !cannotReset.contains(session) }
    func resetContext(_ session: UUID) async -> ResetOutcome {
        resets.append(session); log.add("reset \(name(session))")
        onReset?()
        await duringReset?()
        if cannotReset.contains(session) { return .unsupported }
        return resetResults[session] ?? true ? .done : .failed
    }
}

@MainActor
final class FakeSwarmHost: SwarmHost {
    let log: SwarmCallLog
    var existing: Set<UUID> = []
    var busy: Set<UUID> = []
    var atDialog: Set<UUID> = []
    var activity: [UUID: Date] = [:]
    var agentsByProject: [String: [(session: UUID, agentName: String)]] = [:]
    private(set) var woken: [UUID] = []
    init(log: SwarmCallLog) { self.log = log }
    func sessionExists(_ id: UUID) -> Bool { existing.contains(id) }
    /// Tabs that show neither idle nor busy.
    var statusless: Set<UUID> = []
    func isAgentIdle(_ id: UUID) -> Bool { existing.contains(id) && !busy.contains(id) && !statusless.contains(id) && !atDialog.contains(id) }
    func isAgentWorking(_ id: UUID) -> Bool { existing.contains(id) && busy.contains(id) }
    var ended: Set<UUID> = []
    var unreachable: Set<UUID> = []
    /// Tabs that ask whether to trust their folder.
    var askTrust: Set<UUID> = []
    /// Tabs of a lane that no swarm's record names, by worktree.
    var laneTabs: [String: [UUID]] = [:]
    func tabs(inLane worktree: String) -> [UUID] { laneTabs[worktree] ?? [] }
    func knowsActivity(_ id: UUID) -> Bool { !statusless.contains(id) }
    func waitsForFolderTrust(_ id: UUID) -> Bool { askTrust.contains(id) }
    private(set) var askedEnded: [UUID] = []
    func agentProcessEnded(_ id: UUID) -> Bool { askedEnded.append(id); return ended.contains(id) }
    func canReach(_ id: UUID) -> Bool { !unreachable.contains(id) }
    func wakeIfAsleep(_ id: UUID) { woken.append(id); log.add("wake") }
    private(set) var told: [(session: UUID, text: String)] = []
    /// Tabs that may not be told anything now.
    var untellable: Set<UUID> = []
    var tellFails = false
    /// Runs inside `tellAgent`.
    var duringTell: (() async -> Void)?
    func canTell(_ id: UUID) async -> Bool { !untellable.contains(id) }
    /// The conversation a tab is in, when it is not its first.
    var conversations: [UUID: UUID] = [:]
    func conversation(_ id: UUID) -> UUID? { conversations[id] ?? id }
    func tellAgent(_ id: UUID, _ text: String) async -> Bool {
        told.append((id, text))
        log.add("tell")
        await duringTell?()
        return !tellFails
    }
    private(set) var alerts: [(session: UUID, title: String, body: String)] = []
    func alert(_ id: UUID, project: String, title: String, body: String) { alerts.append((id, title, body)) }
    func lastActiveAt(for id: UUID) -> Date? { activity[id] }
    func flywheelAgents(inProject project: String) -> [(session: UUID, agentName: String)] { agentsByProject[project] ?? [] }
}

/// The file locks as the swarm asks of them. Each call is logged: "free <session>", "free task <id>
/// <project>", "carry <old> <new>".
@MainActor
final class FakeSwarmLocks: SwarmLocks {
    let log: SwarmCallLog
    var held: [UUID: [String]] = [:]
    private(set) var carried: [(from: UUID, to: LockHolder)] = []
    init(log: SwarmCallLog) { self.log = log }
    func releaseAll(session: UUID, reason: String) { held[session] = nil; log.add("free \(session)") }
    func releaseAll(task: String, project: String, reason: String) { log.add("free task \(task) \(project)") }
    func paths(heldBy session: UUID) -> [String] { held[session] ?? [] }
    func carry(from old: UUID, to holder: LockHolder) { carried.append((old, holder)); log.add("carry \(old) \(holder.session)") }
    var freed: [String] { log.entries.filter { $0.hasPrefix("free ") } }
}

enum SwarmFixtures {
    static let at = Date(timeIntervalSince1970: 1_790_000_000)
    static let project = "/tmp/swarm-project"

    static func block(_ pool: PoolID = "codex-subs", model: String = "gpt-6-sol", kind: KindID = "tests",
                      pinned: Bool = false, agent: AgentID = .codex) -> ExecutionBlock {
        ExecutionBlock(kind: kind, agent: agent, model: model, pool: pool,
                       source: AssignmentSource(by: pinned ? .manual : .rule, reason: "fixture", at: at), pinned: pinned)
    }

    static func task(_ id: String, _ block: ExecutionBlock?, title: String? = nil) -> ReadyTask {
        ReadyTask(id: id, title: title ?? "Task \(id)", priority: 2, rank: nil,
                  agentContext: block.flatMap { try? ExecutionBlockCodec.encode($0, into: nil) })
    }

    static func lease(_ pool: PoolID, _ label: String, agent: AgentID = .codex) -> AccountLease {
        AccountLease(pool: pool, account: AccountRef(agent: agent, id: UUID(), label: label))
    }
}

/// Everything a controller needs, wired to fakes, with a settable clock.
@MainActor
final class SwarmRig {
    let log = SwarmCallLog()
    let backend: FakeSwarmBackend
    let launcher: FakeSwarmAgentLauncher
    let host: FakeSwarmHost
    let locks: FakeSwarmLocks
    let router = FakeRouter()
    let kinds = FakeKindRegistry()
    let allocator = FakePoolAllocator()
    let capacity = FakeCapacityReader()
    let store: SwarmStore
    var now = SwarmFixtures.at
    var catalogs = AdapterCatalogs([])
    /// The pools Settings defines, for the deleted-pool check; nil skips it.
    var pools: (any PoolDirectory)?
    /// Tasks a hand-off is moving right now.
    var inHandoff: Set<String> = []
    var resetPatience = SwarmTiming.resetPatience
    /// Agents that said BLOCKED:.
    var blocked: Set<UUID> = []
    /// Agents that said WAITING:.
    var waiting: Set<UUID> = []
    /// What each agent's transcript says; `.notStarted` unless scripted.
    var evidence: [UUID: TurnEvidence] = [:]
    var mayStart = true
    /// Runs when the controller asks for catalogs, so a test can act inside `plan`'s await.
    var onCatalogs: (() -> Void)?
    var projectURL: URL { URL(fileURLWithPath: SwarmFixtures.project, isDirectory: true) }

    init() {
        backend = FakeSwarmBackend(log: log)
        launcher = FakeSwarmAgentLauncher(log: log)
        host = FakeSwarmHost(log: log)
        locks = FakeSwarmLocks(log: log)
        store = SwarmStore(root: FileManager.default.temporaryDirectory.appendingPathComponent("swarm-rig-\(UUID().uuidString)"))
        kinds.byProject[projectURL] = SeedKinds.all(createdAt: SwarmFixtures.at)
        launcher.onCreate = { [host] ref in host.existing.insert(ref.id) }
    }

    var deps: SwarmController.Dependencies {
        let catalogs = self.catalogs
        return .init(backend: backend, launcher: launcher, host: host, makeRouter: { [router] in router }, kinds: kinds,
                     allocator: allocator, capacity: capacity,
                     catalogs: { [weak self] in self?.onCatalogs?(); return catalogs }, pools: pools,
                     inHandoff: { [weak self] in self?.inHandoff.contains($0) ?? false },
                     locks: { [locks] in locks }, resetPatience: resetPatience,
                     waitsOnPerson: { [weak self] in self?.blocked.contains($0) ?? false },
                     turnEvidence: { [weak self] id, _ in self?.evidence[id] ?? .notStarted },
                     waitsOnWork: { [weak self] in self?.waiting.contains($0) ?? false },
                     mayStart: { [weak self] in self?.mayStart ?? true })
    }

    @discardableResult
    func leases(_ pool: PoolID, _ count: Int) -> [AccountLease] {
        let made = (1...count).map { SwarmFixtures.lease(pool, "Acct \($0)") }
        allocator.leases[pool, default: []] += made
        return made
    }

    func record(cap: Int = 3, poolCaps: [String: Int] = [:], filter: SwarmFilter = .allReady,
                state: SwarmState = .running, agents: [SwarmAgentRecord] = []) -> SwarmRecord {
        SwarmRecord(id: UUID(), project: SwarmFixtures.project, cap: cap, poolCaps: poolCaps, filter: filter,
                    state: state, agents: agents, createdAt: SwarmFixtures.at)
    }

    func controller(_ record: SwarmRecord) -> SwarmController {
        SwarmController(record: record, store: store, deps: deps, now: { [unowned self] in self.now })
    }

    /// An agent already in the swarm whose tab exists.
    func agent(_ name: String, block: ExecutionBlock = SwarmFixtures.block(), lease: AccountLease? = nil,
               state: SwarmAgentState = .idle, task: String? = nil) -> SwarmAgentRecord {
        let id = UUID()
        host.existing.insert(id)
        launcher.register(SessionRef(id: id, agentName: name))
        return SwarmAgentRecord(session: id, agentName: name, block: block, lease: lease, task: task,
                                state: state, stateSince: SwarmFixtures.at)
    }

    /// One tick plus every launch it started.
    func run(_ controller: SwarmController) async {
        await controller.tick()
        await controller.settle()
    }
}

extension SwarmController {
    /// The watcher's report, as `SwarmService` passes it on.
    func taskSetChanged(inProgress: Set<String>) async {
        deps.inProgress.take(inProgress)
        await taskSetChanged()
    }
}

extension SwarmService {
    /// The project's newest live swarm, else its newest record: the one swarm a single-swarm test runs.
    func newestRecord(project: String) -> SwarmRecord? {
        liveRecords(forProject: project).last ?? records(forProject: project).last
    }

    /// `summary(swarm:)` of `newestRecord(project:)`.
    func headerSummary(project: String, eta: (UUID) -> ETASnapshot? = { _ in nil }) -> SwarmHeaderSummary? {
        newestRecord(project: project).flatMap { summary(swarm: $0.id, eta: eta) }
    }
}
