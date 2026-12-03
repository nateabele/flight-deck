import FleetKit
import SwiftUI

/// The open task on the wave map: its title, a wrap of facts, its description, and the tasks it
/// waits on and unblocks as rows that hop to them — in place of lines running off the card.
/// Tapping the title closes it.
struct WaveMapCardView: View {
    let card: WaveMapCard
    let item: ReviewWaveMap.Item
    let intake: UUID
    let review: WireReleaseReview
    let model: IntakeReviewModel
    let commands: IntakeCommandModel
    let live: Bool
    let drop: @MainActor (WireReviewTask) -> Void
    let close: () -> Void
    let hop: (String) -> Void
    @State private var more = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: close) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(card.title).font(.headline).lineLimit(3).multilineTextAlignment(.leading)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.up").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Closes the task")
            WaveMapFlow(spacing: 6) {
                ForEach(card.chips, id: \.self) { WaveMapChipView(chip: $0) }
            }
            notes
            descriptionText
            dependencies(card.waitsHeader, card.waitsOn)
            dependencies(card.unblocksHeader, card.unblocks)
            if let task = item.task, !item.isContext {
                footer(task)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemGroupedBackground)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 1.5))
        .accessibilityElement(children: .contain)
    }

    // MARK: Words

    @ViewBuilder private var notes: some View {
        if let drift = item.task?.drift {
            Text(drift.confirmed ? "\(drift.reason) · confirmed" : drift.reason)
                .font(.caption).foregroundStyle(drift.kind == "impossible" ? Color.secondary : .orange)
        }
        if let blocker = item.task?.blocker {
            // The questions themselves are on the task's screen.
            Label("\(blocker.agentName): \(blocker.summary)", systemImage: "exclamationmark.octagon.fill")
                .font(.caption.weight(.semibold)).foregroundStyle(.red).lineLimit(3)
        }
        if let gate = card.gateNote {
            Text(gate).font(.caption.weight(.semibold)).foregroundStyle(.orange)
        }
    }

    @ViewBuilder private var descriptionText: some View {
        if let description = card.description {
            VStack(alignment: .leading, spacing: 2) {
                Text(description).font(.subheadline).foregroundStyle(.secondary).lineLimit(more ? nil : 3)
                if WaveMapCard.needsMore(description) {
                    Button(more ? "Less" : "More") { withAnimation(.snappy) { more.toggle() } }
                        .font(.subheadline)
                }
            }
        } else if item.isContext {
            Text("Already in your tasks. This plan doesn't change it.").font(.subheadline).foregroundStyle(.secondary)
        }
    }

    // MARK: Dependencies

    @ViewBuilder private func dependencies(_ header: String?, _ deps: [WaveMapCard.Dependency]) -> some View {
        if let header {
            VStack(alignment: .leading, spacing: 4) {
                Text(header).font(.caption.weight(.semibold)).foregroundStyle(.secondary).textCase(.uppercase)
                    .accessibilityAddTraits(.isHeader)
                ForEach(deps) { dep in
                    Button { hop(dep.id) } label: {
                        HStack(spacing: 8) {
                            if let state = dep.state {
                                Image(systemName: state.symbol).foregroundStyle(state.tint).frame(minWidth: 20).accessibilityHidden(true)
                            }
                            Text(dep.title).font(.subheadline).lineLimit(2).multilineTextAlignment(.leading)
                            Spacer(minLength: 4)
                            Text("\(dep.wave) ›").font(.caption).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                        }
                        .padding(.horizontal, 10).padding(.vertical, 8)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.1)))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel([dep.title, dep.state?.word, dep.wave].compactMap { $0 }.joined(separator: ", "))
                    .accessibilityHint("Opens the task")
                }
            }
        }
    }

    // MARK: Actions

    @ViewBuilder private func footer(_ task: WireReviewTask) -> some View {
        let offered = ReviewLayout.actions(task, in: review)
        HStack(spacing: 10) {
            NavigationLink(value: IntakeRoute.reviewTask(intake: intake, task: item.id)) {
                Text("Open task").font(.subheadline).frame(maxWidth: .infinity)
            }
            if offered.contains(.drop) {
                Button(role: .destructive) { drop(task) } label: {
                    Text("Drop").font(.subheadline).frame(maxWidth: .infinity)
                }
                .disabled(!live || commands.inFlight.contains(.reviewOp(task.op, "drop")))
            }
            if offered.contains(.sendBack) {
                Button {
                    model.sendBack.chosen.insert(task.id)
                    model.showingSendBack = true
                } label: {
                    Text("Send Back…").font(.subheadline).lineLimit(1).minimumScaleFactor(0.7).frame(maxWidth: .infinity)
                }
                .disabled(!live)
            }
        }
        .buttonStyle(.bordered)
        .padding(.top, 2)
    }
}

/// One fact on the card: a state with its glyph and colour, the id in mono, the rest quiet.
struct WaveMapChipView: View {
    let chip: WaveMapCard.Chip

    var body: some View {
        HStack(spacing: 4) {
            if case .state(let state) = chip.kind {
                Image(systemName: state.symbol).accessibilityHidden(true)
            }
            Text(chip.text).font(chip.kind == .id ? .caption.monospaced() : .caption.weight(isState ? .semibold : .regular))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(Capsule().fill(tint.opacity(isState ? 0.15 : 0.12)))
    }

    private var isState: Bool { if case .state = chip.kind { true } else { false } }

    private var tint: Color {
        if case .state(let state) = chip.kind { state.tint } else { Color.secondary }
    }
}

/// Chips that wrap onto the next line when the card runs out of width.
struct WaveMapFlow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let placed = arrange(width: bounds.width, subviews)
        for (view, frame) in zip(subviews, placed.frames) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrange(width: CGFloat, _ subviews: Subviews) -> (frames: [CGRect], size: CGSize) {
        var frames: [CGRect] = []
        var (x, y, rowHeight, widest) = (CGFloat(0), CGFloat(0), CGFloat(0), CGFloat(0))
        for view in subviews {
            let size = view.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return (frames, CGSize(width: widest, height: y + rowHeight))
    }
}
