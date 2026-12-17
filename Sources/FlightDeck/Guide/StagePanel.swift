import GuideKit
import SwiftUI

// The stage as the person sees it: a paper plan against the airfield of the first-launch question, and
// under it the same console, with the next things to say on its keys. `StageFace` decides what it says.

struct StagePanel: View {
    enum Form: Equatable {
        /// Beside the terminal.
        case beside
        /// Under it: the strip and the keys. The plan comes up over the terminal when asked for.
        case folded(console: CGFloat, isOpen: Bool)
    }

    @ObservedObject var stage: GuideStage
    var agent = "Claude"
    var form = Form.beside
    var scale: CGFloat = 1
    /// Kept by the caller, so that going to another tab and back does not start the product over.
    let browser: StageBrowser
    var openPlan: (Bool) -> Void = { _ in }
    /// Takes the stage away until the View menu brings it back.
    var hide: () -> Void = {}
    /// Gives the keyboard back to the terminal.
    var leave: () -> Void = {}

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The person's choice between the plan and the product, until there is news.
    @State private var asked: StageSurface?
    @State private var cursor: StageItem?
    @State private var isOverflowing = false
    @State private var isDropOver = false
    @State private var dropCount: Int?
    @StateObject private var drags = StageDragWatch()
    @ObservedObject private var cargo: StageCargo
    @State private var scroll = StageScroll()

    init(stage: GuideStage, agent: String = "Claude", form: Form = .beside, scale: CGFloat = 1, browser: StageBrowser,
         asked: StageSurface? = nil, cursor: StageItem? = nil, openPlan: @escaping (Bool) -> Void = { _ in },
         hide: @escaping () -> Void = {}, leave: @escaping () -> Void = {}) {
        (self.stage, self.agent, self.form, self.scale, self.browser) = (stage, agent, form, scale, browser)
        (self.openPlan, self.hide, self.leave) = (openPlan, hide, leave)
        _asked = State(initialValue: asked)
        cargo = stage.cargo
        _cursor = State(initialValue: cursor)
    }

    private var face: StageFace { StageFace(stage, isFolded: isFoldedShut, agent: agent) }
    private var surface: StageSurface { .shown(product: stage.product, approval: stage.approval, asked: asked) }
    private var isFoldedShut: Bool { if case .folded(_, false) = form { true } else { false } }
    private var isOverTerminal: Bool { if case .folded(_, true) = form { true } else { false } }

