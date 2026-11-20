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

    /// Writes the project's calibration where the round runner reads it, or removes a stale one.
    func writeCalibration(_ id: UUID, project: String) {
        let url = directory(id).appendingPathComponent(Self.calibrationFile)
        if let calibration = calibration(project: project),
           let data = try? IntakeJSON.encoder.encode(calibration) {
            try? data.write(to: url, options: .atomic)
        } else {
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
