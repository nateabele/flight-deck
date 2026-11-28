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
    /// The widest wave of an intake's released tasks (`IntakeService.launchPlan`), which is what auto
    /// agents-at-once is for an intake; nil when its task set is not known.
    private let waveWidth: (UUID, Set<String>) -> Int?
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

    init(service: SwarmService, intake: @escaping (UUID) -> Intake?, onLaunched: @escaping (UUID, SwarmRecord) -> Void,
         waveWidth: @escaping (UUID, Set<String>) -> Int? = { _, _ in nil }) {
        self.service = service; self.intake = intake; self.onLaunched = onLaunched; self.waveWidth = waveWidth
    }

    /// The refusal code, or nil once the swarm is running (or `token` already started one).
    /// `requireReady: false` starts a swarm even with nothing ready to claim yet, so it takes the
    /// tasks as their blockers close (a release staffing itself); the sheet and the CLI require one.
    func start(project: String, token: UUID, intake intakeID: UUID?, cap: Int?, poolCaps: [String: Int]?,
               requireReady: Bool = true) async -> String? {
        let key = Key(project: project, token: token)
        if started.contains(key) { return nil }
        if let running = inFlight[key] { return await running.value }
        let task = Task { await self.launch(key, intake: intakeID, cap: cap, poolCaps: poolCaps, requireReady: requireReady) }
        inFlight[key] = task
        let answer = await task.value
        inFlight[key] = nil
        return answer
    }

    private func launch(_ key: Key, intake intakeID: UUID?, cap: Int?, poolCaps: [String: Int]?,
                        requireReady: Bool) async -> String? {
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
        guard !requireReady || model.rows.contains(where: { $0.unroutable == nil }) else { return "no_tasks" }
        // The sheet's steppers: left alone they hold what the sheet opened with (auto, a cap not
        // named); a cap given is chosen by hand, as moving the stepper is.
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

    /// What `staffRelease` did for a released intake's tasks.
    enum ReleaseStaffing: Equatable {
        /// No swarm was live, so one now runs this intake's tasks with the sheet's defaults.
        case started
        /// The live swarm ran only another intake; it now claims these tasks too.
        case admitted
        /// The live swarm, running, claims these tasks already.
        case alreadyCovered
        /// The live swarm is paused or draining. A person stopped it, so it is left alone.
        case held(SwarmState)
        /// A start was refused, with the refusal code `start` gives.
        case refused(String)
    }

    /// Makes sure a just-released intake has agents to claim its tasks: released work must never
    /// wait for a person to open Run Tasks. A project with no live swarm gets one, launched as the
    /// sheet launches it; a running swarm that does not admit these tasks is widened to admit them.
    func staffRelease(_ intakeID: UUID) async -> ReleaseStaffing {
        guard let found = intake(intakeID), let release = found.release else { return .refused("not_released") }
        let tasks = release.idMap.values.sorted()
        guard !tasks.isEmpty else { return .refused("no_tasks") }
        let project = found.projectPath
        guard let live = service.liveRecord(forProject: project) else {
            let refusal = await start(project: project, token: UUID(), intake: intakeID, cap: nil, poolCaps: nil,
                                      requireReady: false)
            return refusal.map(ReleaseStaffing.refused) ?? .started
        }
        guard live.state == .running else { return .held(live.state) }
        if tasks.allSatisfy(live.filter.admits) { return .alreadyCovered }
        // An auto swarm now has this release's waves to run too: its cap rises to the wider one.
        guard service.admit(project: project, tasks: tasks, autoCap: waveWidth(intakeID, Set(tasks))) else {
            return .refused("not_ready")
        }
        onLaunched(intakeID, live)
        return .admitted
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
            existing: model.existing?.state.rawValue, error: model.error, autoCap: model.isAuto)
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
        var autoWidth: (() -> Int?)?
        if case .intake(let id, let tasks) = filter { autoWidth = { [waveWidth] in waveWidth(id, Set(tasks)) } }
        return LaunchSheetModel(request: SwarmLaunchRequest(project: project, filter: filter,
                                                            title: URL(fileURLWithPath: project).lastPathComponent),
                                backend: service.backend, service: service, registry: service.registry, autoWidth: autoWidth)
    }
}

extension SwarmService {
    /// The project's swarm unless it is stopped: the one that makes a second launch refuse.
    func liveRecord(forProject path: String) -> SwarmRecord? {
        record(forProject: path).flatMap { $0.state == .stopped ? nil : $0 }
    }
}
