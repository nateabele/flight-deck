import FleetKit
import SwiftUI

/// The review's tasks as waves, one page per wave, swiped sideways or chosen from the strip of
/// wave chips above (`WaveMapStrip`, `WaveMapRows` and `WaveMapCard` decide what is shown; this
/// lays it out). Drawn as one row of the intake screen's `List` so the summary and "Needs a
/// decision" stay above it and the Release bar stays pinned below. Everything sits at the row's
/// edges, the List tab's margin.
struct ReviewWaveMapView: View {
    let map: ReviewWaveMap
    let review: WireReleaseReview
    let intake: UUID
    let model: IntakeReviewModel
    let commands: IntakeCommandModel
    let live: Bool
    let drop: @MainActor (WireReviewTask) -> Void
    let undo: @MainActor (WireReviewTask) -> Void
    /// A card open from the start; the render harness's way to draw one (nothing opens by default).
    var startsOpen: String?
    /// The page the scroll view last reported, and a jump the model asked for that is still
    /// scrolling: its target, and when to stop waiting for it.
    private struct Jump { var page: Int; var until: Date }
    @State private var scrolledTo: Int?
    @State private var jump: Jump?
    /// The task whose card is open: none until a row is tapped. Kept here, not on the model, so a
    /// swipe (which anchors the model's focus on a page's first task) never opens one.
    @State private var open: String?
    /// The pages whose finished tasks are listed one by one.
    @State private var doneOpen: Set<Int> = []
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        let index = review.state == "review" ? nil : ReleasedTaskIndex(review)
        let strip = WaveMapStrip(map: map, index: index, currentWave: review.projectETA?.currentWave)
        let page = shownPage(strip)
        VStack(spacing: 8) {
            if let etaLine = map.etaLine { Text(etaLine).font(.caption).foregroundStyle(.secondary) }
            WaveMapStripView(strip: strip, page: page) { p in withAnimation(.snappy) { model.turn(to: p, in: map) } }
            // One line that shrinks before it wraps (two at accessibility sizes, breaking between words): a wave's name is never broken mid-word.
            Text(strip.line(page: page))
                .font(.footnote.weight(.semibold))
                .lineLimit(type.isAccessibilitySize ? 2 : 1).minimumScaleFactor(0.5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
            // The shown page, laid out but not drawn, is what gives the row its height: a short
            // wave does not sit over a tall wave's empty space, and the list resizes the row as
            // it would any other. The pages slide over it; a taller neighbour is clipped only
            // while it slides in.
            pageView(page, index: index)
                .hidden()
                .overlay(alignment: .top) { pager(page, index: index) }
        }
        .buttonStyle(.borderless)
        .onAppear {
            if open == nil { open = startsOpen }
            // A released plan opens on its current wave: the model holds the page from here on.
            if model.mapPage == nil, model.mapFocus == nil, strip.initialPage != 0 { model.turn(to: strip.initialPage, in: map) }
        }
    }

    /// Where the map opens until a page is turned to or a task chosen.
    private func shownPage(_ strip: WaveMapStrip) -> Int {
        model.mapPage == nil && model.mapFocus == nil ? strip.initialPage : model.shownPage(in: map)
    }

    private func pageView(_ p: Int, index: ReleasedTaskIndex?) -> some View {
        WaveMapPage(map: map, index: index, page: p, intake: intake, review: review, model: model, commands: commands,
                    live: live, drop: drop, undo: undo, open: $open, doneOpen: $doneOpen)
    }

