import FleetKit
import Foundation
import IntakeKit

/// Builds the phone's view of one swarm and the events that keep it current. Read only from the
/// store's `swarmSummaries` cache by `FleetProjection`, so the replicator's drift oracle sees
/// exactly what was last recorded.
enum SwarmWireProjection {
    @MainActor
    static func wire(_ record: SwarmRecord, service: SwarmService, now: Date = Date(),
                     eta: (UUID) -> ETASnapshot? = { _ in nil }) -> WireSwarm? {
        guard record.state != .stopped, let summary = service.summary(swarm: record.id) else { return nil }
        let pending = service.handoffDecisions?.pendingHandoffs ?? []
        let agents = record.agents.filter { $0.state != .done }.map { agent in
            WireSwarmAgent(session: agent.session, task: agent.task ?? agent.lastTask,
                           kind: agent.block.block.kind.rawValue, model: agent.block.block.model,
                           accountName: agent.lease?.account.label, state: agent.state.rawValue,
                           marker: service.annotation(for: agent.session, now: now)?.marker,
                           contested: service.isContested(agent.session),
                           handoffPending: pending.contains(agent.session))
        }
        let meters = service.meters(for: record).map {
            WireSwarmMeter(pool: $0.pool, accountName: $0.label, utilization: $0.value, state: $0.state.rawValue)
        }
        var wire = WireSwarm(state: record.state.rawValue, summary: summary.text, banner: record.banner,
                             agents: agents, meters: meters, waiting: record.waiting.count,
                             id: record.id, intake: record.intake, lane: lane(record.lane), landing: service.landings?.view(record.id))
        // Only an intake swarm has an ETA. Its numbers are the snapshot's own (`etaAt` is when it was
        // built, not `now`), so a clock tick alone changes nothing and sends nothing.
        if case .intake(let id, _) = record.filter, let snapshot = eta(id) {
            wire.etaMinutes = Int(snapshot.result.makespan.rounded())
            wire.etaAt = snapshot.etaAt
            wire.currentWave = snapshot.progress.displayIndex
            wire.waveCount = snapshot.progress.displayCount
            wire.reestimatedAfterWave = snapshot.reestimatedAfterWave
            wire.reestimating = snapshot.reestimating
            wire.waitingOutside = snapshot.result.waitingOutside
        }
        return wire
    }

    /// "main", or the branch name.
    static func lane(_ lane: SwarmLane) -> String {
        switch lane {
        case .main: "main"
        case .branch(let name, _): name
        }
    }

    /// A project's swarms summed into the one `project.swarm` an older phone shows: nil when there
    /// are none, the swarm itself when there is one. Several take the liveliest state (running,
    /// then paused, idle, draining), `summary` (`SwarmAnnotations.projectSummary`), the first
    /// banner, every agent, each pool and account's meter once, and the waiting counts summed. No
    /// ETA and no id: the sum is no one swarm.
    static func legacy(_ swarms: [WireSwarm], summary: String) -> WireSwarm? {
        guard let first = swarms.first else { return nil }
        guard swarms.count > 1 else { return first }
        let rank = ["running", "paused", "idle", "draining"]
        let state = rank.first { s in swarms.contains { $0.state == s } } ?? first.state
        var seen = Set<[String]>()
        let meters = swarms.flatMap(\.meters).filter { seen.insert([$0.pool, $0.accountName]).inserted }
        return WireSwarm(state: state, summary: summary, banner: swarms.lazy.compactMap(\.banner).first,
                         agents: swarms.flatMap(\.agents), meters: meters, waiting: swarms.reduce(0) { $0 + $1.waiting })
    }

    /// Per project whose swarm list changed: its `projectSwarms`, then its `projectSwarm` carrying
    /// `legacy[id]`, so an older phone's summary moves with the list. Sorted by uuid string for
    /// tests — the same contract `IntakeSummaryProjection.changes` keeps.
    static func changes(from old: [UUID: [WireSwarm]], to new: [UUID: [WireSwarm]],
                        legacy: [UUID: WireSwarm?]) -> [FleetEvent] {
        new.keys.sorted { $0.uuidString < $1.uuidString }.flatMap { id -> [FleetEvent] in
            let next = new[id] ?? []
            guard next != (old[id] ?? []) else { return [] }
            return [.projectSwarms(project: id, swarms: next), .projectSwarm(project: id, swarm: legacy[id] ?? nil)]
        }
    }
}
