import IntakeKit
import SwiftUI

/// The fixed rows of the per-tab Observe drawer, in display order. `assignment` (L3-S) is
/// first and appears only for a swarm agent.
enum ObserveLane: Equatable, Sendable {
    case assignment, workingOn, files, dependency, activity
}

/// A jump to another tab — the assignment lane's previous/next hand-off agents.
struct ObserveLaneLink: Equatable, Sendable {
    let title: String
    let session: UUID
}

/// One rendered row. `isUnavailable` means the poll couldn't answer this lane's question
/// at all (a degraded `FlywheelSnapshot` lane, per `FlywheelProjection.lanesUnavailable`) —
/// distinct from an available lane whose answer happens to be empty, which still renders
/// its own "nothing here" copy rather than this flag.
struct ObserveLaneRow: Equatable, Sendable {
    let lane: ObserveLane
    let title: String
    let detail: String
    let isUnavailable: Bool
    var links: [ObserveLaneLink] = []
    /// All of it, where `detail` is cut short. Shown on hover.
    var help = ""
}

/// Pure reduction from a projected `Agent` to the drawer's rows: four, plus the Assignment lane
/// first for a swarm agent. No SwiftUI, no I/O —
/// `ObserveDrawer` is a thin wiring of this plus the collapse/toggle callbacks, so every
/// decision here is unit-testable without a view host (AGENTS.md rule 2: agents can't drive
/// the real GUI, so logic that lived in the view body would be unverifiable by an agent).
struct ObserveLaneModel {
    /// Which `FlywheelProjection.lanesUnavailable` key backs each `ObserveLane`. `dependency`
    /// and `activity` both key off `depEdges`/`events`, which the projection reports
    /// separately — a lane degrades if EITHER of its inputs did, since a partial answer
    /// (edges with no timestamps, or vice versa) isn't one this drawer can render.
    private static func unavailableKeys(for lane: ObserveLane) -> [String] {
        switch lane {
        case .assignment: return []
        case .workingOn: return ["agents", "beads"]
        case .files: return ["reservations"]
        case .dependency: return ["depEdges"]
        case .activity: return ["events"]
        }
    }

    /// `nil` agent means the tab's identity never showed up in this poll (the external
    /// case documented on `FlywheelProjection.agent(for:)`) — there is no per-lane data to
    /// degrade, so the drawer itself is absent rather than showing a column of unavailable rows.
    static func lanes(for agent: FlywheelProjection.Agent?, assignment: SwarmAssignmentDetail? = nil,
                      unavailable: Set<String>) -> [ObserveLaneRow] {
        guard let agent else { return [] }
        let head = assignment.map {
            [ObserveLaneRow(lane: .assignment, title: "Assignment", detail: $0.lines.joined(separator: "\n"),
                            isUnavailable: false, links: $0.links)]
        } ?? []
        return head + [
            row(.workingOn, title: "Working on", unavailable: unavailable) {
                workingOnDetail(agent)
            },
            row(.files, title: "Files", unavailable: unavailable, help: filesHelp(agent, assignment?.contest ?? [])) {
                filesDetail(agent)
            },
            row(.dependency, title: "Dependency", unavailable: unavailable) {
                dependencyDetail(agent)
            },
            row(.activity, title: "Activity", unavailable: unavailable) {
                activityDetail(agent)
            },
        ]
    }

    private static func row(_ lane: ObserveLane, title: String, unavailable: Set<String>, help: String = "",
                             detail: () -> String) -> ObserveLaneRow {
        let degraded = unavailableKeys(for: lane).contains { unavailable.contains($0) }
        return ObserveLaneRow(lane: lane, title: title,
                               detail: degraded ? "unavailable" : detail(),
                               isUnavailable: degraded, help: degraded ? "" : help)
    }

    private static func workingOnDetail(_ agent: FlywheelProjection.Agent) -> String {
        guard let bead = agent.bead else { return "no assigned task" }
        return "\(bead.id) · \(bead.title)"
    }

