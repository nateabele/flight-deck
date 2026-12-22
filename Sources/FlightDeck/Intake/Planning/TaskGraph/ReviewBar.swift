import FleetKit
import IntakeKit
import SwiftUI

/// The review's control bar, pinned under the task views from `.review` on (spec §7.1): what
/// release will write, counted; the drift count, which selects the next drifted task; a
/// disclosure for the export, its refusal, visual warnings and carried notes; and **Send Back…**
/// (the selected tasks, with a note; hidden for a single task) and **Release**, whose help says
/// why when it is disabled. Discard sits alone on the leading
/// edge, as it did in the action bar this replaces. Each drifted op's Confirm and Drop, and an
/// in-progress edit's holder and rating, are the selected task's, in the inspector (spec §7.6).
struct ReviewBar: View {
    let service: IntakeService
    let intake: Intake
    /// Nil until the task graph has been read for drift (`IntakeService.reviewModel`).
    let review: ReleaseReview?
    /// The last read came back empty: the bar says so and offers Retry — with Release held when
    /// there is no earlier read, over the earlier read when there is.
    let loadFailed: Bool
    var onDiscard: (() -> Void)?
    /// The drift count was clicked: select the next drifted task.
    var onNextDrifted: () -> Void = {}
    var onRetry: () -> Void = {}
    /// The review's tasks simulated at their auto cap (`IntakeService.reviewETA`); nil with no estimate.
    var eta: ETAResult?
    /// Whose inspector field has the keyboard, when one does: ⌘↩ commits that field instead.
    @ObservedObject var tasks: TaskFocusModel
    /// The project's swarms, which decide where the released tasks will run. Nil says nothing about it.
    var swarm: SwarmService?

    @State private var releasing = false
    @State private var showsETA = false
    @State private var expanded: Bool

    init(service: IntakeService, intake: Intake, review: ReleaseReview?, loadFailed: Bool = false,
         expanded: Bool = false, onDiscard: (() -> Void)? = nil, onNextDrifted: @escaping () -> Void = {},
         onRetry: @escaping () -> Void = {}, eta: ETAResult? = nil, tasks: TaskFocusModel = TaskFocusModel(), swarm: SwarmService? = nil) {
        self.service = service
        self.intake = intake
        self.review = review
        self.loadFailed = loadFailed
        self.onDiscard = onDiscard
        self.onNextDrifted = onNextDrifted
        self.onRetry = onRetry
        self.eta = eta
        self.tasks = tasks
        self.swarm = swarm
        _expanded = State(initialValue: expanded)
    }

    /// Indexed by stable index, edits applied.
    private var ops: [ChangeOp] { service.reviewOps(intake.id) }

    /// Drops and confirms read off the intake, which publishes them at once; the drift, titles
    /// and export off the last read.
    private var model: ReviewBarModel {
        ReviewBarModel(ops: ops, drift: review?.drift ?? [:], dropped: intake.droppedOps, confirmed: intake.confirmedDrift,
                       titles: review?.titles ?? [:], export: review?.export, exportRefusal: review?.exportRefusal,
                       eta: eta, calibration: service.cachedCalibration(project: intake.projectPath))
    }

    private var busy: Bool { releasing || intake.state == .releasing }

