import FleetKit
import Foundation
import IntakeKit

/// Intakes → the phone's coarse list rows (spec §6.1). `isListed`, `summary` and `changes` are
/// pure: no I/O, no clock of their own. `summaries(for:service:)` is not — it asks the
/// service's `needsAttention`, which reads the intake's commands.jsonl.
enum IntakeSummaryProjection {
    /// The phone lists what the Mac's list does (`IntakeService.intakes(forProject:)`: not
    /// discarded, not archived). A released intake used to leave the phone three days after
    /// release, which hid plans whose swarm was still running their tasks; archiving is what
    /// takes one off both lists now.
    static func isListed(_ i: Intake) -> Bool { i.state != .discarded }

    static func summary(_ i: Intake, tape: Tape?, seats: SeatFiles?, needsAttention: Bool,
                        threadsNeedingYou: Int? = nil, status: IntakeDisplayStatus? = nil) -> WireIntakeSummary {
        var s = WireIntakeSummary(
            id: i.id, title: IntakeTitle(intake: i).lead, state: i.state.rawValue,
            needsAttention: needsAttention, preset: (i.chosenPreset ?? i.recommended)?.rawValue,
            createdAt: i.createdAt, threadsNeedingYou: threadsNeedingYou)
        switch i.state {
        case .triaging:
            s.now = "Triage"
        case .needsAnswers:
            s.now = "Clarify \(i.exchanges.count)"
            s.questionCount = i.exchanges.last?.questions.count
        case .awaitingChoice, .parked:
            s.now = "Ready"
        case .review, .releasing:
            s.now = "Review"
        case .released, .partiallyReleased:
            s.now = "Review"
            s.releasedTaskCount = i.release?.idMap.count
            // Beside the raw state, which stays: release only means planning finished.
            let progress = status ?? IntakeDisplayStatus.derive(i, taskStatuses: nil)
            s.execution = progress.execution?.rawValue
            s.landingNeedsYou = progress.execution == .landing ? progress.landingNeedsYou : nil
            s.releasedTasksDone = progress.done
            if let first = progress.waitingOn.first {
                s.waitingOn = progress.waitingOn.count > 1 ? "\(first) +\(progress.waitingOn.count - 1)" : first
            }
        case .shaping, .failed, .interrupted, .discarded:
            break
        }
        if let tape, i.state == .shaping || i.state == .failed || i.state == .interrupted {
            s.runStatus = tape.status.rawValue
            if let round = tape.roundInProgress {
                s.now = BoardModel.name(stage: round.stage, round: round.round)
            } else if let head = tape.head {
                s.now = BoardModel.name(stage: head.stage, round: head.round)
            }
            switch tape.status {
            case .running: s.clockSince = tape.roundStartedAt ?? tape.head?.createdAt
            case .failed: s.clockSince = tape.failedAt
            case .idle, .paused, .stopped: s.clockSince = tape.head?.createdAt
            case .reachedReview: s.clockSince = nil
            }
            if tape.status == .running, let round = tape.roundInProgress, let seats {
                // `.distantPast`: the row's done/failed glyph does not depend on the clock, and
                // using it keeps this function free of `now`.
                let rows = LiveSeats.rows(round: round, config: i.roundConfig, seats: seats, now: .distantPast)
                s.agentsTotal = rows.count
                s.agentsDone = rows.filter { $0.model.glyph == .done || $0.model.glyph == .failed }.count
            }
        }
        if let halt = HaltStatus.make(intake: i, tape: tape, config: i.roundConfig, failedSeatOutput: nil,
                                      rateLimitedAt: nil, available: .defaults) {
            s.haltKind = halt.kind.rawValue
            s.haltReason = halt.reason
        }
        return s
    }

    @MainActor
    static func summaries(for intakes: [Intake], service: IntakeService) -> [WireIntakeSummary] {
        intakes.filter(isListed).map { i in
            summary(i, tape: service.tapes[i.id], seats: service.seats.files(i.id), needsAttention: service.needsAttention(i),
                    threadsNeedingYou: IntakeThreadProjection.needingYou(intake: i.id, service: service),
                    status: service.displayStatus(i))
        }
    }

    /// One `projectIntakes` per project whose list differs, sorted by uuid string so a test can
    /// compare arrays. An absent key reads as nil, exactly as `FleetProjection` reads a missing
    /// cache entry — so no forced first event is needed for the mirror and the oracle to agree,
    /// and a startup refresh on a Mac with Flight Control off records nothing. A project present
    /// in `old` but gone from `new` emits nothing — `projectRemoved` already took it off the phone.
    static func changes(from old: [UUID: [WireIntakeSummary]?], to new: [UUID: [WireIntakeSummary]?]) -> [FleetEvent] {
        new.keys.sorted { $0.uuidString < $1.uuidString }.compactMap { id in
            let next = new[id] ?? nil
            return next == (old[id] ?? nil) ? nil : .projectIntakes(project: id, intakes: next)
        }
    }
}
