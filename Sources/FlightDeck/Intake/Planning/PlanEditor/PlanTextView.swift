import AppKit
import IntakeKit
import SwiftUI

enum EditPolicy {
    /// Commit when editing ends or after `idle` seconds without a keystroke; never per
    /// keystroke — every commit appends the WHOLE plan to `commands.jsonl`, which never compacts.
    static let idle: TimeInterval = 2

    /// While the view is first responder with uncommitted edits, a new head is NOT swapped in;
    /// the banner offers it. Anything else is safe to replace: a focused view with nothing
    /// uncommitted has nothing to lose, and an unfocused one committed on its way out.
    static func shouldReplace(editing: Bool, dirty: Bool) -> Bool {
        !(editing && dirty)
    }
}

/// The editor's text, what was last committed, and the idle debounce — pure, with the clock
/// passed in, so "never per keystroke" and "never under an active edit" are testable without
/// a window or a timer.
struct PlanEditSession {
    private(set) var current: String
    /// The text as last loaded or committed; `current` differing from it is an uncommitted edit.
    private(set) var committed: String
    private(set) var lastKeystroke: Date?
    /// A head that arrived while replacing the text would have lost keystrokes; the banner
    /// offers it.
    private(set) var held: String?
    var editing = false

    init(text: String) {
        current = text
        committed = text
    }

    var dirty: Bool { current != committed }

    mutating func type(_ text: String, at now: Date) {
        current = text
        lastKeystroke = now
    }

    /// The text to commit once `EditPolicy.idle` has passed since the last keystroke — once
    /// per burst of typing, not once per tick after it.
    mutating func commitIfIdle(now: Date) -> String? {
        guard dirty, let last = lastKeystroke, now.timeIntervalSince(last) >= EditPolicy.idle else { return nil }
        return flush()
    }

    /// Editing ended (focus left, or the view is going away): commit now, without waiting.
    mutating func endEditing() -> String? {
        editing = false
        return flush()
    }

    /// Whatever is uncommitted, marked committed — nil when there is nothing.
    mutating func flush() -> String? {
        guard dirty else { return nil }
        committed = current
        return current
    }

    /// A new text for the editor (a round landed, or another checkpoint was chosen). Taken at
    /// once when `EditPolicy` allows, otherwise held for the banner. Returns whether it replaced.
    mutating func offer(_ text: String) -> Bool {
        guard EditPolicy.shouldReplace(editing: editing, dirty: dirty) else {
            held = text
            return false
        }
        load(text)
        return true
    }

    /// An accepted edit was applied in place (N4): `incoming` is now what is committed, and
    /// `showing` — it with any uncommitted typing on top — is what the editor holds.
    mutating func took(_ incoming: String, showing: String) {
        committed = incoming
        current = showing
        held = nil
    }

    /// The parent withdrew its offer (the human went back to the checkpoint on screen).
    mutating func dropHeld() { held = nil }

    /// Replaces the text outright — the parent asked for it, or the human pressed "Show it".
    mutating func load(_ text: String) {
        current = text
        committed = text
        held = nil
        lastKeystroke = nil
    }
}

/// The plan as live-preview Markdown (spec §7.1): an AppKit `NSTextView` on TextKit 2, since
/// SwiftUI's `TextEditor` can't style ranges of its own text. The storage holds the raw
/// Markdown; `MarkdownStyler` renders it with attributes, revealing the syntax of the block
/// holding the caret only.
///
/// `text` is what the editor was loaded with or last committed — the parent changing it is a
/// load. `incoming` is a newer text the parent would like shown (a round landed); the view
/// takes it only when `EditPolicy` allows and otherwise shows "A new round landed · Show it".
/// Either way it calls `onShowIncoming` when it takes it, and the parent moves `incoming`
/// into `text`. An `incoming` the human asked for (`incomingIsNavigation`: they chose another
/// round) is never held: their edit is committed and the chosen text loads at once.
///
/// VoiceOver reads the raw Markdown, hidden syntax included: the hiding is a font and a
/// colour, which accessibility ignores. Accepted — the text VoiceOver reads is exactly the
/// text the human edits, and "hash hash Settings" is honest about what is stored.
struct PlanTextView: NSViewRepresentable {
    @Binding var text: String
    let editable: Bool
    let onCommit: (String) -> Void
    let incoming: String?
    let onShowIncoming: () -> Void
    var incomingIsNavigation = false
    /// `incoming` is the same checkpoint's plan with an accepted thread edit (or a merge) in it,
    /// not a new round: applied in place as an edit, keeping caret, selection and undo (N4), and
    /// named "Accepted edit applied" when it has to wait behind the banner.
    var incomingIsAccept = false
    var theme: PlanTheme = .standard
    /// The agents' plan under `text` — set, the human's edits over it draw as a layer
    /// (`EditLayer`); nil draws none.
    var generated: String?
    /// Where to take the page once the text and its marks are laid: the first change in a
    /// section — see `PlanJump`. Nil leaves the page where it is.
    var jump: PlanJump?
    /// Highlight-and-annotate (spec §7.3): note highlights, the selection toolbar and the
    /// rail's line positions, all in `PlanNotesBridge`. Nil leaves the editor as a plain editor.
    var notes: PlanNotesController?
    /// The convergence churn lane beside the headings (spec §8.2); nil hides it.
    var churn: ChurnLaneInput?
    /// The parent's way to act through the editor — see `PlanEditorHandle`.
    var handle: PlanEditorHandle?
    /// Where the folded sections are kept — the intake's (`IntakeService.planFolds`), so they
    /// outlive this view; nil keeps them in the editor for as long as it lives.
    var folds: PlanFoldStore?
    /// Where the reading position and the caret are kept (`IntakeService.planScroll`), so they
    /// outlive this view; nil keeps none.
    var scrollMemory: PlanScrollMemory?
    /// What the plan's relative file links resolve against — the intake's project directory.
    var projectPath: String?
    /// The intake's visuals, which the plan's `fd-visual` blocks draw (`VisualBlockOverlay`); nil
    /// draws each as a "missing visual" placeholder.
    var visuals: (any VisualStoreReading)?
    /// The checkpoint whose plan is shown: its visuals are drawn as that checkpoint recorded them.
    var visualCheckpoint: Int?
    /// The tasks that cite each architecture entry, by key, for the chips on the plan's `fd-arch`
    /// blocks, and what a chip does (`ArchBlockOverlay`); none draws no chips.
    var archChips: [String: [ArchTaskChip]] = [:]
    var onSelectArchTask: ((String) -> Void)?
    /// Told the editor's text as it is typed and when it loads, uncommitted edits included
    /// (`observingText`); nil tells no one.
    var onText: ((String) -> Void)?
    /// Writes `text` on every keystroke rather than after `EditPolicy.idle`. For an editor whose
    /// binding is a draft read at once (the intake composer's Triage), where waiting two
    /// seconds would send the text from before the last few keystrokes. A plan keeps the idle
    /// commit: each of its commits appends the whole plan to `commands.jsonl`.
    var commitsEachKeystroke = false
    /// No gutter lanes and no trailing margin, and no minimum height: the editor as a small
    /// box's text rather than a page (the intake composer in the list). The lanes are for
    /// edits, churn and fold chevrons, none of which a draft has.
    var compact = false
    /// Takes the keyboard when it appears — the composer in the popover, which is opened to type in.
    var focusOnAppear = false
    /// What UI tests find the text view by; the composers set their own.
    var identifier = "plan-editor"
    /// See `filling(height:)`.
    var fillHeight: CGFloat = 0

    init(text: Binding<String>, editable: Bool, onCommit: @escaping (String) -> Void, incoming: String?,
         onShowIncoming: @escaping () -> Void, incomingIsNavigation: Bool = false, incomingIsAccept: Bool = false,
         theme: PlanTheme = .standard, compact: Bool = false, focusOnAppear: Bool = false, identifier: String = "plan-editor") {
        self.theme = theme
        self.compact = compact
        self.focusOnAppear = focusOnAppear
        self.identifier = identifier
        _text = text
        self.editable = editable
        self.onCommit = onCommit
        self.incoming = incoming
        self.onShowIncoming = onShowIncoming
        self.incomingIsNavigation = incomingIsNavigation
        self.incomingIsAccept = incomingIsAccept
    }

    /// Draws the human's edits over `generated`, the agents' plan for the same checkpoint.
    func editLayer(generated: String?) -> PlanTextView {
        var copy = self
        copy.generated = generated
        return copy
    }

    /// Takes the page to a change when `target` is new — see `PlanJump`.
    func jump(_ target: PlanJump?) -> PlanTextView {
        var copy = self
        copy.jump = target
        return copy
    }

    /// This view with the churn lane showing `input` — a modifier rather than an init
    /// parameter, so the lane is one line at the call site.
    func churnLane(_ input: ChurnLaneInput?) -> PlanTextView {
        var view = self
        view.churn = input
        return view
    }

    /// Lets the parent act through the editor (Revert all) — see `PlanEditorHandle`.
    func handle(_ handle: PlanEditorHandle?) -> PlanTextView {
        var view = self
        view.handle = handle
        return view
    }

    /// Keeps the folded sections in `store` — see `folds`.
    func folds(_ store: PlanFoldStore?) -> PlanTextView {
        var view = self
        view.folds = store
        return view
    }

    /// Puts the page back where it was left when this view is made again — see `scrollMemory`.
    func remembering(_ memory: PlanScrollMemory?) -> PlanTextView {
        var view = self
        view.scrollMemory = memory
        return view
    }

    /// Resolves the plan's relative file links against `path` — see `projectPath`.
    func links(projectPath path: String?) -> PlanTextView {
        var view = self
        view.projectPath = path
        return view
    }

    /// Draws the plan's visual blocks from `store`, as checkpoint `checkpoint` recorded them — see `visuals`.
    func visuals(_ store: (any VisualStoreReading)?, checkpoint: Int? = nil) -> PlanTextView {
        var view = self
        view.visuals = store
        view.visualCheckpoint = checkpoint
        return view
    }

    /// Draws the plan's `fd-arch` blocks with task chips from `chips` (entry key to the tasks citing
    /// it); `onSelect` is what a chip does, with the task's id.
    func architecture(chips: [String: [ArchTaskChip]], onSelect: ((String) -> Void)?) -> PlanTextView {
        var view = self
        view.archChips = chips
        view.onSelectArchTask = onSelect
        return view
    }

    /// Calls `body` with the editor's whole text on every load and keystroke, before any commit.
    func observingText(_ body: @escaping (String) -> Void) -> PlanTextView {
        var view = self
        view.onText = body
        return view
    }

    /// This view committing on every keystroke — see `commitsEachKeystroke`.
    func committingEachKeystroke() -> PlanTextView {
        var view = self
        view.commitsEachKeystroke = true
        return view
    }

    /// At least `height` tall, the space past the text a place to click into: the composers'
    /// boxes, where the editor reporting only its text's height left the box's empty lower part
    /// to SwiftUI, and a click there placed no caret (`PlanEditorContainer.hitTest`).
    func filling(height: CGFloat) -> PlanTextView {
        var view = self
        view.fillHeight = height
        return view
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func annotating(_ notes: PlanNotesController?) -> PlanTextView {
        var view = self
        view.notes = notes
        return view
    }

    func makeNSView(context: Context) -> PlanEditorContainer {
        let container = PlanEditorContainer(onShow: { [weak coordinator = context.coordinator] in coordinator?.showHeld() })
        let coordinator = context.coordinator
        coordinator.textView = container.textView
        container.textView.onFocusChange = { [weak coordinator] in coordinator?.focusChanged() }
        container.textView.onFindMatch = { [weak coordinator] in coordinator?.focusChanged() }
        container.textView.visualBlocks.onHeightsChanged = { [weak coordinator] in coordinator?.restyleVisuals() }
        container.textView.archBlocks.onHeightsChanged = { [weak coordinator] in coordinator?.restyleVisuals() }
        container.textView.diagramBlocks.onHeightsChanged = { [weak coordinator] in coordinator?.restyleVisuals() }
        container.textView.onContainerWidth = { [weak coordinator] in coordinator?.containerWidthChanged() }
        if let folds { coordinator.foldStore = folds }
        coordinator.readingMemory = scrollMemory
        container.textView.onWindowChange = { [weak coordinator] entering in
            if entering { coordinator?.stepReadingRestore() } else { coordinator?.leavingReading() }
        }
        container.textView.delegate = coordinator
        container.textView.textStorage?.delegate = coordinator
        container.textView.onHover = { [weak container, weak coordinator] point in
            container?.revert.hover(at: point)
            coordinator?.hoverFold(at: point)
            MainActor.assumeIsolated { coordinator?.notesBridge.hover(at: point) }
        }
        container.revert.onRevert = { [weak coordinator] in coordinator?.revert(hunk: $0) }
        coordinator.revertButton = container.revert
        // Before the first load, which a pending "Show in that version" is waiting for.
        coordinator.notesBridge.attach(notes, to: container.textView)
        // Before the first load too: the styler holds each visual block to its height from these.
        container.textView.visualBlocks.store = visuals
        container.textView.visualBlocks.checkpoint = visualCheckpoint
        container.textView.archBlocks.taskChips = archChips
        container.textView.archBlocks.onSelectTask = onSelectArchTask
        coordinator.load(text)
        if focusOnAppear {
            // After the view is in a window; `makeNSView` runs before it is.
            DispatchQueue.main.async { [weak container] in
                guard let container else { return }
                container.window?.makeFirstResponder(container.textView)
            }
        }
        return container
    }

    /// As tall as its text (`PlanEditorContainer.contentHeight`), at whatever width it is
    /// offered: the plan is part of the page, which scrolls it.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView container: PlanEditorContainer, context: Context) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? container.frame.width
        return CGSize(width: width, height: max(container.contentHeight, fillHeight))
    }

