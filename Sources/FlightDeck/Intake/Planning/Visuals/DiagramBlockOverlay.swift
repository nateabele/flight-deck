import AppKit
import CryptoKit
import FleetKit
import IntakeKit
import SwiftUI

/// What the styler leaves on an inline diagram's hidden source lines (`.planDiagram`): the fence's
/// body, which of the plan's diagrams with that body this is, and the height the lines were held
/// to. One object per block, on every line of it, as `PlanArchRef`.
final class PlanDiagramRef: NSObject {
    let source: String
    let ordinal: Int
    let height: CGFloat
    let edit: VisualEdit
    init(source: String, ordinal: Int, height: CGFloat, edit: VisualEdit = []) {
        self.source = source; self.ordinal = ordinal; self.height = height; self.edit = edit
    }
}

extension NSAttributedString.Key {
    /// An inline diagram's hidden source (`PlanDiagramRef`): `DiagramBlockOverlay` lays its card
    /// over exactly these lines.
    static let planDiagram = NSAttributedString.Key("FlightDeck.planDiagram")
}

/// One Mermaid fence as a visual store holding a single revision, so `VisualRenderHost` draws it
/// the way it draws a stored visual: the same `fdvisual:` page, content rules, non-persistent
/// store and one-draw-at-a-time queue. Nothing is written anywhere.
struct InlineDiagramStore: VisualStoreReading {
    static let entry = "diagram.mmd"
    let id: VisualID
    let source: Data

    init(source: String) {
        self.source = Data(source.utf8)
        let digest = SHA256.hash(data: self.source).prefix(8).map { String(format: "%02x", $0) }.joined()
        id = VisualID(rawValue: "inline-\(digest)")!
    }

    private var manifest: VisualManifest {
        VisualManifest(provider: "fd.diagram.mermaid", providerVersion: "inline", kind: "mermaid", title: "Diagram",
                       entry: Self.entry, states: ["default"], sizes: ["default"], madeOnCheckpoint: 0, madeBy: .you,
                       files: [VisualFileEntry(path: Self.entry, size: Int64(source.count),
                                               sha256: SHA256.hash(data: source).map { String(format: "%02x", $0) }.joined())])
    }

    func visuals() -> [VisualID] { [id] }
    func blockState(_ id: VisualID) -> BlockState? { nil }
    func blockState(_ id: VisualID, checkpoint: Int) -> BlockState? { nil }
    func revisions(_ id: VisualID) -> [Int] { id == self.id ? [1] : [] }
    func revision(_ id: VisualID, r: Int) -> VisualRevision? {
        id == self.id && r == 1 ? VisualRevision(id: id, r: 1, manifest: manifest) : nil
    }
    func read(_ id: VisualID, r: Int, name: String, offset: Int64, limit: Int) -> VisualFileSlice? {
        guard id == self.id, r == 1, name == Self.entry, offset >= 0, limit >= 0, offset <= Int64(source.count) else { return nil }
        let start = Int(offset), end = min(source.count, start + limit)
        return VisualFileSlice(data: source.subdata(in: start..<end), size: Int64(source.count))
    }
}

/// The pictures of inline diagrams, by source, drawn once each by `VisualRenderHost.shared` and
/// shared by every editor. Bounded; a source that will not draw is remembered as its message.
@MainActor
final class DiagramPictures {
    static let shared = DiagramPictures()

    enum Outcome {
        case drawn(NSImage)
        case failed(String)
    }

    private var outcomes: [String: Outcome] = [:]
    private var order: [String] = []
    private var waiting: [String: [(Outcome) -> Void]] = [:]
    private let limit = 48
    var host: VisualRenderHost = .shared

    func cached(_ source: String) -> Outcome? { outcomes[source] }

