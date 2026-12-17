import GuideKit
import SwiftUI

// MARK: - The console

/// Whose turn it is, and the keys.
struct StageConsole: View {
    @ObservedObject var stage: GuideStage
    let face: StageFace
    /// No room for the notes on the keys: the plan needs it more.
    let isShort: Bool
    let isOverTerminal: Bool
    let width: CGFloat
    let cursor: StageItem?
    let act: (StageItem) -> Void

    @Environment(\.stageScale) private var scale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(alignment: .top, spacing: 8) {
                StageTurn(face: face, hasDetail: !(isShort && face.approve != nil))
                Spacer(minLength: 0)
                Button { act(.hide) } label: {
                    Image(systemName: isOverTerminal ? "xmark" : "sidebar.right")
                        .font(.system(size: 13 * scale, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(width: 26 * scale, height: 22 * scale)
                        .contentShape(Rectangle())
                        .stageRing(cursor == .hide, radius: 5, outset: 1)
                }
                .buttonStyle(.plain)
                .help(isOverTerminal ? "Back to the terminal" : "Hide the plan. “Show plan” at the window’s edge brings it back.")
                .accessibilityLabel(isOverTerminal ? "Back to the terminal" : "Hide the plan")
                .accessibilitySortPriority(-1)
            }
            if let approve = face.approve, let reading = stage.reading {
                StageApproval(approve: approve, reading: reading, isShort: isShort, cursor: cursor, act: act)
            }
            if StageWorking.isShown(face) { StageWorking(stage: stage, height: 58 * scale, cursor: cursor, act: act) }
            StageKeys(face: face, isSettling: stage.isSettling, width: width - 44, hasNotes: !isShort, room: isShort ? .low : .free, cursor: cursor, act: act)
        }
        .padding(.horizontal, 22)
        .padding(.top, 17)
        .padding(.bottom, 18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { ConsoleMetal() }
        .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.85), value: face)
        .accessibilityElement(children: .contain)
    }
}

/// The plane on its way, and the way to call it back.
struct StageWorking: View {
    @ObservedObject var stage: GuideStage
    let height: CGFloat
    let cursor: StageItem?
    let act: (StageItem) -> Void
    @Environment(\.stageScale) private var scale

    static func isShown(_ face: StageFace) -> Bool { face.lamp == .working && face.approve == nil }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            StageFlight().frame(height: height)
            // It keeps its place while there is nothing to stop yet: a key that jumps in under the pointer
            // is pressed by mistake.
            Button { act(.stop) } label: { EmptyView() }
                .buttonStyle(StageKeyStyle(title: "Stop", size: 16 * scale, colors: .red, height: height, isOn: cursor == .stop))
                .frame(width: 96 * scale)
                .disabled(!stage.canStop)
                .help("Stop what it is doing. What it has already done stays.")
                .accessibilityLabel("Stop")
                .accessibilityHint("Stops what it is doing. What it has already done stays.")
                .accessibilityIdentifier("guide-stage-stop")
        }
    }
}

/// The lamp and the line beside it.
struct StageTurn: View {
    let face: StageFace
    var isOneLine = false
    /// Off where the plan to be read needs the line more. VoiceOver says it either way.
    var hasDetail = true

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            StageLamp(lamp: face.lamp).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
            let words = isOneLine ? AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            words {
                Text(face.line).stageFont(15, .bold).foregroundStyle(.white).lineLimit(isOneLine ? 1 : 3).layoutPriority(1)
                if hasDetail, let detail = face.detail {
                    Text(detail).stageFont(12.5, .medium).foregroundStyle(.white.opacity(0.66)).lineLimit(isOneLine ? 1 : 3)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([face.line, face.detail].compactMap { $0 }.joined(separator: " "))
        .accessibilityIdentifier("guide-stage-turn")
    }
}

/// Amber waits for the person, teal breathes while the agent works, coral wants them in the terminal.
struct StageLamp: View {
    let lamp: StageFace.Lamp
    @Environment(\.stageScale) private var scale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let color = switch lamp {
        case .theirs: StageColor.amber
        case .working: StageColor.teal
        case .asking: StageColor.coral
        }
        TimelineView(.animation(minimumInterval: 1 / 20, paused: reduceMotion || lamp != .working)) { timeline in
            let breath = reduceMotion || lamp != .working ? 1 : 0.7 + 0.3 * sin(timeline.date.timeIntervalSinceReferenceDate * 3)
            Circle().fill(color.opacity(0.35 + 0.65 * breath))
                .shadow(color: color.opacity(breath), radius: 5 * breath)
        }
        .frame(width: 12 * scale, height: 12 * scale)
    }
}

/// A button that is only what it shows. The plain style greys its words out when it is switched off,
/// which made the whole plan flicker at every turn.
struct StageBareStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

/// A key on the console: the welcome screen's, smaller.
struct StageKeyLabel: View {
    let title: String
    var note: String?
    var size: CGFloat = 16
    let colors: KeyColors
    var height: CGFloat?
    var isOn = false
    var isDown = false

    @Environment(\.stageScale) private var scale

