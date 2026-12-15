import FleetKit
import SwiftUI

/// One intake in the Sessions list (spec §4.1): a glyph tile, the title, a pill and one fact.
struct IntakeRow: View {
    let summary: WireIntakeSummary
    /// Mac clock − phone clock, the last one an intake screen learned (`FlightControlModel`).
    let offset: TimeInterval
    let frozenAt: Date?
    /// Set while the intake's session group is closed: how many sessions it hides and the loudest
    /// thing they are doing, drawn before the ask badge so a closed group never hides a session
    /// that needs you.
    var collapsed: Collapsed? = nil
    /// The intake's swarm, folded into this row (`IntakeSwarmLine`): its pause or resume control,
    /// its time left, its reason when it stopped. Nil for an intake with no live swarm.
    var swarm: IntakeSwarmLine? = nil
    var swarmBusy = false
    var onSwarmControl: (IntakeSwarmLine.Control) -> Void = { _ in }
    @Environment(\.dynamicTypeSize) private var typeSize
    /// The type is too large for the pill and the fact to share a line, or for two lines to hold a sentence.
    private var isBig: Bool { typeSize >= .xxxLarge }

    struct Collapsed: Equatable {
        let count: Int
        let status: IntakeGroupStatus?
    }

    /// Only a row with a clock redraws on a timer, and on `ClockSchedule`'s: once a second while
    /// the intake works, once a minute once an idle one is past a minute. A plain 1 s periodic
    /// timeline redrew every row every second forever, clock or not.
    var body: some View {
        if let since = summary.clockSince {
            TimelineView(ClockSchedule(since: since, offset: offset, frozenAt: frozenAt,
                                       idle: IntakeRowStyle.clockIsIdle(summary))) { context in
                row(clock: ClockPolicy.text(ClockPolicy.elapsed(since: since, now: context.date, offset: offset, frozenAt: frozenAt)))
            }
        } else {
            row(clock: nil)
        }
    }

    private func row(clock: String?) -> some View {
        let glyph = IntakeRowStyle.glyph(summary)
        return HStack(spacing: 10) {
            Image(systemName: glyph.symbol)
                .font(.footnote.weight(.bold))
                // The tile does not grow with the type, so the glyph stops where it would leave it.
                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                .frame(width: 26, height: 26)
                .foregroundStyle(glyph.tone == .attention ? Color.black : Self.color(glyph.tone))
                .background(RoundedRectangle(cornerRadius: 7).fill(
                    glyph.tone == .attention ? Color.orange : Self.color(glyph.tone).opacity(0.15)))
            VStack(alignment: .leading, spacing: 2) {
                Text(summary.title).font(.body).lineLimit(1)
                let pill = (swarm?.pill ?? IntakeRowStyle.pill(summary)).uppercased()
                // The pill then has a line to itself: beside the fact it broke inside a word ("LAND-ING").
                // One word shrinks to fit that line; several wrap between them.
                let facts = isBig ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(spacing: 6))
                facts {
                    Text(pill)
                        .font(.caption2.weight(.bold))
                        .lineLimit(isBig && !pill.contains(" ") ? 1 : nil)
                        .minimumScaleFactor(isBig ? 0.5 : 1)
                        .foregroundStyle(swarm?.pill == nil ? Self.color(glyph.tone) : Color.secondary)
                    if let fact = swarm?.fact {
                        Text(fact).font(.caption).lineLimit(1)
                            .foregroundStyle(swarm?.tone == .error ? Color.red : Color.orange)
                    } else if let fact = [IntakeRowStyle.fact(summary, clock: clock), swarm?.suffix]
                        .compactMap({ $0 }).joined(separator: " · ").nonEmpty {
                        Text(fact).font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                if let landing = swarm?.landing {
                    // Why a landing stopped comes last in the Mac's sentence, and one line cut it. In large
                    // type two did as well.
                    LandingLine(landing: landing, offset: offset, frozenAt: frozenAt)
                        .lineLimit(isBig ? nil : 2)
                }
            }
            Spacer(minLength: 0)
            if let collapsed {
                HStack(spacing: 5) {
                    Text("\(collapsed.count)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(collapsed.status == nil ? Color.secondary : Color.accentColor)
                    switch collapsed.status {
                    case .waiting:
                        Image(systemName: "questionmark.circle.fill").font(.caption).foregroundStyle(.orange)
                    case .busy:
                        ProgressView().controlSize(.mini)
                    case nil:
                        EmptyView()
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Self.collapsedLabel(collapsed))
                .accessibilityIdentifier("intake-group-collapsed")
            }
            // Ask threads waiting on the person: a count, so a closed project's header badge and
            // this row agree on why the intake is asking.
            if let badge = IntakeRowStyle.threadsBadge(summary), let n = summary.threadsNeedingYou {
                Text("✦ \(n)").font(.caption2.weight(.bold))
                    .padding(.horizontal, 7).padding(.vertical, 1)
                    .background(Capsule().fill(Color.orange))
                    .foregroundStyle(.black)
                    .accessibilityLabel(badge)
            }
            if let control = swarm?.control {
                // Borderless, like the group chevron: it takes its own tap inside the link's row.
                Button { onSwarmControl(control) } label: {
                    Image(systemName: control == .pause ? "pause.fill" : "play.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(control == .pause ? Color.primary : Color.green)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(control == .pause ? Color.secondary.opacity(0.18) : Color.green.opacity(0.2)))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(swarmBusy)
                .opacity(swarmBusy ? 0.35 : 1)
                .accessibilityLabel(control == .pause ? "Pause swarm" : "Resume swarm")
                .accessibilityIdentifier("intake-swarm-control")
            }
        }
        .accessibilityElement(children: .contain)
    }

    static func collapsedLabel(_ c: Collapsed) -> String {
        let sessions = "\(c.count) session\(c.count == 1 ? "" : "s") hidden"
        switch c.status {
        case .waiting: return sessions + ", one needs you"
        case .busy: return sessions + ", working"
        case nil: return sessions
        }
    }

    static func color(_ tone: IntakeTone) -> Color {
        switch tone {
        case .live: .accentColor
        case .attention: .orange
        case .failure: .red
        case .quiet: .secondary
        }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