    var body: some View {
        let model = model
        VStack(alignment: .leading, spacing: 0) {
            if expanded {
                ScrollView { details(model).padding(.horizontal, 16).padding(.vertical, 10) }
                    .frame(maxHeight: 260)
                    .fixedSize(horizontal: false, vertical: true)
                    .disabled(busy)
                Divider()
            }
            // Why the last Release was refused (drift moved, graph unreadable, …): it lands back
            // in review with nothing written, and the bar keeps the reason in view. Red: a failure.
            if let failure = intake.failure {
                Text(failure)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
                    .accessibilityIdentifier("review-bar-failure")
            }
            if let swarm, !busy { ReleaseLaneLine(swarm: swarm, project: intake.projectPath, intake: intake.id) }
            HStack(spacing: 8) {
                if let onDiscard {
                    Button("Discard", role: .destructive, action: onDiscard)
                        .disabled(busy)
                        .accessibilityIdentifier("intake-discard")
                }
                counts(model)
                Spacer(minLength: 8)
                Button { expanded.toggle() } label: {
                    // The details open upward, over the bar: the chevron points where they go.
                    Label("Details", systemImage: expanded ? "chevron.down" : "chevron.up")
                        .labelStyle(.titleAndIcon)
                        .imageScale(.small)
                }
                .buttonStyle(.borderless)
                .help(expanded ? "Hide what release writes" : "Show what release writes, and anything to resolve first")
                .accessibilityIdentifier("review-bar-details")
                // A single task has no planning rounds to send it back to.
                if DetailLayout.showsPlanToggle(preset: intake.chosenPreset) { sendBackButton }
                releaseButton(model)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(UIText.releaseSheetTitle)
        .accessibilityIdentifier("review-bar")
        // Asked for here or by the inspector's Send Back… (`TaskFocusModel.sendBack`).
        .sheet(item: $tasks.sendBack) { request in
            SendBackSheet(titles: request.chosen.map { tasks.tasks?.node($0)?.title ?? $0 }, note: request.note,
                          onSend: { [service, id = intake.id] note in
                              let refusal = service.sendBack(id, note: note, chosen: request.chosen)
                              if refusal == nil { tasks.sendBack = nil }
                              return refusal
                          },
                          onCancel: { tasks.sendBack = nil })
        }
    }

    // MARK: - Send back

    /// The review's own selected tasks — never a round's, from the plan area's task views.
    private var chosen: [String] { tasks.editable ? tasks.chosen : [] }

    private var sendBackButton: some View {
        let chosen = chosen
        return Button("Send Back…") { tasks.sendBack = SendBackRequest(chosen: chosen) }
            .disabled(busy || chosen.isEmpty)
            .help(ReviewBarModel.sendBackHelp(selected: chosen.count))
            .accessibilityIdentifier("review-bar-send-back")
    }

    // MARK: - Counts

    private func counts(_ model: ReviewBarModel) -> some View {
        HStack(spacing: 6) {
            Text(model.countsLine)
                .accessibilityIdentifier("intake-review-counts")
            if let dropped = model.droppedLine {
                Text("·").foregroundStyle(.tertiary)
                Text(dropped).foregroundStyle(.secondary)
            }
            if let line = model.etaLine {
                Text("·").foregroundStyle(.tertiary)
                Button(line) { showsETA.toggle() }
                    .buttonStyle(.link)
                    .foregroundStyle(.secondary)
                    .popover(isPresented: $showsETA, arrowEdge: .top) {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(model.etaDetails, id: \.self) { Text($0).font(.callout) }
                        }
                        .padding(12)
                        .accessibilityIdentifier("review-bar-eta-details")
                    }
                    .accessibilityIdentifier("review-bar-eta")
            }
            if let drift = model.driftCount {
                Text("·").foregroundStyle(.tertiary)
                Button(drift, action: onNextDrifted)
                    .buttonStyle(.link)
                    .foregroundStyle(.orange)
                    .help(review.map { DetailLayout.driftLine($0.drift, confirmed: intake.confirmedDrift,
                                                              dropped: intake.droppedOps) + " Click to show the next one." } ?? "")
                    .accessibilityIdentifier("intake-review-drift")
            }
            if model.exportBlocksRelease {
                Text("·").foregroundStyle(.tertiary)
                Button { expanded = true } label: { Label("Export", systemImage: "exclamationmark.triangle.fill") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.orange)
                    .help(model.exportRefusal ?? "")
                    .accessibilityIdentifier("review-bar-export-warning")
            }
            if review != nil, loadFailed {
                // A re-read failed: the last read stays, and says it is the last one.
                Text("·").foregroundStyle(.tertiary)
                Text("Couldn't refresh — showing the last loaded review.").foregroundStyle(.orange)
                    .accessibilityIdentifier("review-bar-stale")
                Button("Retry", action: onRetry)
                    .buttonStyle(.link)
                    .accessibilityIdentifier("review-bar-retry")
            } else if ReviewBarModel.current(review, for: intake) == nil, intake.state == .review {
                // Only review reads the graph: a release in flight has nothing left to check. A
                // read of an earlier patch is being replaced, so it checks as if there were none.
                Text("·").foregroundStyle(.tertiary)
                if loadFailed {
                    Text("Couldn't check the task graph").foregroundStyle(.secondary)
                    Button("Retry", action: onRetry)
                        .buttonStyle(.link)
                        .accessibilityIdentifier("review-bar-retry")
                } else {
                    ProgressView().controlSize(.small)
                    Text("Checking for changes since triage…").foregroundStyle(.secondary)
                }
            }
        }
        .font(.callout)
        .lineLimit(1)
    }

    // MARK: - Release

    @ViewBuilder
    private func releaseButton(_ model: ReviewBarModel) -> some View {
        if busy {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Releasing…").foregroundStyle(.secondary)
            }
            .accessibilityIdentifier("review-bar-releasing")
        } else {
            let current = ReviewBarModel.current(review, for: intake)
            Button(model.releaseButton) {
                // Synchronous, before the Task: a second click landing before this re-renders
                // the button still sees `releasing` and bails, so release is entered once.
                guard !releasing else { return }
                // A click doesn't take the keyboard from an inspector field, so what it holds is
                // committed here; a refused commit releases nothing, and the field says why.
                guard tasks.commitPending() else { return }
                releasing = true
                Task {
                    await service.release(intake.id)
                    releasing = false
                }
            }
            .buttonStyle(.borderedProminent)
            // ⌘↩, not Return: Return belongs to the task search field above, and Release writes.
            // Not while an inspector field is being edited: there ⌘↩ commits the field.
            .screenShortcut(model.releaseButton, tasks.editingField ? nil : KeyboardShortcut(.return, modifiers: .command))
            .disabled(current == nil || !model.canRelease)
            .help(model.releaseHelp ?? (current == nil ? "Release waits until the task graph is checked for changes since triage." : ""))
            .accessibilityIdentifier("review-bar-release")
        }
    }

