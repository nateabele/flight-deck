import AppKit
import Combine
import SwiftUI

// Where the stage stands in the window, and the View menu's items for it.

/// The terminal, and the stage beside or under it when the tab has one.
///
/// One view for every tab, with or without a stage: were it only there for a guided one, going from a
/// coder's tab to a guided one would build a second terminal pane and move the surface into it.
/// Without a stage it adds nothing and measures nothing.
struct StageHost<Terminal: View>: View {
    @ObservedObject var stages: GuideStages
    let tab: UUID?
    /// The name of the tab's agent.
    let agent: String
    /// Points, for the size of the stage's words.
    let fontSize: () -> Float?
    let usualFontSize: Float
    let surface: Ghostty.SurfaceView?
    /// The window's, since this view goes while a project's own view is up.
    let browsers: StageBrowsers
    @ViewBuilder let terminal: Terminal

    /// Read off the surface when the body runs. This one is only what makes it run again.
    @State private var lastCell: CGFloat?
    /// The tab whose folded plan is open over its terminal.
    @State private var openTab: UUID?
    /// The tab whose stage has been hidden and is still on its way out.
    @State private var leaving: UUID?
    /// How far the stage is out of sight: 0 is in its place, 1 is past the edge.
    @State private var away = 0.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let stage = stages.visible(for: tab), hidden = stages.hidden(for: tab)
        let _ = lastCell
        let here = stage ?? hidden
        let scale = StageScale.of(fontSize: here == nil ? nil : fontSize(), default: usualFontSize)
        StageSplit(cell: here == nil ? nil : surface.flatMap(Self.cell(of:)), scale: scale, isOpen: openTab != nil && openTab == tab,
                   isHidden: hidden != nil, wanted: stages.width) {
            terminal
            if let hidden { StageHandle(stage: hidden, agent: agent) { stages.isShown = true }.id(hidden.tab).layoutValue(key: StageRole.self, value: .handle) }
            if let panel = stage ?? (leaving == hidden?.tab ? hidden : nil) {
                self.panel(panel, scale).allowsHitTesting(stage != nil).accessibilityHidden(stage == nil)
            }
        }
        .stageArrives(stage?.tab)
        .stageArrives(hidden?.tab)
        .coordinateSpace(name: StageSplit.space)
        .onReceive(stages.$isShown.dropFirst().removeDuplicates()) { slide(isShown: $0) }
        .onReceive(cells(watched: here != nil)) { lastCell = $0 }
        .onReceive(stages.$byTab) { browsers.keep(Set($0.keys)) }
        .onChange(of: tab) { (openTab, leaving, away) = (nil, nil, 0) }
    }

    /// Out to the edge where the handle is, and back from it. The terminal has its new size from the start
    /// and the stage moves over it, so the grid reflows once. Called before `isShown` changes, so that the
    /// stage is never gone for a moment in between.
    private func slide(isShown: Bool) {
        guard !reduceMotion, let tab, stages.byTab[tab] != nil else { return (leaving, away) = (nil, 0) }
        (leaving, away) = isShown ? (nil, 1) : (tab, 0)
        // A turn later: `stageArrives` takes the animation out of the change that brings or removes a stage.
        DispatchQueue.main.async {
            withAnimation(.easeInOut(duration: StageHandle.slide)) { away = isShown ? 0 : 1 } completion: {
                guard !stages.isShown else { return }
                (leaving, away) = (nil, 0)
            }
        }
    }

    private func panel(_ stage: GuideStage, _ scale: CGFloat) -> some View {
        GeometryReader { room in
            let form = StageSplit.form(of: room.frame(in: .named(StageSplit.space)))
            StagePanel(stage: stage, agent: agent, form: form, scale: scale,
                       browser: browsers.browser(for: stage.tab), openPlan: { openTab = $0 ? stage.tab : nil },
                       hide: { stages.isShown = false }, leave: { if let surface { Ghostty.moveFocus(to: surface) } })
                .overlay(alignment: .leading) {
                    if form == .beside { StageEdgeHandle(width: room.size.width) { stages.width = $0 } }
                }
                .offset(x: form == .beside ? away * room.size.width : 0, y: form == .beside ? 0 : away * room.size.height)
        }
        .id(stage.tab)
    }

    /// The width of a character cell in points, as libghostty has it.
    private static func cell(of surface: Ghostty.SurfaceView) -> CGFloat? {
        guard let size = surface.surfaceSize, size.cell_width_px > 0 else { return nil }
        return CGFloat(size.cell_width_px) / (surface.window?.backingScaleFactor ?? 2)
    }

    /// Only when it changes: the surface publishes its size at every step of a window drag.
    private func cells(watched: Bool) -> AnyPublisher<CGFloat?, Never> {
        guard watched, let surface else { return Empty().eraseToAnyPublisher() }
        // A turn later, since the property is published before it is set.
        return surface.$surfaceSize.map { $0?.cell_width_px }.removeDuplicates().receive(on: RunLoop.main)
            .map { [weak surface] _ in surface.flatMap(Self.cell(of:)) }
            .eraseToAnyPublisher()
    }
}