    func updateNSView(_ container: PlanEditorContainer, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        container.textView.isEditable = editable
        container.compact = compact
        container.textView.setAccessibilityIdentifier(identifier)
        container.textView.projectPath = projectPath
        container.textView.obscuredTop = context.environment.pageObscuredTop
        // Before the load, so the first text an editor gets is already seen by the notes (a
        // pending "Show in that version" is waiting for exactly that load).
        coordinator.notesBridge.attach(notes, to: container.textView)
        coordinator.visualsChanged(store: visuals, checkpoint: visualCheckpoint)
        container.textView.archBlocks.taskChips = archChips
        container.textView.archBlocks.onSelectTask = onSelectArchTask
        // While a commit's binding write is still queued, `text` is the pre-commit value; loading
        // it would put back the text the human just replaced.
        if coordinator.inFlight == 0, text != coordinator.lastBound { coordinator.load(text) }
        coordinator.receive(incoming, navigation: incomingIsNavigation, accept: incomingIsAccept)
        container.bannerAccept = incomingIsAccept
        container.bannerVisible = coordinator.session.held != nil
        coordinator.layEditLayer(over: generated)
        coordinator.jump(to: jump)
        container.revert.enabled = editable
        coordinator.reading = context.environment.planReading
        container.churnLane.update(churn)
        coordinator.churnChanged()
        handle?.coordinator = coordinator
    }

    static func dismantleNSView(_ container: PlanEditorContainer, coordinator: Coordinator) {
        // Switching to the diff, or away from the intake, must not drop the last two seconds
        // of typing.
        coordinator.timer?.invalidate()
        coordinator.leavingReading()
        coordinator.undo.removeAllActions()
        if let text = coordinator.session.endEditing() { coordinator.commit(text) }
        coordinator.notesBridge.detach()
        // Gives the blocks' live web views back to the shared pool.
        container.textView.visualBlocks.tearDown()
        container.textView.archBlocks.tearDown()
        container.textView.diagramBlocks.tearDown()
    }

    final class Coordinator: NSObject, NSTextViewDelegate, NSTextStorageDelegate {
        var parent: PlanTextView
        var session = PlanEditSession(text: "")
        /// The last `text` binding value seen or written, so `updateNSView` can tell a load
        /// from the parent apart from its own commit echoing back.
        var lastBound = ""
        weak var textView: PlanNSTextView? {
            didSet { if textView !== oldValue { attachFolding() } }
        }
        weak var revertButton: EditRevertButton?
        var timer: Timer?
        /// The editor's own undo stack, via `undoManager(for:)`, rather than the window's. It
        /// is emptied on every load: its actions are ranges into the text they were typed
        /// into, so ⌘Z after a new head loaded would splice stale edits into it — and the idle
        /// timer would then commit the corrupted plan.
        let undo = UndoManager()
        /// The editor's notes seam (spec §7.3). Main-actor like everything the delegate
        /// callbacks it is called from do; hence `assumeIsolated` at each call.
        let notesBridge = PlanNotesBridge()
        /// Commits whose binding write hasn't run yet — see `commit`.
        private(set) var inFlight = 0
        /// The incoming text already handed to `onShowIncoming`, so a second view update
        /// before the parent swaps it in doesn't ask twice.
        private var taking: String?
        private var blocks: [MarkdownBlock] = []
        private var revealed: Int?
        /// The one character edit since the last restyle, if exactly one; nil after several
        /// (a paste-and-undo in one event), which falls back to a full restyle.
        private var pendingEdit: (range: NSRange, delta: Int)?
        private var editCount = 0
        /// Every character edit of the pass, in order: a pass of several still moves the
        /// proposals in this same pass (`PlanProposal.moved(_:by:)`), as a single edit does.
        private var passEdits: [TextEdit] = []
        /// The edit layer: the agents' plan it was diffed against, the marks drawn, and the
        /// hunks Revert puts back — all as of the text in the view.
        private var layerBase: String?
        /// The last `PlanJump` taken, so a view update that repeats it does not scroll again.
        var jumped: Int?
        var marks: [EditMark] = []
        private(set) var hunks: [PlanHunk] = []
        /// The insertion tint, as its own decoration layer (`DecorationLayer`).
        let editTint = DecorationLayer(key: "edits")
        /// The amber highlight on the sentences a hot section keeps rewriting (spec §8.2), its
        /// own layer. Both layers paint `.backgroundColor`, and removing a rendering attribute
        /// removes it whoever set it, so the two must never share a character: the churn ranges
        /// are cut around every insertion and laid first, then the edit tint — the insertion wins.
        let churnTint = DecorationLayer(key: "churn")
        /// Each hot section's proposals for the cycle the tint was found from — read from the
        /// checkpoints' files once per cycle, not on every keystroke.
        private var churnVersions: (cycle: ConvergenceCycle, bySection: [String: [SectionVersion]])?
        /// Where the hot sections were when the churn tint was last laid, moved with each edit
        /// since. A keystroke outside them leaves the tint as it is (rendering attributes move
        /// with the text): finding the flipping sentences is a pass over the whole plan.
        private var churnSpans: [NSRange]?

        private var undoObservers: [NSObjectProtocol] = []

        init(_ parent: PlanTextView) {
            self.parent = parent
            super.init()
            MainActor.assumeIsolated { notesBridge.reveal = { [weak self] in self?.reveal($0) } }
            // ⌘Z and ⇧⌘Z change the text without a `textDidChange` (measured: NSTextView's
            // undo of a replacement posts no NSText change), which left the edit layer, the
            // notes and the idle commit on the text from before the undo — an undone Revert
            // all showed the plan with no edits marked and never sent it.
            undoObservers = [NSNotification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange].map { name in
                NotificationCenter.default.addObserver(forName: name, object: undo, queue: nil) { [weak self] _ in
                    guard let self, let textView = self.textView, textView.string != self.session.current else { return }
                    self.textDidChange(Notification(name: NSText.didChangeNotification, object: textView))
                }
            }
        }

        deinit { undoObservers.forEach(NotificationCenter.default.removeObserver) }

        func load(_ text: String) {
            lastBound = text
            session.load(text)
            parent.onText?(text)
            guard let textView, let storage = textView.textStorage else { return }
            // The line being read, before the text it is in goes (`resumeReading`).
            let firstLoad = !scrolling.loaded
            let reading = readingBeforeLoad()
            if textView.string != text { textView.string = text }
            undo.removeAllActions()
            blocks = MarkdownStyler.blocks(text)
            // A new text may be a round that made new revisions: the blocks read the store again.
            MainActor.assumeIsolated { textView.visualBlocks.reload() }
            outline = nil
            // A new text (a round landed): folds follow their headings by text, and a fold
            // whose heading is gone is dropped.
            foldStore.folds.reconcile(with: headings)
            applyFolds(relayout: true)
            revealed = caretBlock()
            diffEditLayer(base: parent.generated, text: text)
            style(storage, indices: nil, reveal: revealed)
            pendingEdit = nil
            editCount = 0
            passEdits = []
            taking = nil
            MainActor.assumeIsolated { notesBridge.textChanged() }
            textView.layOutWholePlan()
            resumeReading(reading, in: text, firstLoad: firstLoad)
        }

        func receive(_ incoming: String?, navigation: Bool, accept: Bool = false) {
            guard let incoming else { return session.dropHeld() }
            guard incoming != taking else { return }
            if navigation {
                // The human chose another round: that is not news to hold back. Their edit is
                // committed to the checkpoint it was typed on, then the choice loads.
                timer?.invalidate()
                session.dropHeld()
                if let text = session.flush() { commit(text) }
                return takeIncoming(incoming)
            }
            guard incoming != session.held else { return }
            session.editing = isFirstResponder
            if accept, incoming != session.current, applyInPlace(incoming) { return }
            // Typed text identical to the new head loses nothing by being replaced by it.
            if incoming == session.current || EditPolicy.shouldReplace(editing: session.editing, dirty: session.dirty) {
                // Commit anything unfocused-but-uncommitted before it is replaced.
                if incoming != session.current, let text = session.flush() { commit(text) }
                takeIncoming(incoming)
            } else {
                _ = session.offer(incoming)
            }
        }

        /// "Show it": the human's edit so far is committed to the checkpoint it was typed on,
        /// then the new head is taken.
        func showHeld() {
            timer?.invalidate()
            guard let held = session.held else { return }
            if let text = session.flush() { commit(text) }
            takeIncoming(held)
        }

        /// N4: the same checkpoint's plan with an accepted edit in it, put into the text as an
        /// edit — the smallest one, through the editor's own change path — rather than loaded, so
        /// the caret and selection follow their text and the undo stack is kept. With typing not
        /// yet committed, the accept's lines are replayed onto it (`PlanRebase.replay`); when they
        /// can't be (the typing touched them), false, and the banner holds it as before.
        private func applyInPlace(_ incoming: String) -> Bool {
            guard let textView, let storage = textView.textStorage, !textView.hasMarkedText() else { return false }
            let showing: String
            if session.dirty {
                guard let replayed = PlanRebase.replay(base: session.committed, ours: incoming, onto: session.current) else { return false }
                showing = replayed
            } else {
                showing = incoming
            }
            let old = textView.string as NSString, new = showing as NSString
            if old != new {
                var front = 0
                while front < old.length, front < new.length, old.character(at: front) == new.character(at: front) { front += 1 }
                var back = 0
                while back < old.length - front, back < new.length - front,
                      old.character(at: old.length - 1 - back) == new.character(at: new.length - 1 - back) { back += 1 }
                let range = NSRange(location: front, length: old.length - front - back)
                let replacement = new.substring(with: NSRange(location: front, length: new.length - front - back))
                textView.breakUndoCoalescing()
                guard textView.shouldChangeText(in: range, replacementString: replacement) else { return false }
                storage.replaceCharacters(in: range, with: replacement)
                textView.didChangeText()
                undo.setActionName("Accepted Edit")
                textView.breakUndoCoalescing()
            }
            session.took(incoming, showing: showing)
            // The parent moves `incoming` into `text`; that is no load — it is on screen already.
            lastBound = incoming
            takeIncoming(incoming)
            return true
        }

        private func takeIncoming(_ text: String) {
            taking = text
            // The parent swaps `incoming` into `text`; the next `updateNSView` loads it. Async:
            // this runs inside a view update, where writing SwiftUI state is not allowed.
            let show = parent.onShowIncoming
            DispatchQueue.main.async { show() }
        }

        /// Async because two callers run inside a SwiftUI update (`dismantleNSView`, and
        /// `receive` from `updateNSView`), where writing state is not allowed; the rest go the
        /// same way so commits and `onShowIncoming` stay in one FIFO order.
        func commit(_ text: String) {
            lastBound = text
            inFlight += 1
            let parent = parent
            DispatchQueue.main.async { [weak self] in
                parent.text = text
                parent.onCommit(text)
                self?.inFlight -= 1
            }
        }

        func undoManager(for view: NSTextView) -> UndoManager? { undo }

        private var isFirstResponder: Bool { textView?.isFocused ?? false }