    /// The picture of `source`, now if drawn before, else once the host has drawn it.
    func picture(_ source: String, then done: @escaping (Outcome) -> Void) {
        if let outcome = outcomes[source] { done(outcome); return }
        if waiting[source] != nil { waiting[source]?.append(done); return }
        waiting[source] = [done]
        let store = InlineDiagramStore(source: PlanDiagram(language: .mermaid, source: source).drawable)
        Task { @MainActor in
            let outcome: Outcome
            do {
                let shot = try await host.render(store.id, r: 1, key: VisualSnapshotKey(state: "default", size: "default"), store: store)
                if case .failed(let message, _) = shot.status {
                    outcome = .failed(message)
                } else if let image = NSImage(data: shot.png) {
                    // Points, not pixels: the snapshot is taken at the screen's scale.
                    let scale = shot.pixelSize.width > 0 && image.size.width > 0 ? shot.pixelSize.width / image.size.width : 2
                    image.size = NSSize(width: shot.pixelSize.width / max(scale, 1), height: shot.pixelSize.height / max(scale, 1))
                    outcome = .drawn(image)
                } else {
                    outcome = .failed("The diagram could not be drawn.")
                }
            } catch {
                outcome = .failed("The diagram could not be drawn (\(error)).")
            }
            self.store(outcome, for: source)
            for done in self.waiting.removeValue(forKey: source) ?? [] { done(outcome) }
        }
    }

    private func store(_ outcome: Outcome, for source: String) {
        outcomes[source] = outcome
        order.removeAll { $0 == source }
        order.append(source)
        while order.count > limit { outcomes[order.removeFirst()] = nil }
    }
}

/// A diagram card's model on the Mac: the shared card model plus the picture.
@MainActor
final class MacDiagramModel: ObservableObject {
    let card: DiagramCardModel
    @Published var image: NSImage?

    init(source: String) {
        card = DiagramCardModel(diagram: PlanDiagram(language: .mermaid, source: source))
        switch DiagramPictures.shared.cached(source) {
        case .drawn(let image)?: self.image = image; card.phase = .drawn
        case .failed(let message)?: card.phase = .failed(message)
        case nil:
            DiagramPictures.shared.picture(source) { [weak self] outcome in
                guard let self else { return }
                switch outcome {
                case .drawn(let image): self.image = image; self.card.phase = .drawn
                case .failed(let message): self.card.phase = .failed(message)
                }
            }
        }
    }
}

/// The Mac's card: the shared chrome around the still picture. A still, not a live page, so the
/// plan scrolls over it without the web view taking the wheel.
struct MacDiagramCard: View {
    @ObservedObject var model: MacDiagramModel
    @ObservedObject var card: DiagramCardModel
    var onExpand: () -> Void

    /// Tall sequence diagrams are shown scaled to this; Open larger shows them whole.
    static let maxPictureHeight: CGFloat = 620

    init(model: MacDiagramModel, onExpand: @escaping () -> Void) {
        self.model = model
        card = model.card
        self.onExpand = onExpand
    }

    var body: some View {
        DiagramCardView(model: card, onExpand: onExpand, onCopy: copy) {
            if let image = model.image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: image.size.width, maxHeight: min(image.size.height, Self.maxPictureHeight))
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2, perform: onExpand)
                    .accessibilityLabel(card.diagram.title)
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 120)
            }
        }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(card.diagram.source, forType: .string)
    }
}

/// Lays a diagram card over each inline Mermaid fence in the plan, the way `ArchBlockOverlay` lays
/// the architecture viewer over an `fd-arch` block: the styler hides the fence's source and holds
/// its lines to the card's height; this puts the card in exactly that band, read back from TextKit
/// after every restyle, scroll and layout pass. A fence whose source shows (the caret is in it, or
/// it was never closed) has no `.planDiagram`, so no card.
@MainActor
final class DiagramBlockOverlay {
    unowned let view: PlanNSTextView
    /// A card's height changed: the editor restyles the blocks.
    var onHeightsChanged: (() -> Void)?

    private var models: [String: MacDiagramModel] = [:]
    private(set) var blocks: [String: NSHostingView<MacDiagramCard>] = [:]
    private var restylePending = false

    init(view: PlanNSTextView) { self.view = view }