/// Which of them a view in `StageSplit` is. The first is the terminal.
enum StageRole: LayoutValueKey {
    case stage, handle
    static let defaultValue = StageRole.stage
}

/// Places the terminal and the stage. The terminal's size follows the window and whether there is a stage,
/// never what the stage shows: each size it is given reflows its whole grid.
struct StageSplit: Layout {
    static let space = "stage-split"

    var cell: CGFloat?
    var scale: CGFloat
    /// The folded plan is open, over the terminal.
    var isOpen: Bool
    /// Only the handle is there, which brings the stage back.
    var isHidden = false
    /// The width the person dragged the stage to.
    var wanted: CGFloat?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count > 1 else { return subviews.first?.sizeThatFits(proposal) ?? .zero }
        let least = subviews[0].sizeThatFits(.zero)
        let wanted = proposal.replacingUnspecifiedDimensions(by: subviews[0].sizeThatFits(.unspecified))
        return CGSize(width: max(wanted.width, least.width), height: max(wanted.height, least.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count > 1 else {
            subviews.first?.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: proposal)
            return
        }
        let frames = Self.frames(in: bounds.size, cell: cell, scale: scale, isOpen: isOpen, isHidden: isHidden, wanted: wanted)
        for (at, view) in subviews.enumerated() {
            let frame = at == 0 ? frames.terminal : view[StageRole.self] == .handle ? frames.handle : frames.stage
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }

    static func frames(in size: CGSize, cell: CGFloat?, scale: CGFloat, isOpen: Bool, isHidden: Bool = false, wanted: CGFloat? = nil)
        -> (terminal: CGRect, stage: CGRect, handle: CGRect) {
        let whole = CGRect(origin: .zero, size: size)
        if isHidden {
            // The stage has its old place, to slide out of, and its handle is at the edge it goes to.
            let stage = frames(in: size, cell: cell, scale: scale, isOpen: false, wanted: wanted).stage
            let (handle, terminal) = whole.divided(atDistance: StageHandle.width, from: form(of: stage) == .beside ? .maxXEdge : .maxYEdge)
            return (terminal, stage, handle)
        }
        switch StageArrangement.fit(width: size.width, cell: cell, scale: scale, wanted: wanted) {
        case .beside(let panel):
            let (stage, terminal) = whole.divided(atDistance: panel, from: .maxXEdge)
            return (terminal, stage, .zero)
        case .folded(let console):
            let (stage, terminal) = whole.divided(atDistance: min(console, size.height / 2), from: .maxYEdge)
            return (terminal, isOpen ? whole : stage, .zero)
        }
    }

    /// What the stage is, told by where it was put. It cannot be told before: a layout knows the width and
    /// a view does not.
    static func form(of frame: CGRect) -> StagePanel.Form {
        if frame.minX > 0 { return .beside }
        return .folded(console: frame.height, isOpen: frame.minY <= 0)
    }
}

extension View {
    /// The stage comes and goes at once, whatever animation the change arrives in. Measured: inside a
    /// `withAnimation` of 0.3 s the terminal was otherwise given thousands of sizes, and reflowed at each.
    /// Only for that change, so that everything inside keeps its own animations.
    func stageArrives(_ tab: UUID?) -> some View { transaction(value: tab) { $0.animation = nil } }
}

// MARK: - Hidden

/// What is left of a hidden stage: a strip along the edge it went out by that brings it back. The button that
/// hides the stage goes away with it, and the person who pressed it first found no way back: the only
/// one was in the View menu, and the only thing that said so was that button's own tooltip.
struct StageHandle: View {
    static let width: CGFloat = 38
    static let slide = 0.32

