import Foundation
import IntakeKit

/// Task ETAs on the Mac: what this project's finished tasks say about its estimates, handed to the
/// planning rounds as `calibration.json`.
extension IntakeService {
    /// How the project's real task durations compare with their estimates, from every released
    /// intake of the project that ran in a swarm. A project with no finished task of its own gets the
    /// machine's, every project's, marked so; nil only when nothing has finished anywhere. It is what
    /// the planning prompts are told; the ETA's blend of it is `estimateScale(_:)`.
    func calibration(project: String) -> EstimateCalibration? {
        let key = Self.projectKey(project)
        let linked = intakes.filter { !$0.swarmIDs.isEmpty }
        if let own = EstimateCalibration.from(linked.filter { Self.projectKey($0.projectPath) == key }.flatMap { calibrationSamples($0) }) {
            return own
        }
        var machine = EstimateCalibration.from(linked.flatMap { calibrationSamples($0) })
        machine?.machineWide = true
        return machine
    }

    // MARK: - The ETA's scale

    /// How long the samples behind `estimateScale(_:)` are reused.
    static let scaleTTL: TimeInterval = 60

    /// What turns `id`'s estimates into agent time (`ProjectETA.input`): one scale per wording an
    /// estimate was written under, each blended only from finished tasks of that wording (the
    /// legacy one from its 0.15 prior, the agent wall-time one from 1.0: a fresh plan reads as
    /// written), and which wording each task's estimate in force has. Each blends the machine's
    /// other projects' finished tasks, then this project's other intakes', then this intake's own
    /// (`EstimateScale.blend`), so it is usable before any re-estimate and sharpens as tasks close.
    /// A task whose estimate a re-estimate wrote is agent time already and is not scaled, nor a
    /// sample. A task with no history line (a plan not yet released) has the intake's own wording.
    func estimateScale(_ id: UUID) -> EstimateScaling {
        guard let intake = intake(id) else { return .identity }
        let samples = scaleSamples()
        let key = Self.projectKey(intake.projectPath)
        func pooled(_ include: (Intake) -> Bool) -> [EstimateCalibration.Sample] {
            intakes.filter { !$0.swarmIDs.isEmpty && include($0) }.flatMap { samples[$0.id] ?? [] }
        }
        let machine = pooled { Self.projectKey($0.projectPath) != key }
        let project = pooled { Self.projectKey($0.projectPath) == key && $0.id != id }
        let own = samples[id] ?? []
        func blend(_ basis: EstimateBasis) -> EstimateScale {
            EstimateScale.blend(basis: basis, machine: machine, project: project, swarm: own)
        }
        let history = estimateHistory(id)
        let basisByTask = Dictionary(uniqueKeysWithValues: Set(history.map(\.task)).compactMap { task in
            EstimateHistory.change(of: task, at: .distantFuture, in: history).map { (task, $0.effectiveBasis) }
        })
        return EstimateScaling(legacy: blend(.legacy), agentWallTime: blend(.agentWallTime), basisByTask: basisByTask,
                               defaultBasis: intake.estimateBasis ?? .legacy,
                               unscaled: EstimateHistory.reestimatedTasks(in: history))
    }

    private func scaleSamples() -> [UUID: [EstimateCalibration.Sample]] {
        if let hit = scaleSampleCache, now().timeIntervalSince(hit.computedAt) < Self.scaleTTL { return hit.samples }
        var samples: [UUID: [EstimateCalibration.Sample]] = [:]
        for intake in intakes where !intake.swarmIDs.isEmpty {
            samples[intake.id] = calibrationSamples(intake, plannerOnly: true)
        }
        scaleSampleCache = (samples, now())
        return samples
    }

    // MARK: - Swarms the intake was not told about

    /// Links each of `swarms` to every released intake whose tasks its log shows it claimed and
    /// does not already list it. `noteSwarmLaunched` covers a swarm launched for an intake, but a
    /// swarm started for all ready work, or before intakes remembered their swarms (larkOS's
    /// 479AC403 ran on 2026-11-06, the field arrived on 2026-11-20), never told one; with no link
    /// its tasks' actual times counted for nothing. Re-read only when a log has grown.
    func linkSwarms(_ swarms: [UUID]) {
        for swarm in swarms {
            let log = swarmLogs([swarm]).flatMap { $0 }
            guard !log.isEmpty, linkedLogEntries[swarm] != log.count else { continue }
            linkedLogEntries[swarm] = log.count
            let claimed = Set(log.compactMap { $0.kind == .claim ? $0.task : nil })
            for intake in intakes where intake.state == .released || intake.state == .partiallyReleased {
                guard let release = intake.release, !intake.swarmIDs.contains(swarm),
                      !claimed.isDisjoint(with: release.idMap.values) else { continue }
                noteSwarmLaunched(intake.id, swarm: swarm)
                calibrationCache = [:]
                scaleSampleCache = nil
            }
        }
    }