        /// The block whose syntax shows: the caret's, and only while the editor has focus — an
        /// unfocused plan reads fully rendered, with no stray `##` where the caret last was.
        private func caretBlock() -> Int? {
            guard let textView else { return nil }
            let selection = textView.selectedRange()
            guard let index = MarkdownStyler.blockIndex(at: selection.location, in: blocks) else { return nil }
            if !textView.isFocused {
                // A Find match is selected while the find field has focus. A hidden visual block
                // has the match under its view, so it shows its source. The caret alone does not, and nor
                // does a selection left behind when focus moved elsewhere: only Find's own match.
                guard selection.length > 0, textView.findMatch == selection else { return nil }
                switch blocks[index].kind {
                case .visual, .arch, .diagram: return index
                default: return nil
                }
            }
            // A table never shows its source: the caret in it reveals nothing.
            return blocks[index].kind == .table ? nil : index
        }

        /// Focus came or went: reveal or re-hide the caret block's syntax.
        func focusChanged() {
            MainActor.assumeIsolated { notesBridge.focusChanged() }
            rememberCaret()
            guard let storage = textView?.textStorage else { return }
            let next = caretBlock()
            guard next != revealed else { return }
            style(storage, indices: [revealed, next].compactMap { $0 }, reveal: next)
            revealed = next
        }

        /// The theme with the width the plan's tables are laid out in: the text container less the
        /// padding of its lines. Zero while the view has none yet (`fitContainer` supplies it).
        private var styleTheme: PlanTheme {
            var theme = parent.theme
            if let container = textView?.textContainer, container.size.width < 10_000 {
                theme.contentWidth = max(0, container.size.width - 2 * container.lineFragmentPadding)
            }
            if let overlay = textView?.visualBlocks {
                theme.visualHeight = { [weak overlay] id, pending in
                    MainActor.assumeIsolated { overlay?.height(id: id, pending: pending) } ?? VisualBlockLayout.placeholder
                }
            }
            if let arch = textView?.archBlocks {
                theme.archHeight = { [weak arch] body, ordinal in
                    MainActor.assumeIsolated { arch?.height(body: body, ordinal: ordinal) } ?? 120
                }
            }
            if let diagrams = textView?.diagramBlocks {
                theme.diagramHeight = { [weak diagrams] source, ordinal in
                    MainActor.assumeIsolated { diagrams?.height(source: source, ordinal: ordinal) } ?? 180
                }
            }
            return theme
        }

        /// The width the tables were last laid out in.
        private var tableWidth: CGFloat = 0

        /// The container took a new width: the tables are laid out again in it, once, however many
        /// ticks of a resize arrive this turn. Only tables are restyled; the plan's own
        /// re-wrap is `fitContainer`'s.
        func containerWidthChanged() {
            guard !tablesRestylePending, blocks.contains(where: { $0.kind == .table }) else { return }
            tablesRestylePending = true
            RunLoop.main.perform(inModes: [.common]) { [weak self] in
                MainActor.assumeIsolated { self?.restyleTables() }
            }
        }
        private var tablesRestylePending = false

        private func restyleTables() {
            tablesRestylePending = false
            guard let textView, let storage = textView.textStorage, styleTheme.contentWidth != tableWidth else { return }
            let tables = blocks.indices.filter { blocks[$0].kind == .table }
            guard !tables.isEmpty else { return }
            style(storage, indices: tables, reveal: revealed)
            // The rows' heights changed: the plan's height is an estimate again.
            textView.layOutWholePlan()
        }

        // MARK: Proposed edits

        /// The proposed edits drawn in place of their paragraphs (`PlanProposal`).
        private(set) var proposals: [PlanProposal] = []

        /// One diff's passage and its replacement, for `layProposals`.
        struct ProposalRequest {
            let id: UUID
            let range: NSRange
            let replacement: String
        }

        /// Draws each request in place of the paragraph or list item holding it, and returns the ones
        /// it could. A passage in a table or a code fence, or across blocks, is left to the gutter's bar
        /// and card. Restyles only the blocks whose proposal changed.
        @discardableResult
        func layProposals(_ requests: [ProposalRequest]) -> Set<UUID> {
            guard let storage = textView?.textStorage else { return [] }
            let ns = storage.string as NSString
            var next: [PlanProposal] = []
            for request in requests {
                guard let block = blocks.first(where: { block in
                    switch block.kind {
                    case .paragraph, .listItem:
                        block.range.location <= request.range.location && NSMaxRange(request.range) <= NSMaxRange(block.range)
                    default: false
                    }
                }) else { continue }
                let old = ns.substring(with: block.range)
                let inside = NSRange(location: request.range.location - block.range.location, length: request.range.length)
                let source = (old as NSString).replacingCharacters(in: inside, with: request.replacement)
                let hovered = proposals.first { $0.diff == request.id }?.hovered ?? false
                next.append(PlanProposal(diff: request.id, block: block.range, source: source, old: old, hovered: hovered))
            }
            if next != proposals {
                let touched = Set((proposals + next).map(\.block))
                proposals = next
                let indices = blocks.indices.filter { touched.contains(blocks[$0].range) }
                if !indices.isEmpty { style(storage, indices: indices, reveal: revealed) }
            }
            return Set(next.map(\.diff))
        }

        /// Opens (or closes, for nil) the room above a proposal for the struck old text and the toolbar.
        func hoverProposal(_ id: UUID?) {
            guard let storage = textView?.textStorage else { return }
            var changed: [NSRange] = []
            for i in proposals.indices {
                let on = proposals[i].diff == id
                if proposals[i].hovered != on { proposals[i].hovered = on; changed.append(proposals[i].block) }
            }
            let indices = blocks.indices.filter { changed.contains(blocks[$0].range) }
            if !indices.isEmpty { style(storage, indices: indices, reveal: revealed) }
        }

        /// The block a proposal stands in for, and whether it is drawn now (the caret is not in it).
        func proposalBlock(_ id: UUID) -> (range: NSRange, drawn: Bool)? {
            guard let proposal = proposals.first(where: { $0.diff == id }) else { return nil }
            let at = blocks.firstIndex { $0.range == proposal.block }
            return (proposal.block, at != nil && at != revealed)
        }

        /// Every styler pass goes through here, so the edit layer is laid back over exactly
        /// the blocks the styler just reset (`EditLayer.apply`'s contract).
        private func style(_ storage: NSTextStorage, indices: [Int]?, reveal: Int?) {
            let theme = styleTheme
            tableWidth = theme.contentWidth
            if let indices {
                MarkdownStyler.restyle(storage, blocks: blocks, indices: indices, revealBlock: reveal, edits: marks, proposals: proposals, theme: theme)
                let ranges = Set(indices).filter(blocks.indices.contains).map { i -> NSRange in
                    let r = blocks[i].range
                    return NSRange(location: r.location, length: min(r.length + 1, storage.length - r.location))
                }
                EditLayer.apply(marks, to: storage, within: ranges, theme: theme)
            } else {
                MarkdownStyler.apply(to: storage, blocks: blocks, revealBlock: reveal, edits: marks, proposals: proposals, theme: theme)
                EditLayer.apply(marks, to: storage, within: nil, theme: theme)
            }
            // At once, not next turn: the restyle may have shown a block's source (the caret went
            // in) or moved it (text typed above), and its view must not be drawn over that text
            // even for one frame. Again next turn, for layout that settles after this.
            MainActor.assumeIsolated {
                textView?.visualBlocks.refresh()
                textView?.visualBlocks.setNeedsRefresh()
            }
        }

        /// The visuals the blocks draw from, or the checkpoint shown, may have changed: the
        /// blocks' heights may differ, so their lines are styled again.
        func visualsChanged(store: (any VisualStoreReading)?, checkpoint: Int?) {
            guard let textView, let storage = textView.textStorage else { return }
            let changed = MainActor.assumeIsolated {
                let overlay = textView.visualBlocks
                let before = overlay.store.map(VisualStoreIdentity.of)
                let beforeCheckpoint = overlay.checkpoint
                overlay.store = store
                overlay.checkpoint = checkpoint
                return before != store.map(VisualStoreIdentity.of) || beforeCheckpoint != checkpoint
            }
            guard changed else { return }
            restyleVisuals()
        }

        /// The visual blocks take their heights again (their store changed, or a live drawing
        /// reported its shape) and the plan is laid out around them.
        func restyleVisuals() {
            guard let textView, let storage = textView.textStorage else { return }
            let visuals = blocks.indices.filter {
                switch blocks[$0].kind {
                case .visual, .arch, .diagram: true
                default: false
                }
            }
            guard !visuals.isEmpty else { return }
            style(storage, indices: visuals, reveal: revealed)
            textView.layOutWholePlan()
        }

        // MARK: Edit layer

        /// Re-diffs the layer; returns the blocks whose marks changed, which must be restyled
        /// to take the new marks (and shed the old). `shift` moves the old marks past an edit
        /// the way the storage moved their attributes, so marks the edit didn't touch compare
        /// equal and cost nothing.
        @discardableResult
        private func diffEditLayer(base: String?, text: String, shift: (at: Int, by: Int)? = nil, edit: TextEdit? = nil) -> [Int] {
            layerBase = base
            let old = marks
            (marks, hunks) = base.map { EditLayer.marks(generated: $0, edited: text) } ?? ([], [])
            revertButton?.spans = EditLayer.spans(hunks, edited: text)
            layTints(text, edit: edit)
            func key(_ m: EditMark, moved: Bool) -> String {
                var r = m.range
                if moved, let shift, r.location >= shift.at { r.location += shift.by }
                return "\(m.kind)|\(r.location)|\(r.length)|\(m.inline)|\(m.ghost)"
            }
            let before = Set(old.map { key($0, moved: true) })
            let after = Set(marks.map { key($0, moved: false) })
            let changed = old.filter { !after.contains(key($0, moved: true)) }.map { m -> Int in
                var r = m.range
                if let shift, r.location >= shift.at { r.location += shift.by }
                return r.location
            } + marks.filter { !before.contains(key($0, moved: false)) }.map { $0.range.location }
            let length = (text as NSString).length
            // A table's removed rows can sit just below it, at the start of the next line.
            let places = changed.flatMap { [$0, $0 - 1] }.filter { $0 >= 0 }
            return Set(places.map { min($0, max(length - 1, 0)) }.compactMap { MarkdownStyler.blockIndex(at: $0, in: blocks) }).sorted()
        }

        /// Lays the churn highlight and then the edit tint over `text` — see `churnTint`. After
        /// one keystroke (`edit`) the churn highlight is re-found only if the edit is in a hot
        /// section or on a heading.
        func layTints(_ text: String, edit: TextEdit? = nil) {
            guard let layout = textView?.textLayoutManager else { return }
            let edits = EditLayer.tints(marks, in: text)
            if let edit, let spans = churnSpans, !touchesChurn(edit, spans: spans, in: text as NSString) {
                churnSpans = spans.map(edit.stretch)
            } else {
                churnTint.apply(churnRanges(text, avoiding: edits.map(\.0)).map { ($0, [.backgroundColor: Self.churnColor]) }, to: layout)
            }
            editTint.apply(edits, to: layout)
        }

        /// The churn lane's input changed (a round landed): re-find the flipping sentences.
        func churnChanged() {
            guard let textView, churnVersions?.cycle != parent.churn?.cycle else { return }
            layTints(textView.string)
        }

        /// Whether `edit` lands in (or at an edge of) a hot section, or on a heading line.
        private func touchesChurn(_ edit: TextEdit, spans: [NSRange], in ns: NSString) -> Bool {
            let moved = spans.map(edit.stretch)
            if moved.contains(where: { edit.range.location <= NSMaxRange($0) && NSMaxRange(edit.range) >= $0.location }) { return true }
            let line = ns.lineRange(for: NSRange(location: min(edit.range.location, ns.length), length: 0))
            return ns.substring(with: line).trimmingCharacters(in: .whitespaces).hasPrefix("#")
        }

        static let churnColor = NSColor(LCDMetrics.color(.amber)).withAlphaComponent(0.16)

