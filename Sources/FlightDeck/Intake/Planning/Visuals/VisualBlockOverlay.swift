import AppKit
import IntakeKit

/// What the styler leaves on a visual block's hidden source lines (`.planVisual`): which visual,
/// its caption, and the height the lines were held to. One object per block, on every line of it,
/// so the block's lines read back as one run.
final class PlanVisualRef: NSObject {
    let id: String
    let pending: Bool
    let caption: String
    let height: CGFloat
    /// What the human's edits did to the block's lines (spec §7.2). The block is one picture, so
    /// the edit lane marks it as a whole: `EditLayerFragment` draws a bar the block's height.
    let edit: VisualEdit
    init(id: String, pending: Bool, caption: String, height: CGFloat, edit: VisualEdit = []) {
        self.id = id; self.pending = pending; self.caption = caption; self.height = height; self.edit = edit
    }
}

/// Which marks of the edit layer fall inside a visual block's source: some of it added by the human,
/// some of it removed. Both reads as a changed line does, green over red.
struct VisualEdit: OptionSet, Equatable {
    let rawValue: Int
    static let inserted = VisualEdit(rawValue: 1)
    static let removed = VisualEdit(rawValue: 2)

    /// The marks of `edits` that land inside `block` (its source range, newline included as `whole`).
    ///
    /// A removal is the block's when its place is a line of the block other than the first, or
    /// words removed from a line of it. A whole line removed at the first line's start is a line
    /// above the block, which stays that line's ghost; one at `whole`'s end belongs to the next line.
    static func of(_ edits: [EditMark], in block: NSRange, whole: NSRange) -> VisualEdit {
        var out: VisualEdit = []
        for mark in edits {
            switch mark.kind {
            case .inserted:
                if NSIntersectionRange(mark.range, whole).length > 0 { out.insert(.inserted) }
            case .deleted:
                if owns(mark, in: whole) { out.insert(.removed) }
            }
        }
        return out
    }

    /// Whether a deleted mark belongs to the block whose lines are `whole`.
    static func owns(_ mark: EditMark, in whole: NSRange) -> Bool {
        guard mark.kind == .deleted else { return false }
        let at = mark.range.location
        if mark.inline { return at >= whole.location && at < NSMaxRange(whole) }
        return at > whole.location && at < NSMaxRange(whole)
    }
}

/// The edit lane's bar for a whole visual block, on the block's first line (`.planVisualEdit`):
/// `EditLayerFragment` draws it the block's height, since the block's lines are hidden and a bar
/// per line would be a stripe.
final class VisualEditBar: NSObject {
    let edit: VisualEdit
    let height: CGFloat
    init(edit: VisualEdit, height: CGFloat) { self.edit = edit; self.height = height }
}

extension VisualEdit {
    /// Whether a deleted mark falls inside a hidden visual block of `storage` (its ghost text
    /// would stretch the block's lines, so the block's bar says it instead).
    static func owns(_ mark: EditMark, in storage: NSTextStorage) -> Bool {
        guard mark.kind == .deleted, storage.length > 0 else { return false }
        let at = min(mark.range.location, storage.length - 1)
        var whole = NSRange(location: 0, length: 0)
        let all = NSRange(location: 0, length: storage.length)
        // A hidden architecture block owns its marks the same way (its bar says it).
        guard storage.attribute(.planVisual, at: at, longestEffectiveRange: &whole, in: all) != nil
                || storage.attribute(.planArch, at: at, longestEffectiveRange: &whole, in: all) != nil
                || storage.attribute(.planDiagram, at: at, longestEffectiveRange: &whole, in: all) != nil
        else { return false }
        return owns(mark, in: whole)
    }
}

extension NSAttributedString.Key {
    /// A visual block's edit bar (`VisualEditBar`), on its first hidden line only.
    static let planVisualEdit = NSAttributedString.Key("FlightDeck.planVisualEdit")
    /// A visual block's hidden source (`PlanVisualRef`): `VisualBlockOverlay` lays a
    /// `VisualBlockView` over exactly these lines.
    static let planVisual = NSAttributedString.Key("FlightDeck.planVisual")
}

/// Lays a `VisualBlockView` over each visual block in the plan (V-R1, the table pattern).
///
/// The editor has no attachments, so a block is text like any other: the styler hides its source
/// and holds its lines to the block's fixed height (`MarkdownStyler.styleVisual`), and this puts
/// a view in exactly that band, found the way `PlanTableController.bandOrigin` finds a table row.
///
/// **It never paints over text** (Review Focus 2). The view's frame is the band the hidden lines
/// occupy, read back from TextKit after every restyle, scroll and layout pass, never cached
/// across an edit; a block whose lines are not hidden (the caret is in it, so its source shows,
/// or its fence was deleted, or it was never closed) has no `.planVisual` and so no view — the
/// view goes the moment the source shows.
///
/// It also decides which blocks hold a live web view: one on screen asks `VisualLivePool` for
/// one, one that leaves the screen gives it back and shows its picture.
@MainActor
final class VisualBlockOverlay {
    unowned let view: PlanNSTextView

