import FleetKit
import SwiftUI

/// The card over every tab of a released plan: the intake's state, "3 of 66 done", the ETA, and a
/// thin bar of where the tasks stand. Its edge is the list's own (rows inset 0), as the picker's.
struct ReleasedSummaryCard: View {
    let now: ReleasedNowModel
    let review: WireReleaseReview
    let branch: IntakeBranchLines

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            summary
            branch
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(now.pill.word)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(now.pill.tint)
                    .padding(.horizontal, 10).padding(.vertical, 3)
                    .background(now.pill.tint.opacity(0.16), in: Capsule())
                    .accessibilityIdentifier("review-execution")
                Spacer(minLength: 8)
                Text(now.progress).font(.subheadline.weight(.semibold)).monospacedDigit()
            }
            HStack(alignment: .firstTextBaseline) {
                if let waitingOn = now.waitingOn {
                    Text("Waiting on \(waitingOn)").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 8)
                if now.eta != nil {
                    // Counts down each minute from the Mac's `etaAt`, with no traffic.
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        Text(ReleasedNowModel.eta(review: review, pill: now.pill, now: context.date) ?? "")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
            ReleasedProgressBar(segments: now.segments, total: now.total)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(now.pill.word). \(now.progress)")
        .accessibilityValue(now.eta ?? "")
    }
}

/// The intake's branch and, while it lands, how that goes. Nothing for an intake on main with no
/// landing. A view of its own because it reads the fleet, which changes with every session's status:
/// read by the screen, each change would draw the whole task list again.
struct IntakeBranchLines: View {
    let intake: UUID
    let fleet: FleetModel
    /// The intake's own word on it (`WireIntakeSummary.landingNeedsYou`), which can come without the swarm's.
    let landingNeedsYou: Bool?
    let offset: TimeInterval
    let frozenAt: Date?

    var body: some View {
        let model = IntakeBranchModel(swarm: SwarmStyle.swarm(for: intake, in: fleet.fleet), landingNeedsYou: landingNeedsYou)
        if model.landing != nil || model.branch != nil {
            VStack(alignment: .leading, spacing: 4) {
                if let landing = model.landing { LandingLine(landing: landing, offset: offset, frozenAt: frozenAt) }
                if let onTheMac = model.onTheMac { Text(onTheMac).font(.caption).foregroundStyle(.secondary) }
                if let branch = model.branch {
                    Text("On branch \(branch)").font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("intake-branch")
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Done green, running blue, blocked red, gate orange, the rest grey.
struct ReleasedProgressBar: View {
    let segments: [ReleasedNowModel.Segment]
    let total: Int

    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: 1) {
                ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                    Rectangle()
                        .fill(segment.state == .waiting ? Color.secondary.opacity(0.28) : segment.state.tint)
                        .frame(width: max(2, proxy.size.width * CGFloat(segment.count) / CGFloat(max(total, 1))))
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }
}

/// The Now view's sections (Needs you, Running, Ready, Waiting, Done), as list sections.
struct ReleasedNowSections: View {
    let now: ReleasedNowModel
    let intake: UUID
    let model: IntakeReviewModel
    /// The Mac accepts a reply to a blocked agent from the phone (`detail.blockerReply`).
    let canReply: Bool
    let live: Bool
    let open: (String) -> Void

    var body: some View {
        let needs = now.needsYou.count + now.gates.count
        if needs > 0 {
            Section("Needs you · \(needs)") {
                ForEach(now.needsYou) { blockedCard($0) }
                ForEach(now.gates) { gateRow($0) }
            }
        }
        if !now.running.isEmpty || now.nothingRunning != nil {
            Section(now.running.isEmpty ? "Running" : "Running · \(now.running.count)") {
                ForEach(now.running) { row($0) }
                if let line = now.nothingRunning {
                    Text(line).font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
        if !now.ready.isEmpty {
            Section("Ready · \(now.ready.count)") { ForEach(now.ready) { row($0) } }
        }
        if !now.waiting.isEmpty {
            Section {
                if model.nowExpanded.contains("waiting") {
                    ForEach(now.waitingGroups) { group in
                        Text(group.title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(group.tasks) { row($0) }
                    }
                }
            } header: { collapsibleHeader("Waiting · \(now.waiting.count)", key: "waiting") }
        }
        if !now.done.isEmpty {
            Section {
                if model.nowExpanded.contains("done") { ForEach(now.done) { row($0) } }
            } header: { collapsibleHeader("Done · \(now.done.count)", key: "done") }
        }
    }

    private func row(_ entry: ReleasedTaskIndex.Entry) -> some View {
        NavigationLink(value: IntakeRoute.reviewTask(intake: intake, task: entry.id)) {
            ReleasedTaskRow(entry: entry, index: now.index)
        }
    }

    /// An agent waiting on you: its question, a Reply that opens the form, and the task itself.
    private func blockedCard(_ entry: ReleasedTaskIndex.Entry) -> some View {
        let blocker = entry.task?.blocker
        return VStack(alignment: .leading, spacing: 10) {
            ReleasedTaskRow(entry: entry, index: now.index)
            if let blocker { Text(blocker.summary).font(.subheadline).lineLimit(6) }
            HStack(spacing: 10) {
                if blocker != nil, canReply {
                    Button { model.replying = entry.id } label: { Text("Reply").font(.subheadline.weight(.semibold)) }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .disabled(!live)
                }
                Button { open(entry.id) } label: { Text("Open task").font(.subheadline) }
                    .buttonStyle(.bordered)
            }
            if blocker != nil, !canReply {
                Text("Answer it on your Mac for now.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .listRowBackground(Color.red.opacity(0.12))
    }

    /// The external gate: amber, with how many tasks it holds, opening its task.
    private func gateRow(_ entry: ReleasedTaskIndex.Entry) -> some View {
        row(entry).listRowBackground(Color.orange.opacity(0.14))
    }

    private func collapsibleHeader(_ title: String, key: String) -> some View {
        let open = model.nowExpanded.contains(key)
        return HStack {
            Text(title)
            Spacer()
            Button(open ? "Hide" : "Show") {
                if open { model.nowExpanded.remove(key) } else { model.nowExpanded.insert(key) }
            }
            .font(.subheadline)
            .textCase(nil)
            // Two buttons that both read "Show" tell VoiceOver nothing: each names what it opens.
            .accessibilityLabel("\(open ? "Hide" : "Show") \(key) tasks")
        }
    }
}

/// Answering one blocked agent from the Now view or the banner: the task's own Blocked section in a
/// sheet. It closes once the reply is sent, or when the block has gone.
struct ReleasedReplySheet: View {
    let taskID: String
    let model: IntakeReviewModel
    let commands: IntakeCommandModel
    let canReply: Bool
    let refresh: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let task = model.task(taskID), let blocker = task.blocker {
                    Section { Text(task.title).font(.headline) }
                    BlockedTaskSection(task: task.id, blocker: blocker, review: model, commands: commands,
                                       canReply: canReply, refresh: { refresh(); dismiss() })
                } else {
                    Section { Text("This agent is no longer waiting on you.").font(.subheadline).foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("Reply")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}

extension View {
    /// A card or picker row at the list's own edge: no inset, no row background, no separator.
    func releasedRow(bottom: CGFloat = 4) -> some View {
        listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: bottom, trailing: 0))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }
}
