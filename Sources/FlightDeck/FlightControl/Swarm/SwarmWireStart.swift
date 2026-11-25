import FleetKit
import Foundation
import IntakeKit

/// `swarm.start` and `swarm.options` (`SwarmControlWire.swift`): the launch sheet, driven without a
/// window. It runs the sheet's own `LaunchSheetModel` (`load`, then `launch`), so the routing it
/// shows, the routing it writes back, the defaults it opens with and the refusals Launch makes are
/// the sheet's and cannot drift from it.
@MainActor
final class SwarmWireStarter {
    private let service: SwarmService
    private let intake: (UUID) -> Intake?
    /// Called with the intake a swarm ran for, as the sheet's `onLaunched` is.
    private let onLaunched: (UUID, SwarmRecord) -> Void
    /// Tokens already started, newest last: a repeat is acked without a second swarm (a retry after
    /// a lost ack). Only a launched swarm burns its token, so a refusal can be retried corrected.
    /// A token is one project's: the same token for another project is another start.
    private var started: [Key] = []
    /// Starts still loading, so a retry that arrives meanwhile gets that start's answer, not `already_running`.
    private var inFlight: [Key: Task<String?, Never>] = [:]
    private static let maxRememberedTokens = 16

    private struct Key: Hashable {
        let project: String
        let token: UUID
    }

    init(service: SwarmService, intake: @escaping (UUID) -> Intake?, onLaunched: @escaping (UUID, SwarmRecord) -> Void) {
        self.service = service; self.intake = intake; self.onLaunched = onLaunched
    }

    /// The refusal code, or nil once the swarm is running (or `token` already started one).
    func start(project: String, token: UUID, intake intakeID: UUID?, cap: Int?, poolCaps: [String: Int]?) async -> String? {
        let key = Key(project: project, token: token)
        if started.contains(key) { return nil }
        if let running = inFlight[key] { return await running.value }
        let task = Task { await self.launch(key, intake: intakeID, cap: cap, poolCaps: poolCaps) }
        inFlight[key] = task
        let answer = await task.value
        inFlight[key] = nil
        return answer
    }

    private func launch(_ key: Key, intake intakeID: UUID?, cap: Int?, poolCaps: [String: Int]?) async -> String? {
        let project = key.project
        let poolCaps = poolCaps ?? [:]
        guard cap.map(LaunchSheetModel.capRange.contains) ?? true,
              poolCaps.values.allSatisfy(LaunchSheetModel.capRange.contains) else { return "bad_option" }
        let filter: SwarmFilter
        switch resolveFilter(project: project, intake: intakeID) {
        case .failure(let refusal): return refusal.code
        case .success(let resolved): filter = resolved
        }
        guard let deps = service.dependencies else { return "not_ready" }
        let known = Set(deps.pools.pools().map(\.id.rawValue))
        guard poolCaps.keys.allSatisfy(known.contains) else { return "bad_option" }
        guard service.liveRecord(forProject: project) == nil else { return "already_running" }

        let model = sheet(project: project, filter: filter)
        await model.load()
        if model.error != nil { return "tasks_unreadable" }
        guard model.rows.contains(where: { $0.unroutable == nil }) else { return "no_tasks" }
        // The sheet's steppers: left alone they hold what the sheet opened with.
        if let cap { model.cap = cap }
        for (pool, value) in poolCaps { model.poolCaps[pool] = value }
        guard let record = await model.launch() else {
            return model.existing != nil ? "already_running" : "launch_failed"
        }
        started.append(key)
        if started.count > Self.maxRememberedTokens { started.removeFirst(started.count - Self.maxRememberedTokens) }
        if let intakeID { onLaunched(intakeID, record) }
        return nil
    }

    /// What the sheet offers, with its defaults. Never refuses: a project that cannot launch says why
    /// in `error` and `existing`, which is what a person asking wants to read.
    func options(project: String, intake intakeID: UUID?) async -> WireSwarmOptions {
        let filter = (try? resolveFilter(project: project, intake: intakeID).get()) ?? .allReady
        let model = sheet(project: project, filter: filter)
        await model.load()
        let deps = service.dependencies
        // The catalogs the sheet's own `load` reads.
        let registry = service.registry
        let catalogs = await (deps?.catalogs ?? { await registry.catalogs(enabled: Set(registry.agents)) })()
        return WireSwarmOptions(
            defaultCap: model.cap, minCap: LaunchSheetModel.capRange.lowerBound, maxCap: LaunchSheetModel.capRange.upperBound,
            poolCaps: model.poolCaps,
            agents: model.agents.map { agent in
                let catalog = catalogs.byAgent[agent]
                return WireLaunchAgent(agent: agent.rawValue, models: catalog?.models.map(\.id) ?? [],
                                      defaultModel: catalog?.defaultModel)
            },
            pools: (deps?.pools.pools() ?? []).map { WireLaunchPool(id: $0.id.rawValue, label: $0.label, agent: $0.agent.rawValue) },
            tasks: model.rows.map {
                WireLaunchTask(id: $0.id, title: $0.title, routing: $0.block == nil ? nil : $0.summary, unroutable: $0.unroutable)
            },
            existing: model.existing?.state.rawValue, error: model.error)
    }

    struct Refusal: Error { let code: String }

    /// An intake's launch runs its released tasks (the sheet's "Run Tasks…"); none runs every ready task.
    private func resolveFilter(project: String, intake intakeID: UUID?) -> Result<SwarmFilter, Refusal> {
        guard let intakeID else { return .success(.allReady) }
        guard let found = intake(intakeID),
              SwarmService.key(found.projectPath) == SwarmService.key(project) else { return .failure(Refusal(code: "unknown_intake")) }
        guard let release = found.release else { return .failure(Refusal(code: "not_released")) }
        return .success(.intake(id: intakeID, tasks: release.idMap.values.sorted()))
    }

    private func sheet(project: String, filter: SwarmFilter) -> LaunchSheetModel {
        LaunchSheetModel(request: SwarmLaunchRequest(project: project, filter: filter,
                                                     title: URL(fileURLWithPath: project).lastPathComponent),
                         backend: service.backend, service: service, registry: service.registry)
    }
}

extension SwarmService {
    /// The project's swarm unless it is stopped: the one that makes a second launch refuse.
    func liveRecord(forProject path: String) -> SwarmRecord? {
        record(forProject: path).flatMap { $0.state == .stopped ? nil : $0 }
    }
}
