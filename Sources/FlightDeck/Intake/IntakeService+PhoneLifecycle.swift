import Foundation
import FleetKit
import IntakeKit

/// Discard, Archive and Unarchive over the wire (`intake.discard`, `intake.archive`,
/// `intake.unarchive`), as `FleetService` dispatches them. Each is a thin call into the method the
/// Mac's own control presses, behind the preconditions that control enforces: Discard's are
/// `DetailLayout.closeAction`'s (the states that can still be thrown away) and Archive's are
/// `canArchive`'s. The Mac asks before either; a command line has no dialog, so the CLI asks
/// itself (`intake discard` wants `--yes`).
///
/// `String?` like the sibling phone ops: nil is accepted, otherwise the `err` code. Token-idempotent
/// through the same memory, and idempotent by state for the two that are reversible.
extension IntakeService {
    /// A released intake's tasks live on in `br` and a swarm may be running them, so it is archived
    /// (the released bar's Dismiss), never discarded. `.releasing` is `discard`'s own refusal.
    func phoneDiscard(_ id: UUID, token: UUID) -> String? {
        if alreadyAccepted(token, for: id) { return nil }
        guard let i = intake(id) else { return refuse("unknown_intake", id) }
        switch i.state {
        case .releasing: return refuse("release_in_progress", id)
        case .released, .partiallyReleased: return refuse("intake_released", id)
        case .discarded: return refuse("intake_moved_on", id)
        case .review where i.priorRelease != nil: return refuse("intake_released", id)
        case .triaging, .needsAnswers, .awaitingChoice, .shaping, .parked, .review, .failed, .interrupted: break
        }
        guard discard(id) else { return refuse("release_in_progress", id) }
        accept(token, for: id)
        return nil
    }

    /// Already archived is an ack: the intake is where the caller wants it. A running round is
    /// what the Mac's "Stop and archive?" asks about (`isRoundRunning`): `stopRunning` is the
    /// yes, and without it nothing changes and the answer is `round_running`.
    func phoneArchive(_ id: UUID, token: UUID, stopRunning: Bool = false) -> String? {
        if alreadyAccepted(token, for: id) { return nil }
        guard let i = intake(id) else { return refuse("unknown_intake", id) }
        if archived.contains(id) { return nil }
        guard i.state != .discarded else { return refuse("intake_moved_on", id) }
        guard i.state != .releasing else { return refuse("release_in_progress", id) }
        guard stopRunning || !isRoundRunning(id) else { return refuse("round_running", id) }
        guard archive(id, inProject: i.projectPath) else { return refuse("not_allowed", id) }
        accept(token, for: id)
        return nil
    }

    /// Not archived is an ack, for the reason `phoneArchive` gives.
    func phoneUnarchive(_ id: UUID, token: UUID) -> String? {
        if alreadyAccepted(token, for: id) { return nil }
        guard intake(id) != nil else { return refuse("unknown_intake", id) }
        guard archived.contains(id) else { return nil }
        unarchive(id)
        guard !archived.contains(id) else { return refuse("not_allowed", id) }
        accept(token, for: id)
        return nil
    }

    /// The project's archived intakes, newest archive first: what `intake.unarchive` needs ids
    /// for, since the snapshot lists only the active ones. Discarded ones are in no list.
    func phoneArchivedIntakes(project: String) -> [WireArchivedIntake] {
        let key = Self.projectKey(project)
        return intakes
            .filter { archived.contains($0.id) && $0.state != .discarded && Self.projectKey($0.projectPath) == key }
            .map { i in
                let marker = directory(i.id).appendingPathComponent(IntakeStore.archivedMarker)
                let when = (try? FileManager.default.attributesOfItem(atPath: marker.path))?[.modificationDate] as? Date
                return WireArchivedIntake(id: i.id, title: IntakeTitle(intake: i).lead, state: i.state.rawValue, archivedAt: when)
            }
            .sorted { ($0.archivedAt ?? .distantPast) > ($1.archivedAt ?? .distantPast) }
    }
}