    var body: some View {
        // The folded stage's two rows of low keys.
        let isLow = (height ?? 40 * scale) < 40 * scale
        ConsoleKeyCap(colors: colors, radius: isLow ? 10 : 14, depth: isLow ? 4 : 7, isLit: isOn, isDown: isDown) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: size, weight: .heavy).width(.expanded)).lineLimit(isLow ? 1 : 2)
                    .minimumScaleFactor(0.7)
                if let note { Text(note).stageFont(12, .semibold).opacity(0.86).lineLimit(2) }
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, StageKeyGrid.inset)
            .padding(.vertical, isLow ? 2 : 9)
            .frame(maxWidth: .infinity, minHeight: height ?? 40 * scale, maxHeight: height ?? .infinity, alignment: .leading)
        }
    }
}

struct StageKeyStyle: ButtonStyle {
    let title: String
    var note: String?
    var size: CGFloat = 16
    let colors: KeyColors
    var height: CGFloat?
    /// The keyboard is on it.
    var isOn = false

    @State private var isHovered = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        StageKeyLabel(title: title, note: note, size: size, colors: isEnabled ? colors : colors.unlit, height: height,
                      isOn: isEnabled && (isHovered || isOn), isDown: configuration.isPressed)
            .onHover { isHovered = $0 }
            .stageRing(isOn, radius: 14)
            .animation(reduceMotion ? nil : .spring(response: 0.18, dampingFraction: 0.6), value: configuration.isPressed)
            .animation(reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.65), value: isHovered)
    }
}

/// The agent's keys. Violet comes first: it is what the agent expects to hear. None is teal, which is
/// Flight Deck's own button to approve with, so an agent's "Looks right" never looks like that one.
private struct StageKeys: View {
    static let colors: [KeyColors] = [.violet, .orange, .slate, .slate]

    let face: StageFace
    let isSettling: Bool
    let width: CGFloat
    var hasNotes = true
    var height: CGFloat?
    var room = StageKeyGrid.Height.free
    let cursor: StageItem?
    let act: (StageItem) -> Void

    @Environment(\.stageScale) private var scale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let grid = StageKeyGrid.fit(face.keys, width: width, scale: scale, height: room)
        if !grid.rows.isEmpty {
            Grid(horizontalSpacing: StageKeyGrid.spacing, verticalSpacing: grid.isLow ? 6 : 9) {
                ForEach(grid.rows, id: \.self) { row in
                    GridRow {
                        ForEach(row, id: \.self) { index in
                            key(index, grid).gridCellColumns(grid.columns / row.count)
                        }
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .disabled(face.keysAreDimmed)
            // They rise into place while `GuideStage` still refuses a press meant for what was there before.
            .opacity(isSettling ? 0.6 : 1)
            .offset(y: isSettling && !reduceMotion ? 5 : 0)
            .animation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.7), value: isSettling)
        }
    }

    private func key(_ index: Int, _ grid: StageKeyGrid) -> some View {
        let key = face.keys[index]
        return Button { act(.key(index)) } label: { EmptyView() }
            .buttonStyle(StageKeyStyle(title: key.label, note: hasNotes ? key.note : nil, size: grid.size, colors: Self.colors[index % Self.colors.count],
                                       height: grid.isLow ? 28 * scale : height, isOn: cursor == .key(index)))
            .help(key.says)
            .accessibilityLabel(key.label)
            // What it types, which a person who sees the terminal watches happen.
            .accessibilityHint("Says: \(key.says)")
            .accessibilityIdentifier("guide-stage-key-\(index)")
    }
}

extension StageKeyGrid {
    var columns: Int { rows.map(\.count).max() ?? 1 }
}

/// Flight Deck's own keys, for approving the plan. They are what `BriefCardState` allows, nothing more.
private struct StageApproval: View {
    let approve: StageFace.Approve
    @ObservedObject var reading: BriefCardState
    let isShort: Bool
    let cursor: StageItem?
    let act: (StageItem) -> Void

