import IntakeKit
import SwiftUI

/// The swarm side of a released intake's header. Before a swarm runs for this intake: **Run Tasks…**.
/// While this intake's own swarm runs (any state but stopped): its summary and the controls the
/// project menu has (Pause, Resume, Drain, Stop, Details), all acting on that swarm's id, and no
/// Run Tasks…, since a second launch for the intake would be refused. Another intake's swarm in
/// the project does not show here. Its banner, what went wrong, shows under them in orange.
struct IntakeSwarmSlot: View {
    let swarm: SwarmService?
    let project: String
    let intake: UUID
    /// The task ids the release created.
    let tasks: [String]
    let onRunTasks: (([String]) -> Void)?

    var body: some View {
        if let swarm {
            IntakeSwarmControls(swarm: swarm, project: project, intake: intake, tasks: tasks, onRunTasks: onRunTasks)
        } else {
            IntakeSwarmControls.runTasks(tasks: tasks, onRunTasks: onRunTasks)
        }
    }
}

private struct IntakeSwarmControls: View {
    @ObservedObject var swarm: SwarmService
    let project: String
    let intake: UUID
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
        if let record = swarm.liveRecord(project: project, intake: intake),
           let summary = swarm.summary(swarm: record.id) {
            let id = record.id
            VStack(alignment: .trailing, spacing: 6) {
                HStack(spacing: 8) {
                    Label(summary.text, systemImage: summary.banner == nil ? "airplane.departure" : "exclamationmark.triangle.fill")
                        .foregroundStyle(summary.banner == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                        .lineLimit(1)
                        .accessibilityIdentifier("intake-swarm-summary")
                    if summary.canPause {
                        Button("Pause") { swarm.pause(swarm: id) }
                            .accessibilityIdentifier("intake-swarm-pause")
                    }
                    if summary.canResume {
                        Button("Resume") { swarm.resume(swarm: id) }
                            .accessibilityIdentifier("intake-swarm-resume")
                    }
                    if summary.state == .running || summary.state == .paused {
                        Button("Drain") { swarm.drain(swarm: id) }
                            .help("Finish the tasks in progress, then stop")
                            .accessibilityIdentifier("intake-swarm-drain")
                    }
                    Button("Stop") { swarm.stop(swarm: id) }
                        .accessibilityIdentifier("intake-swarm-stop")
                    Button { showsDetails = true } label: { Image(systemName: "info.circle") }
                        .buttonStyle(.borderless)
                        .help("Swarm details")
                        .accessibilityLabel("Swarm details")
                        .accessibilityIdentifier("intake-swarm-details")
                        .popover(isPresented: $showsDetails, arrowEdge: .bottom) {
                            SwarmPopover(record: record,
                                         pools: { ledger, now in swarm.meterPools(swarm: id, ledger: ledger, now: now) },
                                         summary: summary,
                                         onPause: { swarm.pause(swarm: id) },
                                         onResume: { swarm.resume(swarm: id) })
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