        /// Each of `sections` (heading lines, trimmed) from its heading to the next one.
        static func sectionSpans(_ sections: Set<String>, in ns: NSString) -> [NSRange] {
            guard !sections.isEmpty else { return [] }
            var out: [NSRange] = []
            var open: Int?
            var location = 0
            while location < ns.length {
                let line = ns.lineRange(for: NSRange(location: location, length: 0))
                // `hasPrefix` on the raw line first: only a heading line is worth a substring.
                if ns.character(at: line.location) == 35 {
                    if let start = open { out.append(NSRange(location: start, length: line.location - start)); open = nil }
                    if sections.contains(ns.substring(with: line).trimmingCharacters(in: .whitespacesAndNewlines)) { open = line.location }
                }
                location = NSMaxRange(line)
            }
            if let start = open { out.append(NSRange(location: start, length: ns.length - start)) }
            return out
        }

        private func churnRanges(_ text: String, avoiding insertions: [NSRange]) -> [NSRange] {
            guard let churn = parent.churn else { churnVersions = nil; churnSpans = []; return [] }
            if churnVersions?.cycle != churn.cycle {
                let hot = HeatmapModel.hotSections(churn.cycle)
                churnVersions = (churn.cycle, Dictionary(uniqueKeysWithValues: hot.map { ($0, churn.versions($0)) }))
            }
            churnSpans = Self.sectionSpans(Set(churnVersions?.bySection.keys.map { $0 } ?? []), in: text as NSString)
            let found = churnVersions?.bySection.flatMap { section, versions in
                ChurnLaneModel.flippingSentences(in: text, section: section, versions: versions)
            } ?? []
            return ChurnLaneModel.subtracting(found, insertions)
        }

        /// The parent's agents' plan changed under the same text (a checkpoint with the same
        /// words): re-diff and restyle what moved.
        func layEditLayer(over generated: String?) {
            guard generated != layerBase, let textView, let storage = textView.textStorage else { return }
            let changed = diffEditLayer(base: generated, text: textView.string)
            style(storage, indices: changed + [revealed].compactMap { $0 }, reveal: revealed)
        }

        /// Hover Revert: that hunk goes back to the agents' text as an ordinary edit — undoable,
        /// restyled like typing — and is committed at once, being an explicit action.
        func revert(hunk index: Int) {
            guard let textView, let base = layerBase, hunks.indices.contains(index),
                  let reverted = PlanLayers.revert(hunks[index], generated: base, edited: textView.string) else { return }
            replace(with: reverted, actionName: "Revert Edit")
        }

        /// "Revert all": every hunk back to the agents' plan as ONE undoable change — ⌘Z brings
        /// every edit back, and the typing before it stays on the stack under it. Through the
        /// editor, never a load: a load empties the undo stack, which made Revert all final.
        func revertAll() {
            guard let textView, let base = layerBase, textView.string != base else { return }
            replace(with: base, actionName: "Revert All Edits")
        }

        /// Replaces the text with `new` as the smallest single edit — undoable as one step named
        /// `actionName`, restyled like typing — and commits it at once.
        private func replace(with new: String, actionName: String) {
            guard let textView, let storage = textView.textStorage else { return }
            let old = textView.string as NSString, new = new as NSString
            var front = 0
            while front < old.length, front < new.length, old.character(at: front) == new.character(at: front) { front += 1 }
            var back = 0
            while back < old.length - front, back < new.length - front,
                  old.character(at: old.length - 1 - back) == new.character(at: new.length - 1 - back) { back += 1 }
            let range = NSRange(location: front, length: old.length - front - back)
            let replacement = new.substring(with: NSRange(location: front, length: new.length - front - back))
            // Its own undo step: typing just before it would otherwise coalesce with it, and ⌘Z
            // would take back the typing and the revert together.
            textView.breakUndoCoalescing()
            guard textView.shouldChangeText(in: range, replacementString: replacement) else { return }
            storage.replaceCharacters(in: range, with: replacement)
            textView.didChangeText()
            undo.setActionName(actionName)
            textView.breakUndoCoalescing()
            timer?.invalidate()
            if let text = session.flush() { commit(text) }
        }

        /// The link at `location` and its target's source text, from the parse — see
        /// `PlanNSTextView.linkAt`.
        func link(at location: Int) -> (range: NSRange, target: String)? {
            guard let textView, let span = MarkdownStyler.link(at: location, in: blocks), let target = span.target else { return nil }
            let ns = textView.string as NSString
            guard NSMaxRange(target) <= ns.length else { return nil }
            return (span.range, ns.substring(with: target))
        }

        // MARK: Folding

        /// Where this editor's folds live — the parent's store when it hands one in.
        var foldStore = PlanFoldStore()
        /// The reading position and the caret across editors — see `PlanReadingRestore.swift`.
        let scrolling = PlanScrollState()
        let foldFilter = PlanFoldFilter()
        let foldGutter = PlanFoldGutter()
        /// Where the pane shows the section being read; set from the environment.
        var reading: PlanReadingPosition? {
            didSet {
                guard reading !== oldValue else { return }
                MainActor.assumeIsolated { reading?.jump = { [weak self] in self?.jumpToReadingHeading() } }
                readingMoved()
            }
        }
        /// The headings of the text in the view, found on demand and dropped on every change.
        private var outline: [PlanHeading]?

        var headings: [PlanHeading] {
            if let outline { return outline }
            let found = PlanOutline.headings(blocks, in: (textView?.string ?? "") as NSString)
            outline = found
            return found
        }

        /// Hooks the hiding filter, the chevrons and the text view's fold actions to a new view.
        private func attachFolding() {
            guard let textView else { return }
            (textView.textLayoutManager?.textContentManager as? NSTextContentStorage)?.delegate = foldFilter
            textView.onFoldClick = { [weak self] point in self?.clickFold(at: point) ?? false }
            textView.isOverFoldControl = { [weak self] point in self?.foldGutter.hit(point) != nil }
            textView.onFoldKey = { [weak self] fold in self?.foldCaretSection(fold) ?? false }
            textView.visibleProxy = { [weak self] range in self?.visibleProxy(range) ?? range }
            textView.outline = { [weak self] in self?.headings ?? [] }
            textView.onScroll = { [weak self] in
                self?.layOutFoldGutter()
                self?.scrollTick()
                MainActor.assumeIsolated { self?.textView?.visualBlocks.setNeedsRefresh() }
            }
            textView.linkAt = { [weak self] location in self?.link(at: location) }
            foldGutter.measure = { [weak self] in self?.foldMarks() ?? [] }
            textView.addSubview(foldGutter, positioned: .below, relativeTo: nil)

            layOutFoldGutter()
        }

        /// Hides exactly the folded bodies. `relayout` re-lays the plan: needed when what is
        /// folded changed; an edit that only moved the hidden ranges moves the laid-out
        /// paragraphs with it.
        func applyFolds(relayout: Bool) {
            let hidden = foldStore.folds.hidden(in: headings)
            guard relayout || hidden != foldFilter.hidden else { return }
            let changed = hidden.count != foldFilter.hidden.count
            foldFilter.hidden = hidden
            if relayout || changed, let textView, let layout = textView.textLayoutManager {
                layout.invalidateLayout(for: layout.documentRange)
                textView.needsLayout = true
                textView.needsDisplay = true
                textView.layOutWholePlan()
                // The lines above the reading line changed height: what is read there is another line.
                scrollTick()
            }
            layOutFoldGutter()
        }

        /// A keystroke: the folds follow their headings through it (a folded heading retyped
        /// stays folded), and the hidden ranges move with the text.
        private func foldsFollowEdit() {
            let old = outline
            outline = nil
            if foldStore.folds.isEmpty { return layOutFoldGutter() }
            let before = foldStore.folds
            if let old { foldStore.folds.carry(from: old, to: headings) } else { foldStore.folds.reconcile(with: headings) }
            applyFolds(relayout: before.folded.count != foldStore.folds.folded.count)
        }

        func toggleFold(_ key: PlanFoldKey) {
            guard let index = headings.firstIndex(where: { $0.key == key }) else { return }
            setFold(index, !foldStore.folds.isFolded(key))
        }

        /// Folds or opens heading `index`'s section. Folding with the caret inside it moves the
        /// caret to the end of the heading first: a caret left in hidden text would open it again.
        private func setFold(_ index: Int, _ fold: Bool) {
            guard let textView, headings.indices.contains(index) else { return }
            let heading = headings[index]
            guard !fold || heading.body.length > 0 else { return }
            let caret = textView.selectedRange()
            if fold, NSLocationInRange(caret.location, heading.body) || (caret.location == NSMaxRange(heading.body) && caret.location > heading.body.location) {
                textView.setSelectedRange(NSRange(location: NSMaxRange(heading.line), length: 0))
            }
            foldStore.folds.set(heading.key, folded: fold)
            applyFolds(relayout: true)
        }

        /// ⌥⌘← / ⌥⌘→: fold or open the section holding the caret. Opening also works on a
        /// folded heading's own line.
        func foldCaretSection(_ fold: Bool) -> Bool {
            guard let textView, let index = PlanOutline.innermost(containing: textView.selectedRange().location, in: headings) else { return false }
            // Folding an already-folded section, or with nothing under it, folds its parent.
            var target = index
            if fold {
                while foldStore.folds.isFolded(headings[target].key) || headings[target].body.length == 0 {
                    guard let parent = headings[..<target].lastIndex(where: { $0.level < headings[target].level }) else { return true }
                    target = parent
                }
            }
            setFold(target, fold)
            return true
        }

        /// Opens every folded section hiding any of `range`.
        func unfold(containing range: NSRange) {
            guard !foldStore.folds.isEmpty, foldFilter.hidden.contains(where: { NSLocationInRange(range.location, $0) }) else { return }
            for heading in headings where foldStore.folds.isFolded(heading.key)
                && NSLocationInRange(range.location, heading.body) {
                foldStore.folds.set(heading.key, folded: false)
            }
            applyFolds(relayout: true)
        }

        /// A range as far as the page can show it: inside a folded section, its heading line —
        /// where a note on hidden words sits in the rail, instead of among the detached ones.
        func visibleProxy(_ range: NSRange) -> NSRange {
            guard foldFilter.contains(range.location) else { return range }
            return headings.last { foldStore.folds.isFolded($0.key) && NSLocationInRange(range.location, $0.body) }?.line ?? range
        }

        private func clickFold(at point: NSPoint) -> Bool {
            guard let mark = foldGutter.hit(point) else { return false }
            toggleFold(mark.key)
            return true
        }

        func hoverFold(at point: NSPoint?) {
            foldGutter.hovered = point.flatMap { p in foldGutter.marks.first { p.y >= $0.line.minY && p.y < $0.line.maxY }?.key }
        }

        /// The chevrons and the reading position follow the text: sized to it, redrawn over what is
        /// on screen.
        func layOutFoldGutter() {
            guard let textView else { return }
            if foldGutter.frame != textView.bounds { foldGutter.frame = textView.bounds }
            readingMoved()
            foldGutter.chevronX = textView.textContainerOrigin.x + PlanGutter.chevronCenter
            foldGutter.refresh(textView.visibleRect)
        }

        /// The page's reading line — just under the pinned block — in text-container
        /// coordinates; nil outside a scroll view.
        var readingLine: CGFloat? {
            guard let textView, let clip = textView.enclosingScrollView?.contentView else { return nil }
            return textView.convert(clip.bounds, from: clip).minY + textView.obscuredTop - textView.textContainerOrigin.y
        }

        /// The section being read: the heading of the section at the reading line, when that
        /// heading has scrolled above it; nil while it is on screen, or above the first heading.
        /// Found by position, not from TextKit's viewport range, which trails a scroll until the
        /// next layout; and from the one or two headings around the reading line, never all:
        /// measuring every heading of a long plan was a layout lookup each per keystroke.
        func readingHeading() -> (heading: PlanHeading, top: CGFloat)? {
            guard let readY = readingLine, let layout = textView?.textLayoutManager, let content = layout.textContentManager else { return nil }
            let at = layout.textLayoutFragment(for: CGPoint(x: 1, y: max(readY, 0)))
                .map { content.offset(from: content.documentRange.location, to: $0.rangeInElement.location) } ?? 0
            let visible = headings.filter { !foldFilter.contains($0.line.location) }
            guard let index = visible.lastIndex(where: { $0.line.location <= at }) else { return nil }
            func top(_ h: PlanHeading) -> CGFloat? {
                guard let start = content.location(content.documentRange.location, offsetBy: h.line.location),
                      let fragment = layout.textLayoutFragment(for: start) else { return nil }
                return fragment.layoutFragmentFrame.minY + (fragment.textLineFragments.first?.typographicBounds.minY ?? 0)
            }
            // The next heading may already be just under the reading line's slack.
            let candidates = [index, index + 1].filter(visible.indices.contains).compactMap { i in top(visible[i]).map { (visible[i], $0) } }
            guard let i = PlanOutline.current(tops: candidates.map(\.1), probe: readY + 12), candidates[i].1 < readY else { return nil }
            return candidates[i]
        }

