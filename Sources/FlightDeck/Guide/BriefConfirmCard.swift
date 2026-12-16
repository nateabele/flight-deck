import AppKit
import SwiftUI

// The confirm card itself: what it shows, and when it can be answered.
//
// It comes up by itself over a terminal somebody may be typing in, so nothing that was meant for the
// terminal may answer it, and nothing may be confirmed that was not on it long enough to read.

// MARK: - What may be done, and when

/// Every way to answer (a click, a key, VoiceOver) ends in `answer`, which checks again. A disabled
/// button is not enough: one that has the keyboard still takes a key until the window is redrawn.
@MainActor
final class BriefCardState: ObservableObject {
    /// The text on the card. Answers name it, not whatever the queue has moved on to.
    @Published private(set) var shown: BriefRequest
    /// The text has just appeared, and a click or a key may still be meant for what was there before.
    @Published private(set) var isHeld = true
    /// The end of the text has been on screen.
    @Published private(set) var isRead = false
    /// The person has put the keyboard in the card. Until then no part of it takes a key.
    private(set) var hasKeyboard = false

    /// The parts of the card that take the keyboard, in Tab order. The card keeps its own order, since
    /// AppKit's includes buttons only when "Keyboard navigation" is on, and a person who asked for the
    /// keyboard here needs them either way.
    let keyViews = NSHashTable<NSView>.weakObjects()
    weak var text: BriefScrollView?

    private let hold: Duration
    private let onAnswer: (BriefRequest, Bool) -> Void
    private var holding: Task<Void, Never>?

    init(request: BriefRequest, hold: Duration, onAnswer: @escaping (BriefRequest, Bool) -> Void) {
        shown = request
        self.hold = hold
        self.onAnswer = onAnswer
    }

    var canConfirm: Bool { !isHeld && isRead }

    func answer(_ confirmed: Bool) {
        guard confirmed ? canConfirm : !isHeld else { return }
        onAnswer(shown, confirmed)
    }

    /// The card is on screen, which a sheet waiting behind another one is not.
    func appeared() {
        guard holding == nil else { return }
        startHold()
    }

    /// It has gone from the screen, as with another tab in front. A card never does; the stage's text can.
    func disappeared() {
        holding?.cancel()
        holding = nil
        isHeld = true
    }

    /// New text starts over: held, unread, and without the keyboard.
    func show(_ request: BriefRequest) {
        guard request != shown else { return }
        let isNew = request.digest != shown.digest
        shown = request
        guard isNew else { return }
        isHeld = true
        isRead = false
        hasKeyboard = false
        if holding != nil { startHold() }
    }

    func reachedEnd(of digest: String) {
        if digest == shown.digest, !isRead { isRead = true }
    }

    /// By a click in the text, by VoiceOver moving the keyboard here, or by ⌥⌘Return.
    func takeKeyboard() { if !isHeld { hasKeyboard = true } }

    /// Tab, within the card.
    func moveKeyboard(from view: NSView, backwards: Bool) {
        let ring = keyViews.allObjects.filter { $0 === view || ($0.window === view.window && $0.acceptsFirstResponder) }.sorted { $0.tag < $1.tag }
        guard let at = ring.firstIndex(where: { $0 === view }) else { return }
        view.window?.makeFirstResponder(ring[(at + (backwards ? ring.count - 1 : 1)) % ring.count])
    }

    private func startHold() {
        holding?.cancel()
        holding = Task { [weak self, hold] in
            try? await Task.sleep(for: hold)
            if !Task.isCancelled { self?.isHeld = false }
        }
    }
}

// MARK: - Card

struct BriefConfirmCard: View {
    let request: BriefRequest
    @StateObject private var card: BriefCardState

