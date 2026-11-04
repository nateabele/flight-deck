import AppKit
import IntakeKit
import SwiftUI

/// One `fd-visual` block in the plan (spec §8, option B of the approved render): a header, the
/// body with the selected representation, and a filmstrip of every representation underneath.
///
/// - **Header:** the title, a chip with the shown representation's kind (★ when it is the
///   primary), the manifest's **states** and **sizes** as segmented controls, Compare, and Ask
///   when the block has somewhere to send it.
/// - **Body:** the live web view while the block holds one (`VisualLivePool`), otherwise the
///   snapshot: the revision's stored `snapshot@<state>-<size>.png` if its manifest lists one, or a
///   picture `VisualRenderHost` drew in memory.
/// - **Filmstrip:** a thumbnail per representation, ★ on the primary, an amber outline and the
///   reason on an alternate a round proposed, a dashed tile per alternate still to come
///   ("Generating…", "Couldn't make", or a round's suggestion with "Make it"), and
///   "＋ Another view…".
/// - **Placeholder:** a visual not made yet says where its job stands: "Generating…", "Couldn't
///   make this visual" with the reason, or a suggested visual with its cost and "Make it" (wave 2).
/// - **Compare** splits the body two-up, the primary on the left and another on the right with
///   "Make primary", and collapses back on Done. Both panes are pictures: a compare never takes a
///   second live web view.
///
/// The height is fixed by the model (`VisualBlockLayout`), never by what is drawn, because the
/// text below the block is laid out to it. Laid over the block's hidden source by
/// `VisualBlockOverlay` (V-R1).
@MainActor
final class VisualBlockView: NSView {
    private(set) var model: VisualBlockModel
    private(set) var caption: String
    var store: (any VisualStoreReading)?
    /// Make the representation with this revision the primary. Nil disables the button: the
    /// block state's only writer is ThreadRunner (spec §3), which P2a does not reach from here.
    var onMakePrimary: ((Int) -> Void)? { didSet { rebuildBody() } }
    /// Open the block's thread with a `makeVisual` request filled in. Nil disables the tile.
    var onAnotherView: (() -> Void)? { didSet { rebuildFilmstrip() } }
    /// Ask about this visual in its thread. Nil hides the button.
    var onAsk: (() -> Void)? { didSet { rebuildHeader() } }
    /// "Make it" on a round's suggested visual, by job id. Nil disables it.
    var onMakeIt: ((String) -> Void)? { didSet { apply() } }
    /// The live page drew a revision that has no stored snapshot: its shape, width over height,
    /// so the overlay can size the block's body to it (final review B-M1).
    var onDrawnAspect: ((_ id: VisualID, _ r: Int, _ aspect: Double) -> Void)?

    /// The representation in the body (and on the right in Compare).
    private(set) var selected: Int
    private(set) var state: String?
    private(set) var size: String?
    private(set) var comparing = false
    private(set) var isLive = false
    /// What the block's body shows, in words: VoiceOver reads it as the block's value, and a UI
    /// test reads it to know the diagram was drawn ("live, drawn"), not just laid out.
    private(set) var drawState = "picture" { didSet { setAccessibilityValue(drawState) } }
    /// What the live page last said: drawn, or Mermaid's error.
    private(set) var liveStatus: VisualRenderStatus?

    private let header = NSView()
    private let titleField = NSTextField(labelWithString: "")
    private let chip = NSTextField(labelWithString: "")
    private let compareLabel = NSTextField(labelWithString: "")
    private var statesControl: NSSegmentedControl?
    private var sizesControl: NSSegmentedControl?
    private let compareButton = NSButton(title: "Compare", target: nil, action: nil)
    private var askButton: NSButton?
    private let body = NSView()
    private let mainPane = VisualPane()
    private let otherPane = VisualPane()
    private let filmstrip = NSView()
    private var tiles: [VisualTile] = []
    /// The alternates still to come: dashed, with no picture.
    private var jobTiles: [VisualTile] = []
    private let addTile = VisualTile()
    private let placeholder = FlippedBox()
    private var web: VisualWebView?
    /// A comp's live body (P2b): the canvas's attachment view, hosted. Nil while the block shows a picture.
    private var compHost: NSView?
    /// The comp body's mode, state and size, which the header drives.
    let compState = CanvasCompBlockState()
    private var modeControl: NSSegmentedControl?
    /// Web views that left live mode and are waiting for their picture to be taken.
    private var retiring: [VisualWebView] = []

    override var isFlipped: Bool { true }