    var body: some View {
        Group {
            if case .folded(let console, false) = form {
                StageStrip(stage: stage, face: face, belt: cargo.canTake ? belt : nil, surface: surface, scale: scale, cursor: cursor, act: act)
                    .frame(height: console)
            } else {
                unfolded
            }
        }
        .environment(\.stageScale, scale)
        .onDrop(of: StageCargo.dropTypes, delegate: StageDrop(cargo: cargo, isOver: $isDropOver, count: $dropCount))
        .onAppear { drags.start() }
        .onDisappear { drags.stop() }
        .background {
            StageKeyboard(entered: { cursor = StageCursor.entry(in: items) }, left: { cursor = nil }) { stroke in
                switch stroke {
                case .move(let by): cursor = StageCursor.moved(from: cursor, by: by, in: items)
                case .press: if let cursor { act(cursor) }
                case .leave: leave()
                }
            }
        }
        .onChange(of: items) { if let cursor, !items.contains(cursor) { self.cursor = StageCursor.entry(in: items) } }
        .onChange(of: stage.product) { asked = nil }
        // Something to approve, or a question in the terminal, is not left under a file.
        .onChange(of: stage.approval) { asked = nil; stage.closeDocument() }
        // A question in the terminal must be seen, so nothing stays over it.
        .onChange(of: stage.turn) { if stage.turn == .dialog, isOverTerminal { openPlan(false) } }
        .onChange(of: face.line) { AccessibilityNotification.Announcement(face.line).post() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Flight plan")
        .accessibilityIdentifier("guide-stage")
    }

    private var unfolded: some View {
        GeometryReader { room in
            VStack(spacing: 0) {
                Group {
                    if let document = stage.document {
                        StageDocument(document: document, cursor: cursor, act: act)
                    } else if surface == .product, let product = stage.product {
                        StageProduct(browser: browser, url: product, showing: stage.showings, name: stage.name, agent: agent, cursor: cursor, act: act)
                    } else {
                        StageAirfield(stage: stage, rows: rows, hasProduct: stage.product != nil,
                                      sky: StageAirfield.sky(stage),
                                      width: room.size.width, isOverflowing: $isOverflowing, scroll: scroll, cursor: cursor, act: act)
                    }
                }
                .environment(\.stageIsNarrow, room.size.width < 420 * scale)
                if cargo.canTake {
                    StageBelt(cargo: cargo, face: belt, isShort: room.size.height < 640 * scale, width: room.size.width, cursor: cursor, act: act, open: { stage.open($0) })
                }
                StageConsole(stage: stage, face: face, isShort: room.size.height < 640 * scale, isOverTerminal: isOverTerminal,
                             width: room.size.width, cursor: cursor, act: act)
            }
        }
        .background(Color(red: 0.07, green: 0.08, blue: 0.14))
        .clipped()
    }

    private var belt: StageBeltFace {
        StageBeltFace(cargo, dragged: drags.count, isOver: isDropOver, overCount: dropCount, isWorking: stage.turn == .working, agent: agent)
    }

    /// The usual file window, for whoever does not drag.
    private func chooseFiles() {
        let window = NSOpenPanel()
        (window.allowsMultipleSelection, window.canChooseDirectories, window.canChooseFiles) = (true, true, true)
        window.prompt = "Add"
        window.message = "Choose pictures or files for \(stage.name ?? "your product"). They are copied; yours stay where they are."
        window.begin { if $0 == .OK { cargo.add(window.urls) } }
    }

    private var rows: [StageRow] { StageRow.rows(plan: stage.plan, changes: stage.changes) }

    // MARK: Doing things

    /// Every way to do something here, by mouse or by keyboard, is this.
    private func act(_ item: StageItem) {
        switch item {
        case .toPlan: asked = surface == .plan ? .product : .plan
        case .reload: browser.reload()
        case .openOutside: if let url = stage.document?.url ?? stage.product { DefaultBrowser.open(url) }
        case .closeDocument: stage.closeDocument()
        case .page: browser.takeKeyboard()
        case .more: scroll.showNextPage()
        case .stop: stage.stop(); leave()
        case .addFiles: chooseFiles()
        case .showFiles: if let file = cargo.files.first { NSWorkspace.shared.activateFileViewerSelecting([file]) }
        case .cancelFiles: cargo.cancel()
        case .dismissFiles: cargo.dismiss()
        case .undoFile: cargo.undoRemoval()
        case .read: openPlan(isFoldedShut)
        case .hide: if isOverTerminal { openPlan(false) } else { hide() }; leave()
        case .approve:
            // The button is off until then, and the keyboard can be on it all the same.
            guard let digest = face.approve?.digest, stage.reading?.canConfirm == true else { return }
            stage.approve(digest: digest)
            sent()
        case .keepOld:
            guard let digest = face.approve?.digest, stage.reading?.isHeld == false else { return }
            stage.keepOldPlan(digest: digest)
            sent()
        case .key(let index):
            guard face.keys.indices.contains(index), !stage.isSettling else { return }
            stage.press(face.keys[index])
            sent()
        }
    }

    /// The words go into the terminal where the person can see them, and so does the next key they press.
    private func sent() {
        if isOverTerminal { openPlan(false) }
        leave()
    }

    // MARK: Keyboard

    /// In the order VoiceOver reads them: what is shown, then what can be done about it.
    private var items: [StageItem] {
        var items: [StageItem] = []
        if isFoldedShut {
            items.append(.read)
        } else if stage.document != nil {
            items += [.closeDocument, .openOutside]
        } else if surface == .product {
            items += [.toPlan, .reload, .openOutside, .page]
        } else {
            if stage.product != nil { items.append(.toPlan) }
            if isOverflowing { items.append(.more) }
        }
        if cargo.canTake {
            switch belt {
            case .copying: items.append(.cancelFiles)
            case .refused: items.append(.dismissFiles)
            case .removed: items.append(.undoFile)
            case .empty, .files: items.append(.addFiles)
            case .near, .over: break
            }
        }
        if StageWorking.isShown(face), stage.canStop { items.append(.stop) }
        if let approve = face.approve, !isFoldedShut {
            items.append(.approve)
            if case .change(_, true) = approve { items.append(.keepOld) }
        }
        if !face.keysAreDimmed, !(isFoldedShut && face.approve != nil) { items += face.keys.indices.map { .key($0) } }
        return isFoldedShut ? items : items + [.hide]
    }
}

extension Notification.Name {
    /// View ▸ Use Plan with Keyboard.
    static let flightDeckStageKeyboard = Notification.Name("flightDeckStageKeyboard")
}

/// Takes the keyboard for the stage when the person asks for it, and never by itself: what they type is
/// meant for the terminal. A view of AppKit's, because SwiftUI's focus only moves in the key window and
/// would also take it at a click.
private struct StageKeyboard: NSViewRepresentable {
    enum Stroke { case move(Int), press, leave }

