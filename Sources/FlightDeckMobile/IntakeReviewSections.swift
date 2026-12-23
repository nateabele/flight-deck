import FleetKit
import SwiftUI

/// Review and Release as the intake screen's List sections (spec §4.5): what release will write,
/// what needs a decision, the tasks with Drop and Undo, and Send Back…. Releasing, Released and
/// Partially released draw a status, and once released the same Map and List of tasks read-only,
/// with their live status and the agents blocked on you. Everything it says or gates came from
/// the Mac in `WireReleaseReview`; editing tasks and links stays on the Mac.
struct IntakeReviewSections: View {
    let intake: UUID
    let detail: WireIntakeDetail
    let model: IntakeReviewModel
    let commands: IntakeCommandModel
    /// Fetches the plan for the Plan view.
    let flightControl: FlightControlModel
    /// False while the link is lost: nothing here may send.
    let live: Bool
    /// Reads the detail and the review again, after a command's ack.
    let refresh: () -> Void
    /// The released card's branch and landing.
    let branch: IntakeBranchLines
    /// Pushes a task's screen (the Now view's "Open task" and the banner).
    let open: (String) -> Void

    var body: some View {
        if let review = model.review, review.state == detail.summary.state {
            if review.state == "review" {
                reviewSections(review)
            } else {
                // A plain release says nothing here: the summary card is its status.
                if review.state != "released" || !(review.result?.warnings.isEmpty ?? true) { statusSection(review) }
                if review.state == "releasing" {
                    taskSections(review, rows: ReviewLayout(review).tasks)
                } else {
                    releasedSections(review, rows: ReviewLayout(review).tasks)
                }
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
        taskSections(review, rows: layout.tasks)
        if review.canSendBack {
            Section {
                Button { model.showingSendBack = true } label: { Text("Send Back…").font(.subheadline) }
                    .disabled(!live)
            }
        }
    }

    /// The tasks of a plan in review as a map or a list, or the plan they came from. The map holds
    /// every task, a drifted one too, so its lines have both ends; the list keeps `rows`, the ones
    /// the sections above have not already shown.
    @ViewBuilder private func taskSections(_ review: WireReleaseReview, rows: [WireReviewTask]) -> some View {
        let map = ReviewWaveMap(review)
        let offered = ReviewTaskView.offered(hasPlan: planHead != nil, hasMap: map != nil)
        let shown = ReviewTaskView.shown(model.taskView, hasPlan: planHead != nil, hasMap: map != nil)
        if shown == .plan, let planHead {
            PlanOutlineSection(intake: intake, checkpoint: planHead, flightControl: flightControl,
                               picker: AnyView(taskViewPicker(offered, shown: shown)))
        } else if shown == .map, let map {
            Section {
                taskViewPicker(offered, shown: shown)
                mapRow(map, review)
            } header: {
                Text("Tasks · \(review.tasks.count)")
            } footer: {
                tasksFooter(review)
            }
        } else if !rows.isEmpty || offered.count > 1 {
            // With a map or a plan the section stays even with no rows left for it, so the picker back is.
            Section {
                if offered.count > 1 { taskViewPicker(offered, shown: shown) }
                ForEach(rows) { taskRow($0, in: review) }
            } header: {
                Text("Tasks · \(rows.count)")
            } footer: {
                tasksFooter(review)
            }
        }
    }

    /// The plan head the Mac named: the plan these tasks came from. Nil before the Mac sends it.
    private var planHead: Int? { detail.headCheckpoint }

    private func mapRow(_ map: ReviewWaveMap, _ review: WireReleaseReview) -> some View {
        ReviewWaveMapView(map: map, review: review, intake: intake, model: model, commands: commands, live: live,
                          drop: requestDrop, undo: undo)
            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 8, trailing: 0))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }

