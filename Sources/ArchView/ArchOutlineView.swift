import FleetKit
import SwiftUI

#if canImport(AppKit)
import AppKit
#endif

/// The plan architecture viewer (spec §3), one view for the Mac's plan editor and task inspector
/// and the phone's plan reader: a header with the tally, the filter field and expand/collapse all,
/// the four change chips, the tree, and a footer. It draws `ArchViewModel.state.rows`, so it holds
/// no tree logic of its own, and it reports its height as rows open and close
/// (`ArchViewModel.onHeight`) so the Mac can lay it over exactly that many hidden source lines.
struct ArchOutlineView: View {
    @ObservedObject var model: ArchViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if filterOnOwnLine { filterLine }
            chips
            tree
            if model.style != .inspector { footer }
        }
        .background(ArchMetrics.card, in: RoundedRectangle(cornerRadius: ArchMetrics.radius(model.style)))
        .overlay(RoundedRectangle(cornerRadius: ArchMetrics.radius(model.style)).strokeBorder(ArchMetrics.line))
        .background(GeometryReader { Color.clear.preference(key: ArchHeightKey.self, value: $0.size.height) })
        .onPreferenceChange(ArchHeightKey.self) { model.reportHeight($0) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("arch-view")
        #if os(macOS)
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.rightArrow, phases: .down) { press in
            guard press.modifiers == [.option, .command] else { return .ignored }
            model.state.expandAll(); return .handled
        }
        .onKeyPress(.leftArrow, phases: .down) { press in
            guard press.modifiers == [.option, .command] else { return .ignored }
            model.state.collapseAll(); return .handled
        }
        #endif
    }

    // MARK: - Header

    /// The inspector and the phone are narrow: the filter takes a line under the header.
    private var filterOnOwnLine: Bool { model.style != .plan }

    private var query: Binding<String> {
        Binding(get: { model.state.query }, set: { model.state.query = $0 })
    }

    private var header: some View {
        HStack(spacing: 10) {
            // A phone held upright has no room for the word and the whole tally: the word goes, so
            // the tally never reads "+2…".
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    icon
                    if !model.isCompact { Text("Architecture").fontWeight(.semibold).fixedSize() }
                }
                icon
            }
            .font(ArchMetrics.title)
            tally.fixedSize()
            Spacer(minLength: 0)
            if !filterOnOwnLine { filterField.frame(maxWidth: ArchMetrics.filterWidth) }
            toolButton("rectangle.expand.vertical", help: "Expand all (\u{2325}\u{2318}\u{2192})", id: "arch-expand") { model.state.expandAll() }
            toolButton("rectangle.compress.vertical", help: "Collapse all (\u{2325}\u{2318}\u{2190})", id: "arch-collapse") { model.state.collapseAll() }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .overlay(alignment: .bottom) { ArchMetrics.line.frame(height: 0.5) }
    }

    private var icon: some View {
        Image(systemName: "arrow.triangle.branch").foregroundStyle(.secondary)
    }

    private var tally: some View {
        let t = model.state.visibility.tally
        return HStack(spacing: 8) {
            if t.added > 0 { Text("+\(t.added)").foregroundStyle(ArchPalette.added) }
            if t.removed > 0 { Text("\u{2212}\(t.removed)").foregroundStyle(ArchPalette.removed) }
            if t.modified > 0 { Text("\u{25CF}\(t.modified)").foregroundStyle(ArchPalette.modified) }
            if t.moved > 0 { Text("\u{2192}\(t.moved)").foregroundStyle(ArchPalette.moved) }
        }
        .font(ArchMetrics.tally).monospacedDigit()
        .accessibilityIdentifier("arch-tally")
    }

    private var filterField: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(.tertiary)
            TextField("Filter", text: query)
                .textFieldStyle(.plain)
                .font(ArchMetrics.field)
                #if !os(macOS)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                #endif
                .accessibilityIdentifier("arch-filter")
            if !model.state.query.isEmpty {
                Button { model.state.query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear filter text")
            }
        }
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(ArchMetrics.fieldFill(model.style), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(ArchMetrics.line))
    }

    /// The inspector's filter, on its own line under the compact header.
    private var filterLine: some View {
        filterField
            .padding(.horizontal, 12).padding(.vertical, 7)
            .overlay(alignment: .bottom) { ArchMetrics.line.frame(height: 0.5) }
    }

    private func toolButton(_ symbol: String, help: String, id: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11))
                .frame(width: ArchMetrics.toolSize, height: ArchMetrics.toolSize)
                .background(ArchMetrics.fieldFill(model.style), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(ArchMetrics.line))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityIdentifier(id)
    }

    // MARK: - Chips

    private var chips: some View {
        HStack(spacing: 4) {
            ForEach([ArchOutline.Mark.added, .removed, .modified, .moved], id: \.self) { mark in
                chip(mark)
            }
            Spacer(minLength: 0)
            #if os(macOS)
            if !model.state.isFiltering, model.style == .plan {
                Text("\u{2325}-click opens a whole branch").font(.system(size: 11)).foregroundStyle(.tertiary)
            }
            #endif
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .overlay(alignment: .bottom) { ArchMetrics.line.frame(height: 0.5) }
    }

    private func chip(_ mark: ArchOutline.Mark) -> some View {
        let on = model.state.marks.contains(mark)
        let label = ["added": "Added", "removed": "Removed", "modified": "Modified", "moved": "Moved"][mark.rawValue] ?? mark.rawValue
        return Button {
            if on { model.state.marks.remove(mark) } else { model.state.marks.insert(mark) }
        } label: {
            HStack(spacing: 4) {
                Text(mark.glyph).fontWeight(.bold)
                Text(label)
            }
            .font(ArchMetrics.chip)
            .padding(.horizontal, 8).padding(.vertical, 1.5)
            .foregroundStyle(on ? ArchPalette.color(mark) : Color.secondary)
            .background(on ? ArchPalette.wash(mark) : Color.clear, in: Capsule())
            .overlay(Capsule().strokeBorder(on ? Color.clear : ArchMetrics.line))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityIdentifier("arch-chip-\(mark.rawValue)")
    }

    // MARK: - Tree

    @ViewBuilder private var tree: some View {
        if model.state.visibility.isEmpty {
            empty
        } else {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(model.state.rows) { row in
                    switch row.content {
                    case .entry(let e, let open, let expandable):
                        ArchRowView(model: model, entry: e, depth: row.depth, open: open, expandable: expandable)
                    case .heading(let title):
                        Text(title)
                            .font(ArchMetrics.heading).tracking(0.5).foregroundStyle(.tertiary)
                            .padding(.leading, ArchMetrics.indent(row.depth, style: model.style) + ArchMetrics.headingInset)
                            .padding(.top, 3).padding(.bottom, 1)
                    }
                }
            }
            .padding(.vertical, 6)
            .overlay(alignment: .bottom) { if model.style != .inspector { ArchMetrics.line.frame(height: 0.5) } }
        }
    }

    private var empty: some View {
        let reason = model.state.emptyReason
        let text: String
        var clearable = true
        switch reason {
        case .noMatch(let query)?: text = "Nothing matches \u{201C}\(query)\u{201D}."
        case .noMatchingChange?: text = "Nothing matches the changes chosen."
        case .scopedOut?: text = "None of the entries this task cites are in the plan."; clearable = false
        case .noEntries?, nil: text = "This block lists no entries."; clearable = false
        }
        return HStack(spacing: 4) {
            Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if clearable {
                Button("Clear the filter") { model.state.clear() }
                    .buttonStyle(.plain).foregroundStyle(ArchPalette.accent)
                    .accessibilityIdentifier("arch-clear")
            }
        }
        .font(ArchMetrics.field)
        .padding(.horizontal, 12).padding(.vertical, 16)
        .accessibilityIdentifier("arch-empty")
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Text(model.state.footer)
            Text("calls listed only where they leave their module")
            Spacer(minLength: 0)
        }
        .font(.system(size: 11)).foregroundStyle(.tertiary)
        .padding(.horizontal, 12).padding(.vertical, 6)
    }
}

