import FleetKit
import SwiftUI

/// A project's swarm on the phone: the summary (or banner), the pool meters, and Pause/Resume.
/// Launch and rule editing stay on the Mac (spec §8).
struct SwarmCard: View {
    let swarm: WireSwarm
    let inFlight: Bool
    let onPause: () -> Void
    let onResume: () -> Void
    var message: String?
    /// Names a swarm with no intake ("Ready tasks"); nil leaves the summary as the only line.
    var title: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .accessibilityIdentifier("swarm-card-name")
            }
            Text(SwarmStyle.cardTitle(swarm))
                .font(.subheadline.weight(.semibold))
                .accessibilityIdentifier("swarm-card-title")
            ForEach(swarm.meters, id: \.self) { meter in
                Text(SwarmStyle.meterText(meter))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(meter.state == "overSoft" || meter.state == "overHard" ? .orange : .secondary)
                    .accessibilityIdentifier("swarm-card-meter")
            }
            if let message {
                Text(message).font(.caption).foregroundStyle(.red)
                    .accessibilityIdentifier("swarm-card-error")
            }
            HStack {
                if SwarmStyle.canPause(swarm) {
                    Button("Pause", action: onPause).accessibilityIdentifier("swarm-card-pause")
                }
                if SwarmStyle.canResume(swarm) {
                    Button("Resume", action: onResume).accessibilityIdentifier("swarm-card-resume")
                }
            }
            .buttonStyle(.bordered)
            .disabled(inFlight)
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