    /// Plan | Map | List: Plan where the Mac named a plan head, Map where it sent what the map needs.
    private func taskViewPicker(_ offered: [ReviewTaskView], shown: ReviewTaskView) -> some View {
        Picker("Show tasks as", selection: Binding(get: { shown }, set: { model.taskView = $0 })) {
            ForEach(offered) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    // MARK: - Released tabs

    /// A released plan: one summary card and the Now | Map | List picker in the same place on every
    /// tab, then the tab. Now is where it opens; with no map from the Mac the picker is Now | List.
    @ViewBuilder private func releasedSections(_ review: WireReleaseReview, rows: [WireReviewTask]) -> some View {
        let map = ReviewWaveMap(review)
        let now = ReleasedNowModel(review: review, execution: detail.summary.execution, waitingOn: detail.summary.waitingOn,
                                   landingNeedsYou: detail.summary.landingNeedsYou)
        let chosen = model.releasedTab ?? ReleasedNowModel.defaultTab(state: review.state)
        let tab = ReleasedTab.shown(chosen, hasPlan: planHead != nil, hasMap: map != nil)
        let canReply = detail.blockerReply == true
        Section {
            ReleasedSummaryCard(now: now, review: review, branch: branch).releasedRow()
            let banner = tab == .now ? nil : ReviewLayout.blockedLine(review).flatMap { line in
                now.needsYou.first(where: { $0.task?.blocker != nil }).map { (line, $0) }
            }
            // The section's last row sits deeper than the list's rounded corners, or they cut its own.
            releasedPicker(tab, offered: ReleasedTab.offered(hasPlan: planHead != nil, hasMap: map != nil)).releasedRow(bottom: banner == nil ? 10 : 4)
            if let (line, blocked) = banner {
                blockedBanner(line) { canReply ? model.replying = blocked.id : open(blocked.id) }.releasedRow(bottom: 10)
            }
        }
        switch tab {
        case .now:
            ReleasedNowSections(now: now, intake: intake, model: model, canReply: canReply, live: live, open: open)
        case .plan:
            if let planHead {
                PlanOutlineSection(intake: intake, checkpoint: planHead, flightControl: flightControl, picker: AnyView(EmptyView()))
            }
        case .map:
            if let map {
                Section {
                    mapRow(map, review)
                } header: {
                    Text("Tasks · \(now.progress)")
                } footer: {
                    tasksFooter(review)
                }
            }
        case .list:
            Section {
                // An external gate is often not in the plan, so no row below is it.
                ForEach(now.gates.filter { $0.task == nil }) { gate in
                    NavigationLink(value: IntakeRoute.reviewTask(intake: intake, task: gate.id)) {
                        ReleasedTaskRow(entry: gate, index: now.index)
                    }
                    .listRowBackground(Color.orange.opacity(0.14))
                }
                ForEach(rows) { task in
                    if let entry = now.index.entry(task.id) {
                        NavigationLink(value: IntakeRoute.reviewTask(intake: intake, task: task.id)) {
                            ReleasedTaskRow(entry: entry, index: now.index)
                        }
                        .listRowBackground(entry.state == .gate ? Color.orange.opacity(0.14) : nil)
                    } else {
                        taskRow(task, in: review)
                    }
                }
            } header: {
                Text("Tasks · \(now.progress)")
            } footer: {
                tasksFooter(review)
            }
        }
    }

    private func releasedPicker(_ tab: ReleasedTab, offered: [ReleasedTab]) -> some View {
        Picker("Show tasks as", selection: Binding(get: { tab }, set: { model.releasedTab = $0 })) {
            ForEach(offered) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
    }

    /// Over Map and List while an agent waits on you: names the agent and the task, and opens the reply.
    private func blockedBanner(_ line: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.octagon.fill")
                // Its full height: a wrapped line in a list row was measured short, and the box cut off under it.
                Text(line).font(.subheadline.weight(.semibold)).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.caption.weight(.bold))
            }
            .foregroundStyle(.red)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens the reply")
    }

    private func tasksFooter(_ review: WireReleaseReview) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(review.visualWarnings, id: \.self) { Text($0) }
            if ReviewLayout.isEditable(review) { Text("Edit tasks and links on your Mac.") }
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

    @ViewBuilder private func taskRow(_ task: WireReviewTask, in review: WireReleaseReview) -> some View {
        let actions = ReviewLayout.actions(task, in: review)
        if task.isDropped {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(task.title).font(.subheadline).strikethrough()
                    Text(Self.droppedWord(task.origin)).font(.caption)
                }
                .foregroundStyle(.secondary)
                Spacer()
                if actions.contains(.undo) {
                    Button("Undo") { undo(task) }
                        .font(.subheadline)
                        .buttonStyle(.borderless)
                        .disabled(!live || commands.inFlight.contains(.reviewOp(task.undoOp ?? task.op, "restore")))
                }
            }
        } else {
            NavigationLink(value: IntakeRoute.reviewTask(intake: intake, task: task.id)) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(task.title).font(.subheadline)
                        Spacer(minLength: 6)
                        TaskETABadge(task: task, receivedAt: model.receivedAt)
                        // Review shows what release will write; the status is a released row's news.
                        if !ReviewLayout.isEditable(review), let status = TaskStatusStyle.make(task) {
                            TaskStatusText(style: status)
                        }
                    }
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
                if actions.contains(.drop) {
                    Button("Drop", role: .destructive) { requestDrop(task) }
                        .disabled(!live)
                }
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

/// A task's ETA badge ("~25m", "18m / ~25m", "32m (est ~25m)"). A running one counts its minutes
/// up here, once a minute, from when the review arrived; orange once it runs past its estimate.
struct TaskETABadge: View {
    let task: WireReviewTask
    let receivedAt: Date

