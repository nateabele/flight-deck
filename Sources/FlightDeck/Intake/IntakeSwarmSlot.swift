import IntakeKit
import SwiftUI

/// The swarm side of a released intake's header. Before a swarm runs: **Run Tasks…**. While
/// one runs for the project (any state but stopped): its summary and the controls the project
/// menu has (Pause, Resume, Drain, Stop, Details), and no Run Tasks…, since the service runs one
/// swarm per project and a second launch would be refused. Its banner, what went wrong, shows
/// under them in orange.
struct IntakeSwarmSlot: View {
    let swarm: SwarmService?
    let project: String
    /// The task ids the release created.
    let tasks: [String]
    let onRunTasks: (([String]) -> Void)?

    var body: some View {
        if let swarm {
            IntakeSwarmControls(swarm: swarm, project: project, tasks: tasks, onRunTasks: onRunTasks)
        } else {
            IntakeSwarmControls.runTasks(tasks: tasks, onRunTasks: onRunTasks)
        }
    }
}

private struct IntakeSwarmControls: View {
    @ObservedObject var swarm: SwarmService
    let project: String
    let tasks: [String]
    let onRunTasks: (([String]) -> Void)?
    @State private var showsDetails = false

    /// Run Tasks…, or nothing when there is nothing to run or no way to open the sheet.
    @ViewBuilder
    static func runTasks(tasks: [String], onRunTasks: (([String]) -> Void)?) -> some View {
        if let onRunTasks, !tasks.isEmpty {
            Button("Run Tasks…") { onRunTasks(tasks) }
                .accessibilityIdentifier("intake-run-tasks")
        }
    }

    var body: some View {
        let _ = swarm.revision
        let summary = swarm.summary(forProject: project)
        if let summary, summary.state != .stopped {
            VStack(alignment: .trailing, spacing: 6) {
                HStack(spacing: 8) {
                    Label(summary.text, systemImage: summary.banner == nil ? "airplane.departure" : "exclamationmark.triangle.fill")
                        .foregroundStyle(summary.banner == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                        .lineLimit(1)
                        .accessibilityIdentifier("intake-swarm-summary")
                    if summary.canPause {
                        Button("Pause") { swarm.pause(project: project) }
                            .accessibilityIdentifier("intake-swarm-pause")
                    }
                    if summary.canResume {
                        Button("Resume") { swarm.resume(project: project) }
                            .accessibilityIdentifier("intake-swarm-resume")
                    }
                    if summary.state == .running || summary.state == .paused {
                        Button("Drain") { swarm.drain(project: project) }
                            .help("Finish the tasks in progress, then stop")
                            .accessibilityIdentifier("intake-swarm-drain")
                    }
                    Button("Stop") { swarm.stop(project: project) }
                        .accessibilityIdentifier("intake-swarm-stop")
                    Button { showsDetails = true } label: { Image(systemName: "info.circle") }
                        .buttonStyle(.borderless)
                        .help("Swarm details")
                        .accessibilityLabel("Swarm details")
                        .accessibilityIdentifier("intake-swarm-details")
                        .popover(isPresented: $showsDetails, arrowEdge: .bottom) {
                            if let record = swarm.record(forProject: project) {
                                SwarmPopover(record: record,
                                             pools: { ledger, now in swarm.meterPools(forProject: record.project, ledger: ledger, now: now) },
                                             summary: summary,
                                             onPause: { swarm.pause(project: project) },
                                             onResume: { swarm.resume(project: project) })
                            }
                        }
                }
                .controlSize(.small)
                if let banner = summary.banner {
                    Text(banner)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 420, alignment: .trailing)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("intake-swarm-banner")
                }
            }
            .font(.callout)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("intake-swarm")
        } else {
            Self.runTasks(tasks: tasks, onRunTasks: onRunTasks)
        }
    }
}
