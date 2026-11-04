import FleetKit
import SwiftUI

/// Review and Release as the intake screen's List sections (spec §4.5): what release will write,
/// what needs a decision, the tasks with Drop and Undo, and Send Back…. Releasing, Released and
/// Partially released draw a status. Everything it says or gates came from the Mac in
/// `WireReleaseReview`; editing tasks and links stays on the Mac.
struct IntakeReviewSections: View {
    let intake: UUID
    let detail: WireIntakeDetail
    let model: IntakeReviewModel
    let commands: IntakeCommandModel
    /// False while the link is lost: nothing here may send.
    let live: Bool
    /// Reads the detail and the review again, after a command's ack.
    let refresh: () -> Void

    var body: some View {
        if let review = model.review, review.state == detail.summary.state {
            if review.state == "review" {
                reviewSections(review)
            } else {
                statusSection(review)
            }
        } else if let failure = model.failure {
            Section {
                Text(failure).font(.subheadline).foregroundStyle(.secondary)
                Button { model.refresh() } label: { Text("Retry").font(.subheadline) }
            }
        } else {
            Section {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Checking for changes since triage…").font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Review

    @ViewBuilder private func reviewSections(_ review: WireReleaseReview) -> some View {
        let layout = ReviewLayout(review)
        Section {
            Text(review.summary).font(.subheadline.weight(.semibold))
            if let dropped = review.droppedLine { Text(dropped).font(.caption).foregroundStyle(.secondary) }
            if let refusal = review.exportRefusal {
                Text(refusal).font(.subheadline).foregroundStyle(.red)
            }
        } header: { Text("Review") }
        if !layout.needsDecision.isEmpty {
            Section("Needs a decision · \(layout.needsDecision.count)") {
                ForEach(layout.needsDecision) { decisionRow($0) }
            }
        }
        if !layout.cannotWrite.isEmpty {
            Section("Can't be written · \(layout.cannotWrite.count)") {
                ForEach(layout.cannotWrite) { task in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(task.title).font(.subheadline).strikethrough()
                        Text(task.drift?.reason ?? "").font(.caption).foregroundStyle(.secondary)
                    }
                    .foregroundStyle(.secondary)
                }
            }
        }
        // The map holds every task, a drifted one too, so its lines have both ends; the list
        // keeps the rows the sections above have not already shown.
        let map = ReviewWaveMap(review)
        if let map, model.taskView == .map {
            Section {
                taskViewPicker
                ReviewWaveMapView(map: map, review: review, intake: intake, model: model, commands: commands, live: live,
                                  drop: requestDrop, undo: undo)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 8, trailing: 0))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } header: {
                Text("Tasks · \(review.tasks.count)")
            } footer: {
                tasksFooter(review)
            }
        } else if !layout.tasks.isEmpty || map != nil {
            // With a map the section stays even with no rows left for it, so the picker back is.
            Section {
                if map != nil { taskViewPicker }
                ForEach(layout.tasks) { taskRow($0) }
            } header: {
                Text("Tasks · \(layout.tasks.count)")
            } footer: {
                tasksFooter(review)
            }
        }
        if review.canSendBack {
            Section {
                Button { model.showingSendBack = true } label: { Text("Send Back…").font(.subheadline) }
                    .disabled(!live)
            }
        }
    }

    /// Map | List, offered only where the Mac sent what the map needs.
    private var taskViewPicker: some View {
        Picker("Show tasks as", selection: Bindable(model).taskView) {
            ForEach(ReviewTaskView.allCases) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func tasksFooter(_ review: WireReleaseReview) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(review.visualWarnings, id: \.self) { Text($0) }
            Text("Edit tasks and links on your Mac.")
        }
    }

