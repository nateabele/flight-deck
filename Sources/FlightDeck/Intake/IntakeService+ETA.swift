import Foundation
import IntakeKit

/// Task ETAs on the Mac: what this project's finished tasks say about its estimates, handed to the
/// planning rounds as `calibration.json`.
extension IntakeService {
    /// How the project's real task durations compare with their estimates, from every released
    /// intake of the project that ran in a swarm; nil until there are enough finished tasks.
    func calibration(project: String) -> EstimateCalibration? {
        let key = Self.projectKey(project)
        let samples = intakes
            .filter { Self.projectKey($0.projectPath) == key && !$0.swarmIDs.isEmpty }
            .flatMap(calibrationSamples)
        return EstimateCalibration.from(samples)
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
    nonisolated static func reviewETA(_ set: TaskSet, cap: Int = 3) -> ETAResult? {
        guard let input = ProjectETA.input(set: set, released: false, cap: cap, ranking: [], overhead: 1,
                                           elapsed: { _ in nil }) else { return nil }
        return ProjectETA.simulate(input, waves: Dictionary(set.nodes.map { ($0.id, $0.wave) }, uniquingKeysWith: { first, _ in first }))
    }

    /// The intake's tasks, as a launch would run them, simulated at `cap` agents; nil when none has an
    /// estimate. A released intake's tasks are its released set, else the review's.
    func launchETA(_ id: UUID, cap: Int) -> ETAResult? {
        let graph = triageGraph(id)
        let set = releasedTaskSet(id, graph: graph, live: nil)
            ?? amendments(id).map { TaskSet.review(amendments: $0, graph: graph) }
        return set.flatMap { Self.reviewETA($0, cap: cap) }
    }

    /// Every change to a task's estimate this intake's plans made, in the order they were made.
    func estimateHistory(_ id: UUID) -> [EstimateChange] {
        EstimateHistory(intakeDirectory: directory(id)).read()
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
    /// estimate as of its first claim.
    private func calibrationSamples(_ intake: Intake) -> [EstimateCalibration.Sample] {
        guard let release = intake.release, let changeSet = intake.changeSet else { return [] }
        let actuals = TaskActuals.build(swarmLogs(intake.swarmIDs))
        let history = EstimateHistory(intakeDirectory: directory(intake.id)).read()
        return TaskSet(changeSet: changeSet, graph: nil).nodes.compactMap { node in
            guard node.id.hasPrefix("new:"),
                  let task = release.idMap[String(node.id.dropFirst("new:".count))],
                  let claim = actuals.byTask[task]?.firstClaim,
                  let estimate = EstimateHistory.estimate(of: task, at: claim, in: history),
                  let actual = actuals.actual(task) else { return nil }
            return EstimateCalibration.Sample(kind: node.taskKind, estimate: estimate, actual: actual)
        }
    }
}
