import AppKit
import SwiftUI

/// What the styler leaves on an architecture block's hidden source lines (`.planArch`): the body
/// between the fences, which of the plan's blocks with that body this is, and the height the lines
/// were held to. One object per block, on every line of it.
final class PlanArchRef: NSObject {
    let body: String
    let ordinal: Int
    let height: CGFloat
    /// What the human's edits did to the block's lines; the block is one picture, so the edit lane
    /// marks it as a whole, as a visual block's (`VisualEditBar`).
    let edit: VisualEdit
    init(body: String, ordinal: Int, height: CGFloat, edit: VisualEdit = []) {
        self.body = body; self.ordinal = ordinal; self.height = height; self.edit = edit
    }
}

extension NSAttributedString.Key {
    /// An architecture block's hidden source (`PlanArchRef`): `ArchBlockOverlay` lays the viewer
    /// over exactly these lines.
    static let planArch = NSAttributedString.Key("FlightDeck.planArch")
}

/// Lays the architecture viewer over each `fd-arch` block in the plan, the way `VisualBlockOverlay`
/// lays a visual over its block (V-R1, the table pattern): the styler hides the block's source and
/// holds its lines to the viewer's height, and this puts a view in exactly that band, read back
/// from TextKit after every restyle, scroll and layout pass. A block whose source shows (the caret
/// is in it, or it was never closed) has no `.planArch`, so no view: it goes the moment the source shows.
///
/// A block's model (filter, chips, open rows) lives here, keyed by its body and ordinal, so typing
/// elsewhere in the plan keeps it. The viewer reports its height as rows open and close; the
/// editor styles the block again to that height (`onHeightsChanged`).
@MainActor
final class ArchBlockOverlay {
    unowned let view: PlanNSTextView

    /// Task chips by entry key, and what selecting one does (the Mac selects it in the inspector).
    var taskChips: [String: [ArchTaskChip]] = [:] { didSet { if taskChips != oldValue { for m in models.values { m.taskChips = taskChips } } } }
    var onSelectTask: ((String) -> Void)? { didSet { for m in models.values { m.onSelectTask = onSelectTask } } }
    /// A viewer's height changed: the editor restyles the blocks.
    var onHeightsChanged: (() -> Void)?

    private var models: [String: ArchViewModel] = [:]
    private(set) var blocks: [String: NSHostingView<ArchOutlineView>] = [:]

    init(view: PlanNSTextView) { self.view = view }

    private static func key(_ body: String, _ ordinal: Int) -> String { "\(ordinal)|\(body)" }

    private func model(body: String, ordinal: Int) -> ArchViewModel {
        let key = Self.key(body, ordinal)
        if let model = models[key] { return model }
        let model = ArchViewModel(body: body, style: .plan)
        model.taskChips = taskChips
        model.onSelectTask = onSelectTask
        model.onHeight = { [weak self] _ in self?.heightsChanged() }
        models[key] = model
        return model
    }

    private var restylePending = false

    /// A viewer reported a new height from inside its layout pass: the plan is styled to it on the
    /// next turn of the run loop, once, however many viewers and rows asked.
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

    /// The height the styler holds a block's lines to: the viewer's own once it has drawn, else an
    /// estimate from its rows, until the first layout reports the real one.
    func height(body: String, ordinal: Int) -> CGFloat {
        let model = model(body: body, ordinal: ordinal)
        if model.height > 0 { return model.height }
        return CGFloat(model.state.rows.count) * 22 + 110
    }

    /// Puts every block's view in its band now and removes the views of blocks that are gone or
    /// whose source shows.
    func refresh() {
        guard let storage = view.textStorage else { return }
        var seen = Set<String>()
        storage.enumerateAttribute(.planArch, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            guard let ref = value as? PlanArchRef, let band = view.visualBlocks.band(for: range, attribute: .planArch) else { return }
            let key = Self.key(ref.body, ref.ordinal)
            seen.insert(key)
            let host: NSHostingView<ArchOutlineView>
            if let existing = blocks[key] {
                host = existing
            } else {
                host = NSHostingView(rootView: ArchOutlineView(model: model(body: ref.body, ordinal: ref.ordinal)))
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
        // Each edit of a block's source makes a new body, hence a new model: the ones no longer
        // drawn are kept for a while (the caret leaving a block shows it as it was) and then let go.
        if models.count > 24 { for key in models.keys where !seen.contains(key) { models[key] = nil } }
    }

    /// Every view leaves the text view (the editor is going away).
    func tearDown() {
        for host in blocks.values { host.removeFromSuperview() }
        blocks = [:]
    }
}