    private func decisionRow(_ task: WireReviewTask) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("DRIFTED")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.orange.opacity(0.18), in: Capsule())
                Text(task.title).font(.subheadline.weight(.semibold))
            }
            Text(task.drift?.reason ?? "").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button("Confirm") { commands.reviewOp(task.op, "confirm", onAck: refresh) }
                    .buttonStyle(.bordered)
                    .disabled(!live || commands.inFlight.contains(.reviewOp(task.op, "confirm")))
                Button("Drop", role: .destructive) { requestDrop(task) }
                    .buttonStyle(.bordered)
                    .disabled(!live || commands.inFlight.contains(.reviewOp(task.op, "drop")))
            }
        }
        .padding(.vertical, 2)
    }

    /// An existing task stays when its edit or reopen is dropped; only the plan's change to it
    /// is out, so the row says which.
    static func droppedWord(_ origin: String) -> String {
        switch origin {
        case "edit": "Edit dropped"
        case "reopen": "Reopen dropped"
        default: "Dropped"
        }
    }

    @ViewBuilder private func taskRow(_ task: WireReviewTask) -> some View {
        if task.isDropped {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(task.title).font(.subheadline).strikethrough()
                    Text(Self.droppedWord(task.origin)).font(.caption)
                }
                .foregroundStyle(.secondary)
                Spacer()
                Button("Undo") { undo(task) }
                    .font(.subheadline)
                    .buttonStyle(.borderless)
                    .disabled(!live || commands.inFlight.contains(.reviewOp(task.undoOp ?? task.op, "restore")))
            }
        } else {
            NavigationLink(value: IntakeRoute.reviewTask(intake: intake, task: task.id)) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(task.title).font(.subheadline)
                    let facts = ReviewLayout.facts(task)
                    if !facts.isEmpty { Text(facts).font(.caption).foregroundStyle(.secondary) }
                    let badges = ReviewLayout.badges(task)
                    if !badges.isEmpty {
                        HStack(spacing: 4) {
                            ForEach(badges, id: \.self) { ReviewBadge(text: $0) }
                        }
                    }
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button("Drop", role: .destructive) { requestDrop(task) }
                    .disabled(!live)
            }
        }
    }

    /// Brings a dropped row back through the drop that took it.
    private func undo(_ task: WireReviewTask) {
        commands.reviewOp(task.undoOp ?? task.op, "restore", onAck: refresh)
    }

    /// A drop that takes linked items with it asks first; one that takes nothing goes.
    private func requestDrop(_ task: WireReviewTask) {
        if task.alsoDrops > 0 {
            model.confirmingDrop = task
        } else {
            commands.reviewOp(task.op, "drop", onAck: refresh)
        }
    }

    // MARK: - Releasing, released

    @ViewBuilder private func statusSection(_ review: WireReleaseReview) -> some View {
        Section("Release") {
            switch review.state {
            case "releasing":
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Releasing…").font(.subheadline)
                }
                Text(review.summary).font(.caption).foregroundStyle(.secondary)
            case "partiallyReleased":
                Text(Self.releasedLine(review.result, partial: true)).font(.subheadline.weight(.semibold))
                if let error = review.result?.error { Text(error).font(.subheadline).foregroundStyle(.red) }
            default:
                Text(Self.releasedLine(review.result, partial: false)).font(.subheadline.weight(.semibold))
            }
            ForEach(review.result?.warnings ?? [], id: \.self) { warning in
                Text(warning).font(.caption).foregroundStyle(.orange)
            }
        }
    }

    /// "Released 3 tasks." / "Released 2 tasks, then stopped."
    static func releasedLine(_ result: WireReleaseResult?, partial: Bool) -> String {
        let count = result?.taskCount.map { "\($0) \($0 == 1 ? "task" : "tasks")" }
        switch (count, partial) {
        case (let count?, false): return "Released \(count)."
        case (let count?, true): return "Released \(count), then stopped."
        case (nil, false): return "Released."
        case (nil, true): return "Released part of the plan, then stopped."
        }
    }
}

/// "Revised", "Edited on Mac", "Waits for release": quiet, never a colour that reads as trouble.
struct ReviewBadge: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Color.secondary.opacity(0.15), in: Capsule())
    }
}

/// The Release button pinned under the list while the plan is in review, with why it is disabled.
struct ReviewReleaseBar: View {
    let model: IntakeReviewModel
    let commands: IntakeCommandModel
    let live: Bool