    private func pager(_ page: Int, index: ReleasedTaskIndex?) -> some View {
        ScrollViewReader { scroller in
            ScrollView(.horizontal) {
                // Lazy: only the shown page and the ones swiping in are built. Eager, every wave's
                // rows were laid out on each render, all 19 of them.
                LazyHStack(alignment: .top, spacing: 0) {
                    ForEach(map.pages.indices, id: \.self) { p in
                        pageView(p, index: index)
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
            // The lazy stack has laid out nothing at the first call, so it is made again a beat on.
            .onAppear {
                scrolledTo = page
                scroller.scrollTo(page)
                DispatchQueue.main.async { scroller.scrollTo(page) }
            }
            .onChange(of: page) {
                // A move the model made (a chip, a hop): scroll there, and let the pages passed on
                // the way not turn the model, or the tapped task would be lost.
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
}

// MARK: - A page

/// One wave: its tasks top to bottom, most urgent first once released, the open one as a card.
private struct WaveMapPage: View {
    let map: ReviewWaveMap
    let index: ReleasedTaskIndex?
    let page: Int
    let intake: UUID
    let review: WireReleaseReview
    let model: IntakeReviewModel
    let commands: IntakeCommandModel
    let live: Bool
    let drop: @MainActor (WireReviewTask) -> Void
    let undo: @MainActor (WireReviewTask) -> Void
    @Binding var open: String?
    @Binding var doneOpen: Set<Int>

    var body: some View {
        VStack(spacing: 8) {
            ForEach(WaveMapRows.rows(map, page: page, index: index, expandDone: doneOpen.contains(page), open: open)) { row in
                switch row {
                case .task(let item, let state):
                    // A dropped task has no card: its row, with Undo, replaces the one that was open.
                    if item.id == open, !item.isDropped { card(item, state) } else { taskRow(item, state) }
                case .done(let page, let items, let expanded):
                    doneRow(page: page, items: items, expanded: expanded)
                }
            }
        }
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity, alignment: .top)
    }

    private func toggle(_ id: String) {
        withAnimation(.snappy) {
            if open == id {
                open = nil
            } else {
                open = id
                model.select(id, in: map)
            }
        }
    }

    // MARK: Rows

    private func taskRow(_ item: ReviewWaveMap.Item, _ state: ReleasedTaskState?) -> some View {
        WaveMapClock(live: state == .running, receivedAt: model.receivedAt) { now in
            let detail = WaveMapWords.detail(item, state: state, index: index, receivedAt: model.receivedAt, now: now)
            if item.isDropped, let task = item.task {
                droppedRow(item, task)
            } else {
                Button { toggle(item.id) } label: {
                    WaveMapRowView(title: item.title, state: state, detail: detail, faded: state == nil && item.isContext)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(WaveMapWords.spoken(item, state: state, detail: detail))
                .accessibilityHint("Opens the task")
            }
        }
    }

    /// A dropped plan row keeps its place, struck through, with Undo while the review is open.
    private func droppedRow(_ item: ReviewWaveMap.Item, _ task: WireReviewTask) -> some View {
        HStack(spacing: 8) {
            Text(item.title).font(.subheadline).strikethrough().foregroundStyle(.secondary).lineLimit(2)
            Spacer(minLength: 4)
            if ReviewLayout.actions(task, in: review).contains(.undo) {
                let op = task.undoOp ?? task.op
                Button("Undo") { undo(task) }
                    .font(.subheadline)
                    .disabled(!live || commands.inFlight.contains(.reviewOp(op, "restore")))
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemGroupedBackground)))
    }

    /// The wave's finished tasks as one row; a tap lists them.
    private func doneRow(page: Int, items: [ReviewWaveMap.Item], expanded: Bool) -> some View {
        let title = WaveMapRows.doneTitle(items)
        return Button {
            withAnimation(.snappy) {
                if doneOpen.contains(page) { doneOpen.remove(page) } else { doneOpen.insert(page) }
            }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: ReleasedTaskState.done.symbol).foregroundStyle(ReleasedTaskState.done.tint)
                    .frame(minWidth: 22).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline)
                    if !expanded { Text(WaveMapRows.doneMeta(items)).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                }
                Spacer(minLength: 4)
                Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary).accessibilityHidden(true)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemGroupedBackground)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
        .accessibilityHint(expanded ? "Hides the finished tasks" : "Lists the finished tasks")
    }

    // MARK: Open

    private func card(_ item: ReviewWaveMap.Item, _ state: ReleasedTaskState?) -> some View {
        WaveMapClock(live: state == .running, receivedAt: model.receivedAt) { now in
            WaveMapCardView(card: WaveMapCard.make(item, in: map, index: index, receivedAt: model.receivedAt, now: now),
                            item: item, intake: intake, review: review, model: model, commands: commands, live: live,
                            drop: drop, close: { withAnimation(.snappy) { open = nil } },
                            hop: { id in
                                withAnimation(.snappy) {
                                    open = id
                                    model.hop(to: id, in: map)
                                }
                            })
        }
    }
}

/// A closed row: the state's glyph, the title on up to two lines at the full width, and why
/// under it. A gate carries an amber outline; a plan in review has no glyph.
private struct WaveMapRowView: View {
    let title: String
    let state: ReleasedTaskState?
    let detail: WaveMapDetail?
    let faded: Bool
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if let state {
                Image(systemName: state.symbol).foregroundStyle(state.tint).frame(minWidth: 22).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline).lineLimit(type.isAccessibilitySize ? nil : 2).multilineTextAlignment(.leading)
                if let detail {
                    Text(detail.text).font(.caption).foregroundStyle(tint(detail.tone)).lineLimit(type.isAccessibilitySize ? nil : 2).multilineTextAlignment(.leading)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemGroupedBackground)))
        .overlay {
            if state == .gate { RoundedRectangle(cornerRadius: 12).strokeBorder(Color.orange.opacity(0.85), lineWidth: 1.5) }
        }
        .opacity(faded ? 0.6 : 1)
        .contentShape(Rectangle())
    }

    private func tint(_ tone: WaveMapDetail.Tone) -> Color {
        switch tone {
        case .secondary: .secondary
        case .red: .red
        case .orange: .orange
        }
    }
}

/// Hands its content the time: the minute, for a running task whose elapsed time counts on; else
/// when the review arrived, with no timeline.
private struct WaveMapClock<Content: View>: View {
    let live: Bool
    let receivedAt: Date
    @ViewBuilder let content: (Date) -> Content

    var body: some View {
        if live {
            TimelineView(.periodic(from: .now, by: 60)) { content($0.date) }
        } else {
            content(receivedAt)
        }
    }
}