private struct ArchHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// One row: the disclosure triangle, the mark badge, the kind label, the name or signature and the
/// comment, then the counts under it (closed) and the tasks that cite it.
private struct ArchRowView: View {
    @ObservedObject var model: ArchViewModel
    let entry: ArchOutline.Entry
    let depth: Int
    let open: Bool
    let expandable: Bool
    @State private var hovering = false

    var body: some View {
        let query = model.state.query
        let dim = model.state.filter.isActive && !model.state.visibility.isMatch(entry)
        let context = entry.mark == .context
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            triangle
            badge
            if !entry.kind.label.isEmpty {
                Text(entry.kind.label).font(ArchMetrics.kind).foregroundStyle(.tertiary).fixedSize()
            }
            main(query: query, dim: dim || context)
            if model.style != .phone {
                if !open, expandable { counts }
                tasks
            }
        }
        .padding(.leading, ArchMetrics.indent(depth, style: model.style))
        .padding(.trailing, 12).padding(.vertical, 2)
        .background(hovering ? ArchMetrics.hover : Color.clear, in: RoundedRectangle(cornerRadius: 4))
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
        #if os(macOS)
        .onHover { hovering = $0 }
        .onTapGesture(count: 2) { if expandable { model.toggle(entry, branch: Self.optionDown) } }
        #else
        .onTapGesture { if expandable { model.toggle(entry, branch: false) } }
        #endif
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("arch-row-\(entry.id)")
    }

    private static var optionDown: Bool {
        #if os(macOS)
        NSEvent.modifierFlags.contains(.option)
        #else
        false
        #endif
    }

    private var triangle: some View {
        ZStack {
            if expandable {
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(open ? 90 : 0))
            }
        }
        .frame(width: 14)
        .contentShape(Rectangle())
        .onTapGesture { if expandable { model.toggle(entry, branch: Self.optionDown) } }
        .accessibilityHidden(true)
    }

    private var badge: some View {
        Text(entry.mark.glyph)
            .font(.system(size: ArchMetrics.badgeFont, weight: .bold, design: .monospaced))
            .foregroundStyle(ArchPalette.color(entry.mark))
            .frame(width: 15, height: 15)
            .background(ArchPalette.wash(entry.mark), in: RoundedRectangle(cornerRadius: 4))
            .accessibilityLabel(entry.mark.rawValue)
    }

    @ViewBuilder private func main(query: String, dim: Bool) -> some View {
        let weight: Font.Weight = depth == 0 || entry.kind == .module ? .semibold : .regular
        let name = Text(ArchRowText.attributed(entry, query: query, dim: dim)).font(ArchMetrics.name).fontWeight(weight)
        let comment = ArchRowText.comment(entry).map {
            Text(ArchRowText.attributedComment("\u{2014} " + $0, query: query)).font(ArchMetrics.comment).italic().foregroundColor(.secondary)
        }
        if model.isCompact || model.style == .phone {
            VStack(alignment: .leading, spacing: 0) {
                name
                if let comment { comment }
                // The phone is too narrow for the counts and chips beside a name: they go under it.
                if model.style == .phone, (!open && expandable) || !model.chips(for: entry).isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        if !open, expandable { counts }
                        tasks
                    }
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
        } else if let comment {
            (name + Text("  ") + comment).frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
        } else {
            name.frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var counts: some View {
        let c = entry.counts
        return HStack(spacing: 6) {
            if c.added > 0 { Text("+\(c.added)").foregroundStyle(ArchPalette.added) }
            if c.removed > 0 { Text("\u{2212}\(c.removed)").foregroundStyle(ArchPalette.removed) }
            if c.modified > 0 { Text("\u{25CF}\(c.modified)").foregroundStyle(ArchPalette.modified) }
            if c.moved > 0 { Text("\u{2192}\(c.moved)").foregroundStyle(ArchPalette.moved) }
        }
        .font(ArchMetrics.count).monospacedDigit().fixedSize()
    }

    /// The tasks citing the entry. On the phone they wrap under the name: a module five tasks cite
    /// is a row of chips wider than a phone held upright, and one unwrappable row widened the whole
    /// card past the screen, where it drew nothing and left its height blank.
    @ViewBuilder private var tasks: some View {
        let chips = model.chips(for: entry)
        if !chips.isEmpty {
            if model.style == .phone {
                ChipFlow(spacing: 3, lineSpacing: 3) { chipViews(chips) }
            } else {
                HStack(spacing: 3) { chipViews(chips) }.fixedSize()
            }
        }
    }

    private func chipViews(_ chips: [ArchTaskChip]) -> some View {
        ForEach(chips, id: \.self) { chip in
            let label = Text(chip.label)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(ArchPalette.accent)
                .padding(.horizontal, 4)
                .background(ArchPalette.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 3))
            if model.onSelectTask != nil {
                Button { model.select(chip) } label: { label }
                    .buttonStyle(.plain)
                    .help("Show \(chip.label) in the inspector")
                    .accessibilityIdentifier("arch-task-\(chip.label)")
            } else {
                label
            }
        }
    }
}