    private static func key(_ source: String, _ ordinal: Int) -> String { "\(ordinal)|\(source)" }

    private func model(source: String, ordinal: Int) -> MacDiagramModel {
        let key = Self.key(source, ordinal)
        if let model = models[key] { return model }
        let model = MacDiagramModel(source: source)
        model.card.onHeight = { [weak self] _ in self?.heightsChanged() }
        models[key] = model
        return model
    }

    private func heightsChanged() {
        guard !restylePending else { return }
        restylePending = true
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                self?.restylePending = false
                self?.onHeightsChanged?()
            }
        }
    }

    /// The height the styler holds a fence's lines to: the card's own once it has laid out, else
    /// an estimate until the first layout reports the real one.
    func height(source: String, ordinal: Int) -> CGFloat {
        let model = model(source: source, ordinal: ordinal)
        if model.card.height > 0 { return model.card.height }
        if let image = model.image { return min(image.size.height, MacDiagramCard.maxPictureHeight) + 62 }
        return 180
    }

    func refresh() {
        guard let storage = view.textStorage else { return }
        var seen = Set<String>()
        storage.enumerateAttribute(.planDiagram, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            guard let ref = value as? PlanDiagramRef, let band = view.visualBlocks.band(for: range, attribute: .planDiagram) else { return }
            let key = Self.key(ref.source, ref.ordinal)
            seen.insert(key)
            let host: NSHostingView<MacDiagramCard>
            if let existing = blocks[key] {
                host = existing
            } else {
                let model = model(source: ref.source, ordinal: ref.ordinal)
                host = NSHostingView(rootView: MacDiagramCard(model: model) { [weak self] in self?.expand(model) })
                host.sizingOptions = []
                view.addSubview(host)
                blocks[key] = host
            }
            if host.frame != band { host.frame = band }
        }
        for (key, host) in blocks where !seen.contains(key) {
            host.removeFromSuperview()
            blocks[key] = nil
        }
        if models.count > 24 { for key in models.keys where !seen.contains(key) { models[key] = nil } }
    }

    func tearDown() {
        for host in blocks.values { host.removeFromSuperview() }
        blocks = [:]
    }

    private func expand(_ model: MacDiagramModel) {
        guard let image = model.image else { return }
        DiagramWindow.show(image: image, title: model.card.diagram.title, over: view.window)
    }
}

/// Open larger: the picture at its full size in a window of its own, zoomable (pinch, or ⌘+/⌘−
/// through the scroll view's magnification), on white paper.
@MainActor
enum DiagramWindow {
    private static var open: [NSWindow] = []

    static func show(image: NSImage, title: String, over parent: NSWindow?) {
        let screen = parent?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1400, height: 900)
        let pad: CGFloat = 24
        let size = NSSize(width: min(image.size.width + pad * 2, screen.width * 0.9),
                          height: min(image.size.height + pad * 2, screen.height * 0.9))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        let imageView = NSImageView(frame: NSRect(x: pad, y: pad, width: image.size.width, height: image.size.height))
        imageView.image = image
        imageView.imageScaling = .scaleProportionallyUpOrDown
        let paper = NSView(frame: NSRect(x: 0, y: 0, width: image.size.width + pad * 2, height: image.size.height + pad * 2))
        paper.wantsLayer = true
        paper.layer?.backgroundColor = NSColor.white.cgColor
        paper.addSubview(imageView)
        let scroll = NSScrollView(frame: NSRect(origin: .zero, size: size))
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.allowsMagnification = true
        scroll.minMagnification = 0.25
        scroll.maxMagnification = 6
        scroll.backgroundColor = .white
        scroll.documentView = paper
        window.contentView = scroll
        if let parent {
            window.setFrameOrigin(NSPoint(x: parent.frame.midX - size.width / 2, y: parent.frame.midY - size.height / 2))
        } else {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        open.append(window)
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { note in
            MainActor.assumeIsolated { open.removeAll { $0 === note.object as? NSWindow } }
        }
    }
}
