#if DEBUG
import FleetKit
import Foundation
import IntakeKit

/// `-FlightControlFixtureBackend <dir>` — Debug builds only, and only with
/// `-FlightDeckResetState` (`FlightDeckApp`). Points `br` at the stub
/// `scripts/make-flight-control-fixture.py` built, the swarms root at its `state/`, and routing
/// and capacity at deterministic stand-ins, so SwarmUITests drives the real app with no real
/// br, account or agent. Never compiled into Release.
struct FlightControlFixtureBackend {
    let root: URL

    static func fromDefaults(_ defaults: UserDefaults = .standard) -> FlightControlFixtureBackend? {
        guard let path = defaults.string(forKey: "FlightControlFixtureBackend"), !path.isEmpty else { return nil }
        return FlightControlFixtureBackend(root: URL(fileURLWithPath: path, isDirectory: true))
    }

    var tools: FlywheelToolPaths {
        FlywheelToolPaths(br: root.appendingPathComponent("bin/br").path)
    }
    var projectPath: String { root.appendingPathComponent("project", isDirectory: true).standardizedFileURL.path }
    var swarmsRoot: URL { root.appendingPathComponent("state", isDirectory: true) }

    private struct Table: Decodable {
        // `harness` is the key `scripts/make-flight-control-fixture.py` writes.
        struct Routing: Decodable { let harness: String; let model: String; let pool: String }
        let pools: [String: Int]
        let routing: Routing
    }

    /// Answers the stub agents' edits from `store`'s file locks, for as long as it lives. A real agent's
    /// hook asks over the control socket, which a reset run never opens. A stub writes the file's path to
    /// `edits/<its name>`, and reads the status, then the agent's message, from `edits/<its name>.reply`.
    @MainActor
    func answerEdits(in store: SessionStore) {
        Task { [weak store] in
            while await answerWaitingEdits(in: store) { try? await Task.sleep(for: .milliseconds(250)) }
        }
    }

    @MainActor
    private func answerWaitingEdits(in store: SessionStore?) async -> Bool {
        guard let store else { return false }
        let folder = root.appendingPathComponent("edits", isDirectory: true)
        for agent in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where !agent.contains(".") {
            let request = folder.appendingPathComponent(agent)
            guard let file = try? String(contentsOf: request, encoding: .utf8),
                  let tab = store.session(project: projectPath, agentName: agent) else { continue }
            try? FileManager.default.removeItem(at: request)
            let reply = await store.lockService.handle(WireLockRequest(op: WireLockRequest.Op.edit, paths: [file]), caller: .session(tab.id))
            try? "\(reply.status)\n\(reply.text ?? "")\n"
                .write(to: folder.appendingPathComponent(agent + ".reply"), atomically: true, encoding: .utf8)
        }
        return true
    }

    /// Asked for once by the app, as soon as its store is built; that is also when the stubs' edits begin to
    /// be answered.
    @MainActor
    func dependencies() -> SwarmDependencies? {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("swarm-deps.json")),
              let table = try? JSONDecoder().decode(Table.self, from: data),
              let agent = AgentID(rawValue: table.routing.harness) else { return nil }
        if let store = SessionStore.current, FileManager.default.fileExists(atPath: root.appendingPathComponent("edits").path) {
            answerEdits(in: store)
        }
        let slots = FixtureSlots(pools: table.pools)
        let router = FixtureRouter(agent: agent, model: table.routing.model,
                                   pool: PoolID(table.routing.pool))
        return SwarmDependencies(
            makeRouter: { router }, kinds: FixtureKinds(), allocator: slots, capacity: slots,
            pools: FixturePools(agent: router.agent, ids: table.pools.keys.sorted().map { PoolID($0) }))
    }
}

/// Routes every kind to one model and never spills — the UI test asserts on routing it can predict.
final class FixtureRouter: Router, @unchecked Sendable {
    let agent: AgentID, model: String, pool: PoolID
    init(agent: AgentID, model: String, pool: PoolID) { self.agent = agent; self.model = model; self.pool = pool }
    func assign(kind: TaskKind, project: URL, catalogs: AdapterCatalogs, now: Date) -> Assignment {
        Assignment(block: ExecutionBlock(kind: kind.id, agent: agent, model: model, pool: pool,
                                         source: AssignmentSource(by: .rule, ruleId: "fixture", reason: "fixture routing", at: now)))
    }
    func spill(_ block: ExecutionBlock, kind: TaskKind, project: URL, exhausted: Set<PoolID>,
               catalogs: AdapterCatalogs, now: Date) -> Assignment? { nil }
}

/// The launch sheet's Override picker offers the fixture's own pools, not `claude-default`.
struct FixturePools: PoolDirectory {
    let agent: AgentID
    let ids: [PoolID]
    func pools() -> [PoolSummary] { ids.map { PoolSummary(id: $0, agent: agent, label: $0.rawValue) } }
    func defaultPool(for agent: AgentID) -> PoolID? { agent == self.agent ? ids.first : nil }
}

final class FixtureKinds: KindRegistry, @unchecked Sendable {
    func kinds(project: URL) throws -> [TaskKind] { SeedKinds.all(createdAt: Date(timeIntervalSince1970: 1_791_136_800)) }
    func propose(_ kind: TaskKind, project: URL) throws -> TaskKind { kind }
}

/// Local slots: a pool of N accountless slots, each leased once until released, all under soft.
final class FixtureSlots: PoolAllocator, CapacityReader, @unchecked Sendable {
    private let lock = NSLock()
    private let pools: [String: Int]
    private var taken: [PoolID: Set<Int>] = [:]
    init(pools: [String: Int]) { self.pools = pools }

    private func account(_ index: Int) -> AccountRef { AccountRef(agent: .claude, id: nil, label: "local \(index)") }

    func lease(pool: PoolID) -> AccountLease? {
        lock.withLock {
            guard let count = pools[pool.rawValue], count > 0 else { return nil }
            for index in 1...count where !(taken[pool]?.contains(index) ?? false) {
                taken[pool, default: []].insert(index)
                return AccountLease(pool: pool, account: account(index))
            }
            return nil
        }
    }

    func release(_ lease: AccountLease) {
        lock.withLock {
            if let index = Int(lease.account.label.split(separator: " ").last ?? "") { taken[lease.pool]?.remove(index) }
        }
    }

    func headroom(pool: PoolID) -> [AccountHeadroom] {
        guard let count = pools[pool.rawValue], count > 0 else { return [] }
        return (1...count).map { AccountHeadroom(account: account($0), worstUtilization: 0.3, state: .underSoft, resetsAt: nil) }
    }
}
#endif
