import Combine
import Foundation
import IntakeKit

/// Flight Control's live ETAs and the wave trigger (spec §8.1). It owns one `ReleasedTaskWatcher`
/// per intake swarm that is running, paused or draining, so neither depends on a view being on
/// screen. Each read that lands rebuilds the intake's task set and simulates the swarm, and each
/// wave that newly completes asks the estimator for one re-estimate, off to the side: claims and
/// ticks never wait for it.
@MainActor
final class ETACoordinator: ObservableObject {
    struct Deps {
        var intake: (UUID) -> Intake?
        /// The released task set over the live snapshots; nil unless released.
        var taskSet: (UUID, [String: BeadSnapshot]) -> TaskSet?
        var watchIDs: (UUID) -> Set<String>
        /// A watcher for (project path, task ids), already on its clock.
        var watcher: (String, Set<String>) -> ReleasedTaskWatcher
        var logs: ([UUID]) -> [[SwarmLogEntry]]
        /// (intake, swarm, wave, set, actuals, isOpen): the swarm is the record the run logs to.
        var reestimate: @MainActor (UUID, UUID, Int, TaskSet, TaskActuals, @MainActor (String) -> Bool) async
            -> IntakeService.ReestimateOutcome
        /// Persists `Intake.reestimatedWaves`.
        var markReestimated: (UUID, Set<Int>) -> Void
        var now: () -> Date
    }

    /// By intake id.
    @Published private(set) var snapshots: [UUID: ETASnapshot] = [:]

    private struct Watch {
        var record: SwarmRecord
        let watcher: ReleasedTaskWatcher
        var subscription: AnyCancellable?
        /// The last read; nil until one lands.
        var live: [String: BeadSnapshot]?
        /// The run that is out, if any: a run that ends after its watch was replaced changes nothing.
        var run: UUID?
        var running: Bool { run != nil }
        /// The wave to run next: the highest asked for while one ran, or one that was deferred.
        var pending: Int?
    }

    private let deps: Deps
    private var watches: [UUID: Watch] = [:]

    init(deps: Deps) { self.deps = deps }

    /// Watches every intake swarm that is running, paused or draining, and drops the rest. A
    /// pause or resume recomputes from the last read; any sync retries a deferred run.
    func sync(records: [SwarmRecord]) {
        var wanted: [UUID: SwarmRecord] = [:]
        for record in records where record.state != .stopped {
            if case .intake(let id, _) = record.filter { wanted[id] = record }
        }
        for id in watches.keys where wanted[id] == nil { drop(id) }
        for (id, record) in wanted {
            guard let watch = watches[id] else {
                start(id, record)
                continue
            }
            let moved = watch.record.state != record.state || watch.record.id != record.id
            watches[id]?.record = record
            if moved { refresh(id) } else { pump(id) }
        }
    }

    private func start(_ id: UUID, _ record: SwarmRecord) {
        guard deps.intake(id) != nil else { return }
        let ids = deps.watchIDs(id)
        guard !ids.isEmpty else { return }
        let watcher = deps.watcher(record.project, ids)
        watches[id] = Watch(record: record, watcher: watcher)
        // Past the empty value it starts with: only a read that landed is news.
        watches[id]?.subscription = watcher.$live.dropFirst().sink { [weak self] live in
            self?.watches[id]?.live = live
            self?.refresh(id)
        }
    }

    /// A run still out finishes, but nothing follows it.
    private func drop(_ id: UUID) {
        guard let watch = watches.removeValue(forKey: id) else { return }
        watch.subscription?.cancel()
        watch.watcher.stop()
        clear(id)
    }

    /// Publishes only when there was a snapshot to take away.
    private func clear(_ id: UUID) {
        if snapshots[id] != nil { snapshots[id] = nil }
    }

    /// Rebuilds the intake's snapshot from the last read, and asks for a re-estimate of the
    /// highest wave that newly completed. No estimates on any swarm task: no snapshot, no run.
    private func refresh(_ id: UUID) {
        guard let watch = watches[id], let live = watch.live, let intake = deps.intake(id),
              let set = deps.taskSet(id, live) else {
            clear(id)
            return
        }
        let now = deps.now()
        let actuals = TaskActuals.build(deps.logs(intake.swarmIDs))
        let record = watch.record
        guard let input = ProjectETA.input(set: set, released: true,
                                           cap: ProjectETA.effectiveCap(cap: record.cap, poolCaps: record.poolCaps),
                                           ranking: record.ranking, overhead: actuals.overheadMinutes ?? 1,
                                           elapsed: { actuals.elapsed($0, now: now) }) else {
            clear(id)
            return
        }
        let result = ProjectETA.simulate(input, waves: Dictionary(set.nodes.map { ($0.id, $0.wave) },
                                                                  uniquingKeysWith: { first, _ in first }))
        let progress = WaveProgress.of(set)

        // Marked before the run starts, so a relaunch mid-run never fires the wave again.
        var fired = intake.reestimatedWaves
        let newly = progress.newlyCompleted(since: fired)
        if let wave = newly.max() {
            fired.formUnion(newly)
            deps.markReestimated(id, fired)
            watches[id]?.pending = max(watch.pending ?? wave, wave)
        }

        let paused = record.state == .paused
        snapshots[id] = ETASnapshot(
            result: result, computedAt: now, etaAt: paused ? nil : now.addingTimeInterval(result.makespan * 60),
            paused: paused, progress: progress,
            reestimatedAfterWave: fired.max().map { wave in progress.waves.firstIndex(of: wave).map { $0 + 1 } ?? wave + 1 },
            reestimating: watch.running, actuals: actuals, set: set,
            fallbacks: Set(input.tasks.filter(\.isFallback).map(\.id)))
        pump(id)
    }

    /// Starts the pending run when none is out. It runs over the latest snapshot's tasks.
    private func pump(_ id: UUID) {
        guard let watch = watches[id], !watch.running, let wave = watch.pending, let snapshot = snapshots[id] else { return }
        let run = UUID()
        watches[id]?.run = run
        watches[id]?.pending = nil
        snapshots[id] = snapshot.reestimating(true)
        let swarm = watch.record.id
        Task { [weak self, deps] in
            let outcome = await deps.reestimate(id, swarm, wave, snapshot.set, snapshot.actuals) { [weak self] task in
                self?.isOpen(task, intake: id) ?? false
            }
            self?.finished(id, run: run, wave: wave, outcome)
        }
    }

    /// A deferred wave waits for the next read or sync; otherwise a request that came in meanwhile runs now.
    private func finished(_ id: UUID, run: UUID, wave: Int, _ outcome: IntakeService.ReestimateOutcome) {
        guard let watch = watches[id], watch.run == run else { return }
        watches[id]?.run = nil
        if let snapshot = snapshots[id] { snapshots[id] = snapshot.reestimating(false) }
        if case .deferred = outcome {
            watches[id]?.pending = max(watch.pending ?? wave, wave)
        } else {
            pump(id)
        }
    }

    /// The task's latest live status, as the estimator's answer arrives: neither done nor deferred.
    private func isOpen(_ task: String, intake id: UUID) -> Bool {
        guard let node = snapshots[id]?.set.nodes.first(where: { $0.taskID == task }) else { return false }
        return node.status != .done && node.status != .deferred
    }
}