    // MARK: - Details

    @ViewBuilder
    private func details(_ model: ReviewBarModel) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let review {
                VStack(alignment: .leading, spacing: 3) {
                    Text(summary(review)).font(.caption).foregroundStyle(.secondary)
                    Text(DetailLayout.driftLine(review.drift, confirmed: intake.confirmedDrift, dropped: intake.droppedOps))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            exportSection(model.exportLines)
            // Why release would refuse to export (A-M4), before Release is pressed; and the visual
            // citations validation dropped (A-I2), which release goes ahead without.
            if let refusal = review?.exportRefusal {
                Text(refusal).font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("review-bar-export-refusal")
                // Placeholders never made (A2-4): the way on, without editing the plan.
                if !(review?.unmadePlaceholders.isEmpty ?? true) {
                    HStack(spacing: 8) {
                        Button("Release without them") { service.chooseUnmadePlaceholders(intake.id, .drop); onRetry() }
                            .accessibilityIdentifier("review-bar-unmade-drop")
                        Button("Keep them as notes") { service.chooseUnmadePlaceholders(intake.id, .keep); onRetry() }
                            .accessibilityIdentifier("review-bar-unmade-keep")
                    }
                    .controlSize(.small)
                }
            }
            if let prior = intake.priorRelease {
                let n = prior.idMap.count
                Text("Finishing a release that stopped partway: \(n) task\(n == 1 ? " is" : "s are") already made and will be kept, not made again.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("review-bar-resumed")
            }
            // What the task tracker would refuse, each by task: Release stays blocked until they are edited.
            ForEach(model.trackerProblems.map(\.message), id: \.self) { problem in
                Text(problem).font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("review-bar-tracker-refusal")
            }
            ForEach(review?.visualWarnings ?? [], id: \.self) { warning in
                Text(warning).font(.caption2).foregroundStyle(.orange)
            }
            if let carried = notesCarried {
                Text(carried).font(.caption2).foregroundStyle(.secondary)
                    .accessibilityIdentifier("review-bar-notes-carried")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The repo files and the commit (spec §12, "Confirmation").
    @ViewBuilder
    private func exportSection(_ lines: [String]) -> some View {
        if let head = lines.first, let tail = lines.last, lines.count >= 2 {
            VStack(alignment: .leading, spacing: 2) {
                Text(head).font(.caption).bold()
                ForEach(Array(lines.dropFirst().dropLast().enumerated()), id: \.offset) { _, path in
                    Text(path).font(.system(.caption2, design: .monospaced)).foregroundStyle(.secondary)
                }
                Text(tail).font(.caption2).foregroundStyle(.secondary)
            }
            .accessibilityIdentifier("review-bar-export")
        }
    }

    // MARK: - Helpers

    /// The release's own summary, with what it will send to holders. Drifted ops are counted as
    /// release will write them — against the live state — or a task claimed since triage would
    /// add a notice this never mentions.
    private func summary(_ review: ReleaseReview) -> String {
        var ops = self.ops
        for (n, live) in review.livePre where n < ops.count {
            ops[n] = IntakeService.refreshing(ops[n], to: live,
                                              rating: intake.ratingOverrides[n] ?? suggestedRating(review, n),
                                              reason: driftReason(review, n) ?? "")
        }
        return ReleaseSummary.text(
            ops, drift: ReviewBarModel.parallel(review.drift, count: ops.count), dropped: intake.droppedOps,
            ratings: intake.ratingOverrides,
            hasSession: { [service, project = intake.projectPath] in service.holderHasSession(project: project, agent: $0) })
    }

    /// "1 note carried into task notes" (spec §10) — absent when the rounds consumed none.
    private var notesCarried: String? {
        let n = service.consumedNotesCount(intake.id)
        return n > 0 ? UIText.notesCarried(n) : nil
    }

    private func suggestedRating(_ review: ReleaseReview, _ i: Int) -> DeliveryRating? {
        guard case .drifted(_, let suggested)? = review.drift[i] else { return nil }
        return suggested
    }

    /// The reason release attaches to a delivery triage never rated (`IntakeService.refreshing`).
    private func driftReason(_ review: ReleaseReview, _ i: Int) -> String? {
        guard case .drifted(let reason, _)? = review.drift[i] else { return nil }
        return reason
    }
}

/// Where the released tasks will run, when another intake is at work in the project: on a branch of their own,
/// or in main beside it, and why.
private struct ReleaseLaneLine: View {
    @ObservedObject var swarm: SwarmService
    let project: String
    let intake: UUID
    @Environment(\.controlActiveState) private var window
    @State private var line: LaneCard.Line?
    /// Why Set Up… opened nothing.
    @State private var refusal: String?

    private struct Asked: Equatable { var live: [UUID], isActive: Bool }

    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            if let line {
                VStack(alignment: .trailing, spacing: 4) {
                    LaneLine(line: line) { _ in refusal = swarm.openLaneSettings(project) }
                    if let refusal { LaneAnswer(text: refusal) }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, line == nil ? 0 : 10)
        // It reads the project's settings file, so not in `body`: again when a swarm starts or ends, and when
        // the person comes back, perhaps from Settings.
        .task(id: Asked(live: swarm.liveRecords(forProject: project).map(\.id), isActive: window != .inactive)) {
            await swarm.readOwnWorktrees(project: project, startingFor: intake)
            // The next one answers, and it may not be known yet.
            guard !Task.isCancelled else { return }
            line = LaneCard.start(swarm.laneChoice(project: project, intake: intake))
        }
    }
}