    var body: some View {
        if task.elapsedMinutes != nil {
            TimelineView(.periodic(from: .now, by: 60)) { context in badge(context.date) }
        } else {
            // Not running: nothing to count up, so no timeline.
            badge(receivedAt)
        }
    }

    @ViewBuilder private func badge(_ now: Date) -> some View {
        if let badge = ReleasedProgressModel.badge(task, receivedAt: receivedAt, now: now) {
            Text(badge.text).font(.caption.monospacedDigit()).foregroundStyle(badge.overrun ? Color.orange : .secondary)
                .lineLimit(1).fixedSize()
        }
    }
}

/// A task's status word in the Mac's colour; Blocked (an agent waiting on you) is bold red.
struct TaskStatusText: View {
    let style: TaskStatusStyle
    var body: some View {
        Text(style.word)
            .font(style.tint == .red ? .caption.weight(.bold) : .caption)
            .foregroundStyle(style.color)
    }
}

extension TaskStatusStyle {
    var color: Color {
        switch tint {
        case .green: .green
        case .orange: .orange
        case .blue: .blue
        case .gray: .gray
        case .secondary: .secondary
        case .red: .red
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
    let canReply: Bool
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
            .sheet(isPresented: Binding(get: { model.replying != nil }, set: { if !$0 { model.replying = nil } })) {
                if let task = model.replying {
                    ReleasedReplySheet(taskID: task, model: model, commands: commands, canReply: canReply, refresh: refresh)
                }
            }
    }
}

extension View {
    func reviewPresentations(model: IntakeReviewModel, commands: IntakeCommandModel, canReply: Bool,
                             refresh: @escaping () -> Void) -> some View {
        modifier(ReviewPresentations(model: model, commands: commands, canReply: canReply, refresh: refresh))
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

/// One review task in full, read-only: the text the row only names, and what it depends on. Once
/// released, its live status and holder too, and while its agent waits on you the Blocked section
/// with the agent's questions.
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
                // The holder is in the facts above; the status is a released task's news.
                if let released = review.review, released.state != "review" {
                    // The words the Now, Map and List tabs use, so a gate reads Gate and says what it holds.
                    let index = ReleasedTaskIndex(released)
                    if let entry = index.entry(task.id) {
                        Section("Status") {
                            Label(entry.state.word, systemImage: entry.state.symbol)
                                .font(entry.state == .blocked ? .caption.weight(.bold) : .caption)
                                .foregroundStyle(entry.state.tint)
                            if entry.state == .gate {
                                Text(WaveMapCard.gateNote(holds: index.holds(entry.id))).font(.subheadline)
                            }
                        }
                    } else if let status = TaskStatusStyle.make(task) {
                        Section("Status") { TaskStatusText(style: status) }
                    }
                }
                if let blocker = task.blocker {
                    BlockedTaskSection(task: task.id, blocker: blocker, review: review,
                                       commands: flightControl.commands(for: intake),
                                       canReply: model.detail?.blockerReply == true, refresh: { model.refresh(); review.refresh() })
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
                if review.review.map(ReviewLayout.isEditable) ?? true {
                    Section { Text("Edit tasks and links on your Mac.").font(.caption).foregroundStyle(.secondary) }
                }
            } else {
                Section { Text("This task is no longer in the plan.").font(.subheadline).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("Task")
        .navigationBarTitleDisplayMode(.inline)
        .intakePresence(id: intake, model: model, flightControl: flightControl)
        // The detail poll's tag is what says a status or a block moved; this screen may be the
        // only one of the intake's on screen (`observe` reads once per cue, however many ask).
        .onChange(of: model.detail) { _, detail in review.observe(detail) }
        .onAppear { review.observe(model.detail) }
    }
}
