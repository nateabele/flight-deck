import Foundation
import IntakeKit
import OSLog

/// Stamps tasks an intake released before stamping existed, so they carry the same
/// `fd:<intake>:<tempId>` `external_ref` a new release writes.
struct IntakeStampWriter {
    let runner: FlywheelProcessRunner
    let brPath: String
    /// Where a failed write is reported; a test records it.
    var log: (String) -> Void = { Self.logger.error("\($0, privacy: .public)") }
    private static let logger = Logger(subsystem: "dev.flightdeck.FlightDeck", category: "intake")

    /// `br update <id> --external-ref <ref> --actor flightdeck-intake:<intake>` for each
    /// `IntakeStamp.backfill` pair; returns the ids written. A failed write is logged (with the
    /// first line br printed on stderr) and skipped, so the next backfill retries it. After any
    /// write, one `br sync --flush-only` puts the stamps in the JSONL export.
    func backfill(_ intakes: [Intake], graph: GraphSnapshot, project: String) async -> [String] {
        var written: [String] = []
        for intake in intakes {
            guard let idMap = intake.release?.idMap else { continue }
            for pair in IntakeStamp.backfill(intake: intake.id, idMap: idMap, graph: graph) {
                let args = ["update", pair.id, "--external-ref", pair.ref,
                            "--actor", "flightdeck-intake:\(intake.id.uuidString)"]
                do {
                    let result = try await runner.runCapturingStderr(brPath, args, cwd: project)
                    guard result.exitCode == 0 else {
                        let why = result.stderr.split(separator: "\n").first.map(String.init) ?? "no output"
                        log("could not stamp \(pair.id) (exit \(result.exitCode)): \(why)")
                        continue
                    }
                    written.append(pair.id)
                } catch {
                    log("could not stamp \(pair.id): \(error)")
                }
            }
        }
        if !written.isEmpty {
            _ = try? await runner.run(brPath, ["sync", "--flush-only"], cwd: project)
        }
        return written
    }
}