    /// The intake's visuals; nil makes every block a "missing visual" placeholder.
    var store: (any VisualStoreReading)? {
        didSet {
            let identity = store.map(VisualStoreIdentity.of)
            guard identity != storeIdentity else { return }
            storeIdentity = identity
            reload()
        }
    }
    private var storeIdentity: String?
    /// The plan checkpoint shown, for the block states it recorded (spec §7).
    var checkpoint: Int? { didSet { if checkpoint != oldValue { reload() } } }
    /// Off, no block goes live and every block shows its picture: a render's, since a web view's
    /// content is not in its layer and would draw blank.
    var allowsLive = true
    /// The block's actions, each by visual id (wave 2), bound by the notes bridge to the
    /// intake's thread commands. Nil leaves the control disabled or hidden.
    /// - `onMakePrimary`: Compare's "Make primary" — a command; ThreadRunner writes `block.json`.
    /// - `onMakeIt`: "Make it" on a round's suggested visual, by job id.
    /// - `onAnotherView`: "＋ Another view…", the block's thread with a `makeVisual` request filled in.
    /// - `onAsk`: ✦ Ask, the block's thread.
    var onMakePrimary: ((String, Int) -> Void)? { didSet { rewire() } }
    var onMakeIt: ((String, String) -> Void)? { didSet { rewire() } }
    var onAnotherView: ((String) -> Void)? { didSet { rewire() } }
    var onAsk: ((String) -> Void)? { didSet { rewire() } }

    private func rewire() {
        for (key, block) in blocks { wire(block, id: String(key[..<(key.lastIndex(of: "#") ?? key.endIndex)])) }
    }

    private func wire(_ block: VisualBlockView, id: String) {
        block.onMakePrimary = onMakePrimary.map { action in { r in action(id, r) } }
        block.onMakeIt = onMakeIt.map { action in { job in action(id, job) } }
        block.onAnotherView = onAnotherView.map { action in { action(id) } }
        block.onAsk = onAsk.map { action in { action(id) } }
    }

    private var models: [String: VisualBlockModel] = [:]
    /// The views, by `<id>#<n>` (the n-th block of that id in the plan), so typing that moves a
    /// block keeps its view and its live web view.
    private(set) var blocks: [String: VisualBlockView] = [:]
    private var onScreen: Set<ObjectIdentifier> = []
    private var refreshQueued = false

    init(view: PlanNSTextView) {
        self.view = view
        // A job ended, a revision was made, a Make primary landed (A2-3): nothing in the plan's
        // text changes, so the store says so, and the blocks read again.
        changeObserver = NotificationCenter.default.addObserver(forName: .flightDeckVisualsChanged, object: nil, queue: nil) {
            [weak self] note in
            let path = note.object as? String
            MainActor.assumeIsolated { self?.visualsChanged(path) }
        }
    }

    private var changeObserver: NSObjectProtocol?
    deinit { if let changeObserver { NotificationCenter.default.removeObserver(changeObserver) } }

    private func visualsChanged(_ path: String?) {
        guard let store, let path, VisualStoreIdentity.of(store) == path else { return }
        reload()
        onHeightsChanged?()
        refresh()
    }

    // MARK: - Models

    func model(id: String, pending: Bool) -> VisualBlockModel {
        let key = "\(id)|\(pending)"
        if let model = models[key] { return model }
        let model = VisualBlockModel.load(id: id, pending: pending, store: store, checkpoint: checkpoint)
        models[key] = model
        return model
    }

    /// The height the styler holds a block's lines to, at the text's width.
    func height(id: String, pending: Bool) -> CGFloat {
        let model = model(id: id, pending: pending)
        let primary = model.representations.indices.contains(model.primaryIndex) ? model.representations[model.primaryIndex].revision : nil
        return VisualBlockLayout.height(for: model, width: bodyWidth,
                                        renderedAspect: primary.flatMap { drawnAspects["\($0.id.rawValue)|\($0.r)"] })
    }

    /// The live drawings' shapes, by `id|r`, for revisions with no stored snapshot (this session).
    private var drawnAspects: [String: Double] = [:]
    /// Restyles the blocks: a body's height changed (the editor sets it).
    var onHeightsChanged: (() -> Void)?