    let entered: () -> Void
    let left: () -> Void
    let pressed: (Stroke) -> Void

    func makeNSView(context: Context) -> Catcher { Catcher() }
    func updateNSView(_ view: Catcher, context: Context) { view.keyboard = self }

    final class Catcher: NSView {
        var keyboard: StageKeyboard?

        override init(frame: NSRect) {
            super.init(frame: frame)
            NotificationCenter.default.addObserver(self, selector: #selector(take), name: .flightDeckStageKeyboard, object: nil)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        @objc private func take() { window?.makeFirstResponder(self) }

        override var acceptsFirstResponder: Bool { true }
        /// Not a stop on the way round with Tab, which belongs to the terminal.
        override var canBecomeKeyView: Bool { false }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func becomeFirstResponder() -> Bool { keyboard?.entered(); return true }
        override func resignFirstResponder() -> Bool { keyboard?.left(); return true }

        /// Any other key does nothing here. It is not passed on, which would beep.
        override func keyDown(with event: NSEvent) {
            switch event.keyCode {
            case CardKey.tab: keyboard?.pressed(.move(event.modifierFlags.contains(.shift) ? -1 : 1))
            case CardKey.down, CardKey.right: keyboard?.pressed(.move(1))
            case CardKey.up, CardKey.left: keyboard?.pressed(.move(-1))
            case CardKey.returnKey, CardKey.space: keyboard?.pressed(.press)
            case CardKey.escape: keyboard?.pressed(.leave)
            default: break
            }
        }
    }
}

// MARK: - Words

private struct StageScaleKey: EnvironmentKey { static let defaultValue: CGFloat = 1 }
private struct StageNarrowKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    var stageIsNarrow: Bool {
        get { self[StageNarrowKey.self] }
        set { self[StageNarrowKey.self] = newValue }
    }
    var stageScale: CGFloat {
        get { self[StageScaleKey.self] }
        set { self[StageScaleKey.self] = newValue }
    }
}

private struct StageFont: ViewModifier {
    @Environment(\.stageScale) private var scale
    let size: CGFloat, weight: Font.Weight, isWide: Bool

    func body(content: Content) -> some View {
        content.font(.system(size: size * scale, weight: weight).width(isWide ? .expanded : .standard))
    }
}

extension View {
    func stageFont(_ size: CGFloat, _ weight: Font.Weight = .regular, wide: Bool = false) -> some View {
        modifier(StageFont(size: size, weight: weight, isWide: wide))
    }

    /// The amber ring of the thing the keyboard is on.
    func stageRing(_ isOn: Bool, radius: CGFloat, outset: CGFloat = 4) -> some View {
        overlay {
            if isOn {
                RoundedRectangle(cornerRadius: radius + outset, style: .continuous)
                    .strokeBorder(StageColor.amber, lineWidth: 3)
                    .padding(-outset)
            }
        }
    }
}

enum StageColor {
    static let amber = Color(red: 1, green: 0.76, blue: 0.29)
    static let teal = Color(red: 0.22, green: 0.86, blue: 0.76)
    static let coral = Color(red: 1, green: 0.36, blue: 0.36)
}