    @ObservedObject var stage: GuideStage
    let agent: String
    let show: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: show) {
            GeometryReader { room in
                let isUpright = room.size.height > room.size.width
                let parts = isUpright ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 10))
                parts {
                    Image(systemName: isUpright ? "chevron.left" : "chevron.up").font(.system(size: 13, weight: .heavy))
                    StageLamp(lamp: StageFace(stage, agent: agent).lamp)
                    // Turned text keeps the room it had lying down, so it is given its own.
                    Text("Show plan").font(.system(size: 13, weight: .bold)).fixedSize()
                        .rotationEffect(.degrees(isUpright ? -90 : 0)).frame(width: isUpright ? 18 : 76, height: isUpright ? 76 : 18)
                }
                .frame(width: room.size.width, height: room.size.height)
            }
            .foregroundStyle(.white.opacity(isHovered ? 1 : 0.86))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(isHovered ? Color(red: 0.22, green: 0.20, blue: 0.46) : StageInk.sky.paper)
            .overlay(alignment: .leading) { Rectangle().fill(.white.opacity(0.16)).frame(width: 1) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Show the plan")
        .accessibilityLabel("Show the plan")
        .accessibilityIdentifier("guide-stage-show")
    }
}

// MARK: - Menu

/// View ▸ Hide Plan, and the way into it by keyboard. AppKit items, for the reason `AppKitMenuSlot` gives.
///
/// They are in the menu only while some tab has a stage, so the menu of a person who writes code is the
/// one they always had.
@MainActor
final class StageMenuController: NSObject, NSMenuItemValidation {
    private let stages: GuideStages
    /// The tab on screen.
    private let tab: () -> UUID?
    private let toggle = NSMenuItem(title: "Hide Plan", action: #selector(toggleStage), keyEquivalent: "")
    private let keyboard = NSMenuItem(title: "Use Plan with Keyboard", action: #selector(useKeyboard), keyEquivalent: "\r")
    private let slot = AppKitMenuSlot(path: ["View"], place: { others in
        others.firstIndex { $0.submenu?.title == InspectorMenuShell.title }.map { $0 + 1 } ?? others.count
    })
    private var watching: AnyCancellable?
    private var tabs: Set<UUID> = []

    var items: [NSMenuItem] { slot.items }

    /// `tabs` are those with a stage; a test has them without a conversation behind each.
    init(stages: GuideStages, tabs: AnyPublisher<Set<UUID>, Never>? = nil, tab: @escaping () -> UUID?) {
        self.stages = stages
        self.tab = tab
        super.init()
        toggle.target = self
        keyboard.target = self
        // The chord that brings the keyboard to the brief card, which the stage stands in for.
        keyboard.keyEquivalentModifierMask = [.command, .option]
        watching = (tabs ?? stages.$byTab.map { Set($0.keys) }.eraseToAnyPublisher()).removeDuplicates().sink { [weak self] tabs in
            guard let self else { return }
            let had = !self.tabs.isEmpty
            self.tabs = tabs
            if had == tabs.isEmpty { self.slot.setItems(tabs.isEmpty ? [] : [self.toggle, self.keyboard]) }
        }
    }

    func install(in mainMenu: NSMenu) { slot.install(in: mainMenu) }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        toggle.title = stages.isShown ? "Hide Plan" : "Show Plan"
        guard let tab = tab(), tabs.contains(tab) else { return false }
        return item === toggle || stages.isShown
    }

    @objc func toggleStage() { stages.isShown.toggle() }
    @objc func useKeyboard() { NotificationCenter.default.post(name: .flightDeckStageKeyboard, object: nil) }
}
