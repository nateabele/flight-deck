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
    private func cachedCalibration(project: String) -> EstimateCalibration? {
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