        /// The page scrolled or the text moved: tell the pane what is being read. Async, as a
        /// frame change can arrive inside a SwiftUI update, where publishing is not allowed.
        func readingMoved() {
            guard let reading else { return }
            let title = readingHeading()?.heading.title
            guard title != MainActor.assumeIsolated({ reading.section }) else { return }
            DispatchQueue.main.async { [weak reading] in MainActor.assumeIsolated { reading?.set(title) } }
        }

        /// The crumb was clicked: the heading back just under the pinned block. Scrolling up to a
        /// point-high rect there puts it at the viewport's top, the block's height above it.
        func jumpToReadingHeading() {
            guard let textView, let (_, top) = readingHeading() else { return }
            let y = top + textView.textContainerOrigin.y
            textView.scrollToVisible(NSRect(x: 0, y: y - textView.obscuredTop - 12, width: 1, height: 1))
            readingMoved()
        }

        /// The visible foldable headings' lines, from what is laid out — nothing is laid out
        /// for this (it runs while drawing).
        private func foldMarks() -> [PlanFoldGutter.Mark] {
            guard let textView, let layout = textView.textLayoutManager, let content = layout.textContentManager,
                  let viewport = layout.textViewportLayoutController.viewportRange else { return [] }
            let origin = textView.textContainerOrigin
            let ns = textView.string as NSString
            let first = content.offset(from: content.documentRange.location, to: viewport.location)
            let last = content.offset(from: content.documentRange.location, to: viewport.endLocation)
            var marks: [PlanFoldGutter.Mark] = []
            for heading in headings where heading.body.length > 0 && heading.line.location >= first && heading.line.location <= last {
                guard let at = content.location(content.documentRange.location, offsetBy: heading.line.location),
                      let fragment = layout.textLayoutFragment(for: at), let line = fragment.textLineFragments.first,
                      let final = fragment.textLineFragments.last else { continue }
                let frame = fragment.layoutFragmentFrame
                let bounds = line.typographicBounds.offsetBy(dx: frame.minX + origin.x, dy: frame.minY + origin.y)
                let end = frame.minX + origin.x + final.typographicBounds.minX + final.typographicBounds.width
                let folded = foldStore.folds.isFolded(heading.key)
                marks.append(.init(key: heading.key, line: bounds, textEnd: end, folded: folded,
                                   lines: folded ? PlanOutline.lineCount(heading.body, in: ns) : 0))
            }
            return marks
        }

        // MARK: Editing

        func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                         range editedRange: NSRange, changeInLength delta: Int) {
            guard editedMask.contains(.editedCharacters) else { return }
            editCount += 1
            pendingEdit = (editedRange, delta)
            passEdits.append(TextEdit(range: editedRange, delta: delta))
        }

        func textDidBeginEditing(_ notification: Notification) {
            session.editing = true
        }

        func textDidChange(_ notification: Notification) {
            guard let textView, let storage = textView.textStorage else { return }
            session.editing = true
            session.type(textView.string, at: Date())
            parent.onText?(textView.string)
            // Marked text (an input method mid-composition) is restyled once it is committed.
            if !textView.hasMarkedText() {
                let single = editCount == 1 ? pendingEdit : nil
                let fresh = single.map { MarkdownStyler.blocks(textView.string, after: blocks, edited: $0.range, delta: $0.delta) }
                    ?? MarkdownStyler.blocks(textView.string)
                let next = textView.isFocused ? MarkdownStyler.blockIndex(at: textView.selectedRange().location, in: fresh)
                    .flatMap { fresh[$0].kind == .table ? nil : $0 } : nil
                if let edit = single {
                    let changed = MarkdownStyler.changedBlocks(old: blocks, new: fresh, edited: edit.range, delta: edit.delta)
                    blocks = fresh
                    // Moved with the text in this same pass: left at the old ranges they would match no
                    // block, and the proposal would show its source until the async refresh.
                    proposals = PlanProposal.moved(proposals, by: TextEdit(range: edit.range, delta: edit.delta))
                    let layered = diffEditLayer(base: layerBase, text: textView.string,
                                                shift: (edit.range.location + max(edit.range.length - edit.delta, 0), edit.delta),
                                                edit: TextEdit(range: edit.range, delta: edit.delta))
                    style(storage, indices: changed + layered + [revealed, next].compactMap { $0 }, reveal: next)
                } else {
                    blocks = fresh
                    // Left at the old ranges, the proposals would show their source for a turn.
                    proposals = PlanProposal.moved(proposals, by: passEdits)
                    diffEditLayer(base: layerBase, text: textView.string)
                    style(storage, indices: nil, reveal: next)
                }
                revealed = next
                pendingEdit = nil
                editCount = 0
                passEdits = []
                foldsFollowEdit()
                if let edit = single, let memory = scrolling.memory, let anchor = memory.anchor {
                    memory.anchor = anchor.shifted(by: TextEdit(range: edit.range, delta: edit.delta))
                }
                scrollTick()
            }
            MainActor.assumeIsolated { notesBridge.textChanged() }
            if parent.commitsEachKeystroke, !textView.hasMarkedText(), let text = session.flush() {
                timer?.invalidate()
                commit(text)
            } else {
                scheduleIdleCommit()
            }
        }

        func textDidEndEditing(_ notification: Notification) {
            timer?.invalidate()
            if let text = session.endEditing() { commit(text) }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            // The caret or a Find match landed in a folded section: it opens, rather than the
            // selection sitting in text nobody can see. Not mid-edit: the hidden ranges are the
            // text's before the keystroke until `textDidChange` moves them, and the caret after
            // text typed at a folded heading's end read as inside its old body.
            if editCount == 0, let textView { unfold(containing: textView.selectedRange()) }
            MainActor.assumeIsolated { notesBridge.selectionChanged() }
            rememberCaret()
            // Mid-edit selection changes arrive before `textDidChange` re-parses; that pass
            // restyles the caret block itself.
            guard editCount == 0, let storage = textView?.textStorage else { return }
            let next = caretBlock()
            guard next != revealed else { return }
            style(storage, indices: [revealed, next].compactMap { $0 }, reveal: next)
            revealed = next
        }

        private func scheduleIdleCommit() {
            timer?.invalidate()
            let timer = Timer(timeInterval: EditPolicy.idle, repeats: false) { [weak self] _ in
                self?.idleFired(now: Date())
            }
            // `.common`, so a commit still lands while the human is scrolling.
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }

        /// The idle window elapsed. An input method mid-composition (marked text) waits another
        /// window: committing now would send a half-composed character as the plan.
        func idleFired(now: Date) {
            if textView?.hasMarkedText() == true { return scheduleIdleCommit() }
            if let text = session.commitIfIdle(now: now) { commit(text) }
        }
    }
}

/// The text view, with the "A new round landed" banner above it. The banner lives here rather
/// than in SwiftUI because only the coordinator knows whether a head was held back — a SwiftUI
/// banner keyed on `incoming` alone would flash for one frame on every head the view takes at once.
///
/// **No scroll view of its own.** The plan is part of the detail pane's document: the text view
/// is as tall as its text, this view as tall as the banner and the text together
/// (`contentHeight`), and the pane's one scroll view scrolls all of it. A box scrolling inside a
/// scrolling page was two scrollers for one text — a wheel over the plan scrolled the box, and
/// the page only once the box hit its end. What an inner scroll view used to do for the text is
/// now done against the pane's:
/// - **Height.** The text view sizes itself to TextKit 2's `usageBoundsForTextContainer` (it is
///   vertically resizable). That is an estimate below the laid-out part, so after a load or a
///   re-wrap the whole plan is laid out once, in slices off the keystroke path
///   (`PlanNSTextView.layOutWholePlan`), and the height is exact; a keystroke never lays out the
///   whole plan. This view passes the height on to SwiftUI (`sizeThatFits`) — only a change of a
///   point or more, once a runloop turn (`heightChanged`), since each one relays out the pane.
/// - **Viewport.** TextKit 2 lays out only what the text view's `visibleRect` shows, which AppKit
///   clips through every enclosing clip view, so the pane's scroll bounds it and a scroll of the
///   pane re-lays it on the next display — measured (`PlanEditorOneScrollTests`), so nothing
///   here follows the pane's clip view for it. The notes' bands already do, for their own
///   redraw (`PlanNotesBridge.observeScrolls`).
/// - **Caret.** AppKit's reveal scrolls only the text view's own clip view, which it no longer
///   has, so `PlanNSTextView.scrollRangeToVisible` reveals through the page.
final class PlanEditorContainer: NSView {
    let textView = PlanNSTextView(usingTextLayoutManager: true)
    /// The edit layer's drawing (every paragraph an `EditLayerFragment`) and its hover Revert.
    let editLayout = EditLayerLayout()
    let revert = EditRevertButton()
    /// In the text view's gutter; it follows the text on its own (`ChurnLaneView.attach`) and
    /// hides itself when there is nothing to mark.
    let churnLane = ChurnLaneView()
    private let banner: NSHostingView<IncomingBanner>

    /// The shortest the text runs, so an empty or two-line plan is still a place to type into
    /// rather than a sliver — the height the boxed editor had as its minimum.
    static let minimumTextHeight: CGFloat = 240
    /// A compact editor's floor: one line and its insets, so an empty draft is no taller than its caret.
    static let compactMinimumTextHeight: CGFloat = 28

    /// See `PlanTextView.compact`.
    var compact = false {
        didSet {
            guard compact != oldValue else { return }
            textView.compact = compact
            textView.minSize = NSSize(width: 0, height: minimumHeight)
            heightChanged()
        }
    }
    private var minimumHeight: CGFloat { compact ? Self.compactMinimumTextHeight : Self.minimumTextHeight }
    static let bannerGap: CGFloat = 6

    /// The height last handed to SwiftUI, and whether a hand-over is already queued this turn.
    private(set) var publishedHeight: CGFloat = 0
    private var heightQueued = false
    /// How many heights have been handed to SwiftUI — for tests of the coalescing.
    private(set) var heightPublishes = 0
    private var observers: [NSObjectProtocol] = []

    override var isFlipped: Bool { true }

    /// The banner names an accepted edit rather than a new round (N4).
    var bannerAccept = false {
        didSet {
            guard bannerAccept != oldValue else { return }
            banner.rootView = IncomingBanner(onShow: banner.rootView.onShow, accept: bannerAccept)
        }
    }

    var bannerVisible: Bool {
        get { !banner.isHidden }
        set {
            guard newValue == banner.isHidden else { return }
            banner.isHidden = !newValue
            needsLayout = true
            heightChanged()
        }
    }