    /// How long a computed calibration is reused: finished tasks change it slowly, and the runner
    /// is started again on every tick while it is not ready.
    static let calibrationTTL: TimeInterval = 5 * 60

    /// `calibration(project:)`, reused for `calibrationTTL`.
    func cachedCalibration(project: String) -> EstimateCalibration? {
        let key = Self.projectKey(project)
        if let hit = calibrationCache[key], now().timeIntervalSince(hit.computedAt) < Self.calibrationTTL {
            return hit.value
        }
        let value = calibration(project: project)
        calibrationCache[key] = (value, now())
        return value
    }

    /// Writes the project's calibration where the round runner reads it, or removes a stale one.
    /// The file is touched only when it differs from what the runner would read now. A failed
    /// write removes the old file: a stale calibration misleads more than none.
    func writeCalibration(_ id: UUID, project: String) {
        let url = directory(id).appendingPathComponent(Self.calibrationFile)
        let onDisk = (try? Data(contentsOf: url)).flatMap { try? IntakeJSON.decoder.decode(EstimateCalibration.self, from: $0) }
        let wanted = cachedCalibration(project: project)
        guard wanted != onDisk || (wanted == nil && FileManager.default.fileExists(atPath: url.path)) else { return }
        do {
            if let wanted {
                try IntakeJSON.encoder.encode(wanted).write(to: url, options: .atomic)
            } else {
                try FileManager.default.removeItem(at: url)
            }
        } catch {
            Self.logger.error("check=calibration_write_failed intake=\(id, privacy: .public) error=\(String(describing: error), privacy: .public)")
            try? FileManager.default.removeItem(at: url)
        }
    }

    static let calibrationFile = "calibration.json"

    // MARK: - The review's ETA

    /// `set` (the review's tasks, as the task views show them) simulated at `cap` agents, nothing
    /// started and no ranking (spec §9.1); nil when no task the plan creates has an estimate. Its
    /// waves are the tasks' own, as the Graph's bands read them.
    /// `released` reads a released set (only the tasks the release created run); `only` limits it to
    /// those task ids (`Node.taskID`) and what they wait on.
    /// No `cap` is auto: the cap a swarm would start this work with (`SwarmAutoCap`), so the estimate
    /// is of what will run, and `ETAResult.cap` says which number that was.
    /// `scaling` turns estimates into agent time (`ProjectETA.input`).
    nonisolated static func reviewETA(_ set: TaskSet, cap: Int? = nil, released: Bool = false,
                                      only: Set<String>? = nil, scaling: EstimateScaling = .identity) -> ETAResult? {
        let cap = cap ?? SwarmAutoCap.resolve(width: SwarmAutoCap.waveWidth(
            of: set, only: released ? only ?? Set(set.nodes.map(\.taskID)) : nil))
        guard var input = ProjectETA.input(set: set, released: released, cap: cap, ranking: [], overhead: 1,
                                           elapsed: { _ in nil }, scaling: scaling) else { return nil }
        if let only { input = input.restricted(to: Set(set.nodes.filter { only.contains($0.taskID) }.map(\.id))) }
        return ProjectETA.simulate(input, waves: Dictionary(set.nodes.map { ($0.id, $0.wave) }, uniquingKeysWith: { first, _ in first }))
    }

    /// The launch sheet's ETA for the released tasks `only`, at a cap. The task set is built once, on
    /// the first ask: `known` (the ETA coordinator's last set, live statuses in) when it has one, else
    /// the released set over the last live read. With no live read, only an intake no swarm has run is
    /// known to be untouched; any other has nothing to say, and the closure answers nil.
    func launchETA(_ id: UUID, only: Set<String>, known: @escaping () -> TaskSet?) -> (Int) -> ETAResult? {
        launchPlan(id, only: only, known: known).eta
    }

    /// What the launch sheet reads of the released tasks `only`, off one task set built once: the
    /// ETA at a cap (scaled to agent time, `estimateScale(_:)`), and the auto cap (the widest wave
    /// still to run, `SwarmAutoCap`; nil with no set to read, then the sheet counts the rows it lists).
    func launchPlan(_ id: UUID, only: Set<String>, known: @escaping () -> TaskSet?)
        -> (eta: (Int) -> ETAResult?, autoCap: () -> Int?) {
        final class Built { var set: TaskSet??; var scaling: EstimateScaling? }
        let built = Built()
        let set = { [weak self] () -> TaskSet? in
            if built.set == nil {
                built.set = .some(known() ?? self?.untrackedLaunchSet(id))
                built.scaling = self?.estimateScale(id)
            }
            return built.set ?? nil
        }
        return (eta: { cap in
                    set().flatMap {
                        Self.reviewETA($0, cap: cap, released: true, only: only, scaling: built.scaling ?? .identity)
                    }
                },
                autoCap: { set().map { SwarmAutoCap.waveWidth(of: $0, only: only) } })
    }

