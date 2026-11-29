import FleetKit
import SwiftUI

/// The review's tasks as waves, one page per wave, swiped sideways (`ReviewWaveMap` decides
/// what is on each page and what lights up; this lays it out). Drawn as one row of the intake
/// screen's `List` so the summary and "Needs a decision" stay above it and the Release bar
/// stays pinned below. The lines start at the row's edges, the list's margin: a list cell clips
/// what it holds, so they cannot reach the glass.
struct ReviewWaveMapView: View {
    let map: ReviewWaveMap
    let review: WireReleaseReview
    let intake: UUID
    let model: IntakeReviewModel
    let commands: IntakeCommandModel
    let live: Bool
    let drop: @MainActor (WireReviewTask) -> Void
    let undo: @MainActor (WireReviewTask) -> Void
    /// The page the scroll view last reported, and a jump the model asked for that is still
    /// scrolling: its target, and when to stop waiting for it.
    private struct Jump { var page: Int; var until: Date }
    @State private var scrolledTo: Int?
    @State private var jump: Jump?

    var body: some View {
        let page = model.shownPage(in: map)
        VStack(spacing: 10) {
            if let etaLine = map.etaLine { Text(etaLine).font(.caption).foregroundStyle(.secondary) }
            header(page)
            // The shown page, laid out but not drawn, is what gives the row its height: a short
            // wave does not sit over a tall wave's empty space, and the list resizes the row as
            // it would any other. The pages slide over it; a taller neighbour is clipped only
            // while it slides in.
            pageView(page)
                .hidden()
                .overlay(alignment: .top) { pager(page) }
        }
        .buttonStyle(.borderless)
    }

    /// Every page works from the task open on the shown page, as `turn(to:)` does, so the page
    /// peeking in mid-swipe shows the task the swipe will open.
    private func pageView(_ p: Int) -> some View {
        let from = map.selection(on: model.shownPage(in: map), focus: model.mapFocus)
        return WaveMapPage(map: map, page: p, selected: map.selection(on: p, focus: from),
                    intake: intake, review: review, model: model, commands: commands, live: live,
                    drop: drop, undo: undo)
    }