    init(onShow: @escaping () -> Void) {
        banner = NSHostingView(rootView: IncomingBanner(onShow: onShow))
        super.init(frame: .zero)
        textView.isRichText = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        // Markdown is plain text: smart quotes and dashes would silently rewrite the plan.
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        // The styler tints links itself and the underline is the ⌘-hover cue; AppKit's default
        // link look (blue, underlined, a pointing hand on plain hover) would say "click me" in
        // an editor where a plain click places the caret.
        textView.linkTextAttributes = [:]
        // The gutter lanes sit left of the text (`PlanGutter`, and `textContainerOrigin`
        // below); the inset is half the two margins, since the text view splits it evenly.
        textView.textContainerInset = NSSize(width: (PlanGutter.width(churn: false) + 8) / 2, height: 8)
        textView.textLayoutManager?.delegate = editLayout
        revert.textView = textView
        // Grows to its text (see the type's comment); the width is this view's, set in `layout`.
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.minSize = NSSize(width: 0, height: Self.minimumTextHeight)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.frame.size.height = Self.minimumTextHeight
        // Sized by the text view itself (`PlanNSTextView.fitContainer`), to the pane less the gutter.
        textView.textContainer?.widthTracksTextView = false
        textView.setAccessibilityIdentifier("plan-editor")
        banner.isHidden = true

        // The churn lane lives in the gutter's CHURN column, inside the text view, so it
        // scrolls with the text; the column opens only while the lane has markers.
        churnLane.attach(to: textView)
        churnLane.onShown = { [weak textView] shown in textView?.showsChurn = shown }
        addSubview(banner)
        addSubview(textView)
        textView.postsFrameChangedNotifications = true
        observers = [
            NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: textView,
                                                   queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.heightChanged() }
            },
            NotificationCenter.default.addObserver(forName: NSText.didChangeNotification, object: textView,
                                                   queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.editedAt = CACurrentMediaTime() }
            },
        ]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    /// The banner (when shown) and the text, stacked: what this view needs to show all of it.
    var contentHeight: CGFloat {
        (banner.isHidden ? 0 : banner.fittingSize.height + Self.bannerGap) + max(textView.frame.height, minimumHeight)
    }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: contentHeight) }

    /// Below the text (a composer box taller than its draft, `PlanTextView.filling`) is still
    /// the editor: a click there goes to the text view, which puts the caret at the nearest
    /// character — the end, as in TextEdit — and a drag from there selects. Without it the
    /// click hit this bare container and did nothing.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self && textView.isEditable ? textView : hit
    }

    override func resetCursorRects() {
        if textView.isEditable { addCursorRect(bounds, cursor: .iBeam) }
    }

    override func layout() {
        super.layout()
        var top: CGFloat = 0
        if !banner.isHidden {
            let height = banner.fittingSize.height
            banner.frame = NSRect(x: 0, y: 0, width: bounds.width, height: height)
            top = height + Self.bannerGap
        }
        if textView.frame.origin != NSPoint(x: 0, y: top) { textView.setFrameOrigin(NSPoint(x: 0, y: top)) }
        // Width only: the height is the text's own. A width change re-wraps it, and the text
        // view's resize to the new usage bounds comes back through `heightChanged`.
        if textView.frame.width != bounds.width { textView.setFrameSize(NSSize(width: bounds.width, height: textView.frame.height)) }
    }

    /// The text's height moved (it grew or shrank a line, re-wrapped, or its estimate firmed up
    /// as layout reached further down): hand SwiftUI the new height, at most once a runloop turn
    /// and only for a change of a point or more. Every hand-over relays out the pane, and a burst
    /// of estimate refinements while scrolling or a paste would otherwise each pay for one.
    func heightChanged() {
        guard !heightQueued, abs(contentHeight - publishedHeight) >= 1 else { return }
        heightQueued = true
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated { self?.publishHeight() }
        }
    }

    private func publishHeight() {
        heightQueued = false
        let height = contentHeight
        guard abs(height - publishedHeight) >= 1 else { return }
        // Grown by typing: the keystroke's own reveal ran while the page was still the old
        // height, so a new last line sat below the page's end, out of reach — until the page
        // has grown (`setFrameSize`), when the caret is revealed again. Only just after an edit:
        // an estimate firming up while the human scrolls must not yank the page to the caret.
        revealPending = height > publishedHeight && CACurrentMediaTime() - editedAt < Self.revealWindow
        publishedHeight = height
        heightPublishes += 1
        invalidateIntrinsicContentSize()
        // TextKit 2's viewport layers keep the height the text view had at its first layout
        // (measured: 240 pt under a 314 pt view), so a text view that grew and was not
        // scrolled — the composer's, which stands on its own — left its new last lines
        // undrawn, and its scrolled-to lines blank.
        textView.needsLayout = true
        textView.layoutSubtreeIfNeeded()
    }

    /// When the text last changed, and how long after it a growth still counts as the edit's.
    private var editedAt: CFTimeInterval = -.infinity
    private static let revealWindow: CFTimeInterval = 0.5
    private var revealPending = false

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard revealPending, newSize.height >= publishedHeight - 0.5 else { return }
        revealPending = false
        // Next turn: the page's own frame may be set after this view's in the same pass.
        DispatchQueue.main.async { [weak textView] in
            guard let textView, textView.window?.firstResponder === textView else { return }
            textView.scrollRangeToVisible(textView.selectedRange())
        }
    }
}

/// Reports focus changes, which `NSTextViewDelegate` doesn't: `textDidBeginEditing` waits for
/// the first keystroke, so the caret block's syntax would stay hidden on a click and linger
/// after focus left. `isFocused` is settable so a test can stub focus on a detached view.
class PlanNSTextView: NSTextView {
    var isFocused = false
    var onFocusChange: (() -> Void)?
    /// The range Find last showed its indicator for: the one selection an unfocused plan reveals a
    /// hidden visual block for. Cleared when the plan takes focus.
    private(set) var findMatch: NSRange?
    var onFindMatch: (() -> Void)?
    /// How many times the system's find indicator was shown (tests check it comes after the reveal).
    private(set) var indicatorShows = 0

    override func showFindIndicator(for charRange: NSRange) {
        // Reveal first: the block's source must be laid out before the indicator is placed on it.
        findMatch = charRange
        onFindMatch?()
        if let layout = textLayoutManager, let content = textContentStorage,
           let start = content.location(content.documentRange.location, offsetBy: charRange.location),
           let end = content.location(start, offsetBy: charRange.length), let range = NSTextRange(location: start, end: end) {
            layout.ensureLayout(for: range)
        }
        super.showFindIndicator(for: charRange)
        indicatorShows += 1
    }
    /// Find closing forgets its match, so the block it revealed hides again.
    override func performTextFinderAction(_ sender: Any?) {
        super.performTextFinderAction(sender)
        if (sender as? NSValidatedUserInterfaceItem)?.tag == NSTextFinder.Action.hideFindInterface.rawValue, findMatch != nil {
            findMatch = nil
            onFindMatch?()
        }
    }

    /// The text container took a new width: what the tables are laid out in.
    var onContainerWidth: (() -> Void)?
    /// How much of the page's top edge something is drawn over — the pinned control bar and
    /// board. A caret there is "visible" to AppKit and hidden from the human, so a reveal keeps
    /// this much room above it (`scrollRangeToVisible`).
    var obscuredTop: CGFloat = 0
    /// The pointer over the text (view coordinates), nil when it leaves — the edit layer's
    /// hover Revert.
    var onHover: ((NSPoint?) -> Void)?
    private var hoverArea: NSTrackingArea?
    /// A click at a point (view coordinates): true when it hit a fold chevron or pill and was
    /// handled, so the text doesn't also take it as a caret placement.
    var onFoldClick: ((NSPoint) -> Bool)?
    /// Whether a point (view coordinates) is on a fold chevron or a folded section's pill: a
    /// control, so the pointer is the arrow there, not the text's I-beam.
    var isOverFoldControl: ((NSPoint) -> Bool)?
    /// The pointer was last on a fold control (`isOverFoldControl`); `cursorUpdate` keeps the
    /// arrow there, since the text's I-beam cursor rect covers the whole view.
    private(set) var pointerOnFoldControl = false
    /// ⌥⌘← (true, fold) / ⌥⌘→ (false, open) on the caret's section; true when handled.
    var onFoldKey: ((Bool) -> Bool)?
    /// A range as far as the page shows it — inside a folded section, its heading
    /// (`Coordinator.visibleProxy`). The notes rail places a card by this.
    var visibleProxy: ((NSRange) -> NSRange)?
    /// The plan's headings — the VoiceOver rotor.
    var outline: (() -> [PlanHeading])?
    /// The page scrolled (any enclosing clip view): what is drawn against the viewport follows.
    var onScroll: (() -> Void)?
    /// The view reached a window (true) or is about to leave it (false) — while its layout and
    /// first responder are still its own, which is when the reading position is saved.
    var onWindowChange: ((Bool) -> Void)?
    private var scrollObservers: [NSObjectProtocol] = []
    private var observedClips: [ObjectIdentifier] = []

    /// The text starts after the gutter lanes: the margin is all on the leading side, where
    /// an even `textContainerInset` would split it.
    override var textContainerOrigin: NSPoint {
        NSPoint(x: gutterWidth, y: super.textContainerOrigin.y)
    }

    var compact = false {
        didSet {
            guard compact != oldValue else { return }
            textContainerInset = NSSize(width: gutterWidth / 2 + (compact ? 0 : 4), height: compact ? 4 : 8)
            fitContainer()
            needsDisplay = true
        }
    }

    private var gutterWidth: CGFloat { compact ? 0 : PlanGutter.width(churn: showsChurn) }

    /// Whether the gutter's CHURN column is open (`ChurnLaneView` has markers): the text moves
    /// over for it, and the container narrows to match so lines rewrap rather than clip.
    var showsChurn = false {
        didSet {
            guard showsChurn != oldValue else { return }
            textContainerInset = NSSize(width: gutterWidth / 2 + (compact ? 0 : 4), height: textContainerInset.height)
            fitContainer()
            needsDisplay = true
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fitContainer()
        // The chevrons and the outline cue span the text view.
        onScroll?()
    }

    /// The container at the pane's width less the gutter lanes and the trailing margin
    /// (`PlanGutter.textWidth`): the plan wraps to the pane and reflows as it is resized.
    ///
    /// A resize tick costs only the lines on screen: the new width takes at once, TextKit 2
    /// re-lays the viewport on the next display, and the whole-plan pass (`layOutWholePlan`)
    /// only restarts — a tick bumps its generation, so any number of ticks in a turn leave one
    /// pass, and its slices run in `.default` mode, which a live resize (event tracking) holds
    /// off until the drag ends. Measured in `PlanEditorKeystrokeTests.testResizeReflowIsUnderAFrame`.
    private func fitContainer() {
        guard let container = textContainer else { return }
        let width = compact ? max(0, frame.width) : PlanGutter.textWidth(viewWidth: frame.width, churn: showsChurn)
        guard container.size.width != width else { return }
        container.size = NSSize(width: width, height: container.size.height)
        onContainerWidth?()
        // Every line re-wraps: the height is an estimate again until it is all laid out.
        layOutWholePlan()
    }

    // MARK: Whole-plan layout

    /// The plan is part of the page, so its height is the page's end. TextKit 2 knows it
    /// exactly only for what it has laid out — the rest is an estimate, which ran short for
    /// wrapped paragraphs: the page's end moved down as the human read, six scrolls to the
    /// bottom before it stayed put. So after a load or a re-wrap the whole plan is laid out
    /// once, off the keystroke path: from the next runloop turn, in slices of
    /// `fullLayoutSlice`, a newer load or width starting it over. Typing keeps TextKit 2's
    /// incremental layout: an edit changes the height only by what its paragraph changed.
    private var fullLayoutGeneration = 0
    /// Where the pass has reached, nil when none is running.
    private var fullLayoutNext: NSTextLocation?
    /// Main-thread time the last completed pass took, all slices together, and in how many.
    private(set) var lastFullLayout: (time: Duration, slices: Int)?
    private var fullLayoutSpent: (time: Duration, slices: Int) = (.zero, 0)
    /// Under a frame at 60 Hz, so a slice never costs the human a frame of scrolling.
    static var fullLayoutSlice: Duration = .milliseconds(8)

    /// Passes run to the end — for tests of the coalescing.
    private(set) var fullLayoutPasses = 0
    /// Whether a pass is still running — for tests.
    var layingOutWholePlan: Bool { fullLayoutNext != nil }

    func layOutWholePlan() {
        guard let content = textLayoutManager?.textContentManager else { return }
        fullLayoutGeneration += 1
        fullLayoutNext = content.documentRange.location
        fullLayoutSpent = (.zero, 0)
        scheduleLayoutSlice(fullLayoutGeneration)
    }

    private func scheduleLayoutSlice(_ generation: Int) {
        // `.default` only: a slice waits out a live scroll (`.eventTracking`) rather than
        // stealing its frames.
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated { self?.layOutSlice(generation) }
        }
    }

    private func layOutSlice(_ generation: Int) {
        guard generation == fullLayoutGeneration, let start = fullLayoutNext, let layout = textLayoutManager else { return }
        let clock = ContinuousClock()
        let began = clock.now
        var next: NSTextLocation?
        layout.enumerateTextLayoutFragments(from: start, options: [.ensuresLayout]) { fragment in
            guard clock.now - began < Self.fullLayoutSlice else {
                next = fragment.rangeInElement.endLocation
                return false
            }
            return true
        }
        fullLayoutSpent = (fullLayoutSpent.time + (clock.now - began), fullLayoutSpent.slices + 1)
        fullLayoutNext = next
        guard next == nil else { return scheduleLayoutSlice(generation) }
        lastFullLayout = fullLayoutSpent
        fullLayoutPasses += 1
        // The frame takes the now-exact usage bounds at once; the container passes it on.
        // Not `sizeToFit()`: measured, it left the frame at the estimate until a later layout.
        let height = max(minSize.height, layout.usageBoundsForTextContainer.height + 2 * textContainerInset.height)
        if abs(height - frame.height) >= 0.5 { setFrameSize(NSSize(width: frame.width, height: height)) }
        // Estimates above a visual block firmed up: its band may have moved.
        visualBlocks.setNeedsRefresh()
    }

