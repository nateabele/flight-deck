import SwiftUI

/// The wave chips under the Map picker: one per wave, scrolled sideways, the shown wave solid
/// accent and named ("Wave 3"), the others just their number. Each carries a tiny row of its
/// tasks by state (`WaveMapStrip.Chip.segments`), so where the work is reads at a glance.
struct WaveMapStripView: View {
    let strip: WaveMapStrip
    let page: Int
    let turn: (Int) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(strip.chips) { chip in button(chip).id(chip.page) }
                }
            }
            .scrollIndicators(.hidden)
            // Kept in view: a swipe on the pages below or a hop from a task's card moves it too.
            .onAppear { proxy.scrollTo(page, anchor: .center) }
            .onChange(of: page) { withAnimation(.snappy) { proxy.scrollTo(page, anchor: .center) } }
        }
    }

    private func button(_ chip: WaveMapStrip.Chip) -> some View {
        let selected = chip.page == page
        return Button { turn(chip.page) } label: {
            VStack(spacing: 4) {
                Text(chip.label(selected: selected)).font(.footnote.weight(.semibold)).lineLimit(1).fixedSize()
                progress(chip, selected: selected)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(minWidth: 44, minHeight: 44)
            .foregroundStyle(selected ? Color.white : .primary)
            .background(RoundedRectangle(cornerRadius: 10).fill(selected ? Color.accentColor : Color(.secondarySystemGroupedBackground)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(chip.accessibilityLabel)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// The wave's tasks as dots, on a light pill when the chip is solid so blue and green stay visible.
    @ViewBuilder private func progress(_ chip: WaveMapStrip.Chip, selected: Bool) -> some View {
        let segments = chip.segments()
        if !segments.isEmpty {
            HStack(spacing: 2) {
                ForEach(segments.indices, id: \.self) { i in
                    Circle().fill(Self.color(segments[i])).frame(width: 5, height: 5)
                }
            }
            .padding(.horizontal, selected ? 4 : 0).padding(.vertical, selected ? 2 : 0)
            .background(Capsule().fill(Color(.systemBackground)).opacity(selected ? 1 : 0))
            .accessibilityHidden(true)
        }
    }

    /// Done green, running blue, blocked red, gate orange; everything still to come is gray.
    static func color(_ state: ReleasedTaskState) -> Color {
        switch state {
        case .done, .running, .blocked, .gate: state.tint
        case .ready, .waiting, .notReleased: Color.secondary.opacity(0.5)
        }
    }
}