    @Environment(\.stageScale) private var scale

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let notice = reading.shown.notice {
                Text(notice).stageFont(12.5, .semibold).foregroundStyle(StageColor.amber).fixedSize(horizontal: false, vertical: true)
            }
            switch approve {
            case .plan:
                confirm("Looks right", "Start building").fixedSize(horizontal: false, vertical: true)
            case .change(_, let canKeepOld):
                Grid(horizontalSpacing: StageKeyGrid.spacing) {
                    GridRow {
                        confirm("Approve the change", nil)
                        if canKeepOld {
                            Button { act(.keepOld) } label: { EmptyView() }
                                .buttonStyle(StageKeyStyle(title: "Keep the old plan", size: 14 * scale, colors: .slate, isOn: cursor == .keepOld))
                                .disabled(reading.isHeld)
                                .accessibilityLabel("Keep the old plan")
                                .accessibilityIdentifier("guide-stage-keep")
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func confirm(_ title: String, _ note: String?) -> some View {
        let note = reading.isRead ? note : "Read the plan to its end first"
        return Button { act(.approve) } label: { EmptyView() }
            .buttonStyle(StageKeyStyle(title: title, note: isShort ? nil : note, size: (approveIsAlone ? 18 : 14) * scale, colors: .teal, isOn: cursor == .approve))
            .disabled(!reading.canConfirm)
            .accessibilityLabel(title)
            .accessibilityHint(note ?? "")
            .accessibilityIdentifier("guide-stage-approve")
    }

    private var approveIsAlone: Bool { if case .plan = approve { true } else { false } }
}

// MARK: - Folded

/// The stage when the window has no room beside the terminal: the plan is a strip that opens, above the keys.
struct StageStrip: View {
    @ObservedObject var stage: GuideStage
    let face: StageFace
    /// Nil where files cannot go.
    let belt: StageBeltFace?
    let surface: StageSurface
    let scale: CGFloat
    let cursor: StageItem?
    let act: (StageItem) -> Void

    var body: some View {
        VStack(spacing: 0) {
            Button { act(.read) } label: { strip }
                .buttonStyle(.plain)
                .accessibilityLabel(surface == .product ? "Your product is running. Open it." : "Open the plan. \(written) of \(five.count) parts written.")
                .accessibilityIdentifier("guide-stage-strip")
            GeometryReader { room in
                if let belt, belt.takesTheKeysPlace {
                    StageBelt(cargo: stage.cargo, face: belt, isShort: true, width: room.size.width, cursor: cursor, act: act, open: { stage.open($0) })
                        .frame(maxHeight: .infinity, alignment: .bottom)
                } else if face.lamp == .asking, face.keys.isEmpty {
                    askedAbove.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            StageTurn(face: face, isOneLine: true)
                            Spacer(minLength: 8)
                            if belt != nil {
                                Button { act(.addFiles) } label: { Label("Add files", systemImage: "plus").stageFont(12.5, .bold).foregroundStyle(.white.opacity(0.86)) }
                                    .buttonStyle(.plain).stageRing(cursor == .addFiles, radius: 4).fixedSize()
                            }
                        }
                        .frame(height: 22 * scale)
                        Spacer(minLength: 8)
                        if StageWorking.isShown(face) { StageWorking(stage: stage, height: 54 * scale, cursor: cursor, act: act) } else { keys(width: room.size.width - 40) }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 13)
                    .padding(.bottom, 9)
                }
            }
            .background { ConsoleMetal() }
        }
    }

    /// Flight Deck cannot read the question, so this points at it.
    private var askedAbove: some View {
        HStack(spacing: 14) {
            Image(systemName: "arrow.up").stageFont(20, .black).foregroundStyle(.white)
                .frame(width: 44 * scale, height: 44 * scale).background(Circle().fill(StageColor.coral))
            VStack(alignment: .leading, spacing: 2) {
                Text(face.line).stageFont(16, .bold).foregroundStyle(.white)
                if let detail = face.detail { Text(detail).stageFont(12.5, .medium).foregroundStyle(.white.opacity(0.66)) }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 20)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([face.line, face.detail].compactMap { $0 }.joined(separator: " "))
        .accessibilityIdentifier("guide-stage-turn")
    }

    @ViewBuilder
    private func keys(width: CGFloat) -> some View {
        if face.approve != nil {
            // The plan is approved where it can be read, which is not here. The agent's keys wait there too.
            Button { act(.read) } label: { EmptyView() }
                .buttonStyle(StageKeyStyle(title: "Read the plan", size: 16 * scale, colors: .teal, height: 54 * scale))
                .accessibilityHidden(true)
        } else {
            StageKeys(face: face, isSettling: stage.isSettling, width: width, hasNotes: false, height: 54 * scale, room: .strip, cursor: cursor, act: act)
        }
    }

    private var five: [StageSection] { stage.plan.filter { $0.kind != .other } }
    private var written: Int { five.filter { !$0.isEmpty }.count }

    private var strip: some View {
        HStack(spacing: 12) {
            Text(stage.name ?? "Your flight plan").stageFont(15, .black, wide: true).lineLimit(1).truncationMode(.tail)
            if surface == .product {
                Text("Running on this Mac").stageFont(12.5, .medium).opacity(0.65).lineLimit(1)
            } else {
                HStack(spacing: 5) {
                    ForEach(five) { part in
                        Circle().fill(part.isEmpty ? .clear : StageInk.sky.heading)
                            .overlay(Circle().strokeBorder(part.isEmpty ? StageInk.sky.faint : .clear, lineWidth: 1.5))
                            .frame(width: 9 * scale, height: 9 * scale)
                    }
                }
            }
            Spacer(minLength: 8)
            HStack(spacing: 5) {
                Text(surface == .product ? "Open it" : "Open the plan")
                Image(systemName: "chevron.up")
            }
            .stageFont(12.5, .bold)
            .foregroundStyle(StageInk.sky.heading)
            .fixedSize()
        }
        .foregroundStyle(StageInk.sky.ink)
        .padding(.horizontal, 20)
        .frame(height: 38 * scale)
        .frame(maxWidth: .infinity)
        .background(StageInk.sky.paper)
        .contentShape(Rectangle())
        .stageRing(cursor == .read, radius: 2, outset: -3)
    }
}
