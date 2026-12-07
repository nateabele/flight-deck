import Combine
import Foundation
import IntakeKit
import os

/// Flight Control's live ETAs and the wave trigger (spec §8.1). It owns one `ReleasedTaskWatcher`
/// per intake swarm that is running, paused or draining, so neither depends on a view being on
/// screen. Each read that lands rebuilds the intake's task set and simulates the swarm, and each
/// wave that newly completes asks the estimator for one re-estimate, off to the side: claims and
/// ticks never wait for it.
@MainActor
final class ETACoordinator: ObservableObject {
    /// One re-estimate: the `TaskSet` wave the prompt names, and `label`, the same wave as a
    /// person counts it (the planned wave, `wave + 1`, as the bands label it), for the history and the log.
    struct Request {
        var intake: UUID
        /// The record the run's log lines go to.
        var swarm: UUID
        var wave: Int
        var label: Int
        var set: TaskSet
        var actuals: TaskActuals
    }

    struct Deps {
        var intake: (UUID) -> Intake?
        /// The released task set over the live snapshots; nil unless released.
        var taskSet: (UUID, [String: BeadSnapshot]) -> TaskSet?
        var watchIDs: (UUID) -> Set<String>
        /// A watcher for (project path, task ids), already on its clock.
        var watcher: (String, Set<String>) -> ReleasedTaskWatcher?
        var logs: ([UUID]) -> [[SwarmLogEntry]]
        /// Runs one re-estimate. `onStart` is called once the run is really underway (it has its
        /// estimator and a lease); `isOpen` reads the latest live status.
        var reestimate: @MainActor (Request, _ onStart: @MainActor () -> Void, _ isOpen: @MainActor (String) -> Bool) async
            -> IntakeService.ReestimateOutcome
        /// Persists `Intake.reestimatedWaves`: exactly this set, so a failed run's wave can be taken back.
        var markReestimated: (UUID, Set<Int>) -> Void
        /// Persists `Intake.lastReestimatedWave` (a request's label) once its run applied.
        var noteApplied: (UUID, Int) -> Void
        /// How the intake's estimates read as agent time for (intake, watched swarm): a measured scale
        /// per wording they were written under, and each task's wording; a re-estimated task is left
        /// alone. The default scales nothing.
        var etaScale: (UUID, UUID) -> EstimateScaling = { _, _ in .identity }
        var now: () -> Date
    }

    /// How long a deferred run (no estimator, no capacity) waits before it is asked again.
    static let deferredRetry: TimeInterval = 60

    /// By intake id.
    @Published private(set) var snapshots: [UUID: ETASnapshot] = [:]

    private struct Watch {
        var record: SwarmRecord
        let watcher: ReleasedTaskWatcher
        var subscription: AnyCancellable?
        /// The last read; nil until one lands.
        var live: [String: BeadSnapshot]?
    }

    private struct Run {
        let token: UUID
        /// `onStart` came: the snapshot shows it.
        var started = false
    }

