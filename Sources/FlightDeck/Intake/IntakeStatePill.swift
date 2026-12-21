import IntakeKit
import SwiftUI

/// The state pill drawn beside an intake in the list row and again in the detail header.
///
/// Mirrors `SessionStatusIcon`'s colour language rather than inventing a new one: orange
/// means "needs your attention" (the same meaning `.waiting` carries there), the accent
/// colour means the agent is actively working, green means every task is done, and everything
/// else is a resting or terminal state that should not pull the eye.
struct IntakeStatePill: View {
    let intake: Intake
    /// The intake's tape while `.shaping` (`IntakeService.tapes`), so the pill can say where
    /// the rounds are rather than just "Shaping".
    var tape: Tape? = nil
    /// A released intake's progress (`IntakeService.displayStatus`). Without it a released intake
    /// reads Executing: release finished planning, and nothing says its tasks are done.
    var status: IntakeDisplayStatus? = nil

    var body: some View {
        let tint = Self.tint(for: status ?? IntakeDisplayStatus.derive(intake, taskStatuses: nil))
        Text(Self.label(for: intake, tape: tape, status: status))
            .font(.caption.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.15), in: Capsule())
            .accessibilityIdentifier("intake-state-pill")
    }

    /// Pure so every case can be pinned by `IntakeStatePillTests`. Takes the whole `Intake`
    /// rather than just `IntakeState` because a released intake's words come from its tasks
    /// (`status`), not from the state. A release that wrote no tasks has none to follow and keeps
    /// the old "released · N steps": steps, not beads, as `appliedSteps` counts every recheck and
    /// edge too.
    static func label(for intake: Intake, tape: Tape? = nil, status: IntakeDisplayStatus? = nil) -> String {
        let status = status ?? IntakeDisplayStatus.derive(intake, taskStatuses: nil)
        if let execution = status.execution { return executionLabel(status, execution) }
        switch intake.state {
        case .triaging: return "triaging"
        case .needsAnswers: return "needs answers"
        case .awaitingChoice: return "choose fidelity"
        case .shaping: return tape.map(ShapingModel.pillLabel(for:)) ?? "Shaping"
        case .parked: return "parked"
        case .review: return "review"
        case .releasing: return "releasing"
        case .released:
            let n = intake.release?.appliedSteps ?? 0
            return "released · \(n) step\(n == 1 ? "" : "s")"
        case .partiallyReleased: return "partial"
        case .failed: return "failed"
        case .interrupted: return "interrupted"
        case .discarded: return "discarded"
        }
    }

    /// "Executing · 2 of 3" while tasks run, "Blocked", "Completed"; a partial release leads with
    /// "Partial" so the warning is never lost.
    private static func executionLabel(_ status: IntakeDisplayStatus, _ execution: IntakeDisplayStatus.Execution) -> String {
        var label = status.word ?? execution.word
        if execution != .completed, let done = status.done, let total = status.total { label += " · \(done) of \(total)" }
        return status.isPartial ? "Partial · " + label : label
    }

    /// The state as the detail header's eyebrow names it ("INTAKE · SHAPING", spec §3): the
    /// stage in a word or two. The pill's `label` says where inside the stage things are; the
    /// header has the live card for that, so it names the stage only.
    static func stateName(_ state: IntakeState) -> String {
        switch state {
        case .triaging: "Triaging"
        case .needsAnswers: "Needs answers"
        case .awaitingChoice: "Choose fidelity"
        case .shaping: "Shaping"
        case .parked: "Parked"
        case .review: "Review"
        case .releasing: "Releasing"
        case .released: "Executing"
        case .partiallyReleased: "Partially released"
        case .failed: "Failed"
        case .interrupted: "Interrupted"
        case .discarded: "Discarded"
        }
    }

    /// The eyebrow for a derived status: the tasks' word for a released intake, with the warning
    /// kept for a partial release; the stage's own name for every other state.
    static func stateName(_ status: IntakeDisplayStatus) -> String {
        guard let execution = status.execution else { return stateName(status.state) }
        let word = status.word ?? execution.word
        return status.isPartial ? "Partially released · \(word)" : word
    }

    /// A derived status's colour: Completed is green, Blocked and Paused are orange (nothing moves
    /// until a person acts), Waiting is neutral (it waits on other work, not on you), as is Landing until it
    /// has stopped and needs you, and Executing the accent of work in progress. A partial release is the warning's orange
    /// whatever its tasks do.
    static func tint(for status: IntakeDisplayStatus) -> Color {
        guard let execution = status.execution, !status.isPartial else { return tint(for: status.state) }
        switch execution {
        case .executing, .starting: return .accentColor
        case .blocked, .waitingOnYou, .stalled, .unstaffed, .paused: return .orange
        case .landing: return status.landingNeedsYou ? .orange : .secondary
        case .waiting: return .secondary
        case .completed: return .green
        }
    }

    static func tint(for state: IntakeState) -> Color {
        switch state {
        case .needsAnswers, .awaitingChoice, .review, .partiallyReleased, .failed, .interrupted:
            return .orange
        case .triaging, .releasing, .shaping:
            return .accentColor
        case .released:
            // Release only finished planning: the tasks are what come next (`tint(for: status)`).
            return .accentColor
        case .parked, .discarded:
            return .secondary
        }
    }
}
