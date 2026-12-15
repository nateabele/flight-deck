import IntakeKit
import SwiftUI

/// The swarm side of a released intake's header. Before a swarm runs for this intake: **Run Tasks…**.
/// While this intake's own swarm runs (any state but stopped): its summary and the controls the
/// project menu has (Pause, Resume, Drain, Stop, Details), all acting on that swarm's id, and no
/// Run Tasks…, since a second launch for the intake would be refused. Another intake's swarm in
/// the project does not show here. Its banner, what went wrong, shows under them in orange. Then come the
/// landing and the branch of its work (`LaneCard`), also while no swarm runs but its branch is still there.
struct IntakeSwarmSlot: View {
    let swarm: SwarmService?
    let project: String
    let intake: UUID
    /// The intake's progress, for what the branch's lines say.
    var status: IntakeDisplayStatus? = nil
    /// The task ids the release created.
    let tasks: [String]
    let onRunTasks: (([String]) -> Void)?

    var body: some View {
        if let swarm {
            IntakeSwarmControls(swarm: swarm, project: project, intake: intake, status: status, tasks: tasks, onRunTasks: onRunTasks)
        } else {
            IntakeSwarmControls.runTasks(tasks: tasks, onRunTasks: onRunTasks)
        }
    }
}

private struct IntakeSwarmControls: View {
    @ObservedObject var swarm: SwarmService
    let project: String
    let intake: UUID
    let status: IntakeDisplayStatus?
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
           // The landing has a line of its own below, and so has the branch while it is made.
           let summary = swarm.summary(swarm: record.id, showsHold: record.hold?.kind != .preparing && swarm.landings?.view(record.id) == nil) {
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
                // Not even the space of an empty one for an intake that has main to itself.
                if LaneCard.isNeeded(record, landing: swarm.landings?.view(record.id), status: status) {
                    LaneCardLines(swarm: swarm, record: record, status: status)
                }
            }
            .font(.callout)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("intake-swarm")
        } else if let record = swarm.record(project: project, intake: intake), record.isLaneMade {
            VStack(alignment: .trailing, spacing: 6) {
                // With every task closed there is nothing left to run, only to land.
                if !isDone { Self.runTasks(tasks: tasks, onRunTasks: onRunTasks) }
                LaneCardLines(swarm: swarm, record: record, status: status)
            }
        } else {
            Self.runTasks(tasks: tasks, onRunTasks: onRunTasks)
        }
    }

    private var isDone: Bool { status?.isEveryTaskClosed == true }
}

/// The lines of a `LaneCard`, with what each lets the person do.
struct LaneCardLines: View {
    @ObservedObject var swarm: SwarmService
    let record: SwarmRecord
    let status: IntakeDisplayStatus?
    @Environment(\.controlActiveState) private var window
    @State private var isSetUp = false
    @State private var keptBecause: String?
    @State private var isRetrying = false
    /// Why the last Retry did not start.
    @State private var refusal: String?

    init(swarm: SwarmService, record: SwarmRecord, status: IntakeDisplayStatus?, refusal: String? = nil) {
        self.swarm = swarm
        self.record = record
        self.status = status
        _refusal = State(initialValue: refusal)
    }

    var body: some View {
        let landing = swarm.landings?.view(record.id)
        TimelineView(.everyMinute) { context in
            let card = LaneCard(.init(record: record, landing: landing, hasLog: swarm.landings?.log(record.id) != nil,
                                      waiting: status?.waitingForCode.isEmpty == false ? status?.waitingLine : nil,
                                      allTasksClosed: status?.isEveryTaskClosed == true, isSetUp: isSetUp, keptBecause: keptBecause),
                                now: context.date)
            VStack(alignment: .trailing, spacing: 6) {
                ForEach(card.lines, id: \.subject) { line in
                    LaneLine(line: line, isBusy: isRetrying, perform: perform)
                    if line.actions.contains(.retry), let refusal {
                        Text(refusal)
                            .laneCaption(.secondary)
                            .accessibilityIdentifier("intake-landing-refusal")
                    }
                }
            }
        }
        // Read from disk, so not in `body`: again when the person comes back, perhaps from Settings.
        .task(id: Asked(record: record.id, state: record.state, isActive: window != .inactive)) {
            if case .ready? = record.laneNote == nil ? nil : swarm.laneKeeper?.readiness(record.project) { isSetUp = true } else { isSetUp = false }
            keptBecause = swarm.keptBecause(record)
        }
        .onChange(of: landing) { refusal = nil }
    }

    private struct Asked: Equatable { var record: UUID, state: SwarmState, isActive: Bool }

    private func perform(_ action: LaneCard.Action) {
        switch action {
        case .setUp: swarm.openLaneSettings(record.project)
        case .showLog: if let log = swarm.landings?.log(record.id) { NSWorkspace.shared.open(log) }
        case .retry:
            guard !isRetrying, let landings = swarm.landings else { return }
            isRetrying = true
            refusal = nil
            Task {
                refusal = await landings.retry(record.id)
                isRetrying = false
            }
        }
    }
}

/// One line of a `LaneCard`, shared with the release bar.
struct LaneLine: View {
    let line: LaneCard.Line
    var isBusy = false
    let perform: (LaneCard.Action) -> Void

    var body: some View {
        // On a narrow card the buttons go under the text, or they squeeze a long reason into a column.
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) { text; buttons }
            VStack(alignment: .trailing, spacing: 4) {
                text
                HStack(spacing: 8) { buttons }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var text: some View {
        Text(line.text)
            .laneCaption(line.needsYou ? .orange : .secondary)
            .accessibilityIdentifier("intake-\(line.subject.rawValue)-line")
    }

    private var buttons: some View {
        ForEach(line.actions, id: \.self) { action in
            Button(Self.title(action)) { perform(action) }
                .disabled(action == .retry && isBusy)
                .accessibilityIdentifier("intake-\(line.subject.rawValue)-\(action)")
        }
        .controlSize(.small)
        .fixedSize()
    }

    static func title(_ action: LaneCard.Action) -> String {
        switch action {
        case .showLog: "Show Log"
        case .retry: "Retry"
        case .setUp: "Set Up…"
        }
    }
}

private extension View {
    /// As the swarm's banner above it.
    func laneCaption(_ color: Color) -> some View {
        font(.caption)
            .foregroundStyle(color)
            .multilineTextAlignment(.trailing)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 420, alignment: .trailing)
            .textSelection(.enabled)
    }
}
