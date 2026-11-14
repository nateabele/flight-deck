import IntakeKit
import SwiftUI

/// What the Task inspector shows with no task selected: the set at a glance — how many tasks in
/// how many waves, what kinds, their status, the longest chain, and what review still has to look
/// at. Counts the tasks the plan writes or touches; a task only an edge names is "existing".
struct TaskSetSummary: Equatable {
    var total: Int
    var waves: Int
    /// "3 new · 1 follow-up · 1 edit", nil when there are none.
    var kinds: String?
    /// The existing tasks the plan's links name but leave alone.
    var existing: Int
    var status: [TaskSet.Status: Int]
    /// Tasks per wave, first wave first.
    var perWave: [Int]
    /// The longest dependency chain, first wave first; empty when no task waits on another.
    var criticalPath: [String]
    var drifted: [String]
    var dropped: Int
    var edited: Int

    init(_ set: TaskSet) {
        let planned = set.nodes.filter { $0.origin != .existing && !$0.isDropped }
        total = planned.count
        let lastWave = planned.map(\.wave).max() ?? -1
        waves = lastWave + 1
        perWave = (0...max(lastWave, 0)).map { w in planned.filter { $0.wave == w }.count }
        if planned.isEmpty { perWave = [] }
        var counts: [String: Int] = [:]
        for node in planned {
            let key = switch node.origin {
            case .new: "new"
            case .followUp: "follow-up"
            case .edit: "edit"
            case .reopen: "reopen"
            case .existing: "existing"
            }
            counts[key, default: 0] += 1
        }
        let parts: [String] = [("new", "new", "new"), ("follow-up", "follow-up", "follow-ups"),
                               ("edit", "edit", "edits"), ("reopen", "reopen", "reopens")].compactMap { key, one, many in
            guard let n = counts[key], n > 0 else { return nil }
            return "\(n) \(n == 1 ? one : many)"
        }
        kinds = parts.isEmpty ? nil : parts.joined(separator: " · ")
        existing = set.nodes.filter { $0.origin == .existing }.count
        status = set.statusCounts
        let path = set.criticalPath
        criticalPath = path.count >= 2 ? path : []
        drifted = planned.filter { $0.drift != nil }.map(\.id)
        dropped = set.nodes.filter { $0.isDropped && $0.origin != .existing }.count
        edited = planned.filter { !$0.reviewEdited.isEmpty }.count
    }

    /// "12 tasks in 4 waves".
    var headline: String {
        let tasks = "\(total) \(total == 1 ? "task" : "tasks")"
        return waves > 1 ? "\(tasks) in \(waves) waves" : tasks
    }

    /// "Links to 3 existing tasks", nil with none.
    var existingLine: String? {
        existing == 0 ? nil : "Links to \(existing) existing \(existing == 1 ? "task" : "tasks")"
    }

    /// "2 drifted · 1 dropped · 3 edited in review", nil when review has nothing to show.
    var reviewLine: String? {
        let parts = [(drifted.count, "drifted"), (dropped, "dropped"), (edited, "edited in review")]
            .filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// The summary drawn: a headline, a status bar, the waves as a small histogram, the longest
/// chain (each task a link that selects it) and review's open items.
struct TaskSetSummaryView: View {
    let set: TaskSet
    var onSelect: (String) -> Void

    var body: some View {
        let summary = TaskSetSummary(set)
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(summary.headline).font(.headline)
                if let kinds = summary.kinds { Text(kinds).font(.callout).foregroundStyle(.secondary) }
                if let existing = summary.existingLine { Text(existing).font(.caption).foregroundStyle(.secondary) }
            }
            if summary.total > 0 { statusBar(summary.status) }
            if summary.perWave.count > 1 { waves(summary.perWave) }
            if !summary.criticalPath.isEmpty { chain(summary.criticalPath) }
            if let review = summary.reviewLine { attention(review, drifted: summary.drifted) }
            Text(TaskInspector.placeholder).font(.caption).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("task-inspector-empty")
    }

    private func heading(_ text: String) -> some View {
        Text(text).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
    }

    private func statusBar(_ counts: [TaskSet.Status: Int]) -> some View {
        let shown = TaskGauge.order.filter { (counts[$0] ?? 0) > 0 }
        let total = shown.reduce(0) { $0 + (counts[$1] ?? 0) }
        return VStack(alignment: .leading, spacing: 5) {
            heading("Status")
            GeometryReader { proxy in
                HStack(spacing: 1) {
                    ForEach(shown, id: \.self) { status in
                        TaskGraphCanvas.statusColor(status)
                            .frame(width: max(0, proxy.size.width - CGFloat(shown.count - 1)) * CGFloat(counts[status] ?? 0) / CGFloat(max(total, 1)))
                    }
                }
            }
            .frame(height: 6)
            .clipShape(Capsule())
            HStack(spacing: 10) {
                ForEach(shown, id: \.self) { status in
                    HStack(spacing: 4) {
                        Circle().fill(TaskGraphCanvas.statusColor(status)).frame(width: 7, height: 7)
                        Text("\(counts[status] ?? 0) \(TaskGraphCanvas.statusWord(status))").font(.caption)
                    }
                }
            }
            .foregroundStyle(.secondary)
        }
    }

    private func waves(_ perWave: [Int]) -> some View {
        let most = max(perWave.max() ?? 1, 1)
        return VStack(alignment: .leading, spacing: 5) {
            heading("Waves")
            HStack(alignment: .bottom, spacing: 3) {
                ForEach(Array(perWave.enumerated()), id: \.offset) { i, n in
                    VStack(spacing: 2) {
                        Text("\(n)").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        RoundedRectangle(cornerRadius: 2).fill(Color.accentColor.opacity(0.55))
                            .frame(height: max(3, 34 * CGFloat(n) / CGFloat(most)))
                        Text("\(i + 1)").font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: 28)
                    .help("Wave \(i + 1): \(n) \(n == 1 ? "task" : "tasks")")
                }
            }
        }
    }

    private func chain(_ path: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            heading("Longest chain · \(path.count) tasks")
            ForEach(Array(path.enumerated()), id: \.element) { i, id in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(i + 1)").font(.caption2.monospacedDigit()).foregroundStyle(.tertiary).frame(width: 14, alignment: .trailing)
                    Button { onSelect(id) } label: {
                        Text(set.node(id)?.title ?? id).font(.callout).multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .buttonStyle(.link)
                    .foregroundStyle(.primary)
                }
            }
        }
    }

    private func attention(_ line: String, drifted: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            heading("Review")
            Text(line).font(.callout)
            if let first = drifted.first {
                Button(drifted.count == 1 ? "Show the drifted task" : "Show the first drifted task") { onSelect(first) }
                    .buttonStyle(.link).font(.caption)
            }
        }
    }
}