    /// A block's body width: the text container's, as the block's view is laid in it.
    private var bodyWidth: CGFloat {
        guard let container = view.textContainer, container.size.width < 10_000, container.size.width > 0 else { return 760 }
        return max(0, container.size.width - 2 * container.lineFragmentPadding - 2)
    }

    private func drawn(_ id: VisualID, r: Int, aspect: Double) {
        let key = "\(id.rawValue)|\(r)"
        guard drawnAspects[key].map({ abs($0 - aspect) > 0.01 }) ?? true else { return }
        drawnAspects[key] = aspect
        onHeightsChanged?()
    }

    /// Forget what was read: a new plan was loaded, or the store changed.
    func reload() { models = [:] }

    // MARK: - Placing

    struct Placement: Equatable {
        let key: String
        /// The hidden source, in the text.
        let range: NSRange
        /// Where the view goes, in the text view's coordinates.
        let band: CGRect
    }

    /// Every visual block's hidden source and band, in text order.
    func placements() -> [Placement] {
        guard let storage = view.textStorage, storage.length > 0 else { return [] }
        var out: [Placement] = []
        var counts: [String: Int] = [:]
        storage.enumerateAttribute(.planVisual, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            guard let ref = value as? PlanVisualRef else { return }
            let n = counts[ref.id, default: 0]
            counts[ref.id] = n + 1
            guard let band = band(for: range) else { return }
            out.append(Placement(key: "\(ref.id)#\(n)", range: range, band: band))
        }
        return out
    }

    /// The band `range`'s laid-out lines occupy: from the first line's top to the last line's
    /// bottom, without the spacing kept above and below the block. Nil when its lines are not
    /// laid out as the block's (a folded section hides them).
    func band(for range: NSRange, attribute: NSAttributedString.Key = .planVisual) -> CGRect? {
        guard range.length > 0, let layout = view.textLayoutManager, let content = layout.textContentManager,
              let start = content.location(content.documentRange.location, offsetBy: range.location),
              let end = content.location(content.documentRange.location, offsetBy: NSMaxRange(range) - 1) else { return nil }
        if let whole = NSTextRange(location: start, end: content.location(end, offsetBy: 1) ?? end) { layout.ensureLayout(for: whole) }
        guard let first = layout.textLayoutFragment(for: start), let last = layout.textLayoutFragment(for: end),
              Self.isHidden(first, attribute), Self.isHidden(last, attribute) else { return nil }
        let top = first.layoutFragmentFrame.minY + (first.textLineFragments.first?.typographicBounds.minY ?? 0)
        let bottom = last.layoutFragmentFrame.minY + (last.textLineFragments.last?.typographicBounds.maxY ?? last.layoutFragmentFrame.height)
        let origin = view.textContainerOrigin
        let padding = view.textContainer?.lineFragmentPadding ?? 0
        let width = (view.textContainer?.size.width ?? view.bounds.width) - 2 * padding
        return CGRect(x: origin.x + padding, y: origin.y + top, width: max(0, width), height: max(0, bottom - top))
    }

    private static func isHidden(_ fragment: NSTextLayoutFragment, _ attribute: NSAttributedString.Key) -> Bool {
        guard let paragraph = (fragment.textElement as? NSTextParagraph)?.attributedString, paragraph.length > 0 else { return false }
        return paragraph.attribute(attribute, at: 0, effectiveRange: nil) != nil
    }