    init(request: BriefRequest, hold: Duration = .seconds(1), onAnswer: @escaping (BriefRequest, Bool) -> Void) {
        self.request = request
        _card = StateObject(wrappedValue: BriefCardState(request: request, hold: hold, onAnswer: onAnswer))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Confirm the direction").font(.headline)
                Text(card.shown.project.lastPathComponent)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let notice = card.shown.notice {
                Text(notice)
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("brief-confirm-notice")
            }
            BriefTextView(card: card, shown: card.shown)
            HStack {
                if !card.isRead {
                    CardButton(card: card, role: .more)
                }
                Spacer()
                CardButton(card: card, role: .keepEditing).disabled(card.isHeld)
                CardButton(card: card, role: .confirm).disabled(!card.canConfirm)
            }
            // Only a person who moves around by keyboard needs to know how to bring it here.
            if NSApp.isFullKeyboardAccessEnabled {
                Text("Press ⌥⌘Return to use the keyboard in this card.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(width: 520, alignment: .leading)
        .interactiveDismissDisabled()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("brief-confirm-sheet")
        .onChange(of: request) { card.show(request) }
    }
}

// MARK: - Buttons

/// A push button of the card. AppKit's own, because SwiftUI's cannot refuse the keyboard: with
/// "Keyboard navigation" on, the first one had it as the card appeared, and a Space typed at the
/// terminal pressed it. VoiceOver presses a button directly and needs no keyboard in the card.
private struct CardButton: NSViewRepresentable {
    enum Role: Int {
        case more = 1, keepEditing, confirm

        var title: String {
            switch self {
            case .more: "More below"
            case .keepEditing: "Keep editing"
            case .confirm: "Confirm"
            }
        }
        var identifier: String {
            switch self {
            case .more: "brief-confirm-more"
            case .keepEditing: "brief-confirm-keep-editing"
            case .confirm: "brief-confirm-confirm"
            }
        }
    }

    final class Button: NSButton {
        weak var card: BriefCardState?
        var role = Role.more

        @objc func pressed() {
            switch role {
            case .more: card?.text?.showNextPage()
            case .keepEditing: card?.answer(false)
            case .confirm: card?.answer(true)
            }
        }

        override var acceptsFirstResponder: Bool { isEnabled && card?.hasKeyboard == true }
        override func becomeFirstResponder() -> Bool { acceptsFirstResponder && super.becomeFirstResponder() }
        override func setAccessibilityFocused(_ isFocused: Bool) {
            if isFocused {
                card?.takeKeyboard()
                window?.makeFirstResponder(self)
            }
        }
        override func keyDown(with event: NSEvent) {
            guard event.keyCode == CardKey.tab else { return super.keyDown(with: event) }
            card?.moveKeyboard(from: self, backwards: event.modifierFlags.contains(.shift))
        }
    }

    let card: BriefCardState
    let role: Role

    func makeNSView(context: Context) -> Button {
        let button = Button(title: role.title, target: nil, action: #selector(Button.pressed))
        button.target = button
        button.card = card
        button.role = role
        button.tag = role.rawValue
        button.setAccessibilityIdentifier(role.identifier)
        if role == .more {
            button.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)
            button.imagePosition = .imageTrailing
        }
        button.setContentHuggingPriority(.required, for: .horizontal)
        card.keyViews.add(button)
        return button
    }

    /// `.disabled` outside, and not a value set here: SwiftUI writes its own over a control's.
    func updateNSView(_ button: Button, context: Context) { button.isEnabled = context.environment.isEnabled }
}

enum CardKey {
    static let returnKey: UInt16 = 36, tab: UInt16 = 48, space: UInt16 = 49, escape: UInt16 = 53
    static let home: UInt16 = 115, pageUp: UInt16 = 116, end: UInt16 = 119, pageDown: UInt16 = 121
    static let left: UInt16 = 123, right: UInt16 = 124, down: UInt16 = 125, up: UInt16 = 126
}

// MARK: - Text

/// The brief in one text view. SwiftUI's `Text` laid out a long list's styled runs for seconds on the
/// main thread, and does not say when its end has been on screen.
private struct BriefTextView: NSViewRepresentable {
    let card: BriefCardState
    let shown: BriefRequest

    func makeNSView(context: Context) -> BriefScrollView {
        let view = BriefScrollView(card: card)
        view.show(shown)
        return view
    }

    func updateNSView(_ view: BriefScrollView, context: Context) { view.show(shown) }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: BriefScrollView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        return CGSize(width: width, height: min(nsView.textHeight(forWidth: width), BriefScrollView.maxHeight))
    }
}

final class BriefScrollView: NSScrollView {
    static let maxHeight: CGFloat = 420

    private final class TextView: NSTextView {
        weak var card: BriefCardState?

        override var acceptsFirstResponder: Bool { card?.hasKeyboard == true }
        override func becomeFirstResponder() -> Bool { acceptsFirstResponder && super.becomeFirstResponder() }