    /// The most lines `filesDetail` gives, and so the height of the lane.
    static let filesLines = 2
    private static let filesNamed = 3
    private static let noFiles = "no held or waited-on files"

    private static func filesDetail(_ agent: FlywheelProjection.Agent) -> String {
        func more(_ count: Int) -> String { count > 0 ? " +\(count) more" : "" }
        var lines: [String] = []
        if !agent.holds.isEmpty {
            lines.append("held ✓ " + agent.holds.prefix(filesNamed).map(LockText.shown).joined(separator: ", ")
                         + more(agent.holds.count - filesNamed))
        }
        if let first = agent.waitsOn.first { lines.append(waitingLine(first) + more(agent.waitsOn.count - 1)) }
        return lines.isEmpty ? noFiles : lines.joined(separator: "\n")
    }

    /// Every file, and the refusal in its own words.
    private static func filesHelp(_ agent: FlywheelProjection.Agent, _ contest: [String]) -> String {
        // The contest's first line says what the waiting line does.
        let lines = agent.holds.map { "held ✓ " + LockText.shown($0) } + agent.waitsOn.map(waitingLine)
            + contest.dropFirst(agent.waitsOn.isEmpty ? 0 : 1)
        return lines.isEmpty ? noFiles : lines.joined(separator: "\n")
    }

    private static func waitingLine(_ reservation: FlywheelProjection.Reservation) -> String {
        let idleMinutes = Int(Date().timeIntervalSince(reservation.since) / 60)
        return "waiting ◔ \(LockText.shown(reservation.file)) · held by \(LockText.shownName(reservation.holder)) · idle \(idleMinutes)m"
    }

    private static func dependencyDetail(_ agent: FlywheelProjection.Agent) -> String {
        guard let reservation = agent.waitsOn.first else { return "no blocking dependency" }
        return "blocked on \(LockText.shownName(reservation.holder)) ⤢ open graph"
    }

    private static func activityDetail(_ agent: FlywheelProjection.Agent) -> String {
        guard let lastEventAt = agent.lastEventAt else { return "no recent activity" }
        let idleMinutes = Int(Date().timeIntervalSince(lastEventAt) / 60)
        return idleMinutes <= 0 ? "active just now" : "last event \(idleMinutes)m ago"
    }
}

/// Per-tab bottom drawer, mounted under `TerminalPane`. Every decision (which lanes
/// render, what their detail text says, whether a lane reads as unavailable) comes from
/// `ObserveLaneModel`, tested separately — this body only wires that model's output plus
/// the collapse/jump/open callbacks into SwiftUI, per AGENTS.md rule 2 (this view is
/// GUI-verified by hand in Task 13, not by an agent).
struct ObserveDrawer: View {
    private struct HistoryKey: Equatable { let session: UUID?; let revision: Int }

    let agent: FlywheelProjection.Agent?
    let collapsed: Bool
    let onToggleCollapse: () -> Void
    let onJumpToRootCause: () -> Void
    let onOpenDAG: () -> Void
    var assignment: SwarmAssignmentDetail? = nil
    /// The focused tab, for its hand-off history. Nil outside a swarm.
    var session: UUID? = nil
    /// Read from memory on every render; refreshed off the main thread by `.task` below.
    @ObservedObject private var handoffs = HandoffHistoryCache.shared
    /// Observed so the assignment meter follows readings, like the row's.
    @ObservedObject var usage: UsageService = .shared
    /// The swarm service's revision: a hand-off bumps it, and the log is re-read then.
    var swarmRevision: Int = 0
    var onJumpToSession: (UUID) -> Void = { _ in }

    var body: some View {
        if let agent {
            if collapsed {
                collapsedBar(agent)
            } else {
                expanded(agent)
            }
        }
    }

