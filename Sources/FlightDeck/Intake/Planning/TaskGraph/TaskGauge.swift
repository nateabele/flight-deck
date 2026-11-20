import IntakeKit
import SwiftUI

/// How far a released intake's tasks have got: "Released: 12 ready · 3 in progress · 2 blocked · 40 done"
/// over a bar split by the same status colours the graph draws. A status with no tasks is left out.
/// It counts what the release wrote or touched; the Board also shows tasks only an edge names.
struct TaskGauge: View {
    let counts: [TaskSet.Status: Int]
    /// Its progress line shows under the bar, counting down by the minute.
    var eta: ETASnapshot?

    /// Left to right: the work still ahead, then under way, then finished.
    static let order: [TaskSet.Status] = [.ready, .inProgress, .blocked, .done, .deferred, .notReleased]

    static func text(_ counts: [TaskSet.Status: Int]) -> String {
        "Released: " + order.compactMap { status in
            counts[status].flatMap { $0 > 0 ? "\($0) \(TaskGraphCanvas.statusWord(status))" : nil }
        }.joined(separator: " · ")
    }

    var body: some View {
        let total = Self.order.reduce(0) { $0 + max(counts[$1] ?? 0, 0) }
        if total > 0 {
            VStack(alignment: .leading, spacing: 4) {
                Text(Self.text(counts))
                    .font(.callout)
                    .accessibilityIdentifier("task-gauge-text")
                GeometryReader { proxy in
                    HStack(spacing: 0) {
                        ForEach(Self.order.filter { (counts[$0] ?? 0) > 0 }, id: \.self) { status in
                            TaskGraphCanvas.statusColor(status)
                                .frame(width: proxy.size.width * CGFloat(counts[status] ?? 0) / CGFloat(total))
                        }
                    }
                    .clipShape(Capsule())
                }
                .frame(height: 6)
                .accessibilityHidden(true)
                if let eta {
                    TimelineView(.everyMinute) { context in
                        if let line = eta.progressLine(now: context.date) {
                            Text(line)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("task-eta-line")
                        }
                    }
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("task-gauge")
        }
    }
}