    /// An edit made while a pass was running may have replaced the text it was walking:
    /// start over (what is laid out stays laid out, so the restart is quick).
    override func didChangeText() {
        super.didChangeText()
        if fullLayoutNext != nil { layOutWholePlan() }
        // The underlined link's range is the text's before the edit.
        if hoveredLink != nil { updateLinkHover(at: nil, command: false) }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, window != nil { onWindowChange?(false) }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeScrolls()
        if window != nil { onWindowChange?(true) }
        if window == nil { stopWatchingModifiers() }
    }

    /// Every clip view the page scrolls this view in — observed on exactly those, re-subscribed
    /// when the chain changes (as `PlanNotesBridge.observeScrolls`).
    private func observeScrolls() {
        let clips = PlanNotesBridge.enclosingClips(of: self)
        let ids = clips.map(ObjectIdentifier.init)
        guard ids != observedClips else { return }
        scrollObservers.forEach(NotificationCenter.default.removeObserver)
        observedClips = ids
        scrollObservers = clips.map { clip in
            clip.postsBoundsChangedNotifications = true
            return NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.onScroll?() }
            }
        }
    }

    deinit {
        scrollObservers.forEach(NotificationCenter.default.removeObserver)
        if let flagsMonitor { NSEvent.removeMonitor(flagsMonitor) }
    }

    // MARK: VoiceOver

    /// The plan's outline for VoiceOver: a Headings rotor that steps through the sections and
    /// lands the caret on each — the outline cue's content, reachable without the pointer. A
    /// folded section's heading is still listed; landing inside it is a selection change,
    /// which opens it.
    override func accessibilityCustomRotors() -> [NSAccessibilityCustomRotor] {
        [NSAccessibilityCustomRotor(rotorType: .heading, itemSearchDelegate: headingRotor)]
    }

    private lazy var headingRotor = HeadingRotor(view: self)

    final class HeadingRotor: NSObject, NSAccessibilityCustomRotorItemSearchDelegate {
        weak var view: PlanNSTextView?
        init(view: PlanNSTextView) { self.view = view }

        func rotor(_ rotor: NSAccessibilityCustomRotor,
                   resultFor search: NSAccessibilityCustomRotor.SearchParameters) -> NSAccessibilityCustomRotor.ItemResult? {
            guard let view, let headings = view.outline?(), !headings.isEmpty else { return nil }
            let from = search.currentItem?.targetRange.location ?? (search.searchDirection == .next ? -1 : Int.max)
            let pick = search.searchDirection == .next
                ? headings.first { $0.line.location > from }
                : headings.last { $0.line.location < from }
            guard let heading = pick else { return nil }
            let item = NSAccessibilityCustomRotor.ItemResult(targetElement: view)
            item.targetRange = heading.line
            item.customLabel = heading.title
            return item
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if onFoldClick?(point) == true { return }
        // ⌘-click on a link opens it; without ⌘ a click on a link is a click in an editor — the
        // caret goes there. Taken before AppKit's, where ⌘-click adds a discontiguous selection.
        if event.modifierFlags.contains(.command), event.clickCount == 1, let link = link(at: point) {
            openLink(link)
            return
        }
        // A click on a table drawn as a grid puts the caret in the cell's text. AppKit would put
        // it at the end of the row's hidden line.
        if tables.mouseDown(event, at: point) { return }
        let before = selectedRange()
        // AppKit calls `clicked(onLink:at:)` for a click from inside this call (its tracking
        // loop), so a link reached while this is set is this click's, however late it runs.
        let outer = mouseDownInDispatch
        mouseDownInDispatch = event
        defer { mouseDownInDispatch = outer }
        super.mouseDown(with: event)
        tables.finishDrag(from: point, selectionBefore: before)
    }

    /// The mouse-down AppKit is dispatching to this view right now, nil outside that call.
    private var mouseDownInDispatch: NSEvent?

    override func mouseDragged(with event: NSEvent) {
        if tables.mouseDragged(event, at: convert(event.locationInWindow, from: nil)) { return }
        super.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        if tables.mouseUp() { return }
        super.mouseUp(with: event)
    }

    /// Where a click at `point` (view coordinates) lands in a table drawn as a grid: the source
    /// offset of the character under it in the cell, nil when it isn't on a grid's cells.
    func tableCaret(at point: NSPoint) -> Int? { tables.hit(at: point)?.offset }

    // MARK: Tables

    /// Editing a table in place — see `PlanTableController`.
    lazy var tables = PlanTableController(view: self)
    /// The visual blocks' views, laid over their hidden source (V-R1).
    lazy var visualBlocks = VisualBlockOverlay(view: self)
    /// The architecture viewers, laid over their hidden `fd-arch` source the same way; refreshed by `visualBlocks.refresh()`.
    lazy var archBlocks = ArchBlockOverlay(view: self)
    lazy var diagramBlocks = DiagramBlockOverlay(view: self)

    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        if let replacementString, !tables.structureEditing, !hasMarkedText() {
            switch tables.resolve(affectedCharRange, replacementString) {
            case .allow: break
            case .veto, .done: return false
            }
        }
        return super.shouldChangeText(in: affectedCharRange, replacementString: replacementString)
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelectingFlag)
        tables.selectionChanged(ranges)
    }

    override func moveLeft(_ sender: Any?) { if !tables.handle(#selector(NSResponder.moveLeft(_:)), extending: false) { super.moveLeft(sender) } }
    override func moveRight(_ sender: Any?) { if !tables.handle(#selector(NSResponder.moveRight(_:)), extending: false) { super.moveRight(sender) } }
    override func moveLeftAndModifySelection(_ sender: Any?) {
        if !tables.handle(#selector(NSResponder.moveLeft(_:)), extending: true) { super.moveLeftAndModifySelection(sender) }
    }
    override func moveRightAndModifySelection(_ sender: Any?) {
        if !tables.handle(#selector(NSResponder.moveRight(_:)), extending: true) { super.moveRightAndModifySelection(sender) }
    }
    override func moveUp(_ sender: Any?) {
        let x = tables.caretX()
        if !tables.handle(#selector(NSResponder.moveUp(_:)), extending: false) {
            super.moveUp(sender)
            tables.entered(atX: x, movingDown: false)
        }
    }
    override func moveDown(_ sender: Any?) {
        let x = tables.caretX()
        if !tables.handle(#selector(NSResponder.moveDown(_:)), extending: false) {
            super.moveDown(sender)
            tables.entered(atX: x, movingDown: true)
        }
    }
    override func moveUpAndModifySelection(_ sender: Any?) {
        if !tables.handle(#selector(NSResponder.moveUp(_:)), extending: true) { super.moveUpAndModifySelection(sender) }
    }
    override func moveDownAndModifySelection(_ sender: Any?) {
        if !tables.handle(#selector(NSResponder.moveDown(_:)), extending: true) { super.moveDownAndModifySelection(sender) }
    }
    override func insertTab(_ sender: Any?) { if !tables.handle(#selector(NSResponder.insertTab(_:)), extending: false) { super.insertTab(sender) } }
    override func insertBacktab(_ sender: Any?) {
        if !tables.handle(#selector(NSResponder.insertBacktab(_:)), extending: false) { super.insertBacktab(sender) }
    }
    override func insertNewline(_ sender: Any?) {
        if !tables.handle(#selector(NSResponder.insertNewline(_:)), extending: false) { super.insertNewline(sender) }
    }

    /// A cell's menu adds the structure edits — the only way a table's rows and columns change.
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event)
        guard let menu, let found = tables.hit(at: convert(event.locationInWindow, from: nil)) else { return menu }
        let selection = selectedRange()
        if !(selection.length > 0 && NSLocationInRange(found.offset, selection)) { setSelectedRange(NSRange(location: found.offset, length: 0)) }
        tables.addStructureItems(to: menu, at: found)
        return menu
    }

    /// The plan's tables for VoiceOver: rows of cells, beside the text. And its visual blocks: each
    /// is a view laid over its hidden source lines, which a text view does not list on its own, so
    /// without this VoiceOver (and XCUITest) never reaches a block's size or state controls.
    override func accessibilityChildren() -> [Any]? {
        withVisualBlocks((super.accessibilityChildren() ?? []) + tables.accessibilityTables())
    }

    /// `children` plus each visual block view it does not already list, once.
    private func withVisualBlocks(_ children: [Any]) -> [Any] {
        let listed = Set(children.compactMap { ($0 as? NSView).map(ObjectIdentifier.init) })
        return children + subviews.filter { $0 is VisualBlockView && !listed.contains(ObjectIdentifier($0)) }
    }

    /// The accessibility server asks for children by attribute, which a text view answers its own
    /// way, not through `accessibilityChildren()`.
    override func accessibilityAttributeValue(_ attribute: NSAccessibility.Attribute) -> Any? {
        let value = super.accessibilityAttributeValue(attribute)
        guard attribute == .children else { return value }
        return withVisualBlocks(((value as? [Any]) ?? []) + tables.accessibilityTables())
    }

    override func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        if let table = tables.place(at: range.location), let rect = tables.caretRect(at: range.location, in: table), let window {
            actualRange?.pointee = NSRange(location: range.location, length: 0)
            return window.convertToScreen(convert(rect, to: nil))
        }
        return super.firstRect(forCharacterRange: range, actualRange: actualRange)
    }

    /// A selection in one table copies as Markdown (a cell's text, or whole rows as a table).
    override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard let text = tables.copyText() else { return super.writeSelection(to: pboard, types: types) }
        pboard.declareTypes([.string], owner: nil)
        return pboard.setString(text, forType: .string)
    }

    // MARK: Dropped files

    /// Files and folders dropped here are inserted as their paths (`DroppedPaths`), at the drop
    /// point NSTextView already tracks: it shows the insertion caret, selects the point and hands
    /// the pasteboard to `readSelection`. The file type leads, so a Finder drag isn't read as the
    /// name string or an attachment; browser text and URLs carry none and keep their handling.
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        [.fileURL] + super.acceptableDragTypes.filter { $0 != .fileURL }
    }

    override func preferredPasteboardType(from availableTypes: [NSPasteboard.PasteboardType],
                                          restrictedToTypesFrom allowedTypes: [NSPasteboard.PasteboardType]?) -> NSPasteboard.PasteboardType? {
        if availableTypes.contains(.fileURL), allowedTypes?.contains(.fileURL) != false, isEditable { return .fileURL }
        return super.preferredPasteboardType(from: availableTypes, restrictedToTypesFrom: allowedTypes)
    }

    override func dragOperation(for dragInfo: any NSDraggingInfo, type: NSPasteboard.PasteboardType) -> NSDragOperation {
        type == .fileURL ? (isEditable ? .copy : []) : super.dragOperation(for: dragInfo, type: type)
    }

    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == .fileURL else { return super.readSelection(from: pboard, type: type) }
        return insertDroppedFiles(DroppedPaths.fileURLs(on: pboard))
    }

    /// Inserts `urls` as paths over the selection (the drop point): one undo step, through
    /// `insertText` so a table cell takes it as a paste (`shouldChangeText` → `tables.resolve`).
    /// Several items go one per list line when the point is on an empty line, else `, `-separated.
    @discardableResult
    func insertDroppedFiles(_ urls: [URL]) -> Bool {
        guard !urls.isEmpty, isEditable else { return false }
        let range = selectedRange()
        let source = string as NSString
        let line = source.lineRange(for: NSRange(location: min(range.location, source.length), length: 0))
        let onEmptyLine = source.substring(with: line).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        insertText(DroppedPaths.markdown(urls, projectPath: projectPath, onEmptyLine: onEmptyLine), replacementRange: range)
        return true
    }

    // MARK: Links

    /// The link at a character offset, from the Markdown parse (`MarkdownStyler.link(at:in:)`):
    /// its clickable text and its target's source text — set by the coordinator, which owns the
    /// blocks. The target comes from the parse because off the caret block `(url)` is hidden.
    var linkAt: ((Int) -> (range: NSRange, target: String)?)?
    /// What a relative link resolves against — the intake's project directory; nil resolves only
    /// absolute and `~` paths.
    var projectPath: String?
    /// Opens, reveals and beeps; a test hands in one that records instead.
    var linkOpener = PlanLinkOpener()
    /// The link under the pointer while ⌘ is held — underlined (drawn over the text, so the
    /// storage and the undo stack never see it) with the pointing hand and a tip naming where
    /// it goes.
    private(set) var hoveredLink: NSRange?
    /// The ⌘-hover underline's segments (`underline`).
    private(set) var linkUnderlines: [NSView] = []
    /// The tip under a ⌘-hovered link, or the brief "Not found" notice after a ⌘-click.
    private(set) var linkTip: PlanLinkTip?
    /// Modifier changes while the pointer is over the text. `flagsChanged` reaches only the first
    /// responder, and pressing ⌘ over a link in an unfocused plan must underline it too; the
    /// monitor lives only while the pointer is inside, so it costs nothing elsewhere.
    private var flagsMonitor: Any?

    /// Where `target` goes, resolved against the project.
    func resolveLink(_ target: String) -> PlanLinkTarget {
        PlanLinks.resolve(target, projectPath: projectPath, probe: linkOpener.probe)
    }

    /// The link whose text is under `point` (view coordinates) — only over its glyphs, not
    /// anywhere on its line.
    func link(at point: NSPoint) -> (range: NSRange, target: String)? {
        guard let linkAt else { return nil }
        let index = characterIndexForInsertion(at: point)
        for i in [index, index - 1] where i >= 0 {
            guard let link = linkAt(i) else { continue }
            return segmentRects(link.range).contains { $0.insetBy(dx: -1, dy: -2).contains(point) } ? link : nil
        }
        return nil
    }

    /// `range`'s line segments in view coordinates (one per wrapped line).
    func segmentRects(_ range: NSRange) -> [NSRect] {
        guard let layout = textLayoutManager, let textRange = textRange(range) else { return [] }
        var rects: [NSRect] = []
        let origin = textContainerOrigin
        layout.ensureLayout(for: textRange)
        layout.enumerateTextSegments(in: textRange, type: .standard, options: []) { _, frame, _, _ in
            rects.append(frame.offsetBy(dx: origin.x, dy: origin.y))
            return true
        }
        return rects
    }

    private func textRange(_ range: NSRange) -> NSTextRange? {
        guard let content = textLayoutManager?.textContentManager,
              let start = content.location(content.documentRange.location, offsetBy: range.location),
              let end = content.location(start, offsetBy: range.length) else { return nil }
        return NSTextRange(location: start, end: end)
    }

    /// Opens a link as ⌘-click does; a target that isn't there beeps and says so under the link.
    func openLink(_ link: (range: NSRange, target: String)) {
        let done = linkOpener.perform(resolveLink(link.target))
        guard case .missing = done else { return }
        let text = PlanLinks.describe(done)
        showLinkTip(text, under: link.range, transient: true)
        NSAccessibility.post(element: self, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    /// AppKit's link click — a click on a `.link` run, or VoiceOver's press on the AXLink.
    /// A plain click in an editor places the caret, it never navigates; anything else (the
    /// accessibility press has no mouse event) opens the link.
    /// AppKit's click on a link and VoiceOver's press both land here: a click from inside
    /// `-[NSTextView mouseDown:]`, a press from `-[NSAccessibilityElement accessibilityPerformPress]`
    /// on the text's AXLink, which brings no event. What tells them apart is whether this view is
    /// dispatching a mouse-down now, never `NSApp.currentEvent` (the last event the app took, kept
    /// until the next: a press after a plain click finds that click's mouse-up there) and never an
    /// event's age (a click dispatched late is still a click).
    override func clicked(onLink link: Any, at charIndex: Int) {
        linkClicked(at: charIndex, event: mouseDownInDispatch)
    }

    /// `clicked(onLink:at:)` with the event that caused it passed in, for tests.
    func linkClicked(at charIndex: Int, event: NSEvent?) {
        if let event, [.leftMouseDown, .leftMouseUp, .leftMouseDragged].contains(event.type), !event.modifierFlags.contains(.command) {
            setSelectedRange(NSRange(location: characterIndexForInsertion(at: convert(event.locationInWindow, from: nil)), length: 0))
            return
        }
        if let found = linkAt?(charIndex) { openLink(found) }
    }

    /// Follows the pointer and ⌘ over links. Does nothing unless ⌘ is down or a link is already
    /// underlined, so an ordinary mouse move — and every keystroke — costs nothing here.
    func updateLinkHover(at point: NSPoint?, command: Bool) {
        let hit = command ? point.flatMap(link(at:)) : nil
        if hit?.range == hoveredLink {
            if hit != nil { NSCursor.pointingHand.set() }
            return
        }
        underline(hoveredLink, false)
        hoveredLink = hit?.range
        underline(hoveredLink, true)
        if let hit {
            showLinkTip(PlanLinks.describe(resolveLink(hit.target)), under: hit.range, transient: false)
            NSCursor.pointingHand.set()
        } else {
            if linkTip?.transient == false { hideLinkTip() }
            NSCursor.iBeam.set()
        }
    }

    /// A hairline under each of the link's line segments, as subviews. Not a TextKit 2
    /// `.underlineStyle` rendering attribute: measured, it never drew (the attribute was set,
    /// the glyphs stayed bare) — and a storage attribute would be an edit, on the undo stack.
    private func underline(_ range: NSRange?, _ on: Bool) {
        linkUnderlines.forEach { $0.removeFromSuperview() }
        linkUnderlines = []
        guard on, let range else { return }
        linkUnderlines = segmentRects(range).map { rect in
            let line = PlanLinkUnderline(frame: NSRect(x: rect.minX, y: rect.maxY - 2, width: rect.width, height: 1))
            addSubview(line)
            return line
        }
    }

    private func showLinkTip(_ text: String, under range: NSRange, transient: Bool) {
        hideLinkTip()
        guard let line = segmentRects(range).first else { return }
        let tip = PlanLinkTip(text: text, transient: transient)
        let size = tip.fittingSize
        let x = min(max(line.minX, visibleRect.minX + 4), max(visibleRect.minX + 4, visibleRect.maxX - size.width - 4))
        tip.frame = NSRect(x: x, y: line.maxY + 4, width: size.width, height: size.height)
        addSubview(tip)
        linkTip = tip
        guard transient else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self, weak tip] in
            guard let self, let tip, self.linkTip === tip else { return }
            self.hideLinkTip()
        }
    }

    private func hideLinkTip() {
        linkTip?.removeFromSuperview()
        linkTip = nil
    }

    private var pointerInView: NSPoint? {
        guard let window else { return nil }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return visibleRect.contains(point) ? point : nil
    }

    private func watchModifiers() {
        guard flagsMonitor == nil else { return }
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.window === self.window else { return }
                self.updateLinkHover(at: self.pointerInView, command: event.modifierFlags.contains(.command))
            }
            return event
        }
    }

    private func stopWatchingModifiers() {
        if let flagsMonitor { NSEvent.removeMonitor(flagsMonitor) }
        flagsMonitor = nil
        updateLinkHover(at: nil, command: false)
    }

    override func cursorUpdate(with event: NSEvent) {
        if hoveredLink != nil { return NSCursor.pointingHand.set() }
        if pointerOnFoldControl { return NSCursor.arrow.set() }
        super.cursorUpdate(with: event)
    }

    /// ⌥⌘← folds the caret's section and ⌥⌘→ opens it — only while this view has focus. No
    /// menu item uses the chord, and Ghostty's own ⌥⌘← (goto_split) only acts in a focused
    /// terminal surface (`SurfaceView.performKeyEquivalent` returns early unfocused).
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function])
        if window?.firstResponder === self, mods == [.command, .option], let key = event.specialKey,
           key == .leftArrow || key == .rightArrow, onFoldKey?(key == .leftArrow) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if hoverArea == nil {
            let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            hoverArea = area
        }
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let point = convert(event.locationInWindow, from: nil)
        // After `onHover`, which shows the line's chevron, so the test sees the chevron that's drawn.
        onHover?(point)
        pointerOnFoldControl = isOverFoldControl?(point) ?? false
        watchModifiers()
        let command = event.modifierFlags.contains(.command)
        if command || hoveredLink != nil { updateLinkHover(at: point, command: command) }
        if pointerOnFoldControl, hoveredLink == nil { NSCursor.arrow.set() }
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if event.trackingArea === hoverArea { watchModifiers() }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        guard event.trackingArea === hoverArea else { return }
        pointerOnFoldControl = false
        onHover?(nil)
        stopWatchingModifiers()
    }

    /// The delegate's `undoManager(for:)` first. Measured: a plain `NSTextView` never
    /// consulted it (its `undoManager` came back nil in a window), so without this ⌘Z and
    /// typing fell through to whatever stack the responder chain found — one that outlives a
    /// load.
    override var undoManager: UndoManager? {
        delegate?.undoManager?(for: self) ?? super.undoManager
    }

    /// Typing, moving the caret and Find all reveal through here. AppKit's own reveal scrolls
    /// only a clip view the text view is the document of — measured: typing at the end of a
    /// plan in the page never moved the page — so the range's first line is revealed here, with
    /// `scrollToVisible`, which walks up to the page's clip view. With `obscuredTop` of room
    /// above it, so typing near the top of the page doesn't go on under the pinned block.
    override func scrollRangeToVisible(_ range: NSRange) {
        super.scrollRangeToVisible(range)
        guard let line = caretRect(at: range.location) else { return }
        scrollToVisible(NSRect(x: line.minX, y: line.minY - obscuredTop, width: max(line.width, 1), height: line.height + obscuredTop))
    }

    /// The insertion point at `location`, in this view's coordinates — laid out on demand, for
    /// that one line. `firstRect(forCharacterRange:)` answers an empty rect for an empty range
    /// on TextKit 2.
    func caretRect(at location: Int) -> NSRect? {
        if let table = tables.place(at: location), let rect = tables.caretRect(at: location, in: table) { return rect }
        guard let layout = textLayoutManager, let content = layout.textContentManager,
              let at = content.location(content.documentRange.location, offsetBy: location) else { return nil }
        let range = NSTextRange(location: at)
        layout.ensureLayout(for: range)
        var caret: CGRect?
        layout.enumerateTextSegments(in: range, type: .selection, options: []) { _, frame, _, _ in
            caret = frame
            return false
        }
        guard let caret else { return nil }
        let origin = textContainerOrigin
        return caret.offsetBy(dx: origin.x, dy: origin.y)
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        isFocused = true
        findMatch = nil
        onFocusChange?()
        tables.focusChanged()
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        isFocused = false
        onFocusChange?()
        tables.focusChanged()
        return true
    }
}

