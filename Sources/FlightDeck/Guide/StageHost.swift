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

    var body: some View {
        let stage = stages.visible(for: tab)
        let _ = lastCell
        let scale = StageScale.of(fontSize: stage == nil ? nil : fontSize(), default: usualFontSize)
        StageSplit(cell: stage == nil ? nil : surface.flatMap(Self.cell(of:)), scale: scale, isOpen: openTab != nil && openTab == tab) {
            terminal
            if let stage { panel(stage, scale) }
        }
        .stageArrives(stage?.tab)
        .coordinateSpace(name: StageSplit.space)
        .onReceive(cells(watched: stage != nil)) { lastCell = $0 }
        .onReceive(stages.$byTab) { browsers.keep(Set($0.keys)) }
        .onChange(of: tab) { openTab = nil }
    }

    private func panel(_ stage: GuideStage, _ scale: CGFloat) -> some View {
        GeometryReader { room in
            StagePanel(stage: stage, agent: agent, form: StageSplit.form(of: room.frame(in: .named(StageSplit.space))), scale: scale,
                       browser: browsers.browser(for: stage.tab), openPlan: { openTab = $0 ? stage.tab : nil },
                       hide: { stages.isShown = false }, leave: { if let surface { Ghostty.moveFocus(to: surface) } })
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

/// Places the terminal and the stage. The terminal's size follows the window and whether there is a stage,
/// never what the stage shows: each size it is given reflows its whole grid.
struct StageSplit: Layout {
    static let space = "stage-split"

    var cell: CGFloat?
    var scale: CGFloat
    /// The folded plan is open, over the terminal.
    var isOpen: Bool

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
        let frames = Self.frames(in: bounds.size, cell: cell, scale: scale, isOpen: isOpen)
        for (view, frame) in zip(subviews, [frames.terminal, frames.stage]) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }

    static func frames(in size: CGSize, cell: CGFloat?, scale: CGFloat, isOpen: Bool) -> (terminal: CGRect, stage: CGRect) {
        let whole = CGRect(origin: .zero, size: size)
        switch StageArrangement.fit(width: size.width, cell: cell, scale: scale) {
        case .beside(let panel):
            let (stage, terminal) = whole.divided(atDistance: panel, from: .maxXEdge)
            return (terminal, stage)
        case .folded(let console):
            let (stage, terminal) = whole.divided(atDistance: min(console, size.height / 2), from: .maxYEdge)
            return (terminal, isOpen ? whole : stage)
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