    private static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "eta")
    private static let signposter = OSSignposter(logger: logger)

    private let deps: Deps
    private var watches: [UUID: Watch] = [:]
    // By intake, apart from `watches`: a run and its follow-up outlive a stop and relaunch, so a
    // relaunched swarm never has two runs out.
    private var runs: [UUID: Run] = [:]
    /// The wave to run next: the highest asked for while one ran, or one that was deferred.
    private var pending: [UUID: Int] = [:]
    /// No run before this, after a deferral or a failure.
    private var retryAt: [UUID: Date] = [:]
    /// The waves the run out (or last failed or deferred) marked, which a failure or deferral
    /// takes back: a wave is re-estimated only once a run applied.
    private var marked: [UUID: Set<Int>] = [:]
    /// Failed runs and the last error, by intake (`ReestimateRetry`): the backoff and its bound.
    private var retries: [UUID: ReestimateRetry] = [:]
    /// The record and intake a watch could not start for: asked again only once either changes.
    private var failedStarts: [UUID: (record: UUID, intake: Intake?)] = [:]

    init(deps: Deps) { self.deps = deps }

    /// Watches every intake swarm that is running, paused or draining, and drops the rest. A
    /// pause or resume recomputes from the last read; any sync may start a waiting run.
    func sync(records: [SwarmRecord]) {
        var wanted: [UUID: SwarmRecord] = [:]
        for record in records where record.state != .stopped {
            if case .intake(let id, _) = record.filter { wanted[id] = record }
        }
        for id in watches.keys where wanted[id] == nil { drop(id) }
        failedStarts = failedStarts.filter { wanted[$0.key] != nil }
        for (id, record) in wanted {
            guard let watch = watches[id] else {
                start(id, record)
                continue
            }
            let pauseFlipped = Self.isHeld(watch.record.state) != Self.isHeld(record.state)
            watches[id]?.record = record
            if pauseFlipped { refresh(id) } else { pump(id) }
        }
    }

    /// Nothing is being worked: paused, or parked idle on a gate. Either way there is no end time.
    private static func isHeld(_ state: SwarmState) -> Bool { state == .paused || state == .idle }

    private func start(_ id: UUID, _ record: SwarmRecord) {
        let intake = deps.intake(id)
        if let failed = failedStarts[id], failed.record == record.id, failed.intake == intake { return }
        let ids = intake == nil ? [] : deps.watchIDs(id)
        guard !ids.isEmpty, let watcher = deps.watcher(record.project, ids) else {
            failedStarts[id] = (record.id, intake)
            return
        }
        failedStarts[id] = nil
        watches[id] = Watch(record: record, watcher: watcher)
        // Past the empty value it starts with: only a read that landed is news. The watcher is
        // main-actor and publishes there.
        watches[id]?.subscription = watcher.$live.dropFirst().sink { [weak self] live in
            MainActor.assumeIsolated {
                self?.watches[id]?.live = live
                self?.refresh(id)
            }
        }
    }

    private func drop(_ id: UUID) {
        guard let watch = watches.removeValue(forKey: id) else { return }
        watch.subscription?.cancel()
        watch.watcher.stop()
        if snapshots[id] != nil { snapshots[id] = nil }
    }

    /// Rebuilds the intake's snapshot from the last read, and asks for a re-estimate of the
    /// highest wave that newly completed. No estimates on any swarm task: no snapshot, no run. A
    /// rebuild that moves nothing (`moved(from:to:)`: a new holder, an `updated_at`) keeps the
    /// snapshot it had, its `etaAt` too, and publishes nothing: no view redraws, no swarm push.
    private func refresh(_ id: UUID) {
        // Timed whole: the log read and decode, the task set build and the simulation.
        let started = ContinuousClock.now
        let signpost = Self.signposter.beginInterval("refresh")
        var taskCount = 0
        defer {
            Self.signposter.endInterval("refresh", signpost)
            let spent = started.duration(to: .now).components
            let millis = Double(spent.seconds) * 1000 + Double(spent.attoseconds) / 1e15
            Self.logger.notice("refresh \(taskCount, privacy: .public) tasks in \(millis, format: .fixed(precision: 2), privacy: .public) ms")
        }
        guard let watch = watches[id], let live = watch.live, let intake = deps.intake(id),
              let set = deps.taskSet(id, live) else {
            if snapshots[id] != nil { snapshots[id] = nil }
            return
        }
        taskCount = set.nodes.count
        let now = deps.now()
        let record = watch.record
        // The watched swarm's own log counts before the intake has noted the swarm.
        let swarms = intake.swarmIDs.contains(record.id) ? intake.swarmIDs : intake.swarmIDs + [record.id]
        let actuals = TaskActuals.build(deps.logs(swarms))
        let cap = ProjectETA.effectiveCap(cap: record.cap, poolCaps: record.poolCaps)
        let scaling = deps.etaScale(id, record.id)
        guard let input = ProjectETA.input(set: set, released: true, cap: cap,
                                           ranking: record.ranking, overhead: actuals.overheadMinutes ?? 1,
                                           elapsed: { actuals.elapsed($0, now: now) },
                                           scaling: scaling) else {
            if snapshots[id] != nil { snapshots[id] = nil }
            return
        }
        let result = ProjectETA.simulate(input, waves: Dictionary(set.nodes.map { ($0.id, $0.wave) },
                                                                  uniquingKeysWith: { first, _ in first }))
        let progress = WaveProgress.of(set)

        // Asked for, not marked: a wave is marked when its run starts (`pump`), so one that fails
        // is taken back and tried again, which the early mark here used to make impossible.
        if let wave = progress.newlyCompleted(since: intake.reestimatedWaves).max() {
            pending[id] = max(pending[id] ?? wave, wave)
        }

        let paused = Self.isHeld(record.state)
        let next = ETASnapshot(
            result: result, cap: cap, computedAt: now, etaAt: paused ? nil : now.addingTimeInterval(result.makespan * 60),
            paused: paused, progress: progress, reestimatedAfterWave: intake.lastReestimatedWave,
            reestimating: runs[id]?.started == true, actuals: actuals, set: set,
            fallbacks: Set(input.tasks.filter(\.isFallback).map(\.id)), reestimateError: retries[id]?.lastError)
        if snapshots[id].map({ Self.moved(from: $0, to: next) }) ?? true { snapshots[id] = next }
        pump(id)
    }

    /// Whether `next` says anything `previous` does not: a status, an estimate, a re-estimate or a
    /// pause (its tag), the simulated result (the makespan and each finish), or the cap.
    static func moved(from previous: ETASnapshot, to next: ETASnapshot) -> Bool {
        previous.tag != next.tag || previous.cap != next.cap
            || previous.result.makespan != next.result.makespan || previous.result.finish != next.result.finish
    }

    /// Starts the pending run when none is out, over the latest snapshot's tasks. With no swarm
    /// task left unfinished there is nothing to re-estimate (§8.1): the request is dropped, its
    /// waves marked so they are not asked for again. A run's waves are marked as it starts, so a
    /// second never fires for them; `finished` takes them back if it did not apply.
    private func pump(_ id: UUID) {
        guard let watch = watches[id], runs[id] == nil, let wave = pending[id], let snapshot = snapshots[id],
              let intake = deps.intake(id) else { return }
        let newly = snapshot.progress.newlyCompleted(since: intake.reestimatedWaves).filter { $0 <= wave }
        guard snapshot.progress.unfinished > 0, snapshot.progress.waves.contains(wave) else {
            pending[id] = nil
            retryAt[id] = nil
            // `newlyCompleted` is empty once nothing is unfinished, so the finished waves are read directly.
            let finished = snapshot.progress.completed.subtracting(intake.reestimatedWaves)
            if !finished.isEmpty { deps.markReestimated(id, intake.reestimatedWaves.union(finished)) }
            return
        }
        if let at = retryAt[id], deps.now() < at { return }
        retryAt[id] = nil
        pending[id] = nil
        marked[id] = newly
        deps.markReestimated(id, intake.reestimatedWaves.union(newly))
        let token = UUID()
        runs[id] = Run(token: token)
        let request = Request(intake: id, swarm: watch.record.id, wave: wave, label: wave + 1,
                              set: snapshot.set, actuals: snapshot.actuals)
        Task { [weak self, deps] in
            let outcome = await deps.reestimate(request, { [weak self] in self?.started(id, token: token) },
                                                { [weak self] task in self?.isOpen(task, intake: id) ?? false })
            self?.finished(request, token: token, outcome)
        }
    }

    private func started(_ id: UUID, token: UUID) {
        guard runs[id]?.token == token else { return }
        runs[id]?.started = true
        if let snapshot = snapshots[id] {
            snapshots[id] = snapshot.with(reestimating: true, reestimatedAfterWave: snapshot.reestimatedAfterWave,
                                          reestimateError: snapshot.reestimateError)
        }
    }

    /// An applied run sets the label and keeps its waves marked. A deferred one waits `deferredRetry`,
    /// a failed one the next of `ReestimateRetry.delays`, each then for the next read or sync, with
    /// its waves taken back so a relaunch asks again too; a failed one past its bound stays marked
    /// (no more spend) and its last error stays on the snapshot. Otherwise a request that came in
    /// meanwhile runs now.
    private func finished(_ request: Request, token: UUID, _ outcome: IntakeService.ReestimateOutcome) {
        let id = request.intake
        guard runs[id]?.token == token else { return }
        runs[id] = nil
        var waiting = false
        switch outcome {
        case .applied:
            retries[id] = nil
            marked[id] = nil
            deps.noteApplied(id, request.label)
        case .deferred:
            takeBack(id)
            pending[id] = max(pending[id] ?? request.wave, request.wave)
            retryAt[id] = deps.now().addingTimeInterval(Self.deferredRetry)
            waiting = true
        case .failed(let message):
            var retry = retries[id] ?? ReestimateRetry()
            if let delay = retry.failed(wave: request.wave, message: message) {
                takeBack(id)
                pending[id] = max(pending[id] ?? request.wave, request.wave)
                retryAt[id] = deps.now().addingTimeInterval(delay)
                waiting = true
            } else {
                marked[id] = nil
            }
            retries[id] = retry
        }
        if let snapshot = snapshots[id] {
            let next = snapshot.with(reestimating: false, reestimatedAfterWave: deps.intake(id)?.lastReestimatedWave,
                                     reestimateError: retries[id]?.lastError)
            if next != snapshot { snapshots[id] = next }
        }
        if !waiting { pump(id) }
    }

    /// The waves the run just ended had marked, unmarked: it did not apply and will run again.
    private func takeBack(_ id: UUID) {
        guard let waves = marked.removeValue(forKey: id), !waves.isEmpty, let intake = deps.intake(id) else { return }
        deps.markReestimated(id, intake.reestimatedWaves.subtracting(waves))
    }

    /// The task's latest live status, as the estimator's answer arrives: neither done nor deferred.
    private func isOpen(_ task: String, intake id: UUID) -> Bool {
        guard let node = snapshots[id]?.set.nodes.first(where: { $0.taskID == task }) else { return false }
        return node.status != .done && node.status != .deferred
    }
}