        override func mouseDown(with event: NSEvent) {
            takeKeyboard()
            super.mouseDown(with: event)
        }

        override func setAccessibilityFocused(_ isFocused: Bool) { if isFocused { takeKeyboard() } }

        /// ⌥⌘Return, for a person who uses no mouse. It answers nothing, and no terminal is sent it.
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            guard event.keyCode == CardKey.returnKey, flags == [.command, .option] else { return super.performKeyEquivalent(with: event) }
            takeKeyboard()
            return true
        }

        /// Keys that read the text or leave it. A text view that is not edited does nothing with them.
        override func keyDown(with event: NSEvent) {
            switch event.keyCode {
            case CardKey.tab: card?.moveKeyboard(from: self, backwards: event.modifierFlags.contains(.shift))
            case CardKey.space, CardKey.pageDown: card?.text?.showNextPage()
            case CardKey.pageUp: enclosingScrollView?.pageUp(nil)
            case CardKey.down: enclosingScrollView?.scrollLineDown(nil)
            case CardKey.up: enclosingScrollView?.scrollLineUp(nil)
            case CardKey.home: scroll(.zero)
            case CardKey.end: scroll(NSPoint(x: 0, y: frame.height))
            default: super.keyDown(with: event)
            }
        }

        private func takeKeyboard() {
            card?.takeKeyboard()
            if card?.hasKeyboard == true { window?.makeFirstResponder(self) }
        }
    }

    private weak var card: BriefCardState?
    private let text: TextView
    private var digest: String?
    private var isLooking = false

    init(card: BriefCardState) {
        self.card = card
        // TextKit 1, whose heights are laid out and not estimated: whether the end has been on screen
        // is read off them.
        let storage = NSTextStorage(), layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        text = TextView(frame: .zero, textContainer: container)
        super.init(frame: .zero)
        text.card = card
        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.textContainerInset = .zero
        text.isVerticallyResizable = true
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        text.autoresizingMask = .width
        text.setAccessibilityLabel("Direction brief")
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        documentView = text
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: contentView)
        card.text = self
        card.keyViews.add(text)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ request: BriefRequest) {
        guard request.digest != digest else { return }
        let isFirst = digest == nil
        digest = request.digest
        text.textStorage?.setAttributedString(BriefText.rendered(request.markdown))
        text.scroll(.zero)
        needsLayout = true
        // A button that kept the keyboard would take the next key for a text nobody has read.
        if !isFirst, let holder = window?.firstResponder as? NSView, card?.keyViews.contains(holder) == true {
            window?.makeFirstResponder(nil)
        }
    }

    func textHeight(forWidth width: CGFloat) -> CGFloat {
        if text.frame.width != width { text.setFrameSize(NSSize(width: width, height: text.frame.height)) }
        return laidOutHeight
    }

    private var laidOutHeight: CGFloat {
        guard let layout = text.layoutManager, let container = text.textContainer else { return 0 }
        layout.ensureLayout(for: container)
        return ceil(layout.usedRect(for: container).height)
    }

    /// A page down, less a line to keep the place.
    func showNextPage() {
        let visible = contentView.bounds
        let last = max(0, laidOutHeight - visible.height)
        contentView.scroll(to: NSPoint(x: 0, y: min(visible.minY + visible.height - 20, last)))
        reflectScrolledClipView(contentView)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        // Lets ⌘Q work while the card is up. AppKit refuses to quit under a sheet, and this one comes
        // up by itself and may stay for hours; quitting only withdraws the request.
        window.preventsApplicationTerminationWhenModal = false
        card?.appeared()
    }

    override func layout() {
        super.layout()
        noteEnd()
    }

    @objc private func scrolled() { noteEnd() }

    /// Looks after this pass and not in it: SwiftUI may be laying the card out, when its state may not
    /// change, and the sizes are not settled.
    private func noteEnd() {
        guard !isLooking else { return }
        isLooking = true
        DispatchQueue.main.async { [weak self] in
            self?.isLooking = false
            self?.lookForEnd()
        }
    }

    private func lookForEnd() {
        let clip = contentView.bounds
        guard let digest, window != nil, clip.width > 0, clip.height > 0, text.frame.width > 0 else { return }
        // Capped, because a view can be given more room for a moment before it is sized.
        if clip.minY + min(clip.height, Self.maxHeight) >= laidOutHeight - 2 { card?.reachedEnd(of: digest) }
    }
}
