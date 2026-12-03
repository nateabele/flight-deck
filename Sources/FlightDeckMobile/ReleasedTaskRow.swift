import FleetKit
import SwiftUI

/// The words under a released task's title, by state, decided here so a test can run them:
/// Blocked "Blocked · QuietChapel asked you 14 m ago", Gate "Gate · outside the swarm · holds 61",
/// Running "Running · PinkPelican · 18m of ~25m", Ready "Ready", Waiting "Waiting on 2 · Wave 4",
/// Done "Done · 32m". A part the Mac did not send is left out, never guessed.
enum ReleasedTaskMeta {
    static func line(_ entry: ReleasedTaskIndex.Entry, index: ReleasedTaskIndex, now: Date = Date()) -> String {
        switch entry.state {
        case .blocked:
            guard let blocker = entry.task?.blocker else { return "Blocked" }
            return "Blocked · \(blocker.agentName) asked you" + (blocker.since.map { " " + ago($0, now: now) } ?? "")
        case .gate:
            let holds = index.holds(entry.id)
            return "Gate · outside the swarm" + (holds > 0 ? " · holds \(holds)" : "")
        case .running:
            var parts = ["Running"]
            if let holder = entry.task?.holder { parts.append(holder) }
            if let task = entry.task {
                let est = task.estimateMinutes.map { task.estimateIsFallback == true ? "~?" : ETAFormat.duration(Double($0)) }
                switch (task.elapsedMinutes, est) {
                case (let elapsed?, let est?): parts.append("\(elapsed)m of \(est)")
                case (let elapsed?, nil): parts.append("\(elapsed)m")
                case (nil, let est?): parts.append("est \(est)")
                case (nil, nil): break
                }
            }
            return parts.joined(separator: " · ")
        case .ready:
            return "Ready"
        case .waiting:
            let open = entry.dependsOn.filter { index.state($0).map { $0 != .done } ?? false }.count
            var parts = [open > 0 ? "Waiting on \(open)" : "Waiting"]
            if let wave = entry.wave { parts.append("Wave \(wave + 1)") }
            return parts.joined(separator: " · ")
        case .done:
            return entry.task?.actualMinutes.map { "Done · \($0)m" } ?? "Done"
        case .notReleased:
            return "Not released"
        }
    }

    /// "just now", "14 m ago", "3 h ago", "2 d ago".
    static func ago(_ date: Date, now: Date) -> String {
        let minutes = Int(max(0, now.timeIntervalSince(date)) / 60)
        switch minutes {
        case 0: return "just now"
        case 1..<60: return "\(minutes) m ago"
        case 60..<(60 * 24): return "\(minutes / 60) h ago"
        default: return "\(minutes / (60 * 24)) d ago"
        }
    }

    static func tint(_ state: ReleasedTaskState) -> Color {
        switch state {
        case .blocked: .red
        case .gate: .orange
        default: .secondary
        }
    }
}

/// One released task as a row, shared by the Now view, the Map and the List: its state glyph in its
/// tint, the title (two lines, no id), and one line saying where the task stands. The caller wraps
/// it in whatever opens the task.
struct ReleasedTaskRow: View {
    let entry: ReleasedTaskIndex.Entry
    let index: ReleasedTaskIndex

    var body: some View {
        let meta = ReleasedTaskMeta.line(entry, index: index)
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: entry.state.symbol)
                .font(.system(size: 22))
                .foregroundStyle(entry.state.tint)
                .frame(width: 26)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(meta)
                    .font(.caption)
                    .foregroundStyle(ReleasedTaskMeta.tint(entry.state))
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(entry.state.word), \(entry.title)")
        .accessibilityValue(meta)
    }
}
