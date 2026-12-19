import FleetKit
import SwiftUI

/// A swarm with no intake row to live on (Run Ready Tasks, an archived intake's): its name, what it
/// is doing or why it stopped, and the intake row's own pause button. Account usage, launch and
/// rule editing stay on the Mac (spec §8).
struct SwarmCard: View {
    let swarm: WireSwarm
    let inFlight: Bool
    let onPause: () -> Void
    let onResume: () -> Void
    var message: String?
    /// Names a swarm with no intake ("Ready tasks"); nil leaves the summary as the only line.
    var title: String?

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                if let title {
                    Text(title).font(.body).lineLimit(1)
                        .accessibilityIdentifier("swarm-card-name")
                }
                Text(message ?? SwarmStyle.cardTitle(swarm))
                    .font(.caption)
                    .foregroundStyle(message != nil ? Color.red : swarm.banner != nil ? .orange : .secondary)
                    .lineLimit(2)
                    .accessibilityIdentifier(message == nil ? "swarm-card-title" : "swarm-card-error")
            }
            Spacer(minLength: 0)
            // Draining can do both; play resumes it, and the project header's menu still offers Pause.
            if SwarmStyle.canResume(swarm) {
                SwarmControlButton(control: .resume, busy: inFlight, action: onResume)
                    .accessibilityIdentifier("swarm-card-resume")
            } else if SwarmStyle.canPause(swarm) {
                SwarmControlButton(control: .pause, busy: inFlight, action: onPause)
                    .accessibilityIdentifier("swarm-card-pause")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("swarm-card")
    }
}

/// A landing in the Mac's words, with how long it has been at it. On its own timer, so a clock that
/// ticks redraws this line and not the row or the list around it.
struct LandingLine: View {
    let landing: LandingNote
    /// As `IntakeRow`'s.
    let offset: TimeInterval
    let frozenAt: Date?

    var body: some View {
        Group {
            if let since = landing.since {
                TimelineView(ClockSchedule(since: since, offset: offset, frozenAt: frozenAt,
                                           idle: LandingStyle.clockIsIdle(landing))) { context in
                    line(clock: ClockPolicy.text(ClockPolicy.elapsed(since: since, now: context.date, offset: offset, frozenAt: frozenAt)))
                }
            } else {
                line(clock: nil)
            }
        }
        .accessibilityIdentifier("landing-line")
    }

    private func line(clock: String?) -> some View {
        Text(LandingStyle.text(landing, clock: clock))
            .font(.caption.monospacedDigit())
            .foregroundStyle(landing.needsYou ? Color.orange : Color.secondary)
    }
}

/// Pause or resume one swarm: a 30pt circle with a 44pt target. Borderless, like the group chevron,
/// so it takes its own tap inside a link's row.
struct SwarmControlButton: View {
    let control: IntakeSwarmLine.Control
    let busy: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: control == .pause ? "pause.fill" : "play.fill")
                .font(.caption.weight(.bold))
                .foregroundStyle(control == .pause ? Color.primary : Color.green)
                .frame(width: 30, height: 30)
                .background(Circle().fill(control == .pause ? Color.secondary.opacity(0.18) : Color.green.opacity(0.2)))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(busy)
        .opacity(busy ? 0.35 : 1)
        .accessibilityLabel(control == .pause ? "Pause swarm" : "Resume swarm")
    }
}