    var body: some View {
        if let review = model.review, review.state == "review" {
            let button = ReleaseButtonModel.make(review, inFlight: commands.inFlight, live: live)
            VStack(spacing: 6) {
                Button { model.confirmingRelease = true } label: {
                    Text(button.title).font(.headline).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(!button.enabled)
                if let help = button.help {
                    Text(help).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(.bar)
        }
    }
}

/// The review's three presentations — the confirmation before a drop that takes linked items, the
/// Release alert with the Mac's sentence, and the Send Back sheet — on one view, so the intake
/// screen carries one modifier.
struct ReviewPresentations: ViewModifier {
    let model: IntakeReviewModel
    let commands: IntakeCommandModel
    let refresh: () -> Void

    func body(content: Content) -> some View {
        let bound = Bindable(model)
        content
            .confirmationDialog(
                model.confirmingDrop.map { "Drop “\($0.title)”?" } ?? "",
                isPresented: Binding(get: { model.confirmingDrop != nil }, set: { if !$0 { model.confirmingDrop = nil } }),
                titleVisibility: .visible, presenting: model.confirmingDrop
            ) { task in
                Button("Drop", role: .destructive) { commands.reviewOp(task.op, "drop", onAck: refresh) }
                Button("Cancel", role: .cancel) {}
            } message: { task in
                Text(ReviewLayout.alsoDrops(task) ?? "").font(.subheadline)
            }
            .alert("Release plan as tasks", isPresented: bound.confirmingRelease) {
                Button("Release") { commands.release(onAck: refresh) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(model.review?.confirmation ?? "")
            }
            .sheet(isPresented: bound.showingSendBack) {
                SendBackSheet(model: model, commands: commands, refresh: refresh)
            }
    }
}

extension View {
    func reviewPresentations(model: IntakeReviewModel, commands: IntakeCommandModel, refresh: @escaping () -> Void) -> some View {
        modifier(ReviewPresentations(model: model, commands: commands, refresh: refresh))
    }
}

/// Send Back…: a note and the tasks to take back to planning. Send waits for a note and one tick;
/// the Mac's refusal ("A single task has no planning rounds…") shows here, in words, with the draft
/// kept.
struct SendBackSheet: View {
    let model: IntakeReviewModel
    let commands: IntakeCommandModel
    let refresh: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let bound = Bindable(model)
        let tasks = (model.review?.tasks ?? []).filter { !$0.isDropped }
        let chosen = model.review.map { model.sendBack.chosenIDs(in: $0) } ?? []
        let sending = commands.inFlight.contains(.sendBack(note: model.sendBack.note, chosen: chosen))
        NavigationStack {
            List {
                Section("What should change?") {
                    TextEditor(text: bound.sendBack.note)
                        .frame(minHeight: 110)
                        .font(.subheadline)
                }
                Section("Send these tasks back") {
                    ForEach(tasks) { task in
                        Button { toggle(task.id) } label: {
                            HStack {
                                Image(systemName: model.sendBack.chosen.contains(task.id) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(model.sendBack.chosen.contains(task.id) ? Color.accentColor : .secondary)
                                Text(task.title).font(.subheadline).foregroundStyle(.primary)
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                if let message = commands.message {
                    Section { Text(message).font(.subheadline).foregroundStyle(.orange) }
                }
            }
            .navigationTitle("Send Back")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(sending ? "Sending…" : "Send") {
                        commands.sendBack(note: model.sendBack.note, chosen: chosen) {
                            model.sendBack = SendBackDraft()
                            dismiss()
                            refresh()
                        }
                    }
                    .disabled(!model.sendBack.canSend || chosen.isEmpty || sending)
                }
            }
            .onAppear { commands.clearMessage() }
        }
    }

    private func toggle(_ id: String) {
        if model.sendBack.chosen.contains(id) { model.sendBack.chosen.remove(id) } else { model.sendBack.chosen.insert(id) }
    }
}

/// One review task in full, read-only: the text the row only names, and what it depends on.
struct ReviewTaskScreen: View {
    let intake: UUID
    let taskID: String
    let model: IntakeDetailModel
    let review: IntakeReviewModel
    let flightControl: FlightControlModel

    var body: some View {
        List {
            if let task = review.task(taskID) {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(task.title).font(.headline)
                        if let shown = task.shownID {
                            Text(shown).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        let facts = ReviewLayout.facts(task)
                        if !facts.isEmpty { Text(facts).font(.subheadline).foregroundStyle(.secondary) }
                        if !task.labels.isEmpty {
                            Text(task.labels.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                        }
                        let badges = ReviewLayout.badges(task)
                        if !badges.isEmpty {
                            HStack(spacing: 4) { ForEach(badges, id: \.self) { ReviewBadge(text: $0) } }
                        }
                    }
                    if let drift = task.drift {
                        Text(drift.reason).font(.subheadline).foregroundStyle(drift.kind == "impossible" ? Color.secondary : .orange)
                    }
                }
                if let description = task.description, !description.isEmpty {
                    Section("Description") { Text(description).font(.subheadline).textSelection(.enabled) }
                }
                if let acceptance = task.acceptance, !acceptance.isEmpty {
                    Section("Acceptance") { Text(acceptance).font(.subheadline).textSelection(.enabled) }
                }
                if !task.dependsOn.isEmpty {
                    Section("Depends on") { ForEach(task.dependsOn, id: \.self) { Text($0).font(.subheadline) } }
                }
                if !task.neededBy.isEmpty {
                    Section("Needed by") { ForEach(task.neededBy, id: \.self) { Text($0).font(.subheadline) } }
                }
                Section { Text("Edit tasks and links on your Mac.").font(.caption).foregroundStyle(.secondary) }
            } else {
                Section { Text("This task is no longer in the plan.").font(.subheadline).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("Task")
        .navigationBarTitleDisplayMode(.inline)
        .intakePresence(id: intake, model: model, flightControl: flightControl)
    }
}