    private func pager(_ page: Int) -> some View {
        ScrollViewReader { scroller in
            ScrollView(.horizontal) {
                // Lazy: only the shown page and the ones swiping in are built. Eager, every wave's
                // cards, preferences and lines were laid out on each render, all 14 of them.
                LazyHStack(alignment: .top, spacing: 0) {
                    ForEach(map.pages.indices, id: \.self) { p in
                        pageView(p)
                            .fixedSize(horizontal: false, vertical: true)
                            .containerRelativeFrame(.horizontal)
                            .id(p)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollIndicators(.hidden)
            .scrollPosition(id: Binding(get: { page as Int? }, set: { p in scrolled(to: p) }))
            // A scroll view made after the model moved (back from a task, a render) starts at its
            // first page whatever its position says; put it where the header is.
            .onAppear { scrolledTo = page; scroller.scrollTo(page) }
            .onChange(of: page) {
                // A move the model made (a chip, a header tap): scroll there, and let the pages
                // passed on the way not turn the model, or the tapped task would be lost.
                guard scrolledTo != page else { return }
                jump = Jump(page: page, until: Date().addingTimeInterval(0.8))
                withAnimation(.snappy) { scroller.scrollTo(page) }
            }
        }
    }

    private func scrolled(to p: Int?) {
        guard let p else { return }
        scrolledTo = p
        if let jump, Date() < jump.until, p != jump.page { return }
        jump = nil
        withAnimation(.snappy) { model.turn(to: p, in: map) }
    }

    /// "‹ Wave 1    Wave 2 of 3 ●●●    Wave 3 ›", the sides one tap to the neighbour.
    private func header(_ page: Int) -> some View {
        HStack {
            side(page, step: -1)
            Spacer(minLength: 4)
            HStack(spacing: 6) {
                Text(map.title(page: page)).font(.footnote.weight(.semibold))
                HStack(spacing: 4) {
                    ForEach(map.pages.indices, id: \.self) { p in
                        Circle().fill(p == page ? Color.primary : Color.secondary.opacity(0.4)).frame(width: 6, height: 6)
                    }
                }
                .accessibilityHidden(true)
            }
            Spacer(minLength: 4)
            side(page, step: 1)
        }
        .frame(minHeight: 28)
    }

    @ViewBuilder private func side(_ page: Int, step: Int) -> some View {
        let name = map.neighbour(of: page, by: step)
        Button {
            withAnimation(.snappy) { model.turn(to: page + step, in: map) }
        } label: {
            Text(step < 0 ? "‹ \(name ?? "")" : "\(name ?? "") ›").font(.caption).foregroundStyle(.secondary)
                .frame(minWidth: 64, minHeight: 28, alignment: step < 0 ? .leading : .trailing)
        }
        .opacity(name == nil ? 0 : 1)
        .disabled(name == nil)
    }
}

// MARK: - A page

/// Which frame a line ends on: a collapsed row, or a chip on the open card.
private enum MapAnchor: Hashable {
    case row(String)
    case card
    case chip(String, out: Bool)
}

private struct MapAnchors: PreferenceKey {
    static var defaultValue: [MapAnchor: Anchor<CGRect>] { [:] }
    static func reduce(value: inout [MapAnchor: Anchor<CGRect>], nextValue: () -> [MapAnchor: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }
}

/// One wave: its tasks top to bottom, the open one as a card, and the lines at its edges drawn
/// over them.
private struct WaveMapPage: View {
    let map: ReviewWaveMap
    let page: Int
    let selected: String?
    let intake: UUID
    let review: WireReleaseReview
    let model: IntakeReviewModel
    let commands: IntakeCommandModel
    let live: Bool
    let drop: @MainActor (WireReviewTask) -> Void
    let undo: @MainActor (WireReviewTask) -> Void

    /// The room between the row's edge and the cards, where the lines run.
    static let gutter: CGFloat = 16

    var body: some View {
        VStack(spacing: 8) {
            ForEach(map.pages[page]) { item in
                if item.id == selected {
                    card(item).transformAnchorPreference(key: MapAnchors.self, value: .bounds) { $0[.card] = $1 }
                } else {
                    row(item).transformAnchorPreference(key: MapAnchors.self, value: .bounds) { $0[.row(item.id)] = $1 }
                }
            }
        }
        .padding(.horizontal, Self.gutter)
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity, alignment: .top)
        .overlayPreferenceValue(MapAnchors.self) { anchors in
            GeometryReader { proxy in
                // Resolved here, in the page's own space, and compared: a vertical scroll of the
                // list moves every anchor but none of these, and an unchanged set of frames
                // skips rebuilding the paths on every frame of it.
                WaveMapLines(lines: map.lines(page: page, selected: selected),
                             frames: anchors.mapValues { proxy[$0] }, width: proxy.size.width)
                    .equatable()
            }
            .allowsHitTesting(false)
        }
    }

    // MARK: Collapsed

    @ViewBuilder private func row(_ item: ReviewWaveMap.Item) -> some View {
        HStack(spacing: 8) {
            StatusDot(style: item.isDropped ? nil : item.task.flatMap(TaskStatusStyle.make) ?? TaskStatusStyle.make(status: item.status))
            Text(item.title).font(.subheadline).lineLimit(1)
                .strikethrough(item.isDropped)
                .foregroundStyle(item.isDropped ? .secondary : .primary)
            Spacer(minLength: 4)
            if let task = item.task, task.isDropped {
                if ReviewLayout.actions(task, in: review).contains(.undo) {
                    let op = task.undoOp ?? task.op
                    Button("Undo") { undo(task) }
                        .font(.subheadline)
                        .disabled(!live || commands.inFlight.contains(.reviewOp(op, "restore")))
                }
            } else if item.task?.blocker != nil {
                Text("Blocked").font(.caption2.weight(.bold)).foregroundStyle(.red)
            } else if item.task?.drift?.kind == "drifted" {
                Text("Drifted").font(.caption2).foregroundStyle(.orange)
            } else if let shown = item.shownID, item.isContext {
                Text(shown).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            if let task = item.task { TaskETABadge(task: task, receivedAt: model.receivedAt) }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemGroupedBackground)))
        .opacity(item.isContext ? 0.6 : 1)
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(.snappy) { model.select(item.id, in: map) } }
        .accessibilityAddTraits(item.selectable ? .isButton : [])
    }

    // MARK: Open

    private func card(_ item: ReviewWaveMap.Item) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                cardTitle(item)
                if let shown = item.shownID {
                    Text(shown).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                let facts = ReviewWaveMap.facts(item)
                HStack(spacing: 4) {
                    if !facts.isEmpty { Text(facts).font(.caption).foregroundStyle(.secondary) }
                    ReviewBadge(text: ReviewWaveMap.originBadge(item))
                    ForEach(item.task.map(ReviewLayout.badges) ?? [], id: \.self) { ReviewBadge(text: $0) }
                    if let task = item.task { TaskETABadge(task: task, receivedAt: model.receivedAt) }
                }
                .lineLimit(1)
            }
            if let drift = item.task?.drift {
                Text(drift.confirmed ? "\(drift.reason) · confirmed" : drift.reason)
                    .font(.caption).foregroundStyle(drift.kind == "impossible" ? Color.secondary : .orange)
            }
            if let blocker = item.task?.blocker {
                // The questions themselves are on the task's screen, through the title.
                Label("\(blocker.agentName): \(blocker.summary)", systemImage: "exclamationmark.octagon.fill")
                    .font(.caption.weight(.semibold)).foregroundStyle(.red).lineLimit(3)
            }
            if let description = item.task?.description, !description.isEmpty {
                Text(description).font(.subheadline).foregroundStyle(.secondary).lineLimit(6)
            } else if item.isContext {
                Text("Already in your tasks. This plan doesn't change it.").font(.subheadline).foregroundStyle(.secondary)
            }
            chips(item.dependsOn, out: false)
            chips(item.neededBy, out: true)
            if let task = item.task, !item.isContext, !ReviewLayout.actions(task, in: review).isEmpty {
                actions(task)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemGroupedBackground)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 1.5))
    }

    /// The title opens the task in full (description, acceptance) for a plan task, as the
    /// list's row does; an existing task has nothing more to show.
    @ViewBuilder private func cardTitle(_ item: ReviewWaveMap.Item) -> some View {
        let title = Text(item.title).font(.headline).multilineTextAlignment(.leading)
        if item.isContext {
            title.foregroundStyle(.primary)
        } else {
            NavigationLink(value: IntakeRoute.reviewTask(intake: intake, task: item.id)) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    title.foregroundStyle(.primary)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(.plain)
        }
    }

    /// "Waits on" chips at the left, where their lines come in; "Needed by" at the right.
    @ViewBuilder private func chips(_ ids: [String], out: Bool) -> some View {
        let alignment: HorizontalAlignment = out ? .trailing : .leading
        VStack(alignment: alignment, spacing: 6) {
            if ids.isEmpty {
                Text(out ? "Nothing waits on this" : "Waits on nothing")
                    .font(.caption2).textCase(.uppercase).foregroundStyle(.tertiary)
            } else {
                Text(out ? "Needed by" : "Waits on").font(.caption2).textCase(.uppercase).foregroundStyle(.secondary)
                ForEach(ids, id: \.self) { id in
                    Button { withAnimation(.snappy) { model.hop(to: id, in: map) } } label: {
                        WaveChip(label: map.chipLabel(id), out: out)
                    }
                    .buttonStyle(.plain)
                    .anchorPreference(key: MapAnchors.self, value: .bounds) { [.chip(id, out: out): $0] }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: Alignment(horizontal: alignment, vertical: .center))
    }

    @ViewBuilder private func actions(_ task: WireReviewTask) -> some View {
        let offered = ReviewLayout.actions(task, in: review)
        HStack(spacing: 10) {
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
                    Text("Send Back…").font(.subheadline).frame(maxWidth: .infinity)
                }
                .disabled(!live)
            }
        }
        .buttonStyle(.bordered)
        .padding(.top, 2)
    }
}

