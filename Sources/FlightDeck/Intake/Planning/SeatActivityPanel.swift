import IntakeKit
import SwiftUI

/// What opens under a seat row's footer: the context, the rhythm of the seat's recent actions,
/// its checklist and a live tree of the files it has touched. Drawn from `SeatRowModel` alone and
/// clockless like the row — the model's `flash` is what says a file was just touched.
struct SeatActivityPanel: View {
    let model: SeatRowModel

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let line = model.contextLine { context(line) }
            rhythm
            if let items = model.checklist?.items, !items.isEmpty { checklist(items) }
            files
        }
        .padding(.horizontal, 10)
        .padding(.top, 9)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.08)))
    }

    private func header(_ title: String, _ trailing: String? = nil) -> some View {
        HStack {
            Text(title.uppercased()).fontWeight(.semibold).tracking(0.5)
            Spacer(minLength: 8)
            if let trailing { Text(trailing).monospacedDigit() }
        }
        .font(.system(size: 10.5))
        .foregroundStyle(.tertiary)
        .accessibilityHidden(true)
    }

    // MARK: - Context

    private func context(_ line: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            header("Context", line)
            if let fraction = model.contextFraction {
                Capsule().fill(Color.primary.opacity(0.1))
                    .overlay(alignment: .leading) {
                        GeometryReader { g in
                            Capsule().fill(Color.secondary).frame(width: g.size.width * min(max(fraction, 0), 1))
                        }
                    }
                    .frame(height: 5)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Context used")
        .accessibilityValue(line)
    }

    // MARK: - Rhythm

    private var rhythm: some View {
        let ticks = SeatRowModel.rhythm(model.recent)
        return VStack(alignment: .leading, spacing: 5) {
            header("Rhythm", ticks.isEmpty ? nil : "last \(ticks.count) action\(ticks.count == 1 ? "" : "s")")
            if ticks.isEmpty {
                Text("No actions yet").font(.system(size: 11)).foregroundStyle(.tertiary)
            } else {
                HStack(alignment: .bottom, spacing: 2) {
                    ForEach(ticks) { tick in
                        if tick.gapBefore { Color.clear.frame(width: 10, height: 1) }
                        RoundedRectangle(cornerRadius: 1)
                            .fill(Self.color(tick.kind))
                            .frame(width: 4, height: 4 + 14 * tick.height)
                            .help(tick.help)
                    }
                }
                // Newest on the right: when the ticks outrun the panel it is the oldest that clip.
                .frame(maxWidth: .infinity, minHeight: 18, maxHeight: 18, alignment: .bottomTrailing)
                .clipped()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Recent actions")
                .accessibilityValue(Self.rhythmSummary(ticks))
                legend
            }
        }
    }

    private var legend: some View {
        HStack(spacing: 10) {
            ForEach([ActivityKind.think, .read, .search, .run, .edit], id: \.self) { kind in
                HStack(spacing: 4) {
                    Circle().fill(Self.color(kind)).frame(width: 6, height: 6)
                    Text(kind.rawValue)
                }
            }
        }
        .font(.system(size: 10.5))
        .foregroundStyle(.tertiary)
        .accessibilityHidden(true)
    }

    /// The mockup's palette: the dot on a file and the tick of an action share one colour per kind.
    static func color(_ kind: ActivityKind) -> Color {
        switch kind {
        case .read: .blue
        case .search: .purple
        case .run: .orange
        case .edit: .green
        case .think, .other: Color.primary.opacity(0.32)
        }
    }

    static func rhythmSummary(_ ticks: [SeatRhythmTick]) -> String {
        let counts = Dictionary(grouping: ticks, by: \.kind).mapValues(\.count)
        let order: [ActivityKind] = [.think, .read, .search, .run, .edit, .other]
        return order.compactMap { kind in counts[kind].map { "\($0) \(kind.rawValue)" } }.joined(separator: ", ")
    }

    // MARK: - Checklist

    private func checklist(_ items: [ActivityStepItem]) -> some View {
        let done = items.filter { $0.state == .done }.count
        return VStack(alignment: .leading, spacing: 4) {
            header("Checklist", "\(done) done")
            VStack(alignment: .leading, spacing: 1) {
                ForEach(items.indices, id: \.self) { i in
                    let item = items[i]
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(Self.marker(item.state))
                            .foregroundStyle(Self.markerColor(item.state))
                            .frame(width: 12)
                        Text(item.text).lineLimit(1).truncationMode(.tail)
                    }
                    .font(.system(size: 11.5))
                    .foregroundStyle(item.state == .active ? .primary : item.state == .done ? .tertiary : .secondary)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(item.text), \(Self.stateWord(item.state))")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Checklist")
    }

    static func marker(_ state: ActivityStepItem.State) -> String {
        switch state {
        case .done: "✓"
        case .active: "●"
        case .pending: "○"
        }
    }

    private static func markerColor(_ state: ActivityStepItem.State) -> Color {
        switch state {
        case .done: .green
        case .active: .accentColor
        case .pending: Color.primary.opacity(0.38)
        }
    }

    private static func stateWord(_ state: ActivityStepItem.State) -> String {
        switch state {
        case .done: "done"
        case .active: "in progress"
        case .pending: "not started"
        }
    }

    // MARK: - Files

    @ViewBuilder private var files: some View {
        let tree = SeatRowModel.fileTree(model.files, flash: model.flash?.path)
        VStack(alignment: .leading, spacing: 4) {
            header("Files", model.fileCount > 0 ? "\(model.fileCount) touched" : nil)
            if model.files.isEmpty {
                // An activity.json from before the engine named files: the directories still count.
                if model.footprintAll.isEmpty {
                    Text("None yet").font(.system(size: 11)).foregroundStyle(.tertiary)
                } else {
                    ForEach(model.footprintAll, id: \.dir) { entry in
                        HStack(spacing: 6) {
                            Text(entry.dir + "/").foregroundStyle(.tertiary).lineLimit(1)
                            Spacer(minLength: 8)
                            Text("\(entry.count)").monospacedDigit().foregroundStyle(.tertiary)
                        }
                        .font(.system(size: 11.5, design: .monospaced))
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(tree.rows) { row in
                        FileRowView(row: row, flash: row.path != nil && row.path == model.flash?.path ? model.flash?.at : nil,
                                    reduceMotion: reduceMotion)
                    }
                }
                if tree.hidden > 0 {
                    Text("+\(tree.hidden) more").font(.system(size: 11)).foregroundStyle(.tertiary).padding(.horizontal, 4)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Files touched")
    }

    /// One tree row. `flash` is when the file was just touched (nil otherwise): a change in it
    /// lights the row and eases it out, once — never under Reduce Motion, where the newest
    /// file's standing highlight is all there is.
    private struct FileRowView: View {
        let row: SeatFileRow
        let flash: Date?
        let reduceMotion: Bool
        @State private var lit = false

        var body: some View {
            HStack(spacing: 6) {
                switch row.kind {
                case .folder(let count):
                    Text(row.name).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    Text("\(count)").font(.system(size: 10.5)).monospacedDigit().foregroundStyle(.tertiary)
                case .file(let kinds, let newest):
                    HStack(spacing: 2) {
                        ForEach(kinds, id: \.self) { Circle().fill(SeatActivityPanel.color($0)).frame(width: 6, height: 6) }
                    }
                    Text(row.name)
                        .foregroundStyle(newest ? .primary : .secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                }
            }
            .font(.system(size: 11.5, design: .monospaced))
            .padding(.leading, 4 + CGFloat(row.depth) * 14)
            .padding(.trailing, 4)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color.accentColor.opacity(isNewest ? 0.14 : 0)))
            .overlay(RoundedRectangle(cornerRadius: 4).fill(Color.accentColor.opacity(lit ? 0.28 : 0)))
            .onChange(of: flash) { _, touched in
                guard touched != nil, !reduceMotion else { return }
                lit = true
                withAnimation(.easeOut(duration: 1.4)) { lit = false }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(accessibilityText)
        }

        private var isNewest: Bool {
            if case .file(_, true) = row.kind { true } else { false }
        }

        private var accessibilityText: String {
            switch row.kind {
            case .folder(let count): "\(row.name), \(count) file\(count == 1 ? "" : "s")"
            case .file(let kinds, _): "\(row.name), \(kinds.map { SeatRowModel.verb($0).lowercased() }.joined(separator: " and "))"
            }
        }
    }
}