    private func untrackedLaunchSet(_ id: UUID) -> TaskSet? {
        guard let intake = intake(id), intake.swarmIDs.isEmpty || phoneLastLive[id] != nil else { return nil }
        return releasedTaskSet(id, graph: triageGraph(id), live: phoneLastLive[id])
    }

    /// Every change to a task's estimate this intake's plans made, in the order they were made.
    func estimateHistory(_ id: UUID) -> [EstimateChange] {
        EstimateHistory(intakeDirectory: directory(id)).read()
    }

    // MARK: - Actual task times

    /// What the given swarms' logs say each task took (`TaskActuals`), from the log cache when the
    /// app has one.
    func swarmActuals(_ ids: [UUID]) -> TaskActuals {
        cachedSwarmActuals?(ids) ?? TaskActuals.build(swarmLogs(ids))
    }

    /// What the intake's tasks took, from every swarm that ran them, for when no swarm runs it now
    /// (a running swarm's ETA snapshot has its own): a done task keeps its actual after its swarm
    /// stops, and after a relaunch. Nil for an intake no swarm ran.
    func loggedActuals(_ id: UUID) -> TaskActuals? {
        guard let ids = intake(id)?.swarmIDs, !ids.isEmpty else { return nil }
        return swarmActuals(ids)
    }

    // MARK: - The released task set

    /// The released plan's tasks: the change set over `graph` (the triage graph) with no drift (it
    /// is answered once released), the live snapshots and the release's ids, the agent-blocked
    /// tasks marked, and, after a send-back, what its Revise round changed marked revised. The one
    /// builder for the Mac's Tasks view and the phone's. Nil unless the intake is released (whole
    /// or partway) and has amendments.
    func releasedTaskSet(_ id: UUID, graph: GraphSnapshot?, live: [String: BeadSnapshot]?,
                         blocked: Set<String> = []) -> TaskSet? {
        guard let set = releasedBaseSet(id, graph: graph, live: live) else { return nil }
        let marked = blocked.isEmpty ? set : set.markingAgentBlocked(blocked)
        return reviseDiff(id).map { Self.markingRevised(marked, by: $0) } ?? marked
    }

    /// What a released intake's watcher reads (`ReleasedTaskWatcher.watchedIDs`) over the same set.
    func releasedWatchIDs(_ id: UUID, graph: GraphSnapshot?) -> Set<String> {
        guard let release = intake(id)?.release, let set = releasedBaseSet(id, graph: graph, live: nil) else { return [] }
        return ReleasedTaskWatcher.watchedIDs(idMap: release.idMap, tasks: set, triage: graph)
    }

    private func releasedBaseSet(_ id: UUID, graph: GraphSnapshot?, live: [String: BeadSnapshot]?) -> TaskSet? {
        guard let i = intake(id), i.state == .released || i.state == .partiallyReleased,
              let release = i.release, let am = amendments(id) else { return nil }
        return TaskSet.review(amendments: am, graph: graph, live: live, idMap: release.idMap,
                              partial: i.state == .partiallyReleased)
    }

    /// One sample per task the intake created that a swarm claimed and closed, and that has an
    /// estimate as of its first claim. The tasks are the amended plan's, so one the review added counts.
    /// With `plannerOnly`, not one whose estimate in force at its claim a re-estimate wrote.
    private func calibrationSamples(_ intake: Intake, plannerOnly: Bool = false) -> [EstimateCalibration.Sample] {
        guard let release = intake.release, let amended = amendments(intake.id)?.amended else { return [] }
        let actuals = swarmActuals(intake.swarmIDs)
        let history = EstimateHistory(intakeDirectory: directory(intake.id)).read()
        return TaskSet(changeSet: amended, graph: nil).nodes.compactMap { node in
            guard node.id.hasPrefix("new:"),
                  let task = release.idMap[String(node.id.dropFirst("new:".count))],
                  let claim = actuals.byTask[task]?.firstClaim,
                  let change = EstimateHistory.change(of: task, at: claim, in: history),
                  !(plannerOnly && change.isReestimate),
                  let actual = actuals.actual(task) else { return nil }
            return EstimateCalibration.Sample(kind: node.taskKind, estimate: change.to, actual: actual,
                                              basis: change.effectiveBasis)
        }
    }
}