    init(model: VisualBlockModel, caption: String, store: (any VisualStoreReading)?) {
        self.model = model
        self.caption = caption
        self.store = store
        selected = model.primaryIndex
        super.init(frame: NSRect(x: 0, y: 0, width: 600, height: VisualBlockLayout.height(for: model)))
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 1
        layer?.masksToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("visual-block-\(model.id)")
        [header, body, filmstrip, placeholder].forEach(addSubview)
        header.wantsLayer = true
        titleField.font = .systemFont(ofSize: 14, weight: .semibold)
        titleField.lineBreakMode = .byTruncatingTail
        chip.font = .systemFont(ofSize: 12)
        chip.alignment = .center
        chip.wantsLayer = true
        chip.layer?.cornerRadius = 10
        chip.layer?.borderWidth = 1
        compareLabel.font = .systemFont(ofSize: 12)
        compareLabel.textColor = .secondaryLabelColor
        compareButton.bezelStyle = .rounded
        compareButton.controlSize = .small
        compareButton.target = self
        compareButton.action = #selector(toggleCompare)
        compareButton.setAccessibilityIdentifier("visual-compare")
        [titleField, chip, compareLabel, compareButton].forEach(header.addSubview)
        body.addSubview(mainPane)
        body.addSubview(otherPane)
        otherPane.onMakePrimary = { [weak self] in self?.makePrimary() }
        addTile.isAdd = true
        addTile.onClick = { [weak self] in self?.onAnotherView?() }
        filmstrip.wantsLayer = true
        apply()
        // `didSet` does not run in an initializer: VoiceOver reads the value from the start.
        setAccessibilityValue(drawState)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// A new model or caption (the plan was edited, or a round landed). The selection survives
    /// when the representation it named is still there.
    func update(model: VisualBlockModel, caption: String) {
        guard model != self.model || caption != self.caption else { return }
        let shown = self.model.representations.indices.contains(selected) ? self.model.representations[selected].revision.r : nil
        self.model = model
        self.caption = caption
        selected = shown.flatMap { r in model.representations.firstIndex { $0.revision.r == r } } ?? model.primaryIndex
        if model.representations.count < 2 { comparing = false }
        if isLive { goSnapshot() }
        apply()
    }

    // MARK: - Building

    private func apply() {
        let ready = !model.representations.isEmpty
        header.isHidden = !ready
        body.isHidden = !ready
        filmstrip.isHidden = !model.showsFilmstrip
        placeholder.isHidden = ready
        if ready { rebuildHeader(); rebuildBody(); rebuildFilmstrip() } else { rebuildPlaceholder() }
        setAccessibilityLabel(accessibilitySummary)
        needsLayout = true
        updateColors()
    }

    private var accessibilitySummary: String {
        switch model.content {
        case .missing: "Missing visual \(model.id)"
        case .pending: placeholderLines.0
        case .ready(let reps): "Visual: \(model.title ?? caption), \(reps[selected].label)"
        }
    }

    private var shown: VisualBlockModel.Representation? {
        model.representations.indices.contains(selected) ? model.representations[selected] : nil
    }

    private func rebuildHeader() {
        guard let rep = shown else { return }
        titleField.stringValue = model.title ?? (caption.isEmpty ? model.id : caption)
        chip.stringValue = comparing ? "" : (rep.isPrimary ? "★ " : "") + rep.label
        chip.isHidden = comparing
        compareLabel.stringValue = comparing ? "Comparing 2 of \(model.representations.count)" : ""
        compareLabel.isHidden = !comparing
        compareButton.title = comparing ? "Done" : "Compare"
        compareButton.isHidden = model.representations.count < 2
        statesControl?.removeFromSuperview()
        sizesControl?.removeFromSuperview()
        statesControl = segmented(rep.revision.manifest.states, current: state, action: #selector(stateChosen(_:)), id: "visual-states", label: "State")
        sizesControl = segmented(rep.revision.manifest.sizes, current: size, action: #selector(sizeChosen(_:)), id: "visual-sizes", label: "Size")
        modeControl?.removeFromSuperview()
        modeControl = nil
        if compHost != nil {
            let control = NSSegmentedControl(labels: CanvasAttachmentMode.allModes.map(\.segmentTitle), trackingMode: .selectOne,
                                             target: self, action: #selector(compModeChosen(_:)))
            control.controlSize = .small
            control.selectedSegment = CanvasAttachmentMode.allModes.firstIndex(of: compState.mode) ?? 0
            control.setAccessibilityIdentifier("visual-comp-mode")
            control.setAccessibilityLabel("Comp mode")
            header.addSubview(control)
            modeControl = control
        }
        askButton?.removeFromSuperview()
        askButton = nil
        if onAsk != nil {
            let ask = NSButton(title: "✦ Ask", target: self, action: #selector(askTapped))
            ask.bezelStyle = .rounded
            ask.controlSize = .small
            header.addSubview(ask)
            askButton = ask
        }
        needsLayout = true
    }

    private func segmented(_ names: [String], current: String?, action: Selector, id: String, label: String) -> NSSegmentedControl? {
        guard names.count > 1, !comparing else { return nil }
        let control = NSSegmentedControl(labels: names, trackingMode: .selectOne, target: self, action: action)
        control.controlSize = .small
        control.selectedSegment = current.flatMap { names.firstIndex(of: $0) } ?? 0
        control.setAccessibilityIdentifier(id)
        control.setAccessibilityLabel(label)
        header.addSubview(control)
        return control
    }

    private func rebuildBody() {
        guard let rep = shown else { return }
        let primary = model.representations[model.primaryIndex]
        if comparing {
            let other = selected == model.primaryIndex ? model.representations[(model.primaryIndex + 1) % model.representations.count] : rep
            mainPane.configure(title: "★ " + primary.label, makePrimary: nil)
            otherPane.configure(title: other.label, makePrimary: onMakePrimary == nil ? false : true)
            otherPane.isHidden = false
            picture(primary, into: mainPane)
            picture(other, into: otherPane)
        } else {
            mainPane.configure(title: nil, makePrimary: nil)
            otherPane.isHidden = true
            picture(rep, into: mainPane)
        }
        needsLayout = true
    }

    private func rebuildFilmstrip() {
        tiles.forEach { $0.removeFromSuperview() }
        tiles = []
        jobTiles.forEach { $0.removeFromSuperview() }
        jobTiles = []
        addTile.removeFromSuperview()
        if model.hasStoryboard, let rep = shown { rebuildStoryboard(rep); return }
        guard model.showsFilmstrip else { return }
        for (i, rep) in model.representations.enumerated() {
            let tile = VisualTile()
            tile.label = rep.isPrimary ? "\(rep.label) ★" : rep.label
            tile.reason = rep.proposedByRound ? rep.reason : nil
            tile.proposed = rep.proposedByRound
            tile.isSelected = comparing ? i == otherIndex : i == selected
            tile.onClick = { [weak self] in self?.choose(i) }
            tile.setAccessibilityIdentifier("visual-tile-\(i)")
            filmstrip.addSubview(tile)
            tiles.append(tile)
            picture(rep, thumbnail: tile)
        }
        for job in model.alternateJobs {
            // Two short lines a tile can hold: the kind, then where its job stands; the whole
            // story (the round's reason, the cost, why it failed) is the tile's tooltip.
            let tile = VisualTile()
            tile.isPending = true
            tile.proposed = job.byRound
            let detail: String
            switch job.phase {
            case .generating:
                tile.label = job.label
                tile.reason = "Generating…"
                detail = job.reason ?? job.brief
            case .failed(let why) where job.editParent != nil:
                // The human's edit is kept in the canvas under its staging checkpoint (R2-6).
                tile.label = "\(job.label) · Try again"
                tile.reason = "Couldn't save it"
                detail = why
                tile.onClick = { [weak self] in self?.retryEdit(job.id, parent: job.editParent ?? 0) }
                // Or dismissed: the tile goes and the staging checkpoint stays in the canvas.
                let menu = NSMenu()
                for (title, action) in [("Try again", #selector(editMenuTryAgain(_:))), ("Discard edit", #selector(editMenuDiscard(_:)))] {
                    let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
                    item.target = self
                    item.representedObject = [job.id, String(job.editParent ?? 0)]
                    menu.addItem(item)
                }
                tile.menu = menu
            case .failed(let why):
                tile.label = job.label
                tile.reason = "Couldn't make it"
                detail = why
            case .suggested(let cost):
                tile.label = "\(job.label) · Make it"
                tile.reason = "Suggested" + (VisualBlockModel.costText(cost).map { " · \($0)" } ?? "")
                detail = job.reason ?? job.brief
                tile.onClick = { [weak self] in self?.onMakeIt?(job.id) }
                tile.isEnabled = onMakeIt != nil
            }
            tile.toolTip = [tile.reason, detail].compactMap { $0 }.joined(separator: ": ")
            tile.setAccessibilityIdentifier(job.editParent == nil ? "visual-job-\(job.id)" : "visual-edit-\(job.id)")
            filmstrip.addSubview(tile)
            jobTiles.append(tile)
        }
        addTile.label = "＋ Another view…"
        addTile.isEnabled = onAnotherView != nil
        filmstrip.addSubview(addTile)
        needsLayout = true
    }

    private var otherIndex: Int {
        selected == model.primaryIndex ? (model.primaryIndex + 1) % model.representations.count : selected
    }

    /// What the placeholder says, in two lines: where the visual's job stands when it has one.
    private var placeholderLines: (String, String) {
        let missing = model.content == .missing
        guard let job = model.placeholderJob else {
            return (missing ? "Missing visual · \(model.id)" : "Visual requested · \(model.id)",
                    caption.isEmpty ? (missing ? "No revision of it is on disk." : "It shows here once it is made.") : caption)
        }
        switch job.phase {
        case .generating:
            return ("Generating… · \(job.label)", caption.isEmpty ? job.brief : caption)
        case .failed(let why):
            return ("Couldn't make this visual · \(model.id)", why)
        case .suggested(let cost):
            return ("Suggested visual · \(job.label)" + (VisualBlockModel.costText(cost).map { " · \($0)" } ?? ""),
                    [job.reason ?? (caption.isEmpty ? job.brief : caption), "Nothing is spent until you make it."]
                        .joined(separator: " · "))
        }
    }

    private func rebuildPlaceholder() {
        placeholder.subviews.forEach { $0.removeFromSuperview() }
        let (first, second) = placeholderLines
        let line1 = NSTextField(labelWithString: first)
        line1.font = .systemFont(ofSize: 13, weight: .medium)
        line1.textColor = .secondaryLabelColor
        line1.lineBreakMode = .byTruncatingTail
        let line2 = NSTextField(labelWithString: second)
        line2.font = .systemFont(ofSize: 12)
        line2.textColor = .tertiaryLabelColor
        line2.lineBreakMode = .byTruncatingTail
        if case .failed? = model.placeholderJob?.phase { line1.textColor = .systemRed }
        [line1, line2].forEach(placeholder.addSubview)
        if let job = model.placeholderJob, case .suggested = job.phase {
            let make = NSButton(title: "Make it", target: self, action: #selector(makeItTapped))
            make.bezelStyle = .rounded
            make.controlSize = .small
            make.isEnabled = onMakeIt != nil
            make.setAccessibilityIdentifier("visual-make-it")
            placeholder.addSubview(make)
        }
        placeholder.setAccessibilityIdentifier("visual-placeholder")
        needsLayout = true
    }

    @objc private func makeItTapped() {
        guard let job = model.placeholderJob else { return }
        onMakeIt?(job.id)
    }

    // MARK: - Pictures

    /// The key a revision's picture is stored and cached under, in this block's state and size.
    private func snapshotKey(_ rep: VisualBlockModel.Representation) -> VisualSnapshotKey {
        let m = rep.revision.manifest
        let s = state.flatMap { m.states.contains($0) ? $0 : nil } ?? m.states.first ?? "default"
        let z = size.flatMap { m.sizes.contains($0) ? $0 : nil } ?? m.sizes.first ?? "default"
        return VisualSnapshotKey(state: s, size: z)
    }

    /// Pictures are drawn only once the overlay says the block is near the screen.
    private(set) var wantsPictures = false
    func setWantsPictures(_ wants: Bool) {
        guard wants != wantsPictures else { return }
        wantsPictures = wants
        if wants { rebuildBody(); rebuildFilmstrip() }
    }

    private func picture(_ rep: VisualBlockModel.Representation, into pane: VisualPane) {
        // The live comp fills the body; no picture behind it.
        if pane === mainPane, compHost != nil { return }
        pane.image = (pane === mainPane && !comparing && !hasStored(rep) ? fitted(rep) : nil) ?? storedOrCached(rep)
        // A picture already shown (the live view's fitted capture) stays: a full-size render of
        // the same revision would lay out differently and make the body jump (B-M2).
        guard pane.image == nil else { return }
        pane.message = wantsPictures ? "Drawing…" : nil
        fetch(rep) { [weak pane] image in pane?.image = image; if image == nil { pane?.message = "No picture of this visual yet." } }
    }

    private func picture(_ rep: VisualBlockModel.Representation, thumbnail tile: VisualTile) {
        tile.image = storedOrCached(rep)
        fetch(rep) { [weak tile] image in tile?.image = image }
    }

    private func cacheKey(_ rep: VisualBlockModel.Representation, _ store: any VisualStoreReading, fit: Bool = false) -> VisualSnapshotCache.Key {
        VisualSnapshotCache.Key(store: VisualStoreIdentity.of(store), id: rep.revision.id, r: rep.revision.r, snapshot: snapshotKey(rep), fit: fit)
    }

    /// Whether the revision's manifest lists a stored snapshot for this state and size, which is
    /// then the picture; a live capture only stands in where there is none.
    private func hasStored(_ rep: VisualBlockModel.Representation) -> Bool {
        let name = snapshotKey(rep).fileName
        return rep.revision.manifest.files.contains { $0.path == name }
    }

    /// What the live view last drew, fitted to the body (`goSnapshot`), if it is still held.
    private func fitted(_ rep: VisualBlockModel.Representation) -> NSImage? {
        guard let store else { return nil }
        return VisualSnapshotCache.shared.image(cacheKey(rep, store, fit: true))
    }

    /// The revision's picture: one already decoded or drawn, else its stored snapshot, read through
    /// the store like every other file of the revision. A stored file is decoded once and kept in the
    /// shared cache under its key (V1 review, M6): a block asks for each picture on every redraw
    /// (a scroll tick, a selection, a variant change), on the main thread.
    private func storedOrCached(_ rep: VisualBlockModel.Representation) -> NSImage? {
        guard let store else { return nil }
        let key = cacheKey(rep, store)
        if let image = VisualSnapshotCache.shared.image(key) { return image }
        let name = snapshotKey(rep).fileName
        if rep.revision.manifest.files.contains(where: { $0.path == name }),
           let slice = store.read(rep.revision.id, r: rep.revision.r, name: name, offset: 0, limit: VisualStoreLimits.maxFileBytes),
           let image = NSImage(data: slice.data) {
            VisualSnapshotCache.shared.put(image, for: key)
            return image
        }
        return nil
    }

    private func fetch(_ rep: VisualBlockModel.Representation, done: @escaping (NSImage?) -> Void) {
        guard wantsPictures, let store, storedOrCached(rep) == nil else { return }
        VisualSnapshotCache.shared.fetch(cacheKey(rep, store), store: store, done: done)
    }

    // MARK: - Live

    /// Puts the shown representation in a live web view (`VisualLivePool` decided this block
    /// may have one). Not while comparing: both panes are pictures then.
    func goLive() {
        guard !isLive, !comparing, let rep = shown, let store else { return }
        if VisualRenderer.of(rep.revision.manifest) == .canvas { return goLiveComp(rep, store: store) }
        let web = VisualWebView(store: store, frame: mainPane.contentFrame, fit: true)
        web.onStatus = { [weak self] status in self?.liveStatusChanged(status) }
        mainPane.attach(web.view)
        web.show(rep.revision.id, r: rep.revision.r, state: snapshotKey(rep).state, size: snapshotKey(rep).size)
        self.web = web
        isLive = true
        liveStatus = .loading
        drawState = "live, loading"
    }

    /// Back to the picture. What the live view drew is kept as the picture when there is none
    /// yet, so the block does not go blank as it scrolls away.
    ///
    /// **The web view stays until its picture is taken** (V1 review, M1). `takeSnapshot` is
    /// asynchronous and a view detached in the same turn can hand back a blank image, which then sat
    /// in the cache as the block's picture. The picture is filed under the fitted key: the live view
    /// is scaled to the body, so it is not the full-size render the plain key stands for.
    func goSnapshot() {
        if let host = compHost {
            // A comp's picture is its stored snapshot, which the canvas took; nothing is captured from the live view.
            isLive = false
            drawState = "picture"
            compHost = nil
            compState.mode = .readOnly
            mainPane.detachWeb(host)
            VisualLivePool.shared.release(self)
            rebuildHeader(); rebuildBody()
            return
        }
        guard isLive, let web else { return }
        isLive = false
        drawState = "picture"
        self.web = nil
        VisualLivePool.shared.release(self)
        var key: VisualSnapshotCache.Key?
        if let rep = shown, let store, case .rendered = liveStatus, !hasStored(rep), fitted(rep) == nil { key = cacheKey(rep, store, fit: true) }
        guard let key else {
            retire(web)
            rebuildBody()
            return
        }
        retiring.append(web)
        // It still holds a web content process, so it counts against the live pool until it goes
        // (B-M4), once, whichever of the capture and the timeout comes first, block or no block.
        let pool = VisualLivePool.shared
        pool.beginRetiring()
        let freed = VisualOnce { pool.endRetiring() }
        snapshotter(web) { [weak self] image in
            // A blank or empty capture (a view that had left its window) is not the block's picture.
            if let image, !Self.isBlank(image) { VisualSnapshotCache.shared.put(image, for: key) }
            freed.run()
            guard let self else { return }
            self.retire(web)
            self.rebuildBody()
        }
        // A web view that never answers (the block left its window) must not be kept for ever.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            freed.run()
            self?.retire(web)
        }
        rebuildBody()
    }

    /// Takes the live view's picture; replaceable so a test can hand back a blank one.
    var snapshotter: (VisualWebView, @escaping (NSImage?) -> Void) -> Void = { web, done in
        web.view.takeSnapshot(with: nil) { image, _ in MainActor.assumeIsolated { done(image) } }
    }

    /// True for a picture with nothing in it: no size, or one colour throughout (sampled on a grid).
    static func isBlank(_ image: NSImage) -> Bool {
        guard image.size.width >= 1, image.size.height >= 1,
              let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              rep.pixelsWide > 0, rep.pixelsHigh > 0 else { return true }
        var first: NSColor?
        let stepX = max(1, rep.pixelsWide / 24), stepY = max(1, rep.pixelsHigh / 24)
        for y in stride(from: 0, to: rep.pixelsHigh, by: stepY) {
            for x in stride(from: 0, to: rep.pixelsWide, by: stepX) {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                guard let f = first else { first = c; continue }
                if abs(c.redComponent - f.redComponent) + abs(c.greenComponent - f.greenComponent) + abs(c.blueComponent - f.blueComponent) > 0.02 { return false }
            }
        }
        return true
    }

    /// The picture in the body pane (tests).
    var bodyImage: NSImage? { mainPane.image }

    private func retire(_ web: VisualWebView) {
        retiring.removeAll { $0 === web }
        mainPane.detachWeb(web.view)
        web.stop()
    }

    /// Whether a web view is still attached, live or waiting for its picture to be taken (tests).
    var holdsWebView: Bool { web != nil || !retiring.isEmpty }

    /// The live page's word. The block's accessibility value carries it, which is what VoiceOver
    /// reads: "live, drawn, <size>, <width> pt", or Mermaid's error until the next draw clears it.
    func liveStatusChanged(_ status: VisualRenderStatus) {
        liveStatus = status
        switch status {
        case .loading: drawState = "live, loading"
        case .rendered(let width, _):
            let size = shown.map { snapshotKey($0).size } ?? "default"
            drawState = "live, drawn, \(size), \(Int(width.rounded())) pt"
            if let rep = shown, !hasStored(rep), let aspect = web?.drawnAspect {
                onDrawnAspect?(rep.revision.id, rep.revision.r, aspect)
            }
        case .failed(let message, _): drawState = "live, failed: Mermaid could not draw this diagram: \(message)"
        }
    }

    // MARK: - Comps (P2b)

    /// Mounts the comp read-only at its revision's exact checkpoint, through the canvas. Without the app's canvas (or with
    /// it off) the block keeps the stored picture, which is the canvas's own snapshot.
    private func goLiveComp(_ rep: VisualBlockModel.Representation, store: any VisualStoreReading) {
        guard let engine = CanvasCompHost.engine, CanvasCompHost.enabled(), let artifact = CanvasCompHost.artifact(rep.revision, store: store) else {
            drawState = "picture, comp (Canvas is off)"
            return
        }
        compState.mode = .readOnly
        compState.screen = snapshotKey(rep).state
        compState.viewport = snapshotKey(rep).size
        let body = CanvasCompBlockBody(artifact: artifact, state: compState,
            onSave: { [weak self] saved in
                CanvasCompHost.onEdited?(saved)
                self?.setCompMode(.readOnly)
                self?.watchForEdit(saved)
            },
            onComment: { Task { await CanvasCompHost.mirrorPins(artifact) } })
            .environment(\.canvasAttachmentEngine, engine)
        let host = NSHostingView(rootView: body)
        host.setAccessibilityIdentifier("visual-comp-body")
        // The hosted body is not opaque everywhere (its caption row): the picture must not show through behind it.
        mainPane.image = nil
        mainPane.message = nil
        mainPane.attach(host)
        compHost = host
        isLive = true
        drawState = "live, comp, read only"
        rebuildHeader()
    }

    /// The comp body's mode: read only, the restricted text edit, or comments (D9).
    func setCompMode(_ mode: CanvasAttachmentMode) {
        guard compHost != nil else { return }
        compState.mode = mode
        modeControl?.selectedSegment = CanvasAttachmentMode.allModes.firstIndex(of: mode) ?? 0
        drawState = "live, comp, " + (mode == .readOnly ? "read only" : mode == .edit ? "editing text" : "comments")
        if mode == .annotate, let rep = shown, let store, let artifact = CanvasCompHost.artifact(rep.revision, store: store) {
            Task { await CanvasCompHost.mirrorPins(artifact) }
        }
    }

    @objc private func compModeChosen(_ sender: NSSegmentedControl) {
        guard CanvasAttachmentMode.allModes.indices.contains(sender.selectedSegment) else { return }
        setCompMode(CanvasAttachmentMode.allModes[sender.selectedSegment])
    }

    /// A flow's storyboard: one tile per screen, in step order, each the stored picture of that screen at the block's
    /// size. Choosing a tile shows that screen.
    private func rebuildStoryboard(_ rep: VisualBlockModel.Representation) {
        let manifest = rep.revision.manifest
        let current = snapshotKey(rep)
        for (i, screen) in manifest.states.enumerated() {
            let tile = VisualTile()
            tile.label = "\(i + 1). \(screen)"
            tile.isSelected = screen == current.state
            tile.onClick = { [weak self] in self?.chooseState(screen) }
            tile.setAccessibilityIdentifier("visual-storyboard-\(i)")
            let key = VisualSnapshotKey(state: screen, size: current.size)
            if manifest.files.contains(where: { $0.path == key.fileName }), let store,
               let slice = store.read(rep.revision.id, r: rep.revision.r, name: key.fileName, offset: 0, limit: VisualStoreLimits.maxFileBytes) {
                tile.image = NSImage(data: slice.data)
            }
            filmstrip.addSubview(tile)
            tiles.append(tile)
        }
        needsLayout = true
    }

    /// Shows state `name` (a storyboard tile, or a test).
    func chooseState(_ name: String) {
        guard let rep = shown, rep.revision.manifest.states.contains(name) else { return }
        state = name
        rebuildHeader()
        refreshAfterVariantChange()
        if compHost == nil { rebuildBody() }
    }

    /// Asked to show the model again: a saved edit's revision has landed, or the edit failed.
    var onModelStale: (() -> Void)?
    /// Watches the store after a save until the edit lands: a revision in the block whose manifest
    /// names the edit, whatever number ThreadRunner gave it, never the revision it was made from
    /// (R2-5). A failure recorded after the watch began ends it too, so the block shows it (R2-6).
    func watchForEdit(_ saved: CanvasArtifact, timeout: Duration = .seconds(120), interval: Duration = .milliseconds(500)) {
        guard let id = VisualID(rawValue: model.id) else { return }
        let staged = CanvasArtifact.isStaging(saved.checkpointID, visualID: saved.visualID, parent: saved.revision)
        let job = CanvasCompEditJob(visualID: saved.visualID, revision: saved.revision, staged: staged ? saved.checkpointID : nil)
        let failedAt = { [weak self] () -> Date? in
            (self?.store as? DiskVisualStore).flatMap { ThreadStore(intakeDirectory: $0.intakeDirectory).compEditFailedAt(job) }
        }
        // A failure already recorded (an earlier try of this edit) is not this one's: only a newer one counts.
        let before = failedAt()
        watch(timeout: timeout, interval: interval) { store in
            let landed = store.blockState(id)?.representations.contains { store.revision(id, r: $0.r)?.manifest.job == job.key } == true
            let failed = failedAt().map { at in before.map { at > $0 } ?? true } == true
            return landed || failed
        }
    }

    /// Calls `onModelStale` once `changed` holds, polling the store until the deadline.
    private func watch(timeout: Duration, interval: Duration, _ changed: @escaping @MainActor (any VisualStoreReading) -> Bool) {
        let deadline = ContinuousClock.now + timeout
        Task { @MainActor [weak self] in
            while ContinuousClock.now < deadline {
                guard let self, let store = self.store else { return }
                if changed(store) { self.onModelStale?(); return }
                try? await Task.sleep(for: interval)
            }
        }
    }

    @objc private func editMenuTryAgain(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String], pair.count == 2, let parent = Int(pair[1]) else { return }
        retryEdit(pair[0], parent: parent)
    }

    @objc private func editMenuDiscard(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String], let staged = pair.first else { return }
        discardEdit(staged)
    }

    /// "Discard edit" on a failed edit: ThreadRunner drops its failure, and the block reloads without the
    /// tile once it has. The staging checkpoint stays in the canvas.
    private func discardEdit(_ staged: String) {
        guard let store, let rep = model.representations.first, let artifact = CanvasCompHost.artifact(rep.revision, store: store) else { return }
        CanvasCompHost.onDiscard?(artifact.intakeID, artifact.visualID, staged)
        let job = CanvasCompEditJob(visualID: artifact.visualID, revision: 0, staged: staged)
        watch(timeout: .seconds(120), interval: .milliseconds(500)) { store in
            (store as? DiskVisualStore).map { ThreadStore(intakeDirectory: $0.intakeDirectory).compEditFailedAt(job) == nil } ?? true
        }
    }

    /// Try again on a failed edit (R2-6): the same staging checkpoint, sent against the revision it was made from.
    private func retryEdit(_ staged: String, parent: Int) {
        guard let store, let rep = model.representations.first(where: { $0.revision.r == parent }) ?? model.representations.first,
              var artifact = CanvasCompHost.artifact(rep.revision, store: store) else { return }
        artifact.checkpointID = staged
        artifact.revision = parent
        artifact.createdBy = "you"
        CanvasCompHost.onEdited?(artifact)
        watchForEdit(artifact)
    }

    /// Whether the comp body is mounted (tests).
    var holdsComp: Bool { compHost != nil }

    // MARK: - Actions

    private func choose(_ index: Int) {
        guard model.representations.indices.contains(index) else { return }
        if comparing {
            guard index != model.primaryIndex else { return }
            selected = index
        } else {
            guard index != selected else { return }
            selected = index
            if isLive { goSnapshot() }
        }
        rebuildHeader(); rebuildBody(); rebuildFilmstrip()
        onNeedsLive?(self)
    }

    /// The overlay offers the block a live web view again after something the block did dropped
    /// it (another representation chosen, Compare closed).
    var onNeedsLive: ((VisualBlockView) -> Void)?

    @objc private func toggleCompare() {
        setComparing(!comparing)
    }

    func setComparing(_ on: Bool) {
        guard on != comparing, model.representations.count > 1 else { return }
        if on, isLive { goSnapshot() }
        comparing = on
        if !on, selected != model.primaryIndex, !model.representations.indices.contains(selected) { selected = model.primaryIndex }
        rebuildHeader(); rebuildBody(); rebuildFilmstrip()
        if !on { onNeedsLive?(self) }
    }

    /// Selects representation `index` (the filmstrip's click), for tests and renders.
    func select(_ index: Int) { choose(index) }

    private func makePrimary() {
        guard comparing else { return }
        onMakePrimary?(model.representations[otherIndex].revision.r)
    }

    @objc private func stateChosen(_ sender: NSSegmentedControl) {
        guard let rep = shown, rep.revision.manifest.states.indices.contains(sender.selectedSegment) else { return }
        state = rep.revision.manifest.states[sender.selectedSegment]
        refreshAfterVariantChange()
    }

    @objc private func sizeChosen(_ sender: NSSegmentedControl) {
        guard let rep = shown, rep.revision.manifest.sizes.indices.contains(sender.selectedSegment) else { return }
        size = rep.revision.manifest.sizes[sender.selectedSegment]
        refreshAfterVariantChange()
    }

    private func refreshAfterVariantChange() {
        if compHost != nil, let rep = shown {
            compState.screen = snapshotKey(rep).state
            compState.viewport = snapshotKey(rep).size
            rebuildFilmstrip()
            return
        }
        if isLive, let rep = shown {
            liveStatus = .loading
            drawState = "live, loading"
            web?.show(rep.revision.id, r: rep.revision.r, state: snapshotKey(rep).state, size: snapshotKey(rep).size)
        } else {
            rebuildBody()
        }
        rebuildFilmstrip()
    }

    @objc private func askTapped() { onAsk?() }

    // MARK: - Layout and colour

    override func layout() {
        super.layout()
        let w = bounds.width
        if !placeholder.isHidden {
            placeholder.frame = bounds
            let views = placeholder.subviews
            var textWidth = w - 32
            if views.count == 3 {
                let b = views[2].fittingSize
                views[2].frame = NSRect(x: w - 16 - b.width, y: bounds.midY - b.height / 2, width: b.width, height: b.height)
                textWidth -= b.width + 12
            }
            if views.count >= 2 {
                views[0].frame = NSRect(x: 16, y: bounds.midY - 20, width: textWidth, height: 18)
                views[1].frame = NSRect(x: 16, y: bounds.midY + 2, width: textWidth, height: 16)
            }
            return
        }
        let h = VisualBlockLayout.header
        header.frame = NSRect(x: 0, y: 0, width: w, height: h)
        var right = w - 12
        func placeRight(_ view: NSView?) {
            guard let view, !view.isHidden else { return }
            let size = view.fittingSize
            right -= size.width
            view.frame = NSRect(x: right, y: (h - size.height) / 2, width: size.width, height: size.height)
            right -= 8
        }
        placeRight(askButton)
        placeRight(modeControl)
        placeRight(compareButton)
        placeRight(sizesControl)
        placeRight(statesControl)
        var left: CGFloat = 14
        let title = titleField.fittingSize
        let titleWidth = min(title.width, max(60, right - left - 120))
        titleField.frame = NSRect(x: left, y: (h - title.height) / 2, width: titleWidth, height: title.height)
        left += titleWidth + 10
        if !chip.isHidden {
            let c = chip.fittingSize
            chip.frame = NSRect(x: left, y: (h - c.height - 4) / 2, width: c.width + 18, height: c.height + 4)
        }
        if !compareLabel.isHidden {
            let c = compareLabel.fittingSize
            compareLabel.frame = NSRect(x: left, y: (h - c.height) / 2, width: c.width, height: c.height)
        }
        // Inset a point at the sides, so the block's border still shows beside the white paper.
        body.frame = NSRect(x: 1, y: h, width: w - 2, height: bodyHeight - (filmstrip.isHidden ? 1 : 0))
        let bw = body.frame.width
        if comparing {
            let half = (bw - 14 * 3) / 2
            mainPane.frame = NSRect(x: 13, y: 12, width: half, height: bodyHeight - 24)
            otherPane.frame = NSRect(x: 27 + half, y: 12, width: half, height: bodyHeight - 24)
        } else {
            mainPane.frame = body.bounds
        }
        filmstrip.frame = NSRect(x: 0, y: h + bodyHeight, width: w, height: filmstrip.isHidden ? 0 : VisualBlockLayout.filmstrip)
        // A storyboard has no "＋ Another view…" tile.
        let strip = addTile.superview == nil ? tiles + jobTiles : tiles + jobTiles + [addTile]
        let count = CGFloat(max(1, strip.count))
        let gap: CGFloat = 12
        let tileWidth = min(180, (w - 28 - gap * (count - 1)) / count)
        for (i, tile) in strip.enumerated() {
            tile.frame = NSRect(x: 14 + CGFloat(i) * (tileWidth + gap), y: 12, width: tileWidth, height: VisualBlockLayout.filmstrip - 24)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let ready = !model.representations.isEmpty
            layer?.borderColor = PlanTheme.wash(dark: 0.18, light: 0.16).cgColor
            layer?.backgroundColor = ready ? PlanTheme.wash(dark: 0.03, light: 0.02).cgColor : NSColor.clear.cgColor
            layer?.borderWidth = ready ? 1 : 1.5
            if !ready {
                // Dashed, so a missing visual reads as a hole in the plan and not as a broken card.
                layer?.borderWidth = 0
                placeholder.wantsLayer = true
                let dash = placeholder.layer?.sublayers?.first as? CAShapeLayer ?? CAShapeLayer()
                if dash.superlayer == nil { placeholder.layer?.addSublayer(dash) }
                dash.frame = bounds
                dash.path = CGPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), cornerWidth: 10, cornerHeight: 10, transform: nil)
                dash.fillColor = NSColor.clear.cgColor
                dash.strokeColor = PlanTheme.wash(dark: 0.25, light: 0.22).cgColor
                dash.lineDashPattern = [5, 4]
                dash.lineWidth = 1.5
            }
            header.layer?.backgroundColor = PlanTheme.wash(dark: 0.05, light: 0.04).cgColor
            filmstrip.layer?.backgroundColor = PlanTheme.wash(dark: 0.05, light: 0.04).cgColor
            chip.layer?.borderColor = PlanTheme.wash(dark: 0.3, light: 0.3).cgColor
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if model.representations.isEmpty { updateColors() }
    }

    /// The body's height: what the overlay's frame leaves below the header and above the
    /// filmstrip (the overlay sizes the block from the drawing's shape, B-M1).
    private var bodyHeight: CGFloat {
        max(0, bounds.height - VisualBlockLayout.header - (filmstrip.isHidden ? 0 : VisualBlockLayout.filmstrip))
    }

    // Lines between the header, body and filmstrip.
    override func draw(_ dirtyRect: NSRect) {
        guard !model.representations.isEmpty else { return }
        PlanTheme.wash(dark: 0.14, light: 0.12).setFill()
        NSRect(x: 0, y: VisualBlockLayout.header - 1, width: bounds.width, height: 1).fill()
        if !filmstrip.isHidden { NSRect(x: 0, y: VisualBlockLayout.header + bodyHeight, width: bounds.width, height: 1).fill() }
    }

    // MARK: - For tests

    /// Every picture the block shows is in: the body's (both panes in Compare) and each thumbnail's.
    var picturesReady: Bool {
        guard !model.representations.isEmpty else { return true }
        return mainPane.image != nil && (otherPane.isHidden || otherPane.image != nil) && tiles.allSatisfy { $0.image != nil }
    }

    var testSnapshot: (comparing: Bool, selected: Int, tiles: [String], chip: String, compareTitle: String, placeholder: String?) {
        (comparing, selected, (tiles + jobTiles).map(\.label), chip.stringValue, compareButton.title,
         placeholder.isHidden ? nil : (placeholder.subviews.first as? NSTextField)?.stringValue)
    }

    /// The placeholder's second line and whether it offers Make it (tests).
    var testPlaceholderDetail: (detail: String?, makeIt: Bool) {
        let fields = placeholder.subviews.compactMap { $0 as? NSTextField }
        return (placeholder.isHidden ? nil : fields.dropFirst().first?.stringValue,
                placeholder.subviews.contains { ($0 as? NSButton)?.title == "Make it" })
    }
}

/// An action that runs at most once, from whichever caller gets there first.
@MainActor
final class VisualOnce {
    private var action: (() -> Void)?
    init(_ action: @escaping () -> Void) { self.action = action }
    func run() { action?(); action = nil }
}

/// The body's one picture, or its live web view, on white paper (the page's own colour, so
/// switching between the two does not flash). In Compare it has a small header of its own.
@MainActor
final class VisualPane: NSView {
    var image: NSImage? { didSet { imageView.image = image; messageField.isHidden = image != nil || webView != nil } }
    var message: String? { didSet { messageField.stringValue = message ?? ""; messageField.isHidden = image != nil || message == nil } }
    var onMakePrimary: (() -> Void)?
    /// Where the picture is drawn and how it sits there (tests).
    var pictureFrame: NSRect { imageView.frame }
    var pictureAlignment: NSImageAlignment { imageView.imageAlignment }
    private let imageView = NSImageView()
    private let messageField = NSTextField(labelWithString: "")
    private let titleField = NSTextField(labelWithString: "")
    private let makePrimaryButton = NSButton(title: "Make primary", target: nil, action: nil)
    private var webView: NSView?
    private var titled = false

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.white.cgColor
        layer?.cornerRadius = 0
        imageView.imageScaling = .scaleProportionallyDown
        // Centred and filling the body, as the fitted live page draws: a picture that replaces
        // the live view (or the reverse) does not move (B-M2).
        imageView.imageAlignment = .alignCenter
        messageField.font = .systemFont(ofSize: 12)
        messageField.textColor = NSColor.black.withAlphaComponent(0.45)
        messageField.alignment = .center
        messageField.isHidden = true
        titleField.font = .systemFont(ofSize: 12, weight: .medium)
        titleField.textColor = NSColor.black.withAlphaComponent(0.8)
        makePrimaryButton.bezelStyle = .rounded
        makePrimaryButton.controlSize = .small
        makePrimaryButton.target = self
        makePrimaryButton.action = #selector(makePrimaryTapped)
        makePrimaryButton.setAccessibilityIdentifier("visual-make-primary")
        makePrimaryButton.appearance = NSAppearance(named: .aqua)
        [imageView, messageField, titleField, makePrimaryButton].forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// `title` nil is the plain body; `makePrimary` nil hides the button, false shows it disabled.
    func configure(title: String?, makePrimary: Bool?) {
        titled = title != nil
        titleField.stringValue = title ?? ""
        titleField.isHidden = title == nil
        makePrimaryButton.isHidden = makePrimary == nil
        makePrimaryButton.isEnabled = makePrimary == true
        layer?.cornerRadius = titled ? 8 : 0
        layer?.borderWidth = titled ? 1 : 0
        layer?.borderColor = NSColor.black.withAlphaComponent(0.15).cgColor
        needsLayout = true
    }

    var contentFrame: NSRect {
        let top: CGFloat = titled ? 30 : 0
        return NSRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
    }

    func attach(_ view: NSView) {
        webView?.removeFromSuperview()
        webView = view
        view.frame = contentFrame
        addSubview(view)
        messageField.isHidden = true
    }

    /// Takes `view` out (nil: whichever is there). A view that was replaced by a newer one is
    /// not this pane's any more, and is left to whoever holds it.
    func detachWeb(_ view: NSView? = nil) {
        if let view, view !== webView { view.removeFromSuperview(); return }
        webView?.removeFromSuperview()
        webView = nil
    }

    @objc private func makePrimaryTapped() { onMakePrimary?() }

    override func layout() {
        super.layout()
        if titled {
            titleField.frame = NSRect(x: 10, y: 7, width: bounds.width - 140, height: 16)
            let b = makePrimaryButton.fittingSize
            makePrimaryButton.frame = NSRect(x: bounds.width - b.width - 8, y: (30 - b.height) / 2, width: b.width, height: b.height)
        }
        let content = contentFrame
        imageView.frame = content
        messageField.frame = NSRect(x: 8, y: content.midY - 8, width: bounds.width - 16, height: 16)
        webView?.frame = content
    }

    override func draw(_ dirtyRect: NSRect) {
        guard titled else { return }
        NSColor.black.withAlphaComponent(0.04).setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 30).fill()
        NSColor.black.withAlphaComponent(0.12).setFill()
        NSRect(x: 0, y: 29, width: bounds.width, height: 1).fill()
    }
}

/// A filmstrip thumbnail: the picture, its label, and for an alternate a round proposed, an amber
/// outline and the round's reason.
@MainActor
final class VisualTile: NSView {
    var image: NSImage? { didSet { imageView.image = image } }
    var label = "" { didSet { labelField.stringValue = label; setAccessibilityLabel(label) } }
    var reason: String? { didSet { reasonField.stringValue = reason ?? ""; reasonField.isHidden = reason == nil; toolTip = reason } }
    var proposed = false { didSet { reasonField.textColor = proposed ? .systemOrange : .secondaryLabelColor; needsDisplay = true } }
    var isSelected = false { didSet { needsDisplay = true } }
    var isAdd = false { didSet { imageView.isHidden = isAdd; needsDisplay = true } }
    /// An alternate still to come: dashed like the add tile, no picture, its label and reason.
    var isPending = false { didSet { imageView.isHidden = isPending; needsDisplay = true } }
    var isEnabled = true { didSet { alphaValue = isEnabled ? 1 : 0.5 } }
    var onClick: (() -> Void)?
    private let imageView = NSImageView()
    private let labelField = NSTextField(labelWithString: "")
    private let reasonField = NSTextField(labelWithString: "")

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        imageView.imageScaling = .scaleProportionallyDown
        imageView.wantsLayer = true
        imageView.layer?.backgroundColor = NSColor.white.cgColor
        imageView.layer?.cornerRadius = 4
        labelField.font = .systemFont(ofSize: 12)
        labelField.alignment = .center
        labelField.lineBreakMode = .byTruncatingTail
        reasonField.font = .systemFont(ofSize: 10)
        reasonField.textColor = .systemOrange
        reasonField.alignment = .center
        reasonField.lineBreakMode = .byTruncatingTail
        reasonField.isHidden = true
        [imageView, labelField, reasonField].forEach(addSubview)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func mouseDown(with event: NSEvent) { if isEnabled { onClick?() } }
    override func accessibilityPerformPress() -> Bool { if isEnabled { onClick?() }; return isEnabled }

    override func layout() {
        super.layout()
        let labelHeight: CGFloat = 16
        let reasonHeight: CGFloat = reasonField.isHidden ? 0 : 13
        if isAdd {
            labelField.frame = NSRect(x: 4, y: (bounds.height - labelHeight) / 2, width: bounds.width - 8, height: labelHeight)
            return
        }
        if isPending {
            labelField.frame = NSRect(x: 6, y: bounds.height / 2 - labelHeight - 2, width: bounds.width - 12, height: labelHeight)
            reasonField.frame = NSRect(x: 6, y: bounds.height / 2 + 2, width: bounds.width - 12, height: 13)
            return
        }
        imageView.frame = NSRect(x: 6, y: 6, width: bounds.width - 12, height: bounds.height - 12 - labelHeight - reasonHeight)
        labelField.frame = NSRect(x: 4, y: bounds.height - 4 - labelHeight - reasonHeight, width: bounds.width - 8, height: labelHeight)
        reasonField.frame = NSRect(x: 4, y: bounds.height - 4 - reasonHeight, width: bounds.width - 8, height: reasonHeight)
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: isSelected || proposed ? 1 : 0.5, dy: isSelected || proposed ? 1 : 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
        if isAdd || isPending { path.setLineDash([4, 3], count: 2, phase: 0) }
        path.lineWidth = isSelected || proposed ? 2 : 1
        (isSelected ? NSColor.controlAccentColor : proposed ? NSColor.systemOrange : PlanTheme.wash(dark: 0.25, light: 0.22)).setStroke()
        path.stroke()
    }
}

/// A plain container laid out top-down, like the block itself.
final class FlippedBox: NSView {
    override var isFlipped: Bool { true }
}