/// Sizes, fonts and the card's surfaces. The phone's are text styles so Dynamic Type applies; the
/// Mac's are the mockup's point sizes.
enum ArchMetrics {
    #if os(macOS)
    static let title = Font.system(size: 13)
    static let tally = Font.system(size: 11.5)
    static let field = Font.system(size: 12)
    static let chip = Font.system(size: 11)
    static let kind = Font.system(size: 10.5)
    static let name = Font.system(size: 12, design: .monospaced)
    static let comment = Font.system(size: 12)
    static let count = Font.system(size: 10.5)
    static let heading = Font.system(size: 10, weight: .semibold)
    static let badgeFont: CGFloat = 11
    static let toolSize: CGFloat = 24
    static let filterWidth: CGFloat = 210
    static func indent(_ depth: Int, style: ArchViewStyle) -> CGFloat { 6 + CGFloat(depth) * 16 }
    static let headingInset: CGFloat = 38
    static let card = Color.primary.opacity(0.03)
    static let line = Color.primary.opacity(0.13)
    static let hover = Color.primary.opacity(0.04)
    static func fieldFill(_ style: ArchViewStyle) -> Color { style == .inspector ? Color.primary.opacity(0.04) : Color(nsColor: .textBackgroundColor) }
    static func radius(_ style: ArchViewStyle) -> CGFloat { style == .inspector ? 8 : 9 }
    #else
    static let title = Font.footnote
    static let tally = Font.caption
    static let field = Font.subheadline
    static let chip = Font.caption
    static let kind = Font.caption2
    static let name = Font.system(.footnote, design: .monospaced)
    static let comment = Font.footnote
    static let count = Font.caption2
    static let heading = Font.caption2.weight(.semibold)
    static let badgeFont: CGFloat = 11
    static let toolSize: CGFloat = 30
    static let filterWidth: CGFloat = 150
    static func indent(_ depth: Int, style: ArchViewStyle) -> CGFloat { 4 + CGFloat(depth) * 12 }
    static let headingInset: CGFloat = 36
    static let card = Color.primary.opacity(0.03)
    static let line = Color.primary.opacity(0.13)
    static let hover = Color.clear
    static func fieldFill(_ style: ArchViewStyle) -> Color { Color.primary.opacity(0.05) }
    static func radius(_ style: ArchViewStyle) -> CGFloat { 9 }
    #endif
}
