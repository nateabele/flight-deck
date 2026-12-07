import Foundation
import IntakeKit

/// Stamps tasks an intake released before stamping existed, so they carry the same
/// `fd:<intake>:<tempId>` `external_ref` a new release writes.
struct IntakeStampWriter {
    let runner: FlywheelProcessRunner
    let brPath: String

    /// `br update <id> --external-ref <ref> --actor flightdeck-intake:<intake>` for each
    /// `IntakeStamp.backfill` pair; returns the ids written. A failed write is skipped, so the
    /// next backfill retries it.
    func backfill(_ intakes: [Intake], graph: GraphSnapshot, project: String) async -> [String] {
        var written: [String] = []
        for intake in intakes {
            guard let idMap = intake.release?.idMap else { continue }
            for pair in IntakeStamp.backfill(intake: intake.id, idMap: idMap, graph: graph) {
                let args = ["update", pair.id, "--external-ref", pair.ref,
                            "--actor", "flightdeck-intake:\(intake.id.uuidString)"]
                guard let (_, code) = try? await runner.run(brPath, args, cwd: project), code == 0 else { continue }
                written.append(pair.id)
            }
        }
        return written
    }
}
