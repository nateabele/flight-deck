import IntakeKit
import SwiftUI

/// The review's control bar, pinned under the task views from `.review` on (spec §7.1): what
/// release will write, counted; the drift count, which selects the next drifted task; a
/// disclosure for the export, its refusal, visual warnings and carried notes; and **Send Back…**
/// and **Release**, whose help says why when it is disabled. Discard sits alone on the leading
/// edge, as it did in the action bar this replaces.
///
/// Interim, until the inspector edits the review (Task 12): the disclosure also lists each
/// drifted op with Confirm and Drop, and each in-progress edit's holder with its rating —
/// the release sheet's own rows, so release still works end to end without it.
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

    @State private var releasing = false
    @State private var expanded: Bool

    init(service: IntakeService, intake: Intake, review: ReleaseReview?, loadFailed: Bool = false,
         expanded: Bool = false, onDiscard: (() -> Void)? = nil, onNextDrifted: @escaping () -> Void = {},
         onRetry: @escaping () -> Void = {}) {
        self.service = service
        self.intake = intake
        self.review = review
        self.loadFailed = loadFailed
        self.onDiscard = onDiscard
        self.onNextDrifted = onNextDrifted
        self.onRetry = onRetry
        _expanded = State(initialValue: expanded)
    }

    /// Indexed by stable index, edits applied.
    private var ops: [ChangeOp] { service.reviewOps(intake.id) }

    /// Drops and confirms read off the intake, which publishes them at once; the drift, titles
    /// and export off the last read.
    private var model: ReviewBarModel {
        ReviewBarModel(ops: ops, drift: review?.drift ?? [:], dropped: intake.droppedOps, confirmed: intake.confirmedDrift,
                       titles: review?.titles ?? [:], export: review?.export, exportRefusal: review?.exportRefusal)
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
                // Task 14 turns this on.
                Button("Send Back…") {}
                    .disabled(true)
                    .help("Sending tasks back to planning with a note isn't available yet.")
                    .accessibilityIdentifier("review-bar-send-back")
                releaseButton(model)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(UIText.releaseSheetTitle)
        .accessibilityIdentifier("review-bar")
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
            }
            // Only review reads the graph: a release in flight has nothing left to check.
            if review == nil, intake.state == .review {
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
            Button(model.releaseButton) {
                // Synchronous, before the Task: a second click landing before this re-renders
                // the button still sees `releasing` and bails, so release is entered once.
                guard !releasing else { return }
                releasing = true
                Task {
                    await service.release(intake.id)
                    releasing = false
                }
            }
            .buttonStyle(.borderedProminent)
            // ⌘↩, not Return: Return belongs to the task search field above, and Release writes.
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(review == nil || !model.canRelease)
            .help(model.releaseHelp ?? (review == nil ? "Release waits until the task graph is checked for changes since triage." : ""))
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
                driftRows(model)
                inProgressRows(model, review)
            }
            exportSection(model.exportLines)
            // Why release would refuse to export (A-M4), before Release is pressed; and the visual
            // citations validation dropped (A-I2), which release goes ahead without.
            if let refusal = review?.exportRefusal {
                Text(refusal).font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("review-bar-export-refusal")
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

    /// Each drifted op, with Confirm and Drop while it is open (interim; Task 12).
    @ViewBuilder
    private func driftRows(_ model: ReviewBarModel) -> some View {
        let rows = model.driftRows
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Changed since triage").font(.caption).bold()
                ForEach(rows) { row in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(row.text).strikethrough(row.resolution == .dropped)
                            Text(row.reason).font(.caption).foregroundStyle(row.resolution == .open ? Color.orange : Color.secondary)
                        }
                        Spacer(minLength: 8)
                        switch row.resolution {
                        case .open:
                            Button("Confirm") { service.confirmDrift(intake.id, op: row.index) }
                                .accessibilityIdentifier("review-bar-confirm-\(row.index)")
                            Button("Drop", role: .destructive) { service.dropTask(intake.id, op: row.index) }
                                .accessibilityIdentifier("review-bar-drop-\(row.index)")
                        case .confirmed: Text("Confirmed").font(.caption2).foregroundStyle(.secondary)
                        case .dropped: Text("Dropped").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    /// The holder of each in-progress task an edit changes, an editable rating, and what release
    /// will do about it — mail always, plus a message or a take-back when the holder has a live
    /// session (interim; Task 12). Gated on the LIVE state for a drifted op, not the triage-time
    /// `pre`: a confirmed drift releases against the task as it is now.
    @ViewBuilder
    private func inProgressRows(_ model: ReviewBarModel, _ review: ReleaseReview) -> some View {
        let rows: [(index: Int, assignee: String, delivery: Delivery?)] = ops.indices.compactMap { i in
            guard case .editBead(_, _, _, let delivery) = ops[i], !intake.droppedOps.contains(i),
                  let pre = review.effectivePre(i), pre.status == "in_progress", let assignee = pre.assignee else { return nil }
            return (i, assignee, delivery)
        }
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Tasks in progress").font(.caption).bold()
                ForEach(rows, id: \.index) { row in
                    let effective = intake.ratingOverrides[row.index] ?? row.delivery?.rating
                        ?? suggestedRating(review, row.index) ?? .scopeChange
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(model.line(ops[row.index]).text).lineLimit(1)
                            Text("Holder: \(row.assignee)").font(.caption).foregroundStyle(.secondary)
                            Spacer(minLength: 8)
                            Picker("Rating", selection: Binding(
                                get: { effective },
                                set: { service.setRating(intake.id, op: row.index, $0) }
                            )) {
                                ForEach(DeliveryRating.allCases, id: \.self) { Text(label($0)).tag($0) }
                            }
                            .labelsHidden()
                            .frame(width: 140)
                            .accessibilityIdentifier("review-bar-rating-\(row.index)")
                        }
                        Text(ReviewBarModel.plannedDelivery(
                            assignee: row.assignee, rating: effective,
                            reason: row.delivery?.reason ?? driftReason(review, row.index) ?? "",
                            hasSession: service.holderHasSession(project: intake.projectPath, agent: row.assignee)))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .controlSize(.small)
                }
            }
        }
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

    private func label(_ rating: DeliveryRating) -> String {
        switch rating {
        case .clarifying: "Clarifying"
        case .scopeChange: "Scope change"
        case .invalidating: "Invalidating"
        }
    }
}