    /// On the next turn of the run loop, once, however many scroll ticks and layout passes ask.
    func setNeedsRefresh() {
        guard !refreshQueued else { return }
        refreshQueued = true
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                self?.refreshQueued = false
                self?.refresh()
            }
        }
    }

    /// Puts every block's view in its band now, removes the views of blocks that are gone or
    /// whose source shows, and settles which blocks are live.
    func refresh() {
        // Every caller that moves a visual's view moves an architecture viewer's too.
        view.archBlocks.refresh()
        view.diagramBlocks.refresh()
        guard let storage = view.textStorage else { return }
        var seen = Set<String>()
        var counts: [String: Int] = [:]
        storage.enumerateAttribute(.planVisual, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            guard let ref = value as? PlanVisualRef else { return }
            let n = counts[ref.id, default: 0]
            counts[ref.id] = n + 1
            let key = "\(ref.id)#\(n)"
            guard let band = band(for: range) else { return }
            seen.insert(key)
            let model = model(id: ref.id, pending: ref.pending)
            let block: VisualBlockView
            if let existing = blocks[key] {
                block = existing
                block.store = store
                block.update(model: model, caption: ref.caption)
            } else {
                block = VisualBlockView(model: model, caption: ref.caption, store: store)
                block.onModelStale = { [weak self] in
                    self?.reload()
                    self?.refresh()
                }
                block.onNeedsLive = { [weak self] block in
                    self?.onScreen.remove(ObjectIdentifier(block))
                    self?.updateLiveness()
                }
                wire(block, id: ref.id)
                block.onDrawnAspect = { [weak self] id, r, aspect in self?.drawn(id, r: r, aspect: aspect) }
                view.addSubview(block)
                blocks[key] = block
            }
            if block.frame != band { block.frame = band }
        }
        for (key, block) in blocks where !seen.contains(key) {
            block.goSnapshot()
            block.removeFromSuperview()
            onScreen.remove(ObjectIdentifier(block))
            blocks[key] = nil
        }
        updateLiveness()
    }

    /// Blocks on screen go live (at most `VisualLivePool.limit` across the app), blocks off it go
    /// back to their pictures, and blocks near the screen draw their pictures.
    func updateLiveness() {
        let visible = view.visibleRect
        let near = visible.insetBy(dx: 0, dy: -max(visible.height, 400))
        for block in blocks.values {
            let id = ObjectIdentifier(block)
            let shown = !visible.isEmpty && block.frame.intersects(visible) && view.window != nil
            let wasShown = onScreen.contains(id)
            if shown { onScreen.insert(id) } else { onScreen.remove(id) }
            block.setWantsPictures(!visible.isEmpty && block.frame.intersects(near))
            guard !block.model.representations.isEmpty else { continue }
            if shown, allowsLive, !block.isLive, !block.comparing {
                // A block that was already on screen and lost its web view to a newer one waits
                // for a free slot, rather than taking one back and starting a tug of war.
                if VisualLivePool.shared.hasRoom || !wasShown { VisualLivePool.shared.grant(block) }
            } else if shown, block.isLive {
                VisualLivePool.shared.touch(block)
            } else if !shown, block.isLive {
                block.goSnapshot()
            }
        }
    }

    /// Every view goes back to its picture and leaves the text view (the editor is going away).
    func tearDown() {
        for block in blocks.values { block.goSnapshot(); block.removeFromSuperview() }
        blocks = [:]
        onScreen = []
    }
}

/// The live web views every plan's blocks share: at most `limit` at once, the least recently
/// used going back to its picture when another block needs one (spec §8). A plan with many
/// visuals never runs many web content processes.
@MainActor
final class VisualLivePool {
    static let limit = 3
    static let shared = VisualLivePool()

    private var budget = VisualLiveBudget<ObjectIdentifier>(limit: VisualLivePool.limit)
    private var views: [ObjectIdentifier: WeakBlock] = [:]

    private struct WeakBlock { weak var block: VisualBlockView? }

    /// Web views out of live mode still waiting for their picture to be taken: they hold a web
    /// content process, so they count against the limit (B-M4).
    private(set) var retiring = 0

    var hasRoom: Bool { prune(); return budget.live.count + retiring < Self.limit }
    func beginRetiring() { retiring += 1 }
    func endRetiring() { retiring = max(0, retiring - 1) }
    var liveCount: Int { prune(); return budget.live.count }

    /// `block` goes live; the least recently used block goes back to its picture if the pool was full.
    func grant(_ block: VisualBlockView) {
        prune()
        let id = ObjectIdentifier(block)
        // Views waiting on their picture take slots too: evict down to what is left.
        while budget.live.count + retiring >= Self.limit, !budget.isLive(id), let oldest = budget.live.first {
            budget.release(oldest)
            views[oldest]?.block?.goSnapshot()
            views[oldest] = nil
        }
        guard budget.live.count + retiring < Self.limit || budget.isLive(id) else { return }
        let evicted = budget.use(id)
        views[id] = WeakBlock(block: block)
        if let evicted, let other = views[evicted]?.block {
            other.goSnapshot()
        }
        block.goLive()
        // A block that could not go live (no store, comparing) must not keep the slot.
        if !block.isLive { release(block) }
    }

    /// Marks a live block as just used; a block that is not live is left alone.
    func touch(_ block: VisualBlockView) {
        let id = ObjectIdentifier(block)
        if budget.isLive(id) { budget.use(id) }
    }

    func release(_ block: VisualBlockView) {
        let id = ObjectIdentifier(block)
        budget.release(id)
        views[id] = nil
    }

    /// A block freed without giving its slot back (its editor went away) holds nothing.
    private func prune() {
        for id in budget.live where views[id]?.block == nil {
            budget.release(id)
            views[id] = nil
        }
    }
}