/// A dependency (blue, coming in) or a dependent (purple, going out), named.
private struct WaveChip: View {
    let label: String
    let out: Bool
    var body: some View {
        let tint = out ? Color.purple : Color.blue
        Text(label)
            .font(.caption)
            .lineLimit(1)
            .foregroundStyle(.primary)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(Capsule().fill(tint.opacity(0.14)))
            .overlay(Capsule().strokeBorder(tint.opacity(0.55), lineWidth: 1))
            .frame(maxWidth: 240, alignment: out ? .trailing : .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The task's status as a dot in the Mac's colours: green can start, orange waits, blue under
/// way, gray done, red an agent waiting on you.
private struct StatusDot: View {
    let style: TaskStatusStyle?
    var body: some View {
        Circle().fill(style.map { $0.tint == .secondary ? Color.secondary.opacity(0.5) : $0.color } ?? Color.secondary.opacity(0.5))
            .frame(width: 8, height: 8)
    }
}

// MARK: - Lines

/// The page's edge lines. A lit line runs from the edge into its chip on the open card,
/// entering above the chip so it reads as one curve; a dim one is a short stub from the edge to
/// its collapsed row, fanned when a row has several.
private struct WaveMapLines: View, @MainActor Equatable {
    let lines: (left: [ReviewWaveMap.Line], right: [ReviewWaveMap.Line])
    let frames: [MapAnchor: CGRect]
    let width: CGFloat

    static func == (a: Self, b: Self) -> Bool {
        a.width == b.width && a.frames == b.frames && a.lines.left == b.lines.left && a.lines.right == b.lines.right
    }

    var body: some View {
        ZStack {
            stubs(lines.left, out: false, width: width).stroke(Color(.systemGray4), lineWidth: 2.5)
            stubs(lines.right, out: true, width: width).stroke(Color(.systemGray4), lineWidth: 2.5)
            lit(lines.left, out: false, width: width).stroke(Color.blue, style: StrokeStyle(lineWidth: 3.5, lineCap: .butt))
            lit(lines.right, out: true, width: width).stroke(Color.purple, style: StrokeStyle(lineWidth: 3.5, lineCap: .butt))
        }
    }

    private func stubs(_ lines: [ReviewWaveMap.Line], out: Bool, width: CGFloat) -> Path {
        Path { path in
            let byRow = Dictionary(grouping: lines.filter { !$0.lit }, by: \.task)
            for (task, group) in byRow {
                guard let rect = frames[.row(task)] else { continue }
                let edgeX = out ? width : 0
                let rowX = out ? rect.maxX : rect.minX
                for (i, _) in group.enumerated() {
                    let offset = CGFloat(i) - CGFloat(group.count - 1) / 2
                    let from = CGPoint(x: edgeX, y: rect.midY + offset * 12)
                    let to = CGPoint(x: rowX, y: rect.midY + offset * 6)
                    path.move(to: from)
                    path.addCurve(to: to, control1: CGPoint(x: (edgeX + rowX) / 2, y: from.y),
                                  control2: CGPoint(x: (edgeX + rowX) / 2, y: to.y))
                }
            }
        }
    }

    private func lit(_ lines: [ReviewWaveMap.Line], out: Bool, width: CGFloat) -> Path {
        Path { path in
            guard let card = frames[.card] else { return }
            let edgeX = out ? width : 0
            let gutter = out ? width - card.maxX : card.minX
            for (i, line) in lines.filter(\.lit).enumerated() {
                guard let chip = frames[.chip(line.other, out: out)] else { continue }
                let chipX = out ? chip.maxX : chip.minX
                // Into the edge above the chip, never above the card's title.
                let edgeY = max(card.minY + 28 + CGFloat(i) * 14, chip.midY - (out ? 44 : 56))
                path.move(to: CGPoint(x: edgeX, y: edgeY))
                path.addCurve(to: CGPoint(x: chipX, y: chip.midY),
                              control1: CGPoint(x: out ? edgeX - gutter * 0.9 : gutter * 0.9, y: edgeY),
                              control2: CGPoint(x: edgeX, y: chip.midY))
            }
        }
    }
}