    private func collapsedBar(_ agent: FlywheelProjection.Agent) -> some View {
        HStack(spacing: 6) {
            statusDot(agent.status)
            Text(agent.bead?.id ?? agent.name)
                .font(.caption)
                .lineLimit(1)
            Spacer()
            Button(action: onToggleCollapse) {
                Image(systemName: "chevron.up")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Expand Observe drawer")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        // Without .contain the id is stamped onto every child, hiding the lanes' own ids.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("observe-drawer-collapsed")
    }

    private func expanded(_ agent: FlywheelProjection.Agent) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                statusDot(agent.status)
                Text(agent.name)
                    .font(.headline)
                Spacer()
                Button(action: onToggleCollapse) {
                    Image(systemName: "chevron.down")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Collapse Observe drawer")
            }

            ForEach(ObserveLaneModel.lanes(for: agent, assignment: assignment, unavailable: []), id: \.lane) { row in
                laneRow(row)
            }

            Button("Jump to root cause", action: onJumpToRootCause)
                .buttonStyle(.plain)
                .font(.caption)
        }
        .padding(8)
        // Without .contain the id is stamped onto every child, hiding the lanes' own ids.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("observe-drawer-expanded")
        .task(id: HistoryKey(session: session, revision: swarmRevision)) { if session != nil { await handoffs.refresh() } }
    }

    private func laneRow(_ row: ObserveLaneRow) -> some View {
        HStack(alignment: .top) {
            Text(row.title)
                .font(.caption.bold())
                .frame(width: 80, alignment: .leading)
            if row.lane == .assignment {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.detail).font(.caption).textSelection(.enabled)
                    if let model = assignment?.meter?.model(ledger: usage.ledger, now: Date()) { AccountMeterBar(model: model) }
                    if let session {
                        ForEach(HandoffHistory.lines(for: session, entries: handoffs.entries(for: session)), id: \.self) {
                            Text($0).font(.caption2).foregroundStyle(.secondary)
                                .accessibilityIdentifier("observe-handoff-history")
                        }
                    }
                    HStack {
                        ForEach(row.links, id: \.session) { link in
                            Button(link.title) { onJumpToSession(link.session) }
                                .buttonStyle(.link)
                                .font(.caption)
                        }
                    }
                }
                // A container id would otherwise stamp every child, hiding the detail text's value.
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("observe-lane-assignment")
            } else if row.lane == .dependency {
                Button(action: onOpenDAG) {
                    ObserveFixedLines(text: row.detail, count: 1)
                }
                .buttonStyle(.plain)
            } else if row.lane == .files {
                ObserveFixedLines(text: row.detail, count: ObserveLaneModel.filesLines)
                    .foregroundStyle(row.isUnavailable ? .secondary : .primary)
                    .help(row.help)
            } else {
                Text(row.detail)
                    .font(.caption)
                    .foregroundStyle(row.isUnavailable ? .secondary : .primary)
            }
        }
    }

    private func statusDot(_ status: AgentStatus) -> some View {
        Circle()
            .fill(color(for: status))
            .frame(width: 8, height: 8)
    }

    private func color(for status: AgentStatus) -> Color {
        switch status {
        case .active: return .green
        case .blocked: return .red
        case .stalled: return .orange
        case .external, .unknown: return .secondary
        }
    }
}

/// Always `count` lines high, whatever the text: a lane that follows the locks must not resize the
/// terminal above it. Each line is cut to fit.
struct ObserveFixedLines: View {
    let text: String
    let count: Int

    var body: some View {
        let lines = text.components(separatedBy: "\n")
        VStack(alignment: .leading, spacing: 0) {
            ForEach(0..<count, id: \.self) { index in
                Text(index < lines.count ? lines[index] : " ").lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .font(.caption)
        .contentShape(Rectangle())
    }
}

/// Redraws `content` when a project's agents or files change. Nothing else does: the rest of the
/// window observes the store, which does not publish for them.
struct ObserveRedraw<Content: View>: View {
    @ObservedObject var service: FlywheelObserveService
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}