extension EnvironmentValues {
    /// How much of the top of the page (the detail pane's document) is drawn over while it
    /// scrolls — the pinned control bar and board. The editor reveals its caret below it, and
    /// a jump to a change (`PlanJump`) lands under it rather than behind it.
    @Entry var pageObscuredTop: CGFloat = 0
    /// Where the pane shows the plan section being read (`PlanReadingPosition`); nil outside it.
    @Entry var planReading: PlanReadingPosition?
}

/// Review Focus 3's banner: a round landed while the human was typing, so it waits.
struct IncomingBanner: View {
    let onShow: () -> Void
    var accept = false

    static func title(accept: Bool) -> String { accept ? "Accepted edit applied" : "A new round landed" }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.accentColor)
            Text(Self.title(accept: accept)).font(.callout.weight(.semibold))
            Spacer(minLength: 0)
            Button("Show it", action: onShow)
                .accessibilityIdentifier("plan-show-incoming")
        }
        .padding(8)
        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("plan-incoming-banner")
    }
}

/// The plan section's way to act through its editor, rather than around it: an action that
/// changes the text must go through the editor's own change path to be undoable — setting the
/// parent's `text` is a load, and a load empties the undo stack. Held by the parent, filled in
/// by the editor on each update.
@MainActor
final class PlanEditorHandle {
    weak var coordinator: PlanTextView.Coordinator?

    nonisolated init() {}

    /// Every edit back to the agents' plan, as one undoable change ("Revert All Edits").
    func revertAll() { coordinator?.revertAll() }
}

/// A request to take the page to the first change in `section` (a heading line; nil for the
/// first change of the plan). `seq` makes a repeat of the same section a new request, so a
/// second click on a heatmap cell scrolls back there.
struct PlanJump: Equatable {
    var section: String?
    var seq: Int
}
